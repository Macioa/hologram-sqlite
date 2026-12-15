defmodule Hologram.DB.Adapter.SQLite.Table do
  @moduledoc false

  # What a session's SQLite needs to know of an entity type: its table, how a value is stored there,
  # and which writes of the type can't be buffered. Worked out once per type from the mapping the
  # PostgreSQL schema is derived from, so the two can't name different columns.
  #
  # Values are kept in SQLite's native forms: ids and uuids as 16-byte blobs, instants as integer
  # microseconds, dates as integer days. Nothing is kept as JSON, so a type with a :map attribute
  # isn't buffered at all. The revisions are the framework's own and are kept as one blob.

  alias Hologram.Auth.RoleGrant
  alias Hologram.DB
  alias Hologram.DB.Codec
  alias Hologram.DB.Mapper
  alias Hologram.DB.Revisions
  alias Hologram.Entity
  alias Hologram.Entity.Derived
  alias Hologram.Entity.Metadata
  alias Hologram.Entity.Model
  alias Hologram.Query.Stage
  alias Hologram.Query.Window
  alias Hologram.Reflection

  @generation_key {__MODULE__, :generation}

  @midnight ~T[00:00:00.000000]

  @storage %{
    boolean: "INTEGER",
    date: "INTEGER",
    datetime: "INTEGER",
    enum: "TEXT",
    float: "REAL",
    id: "BLOB",
    integer: "INTEGER",
    string: "TEXT",
    time: "INTEGER",
    uuid: "BLOB"
  }

  @type t :: %{atom => any}

  @doc """
  Returns the table of the given entity type, or :direct for a type whose writes all go to
  PostgreSQL: users, role grants, jobs, and a type with an attribute SQLite would hold as JSON.
  """
  @spec fetch(module) :: t | :direct
  def fetch(entity_type) do
    cached({__MODULE__, generation(), entity_type}, fn -> build(entity_type) end)
  end

  @doc """
  Makes every table be worked out again, for when the data model changed under a live reload.
  """
  @spec reset() :: :ok
  def reset, do: :persistent_term.put(@generation_key, generation() + 1)

  @doc """
  Returns what the read rules of the given types read beside the row itself: the types of the related
  rows, and whether any of them is read as a set rather than through a reference of the row's.
  """
  @spec read_rules(list(module)) :: %{sets?: boolean, types: list(module)}
  def read_rules(entity_types) do
    rules =
      for entity_type <- entity_types do
        cached({__MODULE__, generation(), :rules, entity_type}, fn -> build_rules(entity_type) end)
      end

    types = Enum.flat_map(rules, & &1.types)

    %{sets?: Enum.any?(rules, & &1.sets?), types: Enum.uniq(types)}
  end

  @doc """
  Returns how the given relationship or inverse is stored.
  """
  @spec relationship_kind(module, atom) :: :to_one | :to_many | {:inverse, map}
  def relationship_kind(entity_type, name) do
    inverse = Entity.inverse_relationship(entity_type, name)

    cond do
      inverse -> {:inverse, inverse}
      is_list(relationship_target(entity_type, name)) -> :to_many
      true -> :to_one
    end
  end

  @doc """
  Returns the field that holds the id of the given to-one relationship's row.
  """
  @spec reference_field(atom) :: atom
  def reference_field(name), do: String.to_existing_atom("#{name}_id")

  @doc """
  Returns the names of the sets a browser's row of the type holds the ids of.
  """
  @spec set_names(module) :: list(atom)
  def set_names(entity_type) do
    entity_type
    |> Entity.includable_names()
    |> Enum.filter(fn name ->
      case relationship_kind(entity_type, name) do
        :to_one -> false
        :to_many -> true
        {:inverse, inverse} -> not inverse.reference?
      end
    end)
  end

  @doc """
  Returns the types whose rows a session can hold and that refer to a user, each with the fields that
  do.
  """
  @spec owned_types(list(module)) :: list({module, list(atom)})
  def owned_types(entity_types) do
    user_entity = Model.user_entity()

    for entity_type <- entity_types,
        user_entity != nil and fetch(entity_type) != :direct,
        fields =
          for(
            {name, ^user_entity, _opts} <- entity_type.__relationships__(),
            do: reference_field(name)
          ),
        fields != [],
        do: {entity_type, fields}
  end

  @doc """
  Returns the values of the given entity, in the order of the table's columns and its revisions last.
  """
  @spec encode_row(t, struct) :: list(any)
  def encode_row(table, entity) do
    meta =
      :erlang.term_to_binary({entity.__meta__.revisions, entity.__meta__.waiting},
        minor_version: 2
      )

    encode_columns(table.columns, entity, [{:blob, meta}])
  end

  @doc """
  Returns the entity the given stored values hold.
  """
  @spec decode_row(t, list(any)) :: struct
  def decode_row(table, values), do: decode_columns(table.columns, values, table.blank)

  @doc """
  Returns the given id as the table stores it.
  """
  @spec encode_id(String.t()) :: {:blob, binary}
  def encode_id(id), do: {:blob, Codec.encode(id, :id)}

  @doc """
  Returns true when the given entity sets a unique key of its type, which only PostgreSQL can judge.
  A key with a nil in it conflicts with nothing, unless the key counts nil as a value.
  """
  @spec sets_unique?(t, struct) :: boolean
  def sets_unique?(table, entity) do
    Enum.any?(table.uniques, fn {fields, nulls_distinct?} ->
      not nulls_distinct? or Enum.all?(fields, &(Map.fetch!(entity, &1) != nil))
    end)
  end

  @doc """
  Returns true when one of the given fields is part of a unique key of the type.
  """
  @spec unique_field?(t, list(atom)) :: boolean
  def unique_field?(table, names) do
    Enum.any?(table.uniques, fn {fields, _nulls_distinct?} ->
      Enum.any?(names, &(&1 in fields))
    end)
  end

  defp build(entity_type) do
    mapping = Map.fetch!(DB.mapping(), entity_type)
    stored = Enum.reject(mapping.columns, &(&1.source == :revisions or Mapper.derived?(&1)))

    if entity_type in [RoleGrant, Model.user_entity()] or Reflection.job?(entity_type) or
         not Enum.all?(stored, &Map.has_key?(@storage, &1.type)) do
      :direct
    else
      build(entity_type, mapping, stored)
    end
  end

  defp build(entity_type, mapping, stored) do
    fields = Map.new(stored, &{&1.name, field_name(&1)})
    settable = Enum.filter(stored, &Revisions.settable?/1)
    name = Mapper.quote_identifier(mapping.table)
    names = Enum.map(stored, &Mapper.quote_identifier(&1.name)) ++ [~s|"$meta"|]
    slots = Enum.map_join(1..(length(names) + 2), ", ", &"?#{&1}")

    uniques =
      for {_index, %{unique: true} = index} <- mapping.indexes do
        {Enum.map(index.columns, &Map.fetch!(fields, &1)), index.nulls_distinct}
      end

    %{
      blank: struct(entity_type),
      columns: Enum.map(stored, &{Map.fetch!(fields, &1.name), &1.type}),
      ddl: ddl(name, stored),
      delete: ~s|DELETE FROM #{name} WHERE "id" = ?1|,
      entity_type: entity_type,
      get: ~s|SELECT "$dirty", "$at", #{Enum.join(names, ", ")} FROM #{name} WHERE "id" = ?1|,
      held:
        ~s|SELECT "$dirty", "$at", #{Enum.join(names, ", ")} FROM #{name} WHERE "$dirty" = 1 OR ("$dirty" = 0 AND "$at" >= ?1)|,
      integers: for(column <- settable, column.type == :integer, do: fields[column.name]),
      prune: ~s|DELETE FROM #{name} WHERE "$dirty" <> 1 AND "$at" < ?1|,
      put:
        ~s|INSERT OR REPLACE INTO #{name} ("$dirty", "$at", #{Enum.join(names, ", ")}) VALUES (#{slots})|,
      settable: Enum.map(settable, &fields[&1.name]),
      uniques: uniques
    }
  end

  # Embedding the rows its rules read in a query of the type is how a page finds them too.
  defp build_rules(entity_type) do
    %{include: include} =
      entity_type
      |> Stage.normalize()
      |> Window.embed(true)

    types =
      include
      |> Map.values()
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(&Window.entity_types/1)
      |> Enum.uniq()

    %{sets?: reads_set?(entity_type, include), types: types}
  end

  defp reads_set?(entity_type, include) do
    Enum.any?(include, fn {name, sub_term} ->
      sub_term == nil or Derived.declared?(entity_type, name) or
        relationship_kind(entity_type, name) != :to_one or
        reads_set?(sub_term.entity, sub_term.include)
    end)
  end

  defp relationship_target(entity_type, name) do
    {^name, target, _opts} = List.keyfind(entity_type.__relationships__(), name, 0)

    target
  end

  defp cached(key, fun) do
    case :persistent_term.get(key, nil) do
      nil ->
        value = fun.()
        :persistent_term.put(key, value)
        value

      value ->
        value
    end
  end

  defp check(%{type: :boolean}, quoted), do: " CHECK (#{quoted} IN (0, 1))"

  defp check(%{type: :enum, enum_values: [_first | _rest] = values}, quoted) do
    labels = Enum.map_join(values, ", ", &"'#{String.replace(label(&1), "'", "''")}'")

    " CHECK (#{quoted} IN (#{labels}))"
  end

  defp check(_column, _quoted), do: ""

  # The sequence numbers are PostgreSQL's to give, so a row that hasn't reached it has none.
  defp ddl(name, stored) do
    columns =
      Enum.map_join(stored, ", ", fn column ->
        quoted = Mapper.quote_identifier(column.name)
        null = if column.null or Mapper.sequence?(column), do: "", else: " NOT NULL"
        key = if column.name == "id", do: " PRIMARY KEY", else: ""

        "#{quoted} #{@storage[column.type]}#{key}#{null}#{check(column, quoted)}"
      end)

    ~s|CREATE TABLE IF NOT EXISTS #{name} ("$dirty" INTEGER NOT NULL, "$at" INTEGER NOT NULL, #{columns}, "$meta" BLOB NOT NULL) STRICT, WITHOUT ROWID|
  end

  defp decode(nil, _type), do: nil
  defp decode(value, :boolean), do: value == 1
  defp decode(value, :date), do: Date.from_gregorian_days(value)
  defp decode(value, :datetime), do: DateTime.from_unix!(value, :microsecond)
  defp decode(value, :time), do: Time.add(@midnight, value, :microsecond)
  defp decode(value, type), do: Codec.decode(value, type)

  defp decode_columns([{field, type} | columns], [value | values], entity) do
    decode_columns(columns, values, Map.put(entity, field, decode(value, type)))
  end

  defp decode_columns([], [meta], entity) do
    {revisions, waiting} = :erlang.binary_to_term(meta)

    %{entity | __meta__: %Metadata{revisions: revisions, waiting: waiting}}
  end

  defp encode(nil, _type), do: nil
  defp encode(true, :boolean), do: 1
  defp encode(false, :boolean), do: 0
  defp encode(value, :date), do: Date.to_gregorian_days(value)
  defp encode(value, :datetime), do: DateTime.to_unix(value, :microsecond)
  defp encode(value, :time), do: Time.diff(value, @midnight, :microsecond)
  defp encode(value, type) when type in [:id, :uuid], do: {:blob, Codec.encode(value, type)}
  defp encode(value, type), do: Codec.encode(value, type)

  defp encode_columns([{field, type} | columns], entity, rest) do
    [encode(Map.fetch!(entity, field), type) | encode_columns(columns, entity, rest)]
  end

  defp encode_columns([], _entity, rest), do: rest

  defp field_name(%{source: :system, name: name}), do: String.to_existing_atom(name)
  defp field_name(%{source: {:attribute, name}}), do: name
  defp field_name(%{source: {:relationship, name}}), do: String.to_existing_atom("#{name}_id")

  defp generation, do: :persistent_term.get(@generation_key, 0)

  defp label(value) when is_binary(value), do: value
  defp label(value), do: Codec.encode(value, :enum)
end
