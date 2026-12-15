defmodule Hologram.DB.Adapter.SQLite.Writes do
  @moduledoc false

  # Turns a write into a change the session's SQLite can take, or into :direct when it can't: a type or
  # a value only PostgreSQL can judge, or a write the rules or the validations would refuse. A write
  # that goes direct is refused by the code that refuses it without the buffer. So is one the bus couldn't
  # judge when it lands it (see Hologram.DB.Adapter.SQLite.Bulk.bufferable?/1).

  alias Hologram.Auth.Context
  alias Hologram.DB.Adapter.SQLite.Bulk
  alias Hologram.DB.Adapter.SQLite.Reader
  alias Hologram.DB.Adapter.SQLite.Session
  alias Hologram.DB.Adapter.SQLite.Table
  alias Hologram.DB.Authority
  alias Hologram.DB.Clock
  alias Hologram.Entity
  alias Hologram.Entity.Metadata
  alias Hologram.Policy

  @type result :: {:ok, map} | :direct

  @doc """
  Returns the change that creates the given entity.
  """
  @spec create(struct, Session.id()) :: result
  def create(%entity_type{} = entity, session_id) do
    with %{} = table <- Table.fetch(entity_type),
         filled = Entity.fill_server_only(entity),
         true <- creatable?(table, filled),
         row = stamp(table, filled),
         true <- allowed(session_id, entity, :create, row) != :no do
      stamp = DateTime.to_unix(row.created_at, :microsecond)

      %{
        actor: Context.actor_user_id(),
        claim: entity.__meta__.claim,
        entity: %{filled | __meta__: %{entity.__meta__ | stamp: stamp}},
        entity_type: entity_type,
        id: entity.id,
        kind: :create,
        row: row
      }
      |> bufferable()
    else
      _not_buffered -> :direct
    end
  end

  @doc """
  Returns the change that sets the given values and adds the given amounts on the given row.
  """
  @spec update(struct, struct, map, map, Session.id()) :: result
  def update(%entity_type{} = entity, row, values, deltas, session_id) do
    names = Map.keys(values) ++ Map.keys(deltas)

    with %{} = table <- Table.fetch(entity_type),
         true <- updatable?(table, names, deltas),
         true <- valid_update?(row, values, deltas),
         true <- allowed(session_id, entity, {:update, names}, row) != :no do
      %{
        actor: Context.actor_user_id(),
        claim: entity.__meta__.claim,
        deltas: deltas,
        entity_type: entity_type,
        id: row.id,
        kind: :update,
        stamp: Clock.stamp(),
        values: values
      }
      |> bufferable()
    else
      _not_buffered -> :direct
    end
  end

  @doc """
  Returns the change that deletes the given row.
  """
  @spec delete(struct, struct, Session.id()) :: result
  def delete(%entity_type{} = entity, row, session_id) do
    with %{} <- Table.fetch(entity_type),
         true <- allowed(session_id, entity, :delete, row) != :no do
      %{
        actor: Context.actor_user_id(),
        claim: entity.__meta__.claim,
        entity_type: entity_type,
        id: row.id,
        kind: :delete
      }
      |> bufferable()
    else
      _not_buffered -> :direct
    end
  end

  defp bufferable(change), do: if(Bulk.bufferable?(change), do: {:ok, change}, else: :direct)

  # :unknown is let through: PostgreSQL judges it when the write gets there, as it does every write.
  defp allowed(session_id, entity, operation, %entity_type{} = row) do
    if Authority.resolve(entity.__meta__.claim) == :rules do
      policy = Policy.build(entity_type)
      user_id = Context.actor_user_id()

      case operation do
        {:update, names} ->
          fields = Policy.changed_field_names(entity_type, names)

          if Policy.judges_change?(entity_type, fields),
            do: :unknown,
            else:
              all(fields, &Reader.judge(session_id, Policy.field_rules(policy, &1), row, user_id))

        name ->
          Reader.judge(session_id, Map.get(policy, name, []), row, user_id)
      end
    else
      :yes
    end
  end

  defp all(fields, fun) do
    answers = Enum.map(fields, fun)

    cond do
      :no in answers -> :no
      :unknown in answers -> :unknown
      true -> :yes
    end
  end

  defp creatable?(table, entity) do
    entity.__meta__.attribute_ops == %{} and entity.__meta__.relationship_ops == %{} and
      Entity.server_only_placeholder_field(table.entity_type, entity) == nil and
      Entity.validate(entity) == :ok and not Table.sets_unique?(table, entity)
  end

  # What the insert makes of the entity, short of the numbers PostgreSQL gives.
  defp stamp(table, entity) do
    stamp = entity.__meta__.stamp || Clock.stamp()
    now = DateTime.from_unix!(stamp, :microsecond)

    %{
      entity
      | __meta__: %Metadata{revisions: Map.new(table.settable, &{&1, stamp})},
        created_at: now,
        server_created_at: now,
        server_created_seq: nil,
        server_updated_at: now,
        server_updated_seq: nil,
        updated_at: now
    }
  end

  defp updatable?(table, names, deltas) do
    names != [] and Enum.all?(names, &(&1 in table.settable)) and
      Enum.all?(deltas, fn {name, amount} -> name in table.integers and is_integer(amount) end) and
      not Table.unique_field?(table, names)
  end

  defp valid_update?(%entity_type{} = row, values, deltas) do
    amounts_fit? = Enum.all?(deltas, fn {name, _amount} -> is_integer(Map.fetch!(row, name)) end)

    if amounts_fit? do
      moved = Map.new(deltas, fn {name, amount} -> {name, Map.fetch!(row, name) + amount} end)
      changes = Map.merge(values, moved)

      Entity.server_only_placeholder_field(entity_type, changes) == nil and
        Entity.validate(entity_type, changes) == :ok
    else
      false
    end
  end
end
