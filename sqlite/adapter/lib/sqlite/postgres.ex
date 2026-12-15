defmodule Hologram.DB.Adapter.SQLite.Postgres do
  @moduledoc false

  # What Hologram.DB.Adapter.SQLite.Bulk needs of Hologram's PostgreSQL side that Hologram keeps private
  # or does for one write at a time. It's kept here so that Hologram's own files don't change, which makes
  # it a copy to keep in step: of Hologram.DB.EntityOperations (how a row is encoded and what the log says
  # of it), Hologram.DB.Oplog (how the log is written), Hologram.DB.ModelHistory (how a data model is
  # recorded) and Hologram.Auth (how a role is looked up).
  #
  # All of it runs on the bus's Ecto repo, in the transaction the bus has open (see
  # Hologram.DB.Adapter.SQLite.Repo).

  import Ecto.Query, only: [from: 2]

  alias Hologram.DB.Adapter.SQLite.Repo
  alias Hologram.DB.Codec
  alias Hologram.DB.EntityOperations
  alias Hologram.DB.Mapper
  alias Hologram.DB.ModelHistory
  alias Hologram.DB.Oplog
  alias Hologram.DB.Revisions
  alias Hologram.DB.SortKey
  alias Hologram.Entity.Model
  alias Hologram.Runtime.Serializer

  # PostgreSQL takes 65,535 parameters in a statement.
  @max_params 65_000

  @doc """
  Appends the given effects to the log as `Hologram.DB.Oplog.append/1` does, but each with the writer it
  names instead of the ambient one: `:actor_id` as the log stores it and `:authority`. Every effect
  carries its `:seq`, taken with `take_seqs/1`.
  """
  @spec append_all(list(map)) :: :ok
  def append_all(effects) do
    data_model_id = data_model_id()

    effects
    |> Enum.map(&log_row(&1, data_model_id))
    |> insert_all(Mapper.system_schema(), "oplog")

    Repo.query!("SELECT pg_notify($1, '')", [Oplog.channel()])

    :ok
  end

  @doc """
  Returns what the log says of the given new row.
  """
  @spec create_effect(struct) :: map
  def create_effect(entity) do
    %{
      entity_id: entity.id,
      entity_type: entity.__struct__,
      new_data: declared_data(entity),
      op: :create,
      server_written_at: entity.server_created_at,
      written_at: entity.created_at
    }
  end

  @doc """
  Returns what the log says of the given deleted row, short of when it was deleted.
  """
  @spec delete_effect(struct) :: map
  def delete_effect(entity) do
    times =
      Map.take(entity, [:created_at, :server_created_at, :server_updated_at, :updated_at])

    old_data =
      entity
      |> declared_data()
      |> Map.merge(times)

    %{
      entity_id: entity.id,
      entity_type: entity.__struct__,
      old_data: old_data,
      op: :delete
    }
  end

  @doc """
  Returns what the given column holds for the given row, as a statement's parameter.
  """
  @spec encode_column(struct, map) :: any
  def encode_column(entity, %{source: {kind, attribute_name}} = column)
      when kind in [:search_key, :sort_key] do
    entity
    |> Map.fetch!(attribute_name)
    |> derived_value(kind)
    |> Codec.encode(column.type)
  end

  def encode_column(entity, column) do
    entity
    |> Map.fetch!(field_name(column))
    |> Codec.encode(column.type)
  end

  @doc """
  Returns the entity's field the given column is kept in.
  """
  @spec field_name(map) :: atom
  def field_name(%{source: :system, name: name}), do: String.to_existing_atom(name)

  def field_name(%{source: {:attribute, name}}), do: name

  def field_name(%{source: {:relationship, name}}), do: String.to_existing_atom("#{name}_id")

  @doc """
  Returns whether the given user, by canonical id, holds one of the given roles in the given scope, the
  grant share-locked until the caller's transaction ends.
  """
  # sobelow_skip ["SQL.Query"]
  @spec hold_grant?(String.t(), any, list(atom)) :: boolean
  def hold_grant?(_user_id, _scope, []), do: false

  def hold_grant?(user_id, scope, role_names) do
    role_values = Enum.map(role_names, &Codec.encode(&1, :enum))
    user_id = Codec.encode(user_id, :id)

    query =
      from(g in "hologram_role_grant",
        where: g.user_id == ^user_id and g.role in ^role_values,
        lock: "FOR SHARE",
        select: 1
      )

    Repo.run(&(&1.all(scope_condition(query, scope), prefix: Mapper.data_schema()) != []))
  end

  @doc """
  Writes the given rows, each a map of column names to values, into the given table with
  Repo.insert_all/3, in as many statements as PostgreSQL's limit on parameters takes. The options go to
  insert_all/3.
  """
  @spec insert_all(list(map), String.t(), String.t(), keyword) :: :ok
  def insert_all(rows, schema, table, opts \\ [])

  def insert_all([], _schema, _table, _opts), do: :ok

  def insert_all([first | _rest] = rows, schema, table, opts) do
    per_statement = max(div(@max_params, map_size(first)), 1)

    rows
    |> Enum.chunk_every(per_statement)
    |> Enum.each(fn chunk ->
      Repo.run(& &1.insert_all(table, chunk, [prefix: schema] ++ opts))
    end)
  end

  @doc """
  Takes the given number of the log's serials, for the caller's transaction, and returns them in rising
  order.
  """
  @spec take_seqs(pos_integer) :: list(pos_integer)
  def take_seqs(count) do
    %Postgrex.Result{rows: rows} =
      Repo.query!("SELECT #{Oplog.next_seq_sql()} FROM generate_series(1, $1::int4)", [count])

    rows
    |> List.flatten()
    |> Enum.sort()
  end

  # A name that is no attribute's is a to-one reference, which holds an id.
  defp attribute_type(entity_type, name) do
    definitions = entity_type.__attributes__() ++ entity_type.__system_attributes__()

    case List.keyfind(definitions, name, 0) do
      nil -> :id
      {_name, type, _opts} -> type
    end
  end

  defp declared_data(entity) do
    for column <- EntityOperations.persisted_columns(entity.__struct__),
        Revisions.settable?(column),
        name = field_name(column),
        into: %{},
        do: {name, Map.fetch!(entity, name)}
  end

  defp derived_value(nil, _kind), do: nil

  defp derived_value(value, :search_key), do: SortKey.search_key(value)

  defp derived_value(value, :sort_key), do: SortKey.compute(value)

  defp encode_fields(fields, entity_type) do
    Map.new(fields, fn {name, value} ->
      {name, Codec.encode_json(value, attribute_type(entity_type, name))}
    end)
  end

  # The log entries of a model the database hasn't recorded yet need it recorded first, as
  # Hologram.DB.Oplog does.
  defp data_model_id do
    {digest, model} = Model.identified()
    encoded = ModelHistory.encode_digest(digest)

    find = fn ->
      Repo.run(fn repo ->
        repo.one(
          from(m in "data_model", where: m.digest == ^encoded, select: m.id),
          prefix: Mapper.system_schema()
        )
      end)
    end

    with nil <- find.() do
      record_model(encoded, model)
      find.()
    end
  end

  defp record_model(encoded, model) do
    row = %{
      definition: model |> Serializer.serialize_for_storage!() |> Jason.decode!(),
      digest: encoded,
      hologram_version: to_string(Application.spec(:hologram, :vsn)),
      recorded_at: DateTime.utc_now(:microsecond)
    }

    insert_all([row], Mapper.system_schema(), "data_model",
      conflict_target: [:digest],
      on_conflict: :nothing
    )
  end

  defp log_row(effect, data_model_id) do
    %{
      actor_id: effect.actor_id,
      authority: Atom.to_string(effect.authority),
      data_model_id: data_model_id,
      entity_id: Codec.encode(effect.entity_id, :id),
      entity_type: Codec.encode_enum_value(effect.entity_type),
      new_data: new_data(effect),
      old_data: old_data(effect),
      op: Atom.to_string(effect.op),
      replica_id: Codec.encode(effect[:replica_id], :uuid),
      seq: effect.seq,
      server_written_at: Codec.encode(effect.server_written_at, :datetime),
      write_batch_seq: effect[:write_batch_seq],
      written_at: Codec.encode(effect.written_at, :datetime)
    }
  end

  defp new_data(%{op: :delete}), do: nil

  defp new_data(effect), do: encode_fields(effect.new_data, effect.entity_type)

  defp old_data(%{old_data: old_data} = effect) when is_map(old_data),
    do: encode_fields(old_data, effect.entity_type)

  defp old_data(_effect), do: nil

  defp scope_condition(query, :global) do
    from(g in query, where: is_nil(g.entity_type) and is_nil(g.entity_id))
  end

  defp scope_condition(query, {:type, entity_type}) do
    type = Codec.encode_enum_value(entity_type)
    from(g in query, where: g.entity_type == ^type and is_nil(g.entity_id))
  end

  defp scope_condition(query, {:instance, entity_type, entity_id}) do
    {type, id} = {Codec.encode_enum_value(entity_type), Codec.encode(entity_id, :id)}
    from(g in query, where: g.entity_type == ^type and g.entity_id == ^id)
  end

  defp scope_condition(query, {:own, entity_type, entity_id}) do
    {type, id} = {Codec.encode_enum_value(entity_type), Codec.encode(entity_id, :id)}

    from(g in query,
      where: g.entity_type == ^type and (g.entity_id == ^id or is_nil(g.entity_id))
    )
  end
end
