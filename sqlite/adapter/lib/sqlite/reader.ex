defmodule Hologram.DB.Adapter.SQLite.Reader do
  @moduledoc false

  # What a session reads: its own rows from SQLite, the rest from the node's cache, and from PostgreSQL
  # what isn't cached. Nothing waits for a write of the session to reach PostgreSQL.
  #
  # A row asked for by its id is one or the other. A list is the cached one with the session's rows
  # laid over it: the rows the session holds take the place of the ones read, the ones it deleted
  # go, and the ones it made or changed into the list come in. The order and the bounds are then taken
  # again by Hologram.Query.Interpreter, which is kept identical to what PostgreSQL answers.
  #
  # Some questions only PostgreSQL can answer for a row it doesn't have yet: a filter or a rule reading
  # a set of other rows, a role, a derived field. They say so by throwing :needs_postgres, and are then
  # answered from what's cached, without waiting for the session's writes.

  require Hologram.Query

  alias Hologram.Auth
  alias Hologram.DB
  alias Hologram.DB.Adapter
  alias Hologram.DB.Adapter.SQLite.Cache
  alias Hologram.DB.Adapter.SQLite.Session
  alias Hologram.DB.Adapter.SQLite.Table
  alias Hologram.DB.QueryRunner
  alias Hologram.Entity
  alias Hologram.Entity.Derived
  alias Hologram.Entity.Validator
  alias Hologram.Policy
  alias Hologram.Policy.Evaluator
  alias Hologram.Query
  alias Hologram.Query.Interpreter
  alias Hologram.Query.Stage
  alias Hologram.Query.Window
  alias Hologram.Sync.Carry

  # A bounded list is read longer than asked by as many rows as the session can take out of it, rounded
  # up so that the next write doesn't make it another question to the cache.
  @spare_rows 16

  @type reader :: :trusted | {:user, any}

  @doc """
  Returns the row with the given id as the session's writes left it, whoever may read it, or nil.
  """
  @spec current_row(Session.id(), module, Entity.id()) :: struct | nil
  def current_row(session_id, entity_type, id) do
    case held_row(session_id, entity_type, id) do
      {:row, row, _stored?} -> row
      :deleted -> nil
      :miss -> stored_row(session_id, entity_type, id)
    end
  end

  @doc """
  Returns whether the rules allow the operation on the row, or :unknown when only PostgreSQL can tell.
  """
  @spec judge(Session.id(), list(map), struct, any) :: :yes | :no | :unknown
  def judge(session_id, rules, row, user_id) do
    actor_id = Auth.canonical_id(user_id)

    Enum.reduce_while(rules, :no, fn rule, answer ->
      case match_rule(session_id, rule, row, actor_id) do
        true -> {:halt, :yes}
        false -> {:cont, answer}
        :unknown -> {:cont, :unknown}
      end
    end)
  end

  @doc """
  Reads a query term for the session.
  """
  @spec read(Session.id(), Query.t(), reader) :: Adapter.QueryRunner.result()
  def read(session_id, term, reader) do
    with {:ok, id} <- asked_id(term),
         {:ok, row} <- read_one(session_id, term.entity, id, reader) do
      row
    else
      _not_one -> read_list(session_id, term, reader)
    end
  end

  @doc """
  Reads the entity with the given id as the given user sees it, from PostgreSQL.
  """
  @spec read_as(any, module, Entity.id()) :: struct | nil
  def read_as(user_id, entity_type, id) do
    entity_type
    |> by_id_term(id)
    |> QueryRunner.run_policied(DB.mapping(), user_id)
  end

  @doc """
  Returns the row the session wrote if the given reader may read it: `{:ok, row}`, `{:ok, nil}`, or
  :unknown when only PostgreSQL can tell.
  """
  @spec visible(Session.id(), struct, reader) :: {:ok, struct | nil} | :unknown
  def visible(_session_id, row, :trusted), do: {:ok, row}

  def visible(session_id, %entity_type{} = row, {:user, user_id}) do
    case judge(session_id, Map.get(Policy.build(entity_type), :read, []), row, user_id) do
      :yes -> {:ok, row}
      :no -> {:ok, nil}
      :unknown -> :unknown
    end
  end

  @doc """
  Returns what visible/3 does for a row PostgreSQL has a copy of. A rule only PostgreSQL can tell is
  answered by whether it lets the reader read that copy.
  """
  @spec visible_stored(Session.id(), struct, reader) :: struct | nil
  def visible_stored(session_id, %entity_type{} = row, reader) do
    case visible(session_id, row, reader) do
      {:ok, visible} ->
        visible

      :unknown ->
        %{types: types} = Table.read_rules([entity_type])
        not_before = Cache.written_at(session_id, types)
        {stored, _at} = cached_read(by_id_term(entity_type, row.id), reader, not_before)

        stored && row
    end
  end

  # ---- one row ----

  defp asked_id(%Query{
         cardinality: :one,
         filter: [{:id, :==, id}],
         include: include,
         skip: nil,
         source: nil
       })
       when is_binary(id) and include == %{},
       do: {:ok, id}

  defp asked_id(_term), do: :error

  defp by_id_term(entity_type, id) do
    entity_type
    |> Query.filter(id: ^id)
    |> Query.one()
    |> Stage.normalize()
  end

  defp held_row(session_id, entity_type, id) do
    if Cache.wrote?(session_id, entity_type),
      do: Session.fetch(session_id, entity_type, id),
      else: :miss
  end

  # The cache holds a row once for every user, and each user's rules are judged on it here.
  defp read_one(session_id, entity_type, id, reader) do
    case current_row(session_id, entity_type, id) do
      nil -> {:ok, nil}
      row -> visible(session_id, row, reader)
    end
  end

  # The session holds the rows it wrote until it closes, so a cached row of any age will do here.
  defp stored_row(_session_id, entity_type, id) do
    if Validator.attribute_value_valid?(id, :id) do
      {row, _at} =
        cached_read(
          by_id_term(entity_type, id),
          :trusted,
          0
        )

      row
    end
  end

  # ---- lists ----

  defp read_list(session_id, term, reader) do
    read_types = Window.entity_types(term)

    rules =
      if reader == :trusted,
        do: %{sets?: false, types: []},
        else: Table.read_rules(read_types)

    types = Enum.uniq(read_types ++ rules.types)

    held =
      if Enum.any?(types, &Cache.wrote?(session_id, &1)),
        do: Session.held(session_id, types),
        else: :none

    if held == :none do
      from_postgres(session_id, term, reader, types)
    else
      try do
        overlaid(session_id, term, reader, rules, held)
      catch
        # Answered from what's cached, without waiting for the session's writes: out-of-date data is
        # accepted.
        :needs_postgres ->
          {result, _at} = cached_read(term, reader, 0)
          result
      end
    end
  end

  defp from_postgres(session_id, term, reader, types) do
    {result, _at} = cached_read(term, reader, Cache.written_at(session_id, types))

    result
  end

  # A write on its way may change what the user may read of the rows PostgreSQL has. That isn't waited
  # for: the held rows are judged as they are, and out-of-date visibility is accepted.
  defp overlaid(session_id, term, reader, rules, held) do
    context = %{
      held: held,
      # The session's own rows are laid over whatever is cached, so only what they can't say has to be
      # newer: its writes past the buffer, and the rows the rules read.
      not_before: Cache.written_at(session_id, rules.types),
      reader: reader,
      session_id: session_id
    }

    run(term, context)
  end

  # Runs the term over the cached rows with the session's laid on top.
  defp run(%Query{} = term, context) do
    unless local?(term), do: throw(:needs_postgres)

    entries = Map.get(context.held, term.entity, [])

    if term.cardinality == :count,
      do: run_count(term, entries, context),
      else: run_rows(term, entries, context)
  end

  # Counted without the rows the session holds, which are then counted here.
  defp run_count(term, entries, context) do
    ids = Enum.map(entries, & &1.id)

    filter =
      if ids == [],
        do: term.filter,
        else: Stage.normalized_filter([{:id, :not_in, Enum.sort(ids)} | term.filter])

    {stored, _at} = base_read(%{term | filter: filter, skip: nil, take: nil}, context)

    held =
      Interpreter.run(
        %{term | skip: nil, take: nil},
        database(term, visible_rows(entries, context))
      )

    total = max(stored + held - (term.skip || 0), 0)

    if term.take, do: min(total, term.take), else: total
  end

  defp run_rows(term, entries, context) do
    skip = term.skip || 0
    take = if term.cardinality == :one, do: 1, else: term.take

    spare =
      entries
      |> length()
      |> Kernel./(@spare_rows)
      |> ceil()
      |> Kernel.*(@spare_rows)

    base_term = %{
      term
      | cardinality: :set,
        skip: nil,
        take: if(take, do: skip + take + spare)
    }

    {stored, at} = base_read(base_term, context)
    newer = newer_than(entries, at)
    newer_ids = MapSet.new(newer, & &1.id)

    kept = Enum.reject(stored, &MapSet.member?(newer_ids, &1.id))
    stored_by_id = Map.new(stored, &{&1.id, &1})
    rows = kept ++ visible_rows(newer, context)

    %{term | include: %{}}
    |> Interpreter.run(database(term, rows))
    |> embed(term.include, stored_by_id, at, context)
  end

  defp base_read(term, context) do
    cached_read(term, context.reader, context.not_before)
  end

  defp database(term, rows),
    do: %{facts: %{}, rows: %{term.entity => Map.new(rows, &{&1.id, &1})}}

  # What PostgreSQL's rows, read at the given moment, don't hold yet.
  defp newer_than(entries, at) do
    Enum.filter(entries, &(&1.change != nil or &1.at >= at))
  end

  defp visible_rows(entries, context) do
    Enum.flat_map(entries, fn
      %{row: nil} ->
        []

      %{row: row} ->
        case visible(context.session_id, row, context.reader) do
          {:ok, nil} -> []
          {:ok, visible} -> [visible]
          :unknown -> throw(:needs_postgres)
        end
    end)
  end

  # ---- includes ----

  defp embed(nil, _include, _stored, _at, _context), do: nil

  defp embed(rows, include, stored, at, context) when is_list(rows) do
    if include == %{},
      do: rows,
      else: Enum.map(rows, &embed(&1, include, stored, at, context))
  end

  defp embed(row, include, stored, at, context) do
    stored_row = Map.get(stored, row.id)

    Enum.reduce(include, row, fn {name, sub_term}, embedded ->
      if sub_term == nil or Derived.declared?(row.__struct__, name), do: throw(:needs_postgres)

      Map.put(embedded, name, included(row, stored_row, name, sub_term, at, context))
    end)
  end

  defp included(row, stored_row, name, sub_term, at, context) do
    case Table.relationship_kind(row.__struct__, name) do
      :to_one ->
        included_one(row, stored_row, name, sub_term, at, context)

      {:inverse, %{reference?: true} = inverse} ->
        included_inverse(row, stored_row, name, inverse, sub_term, at, context)

      _pairs ->
        included_pairs(row, stored_row, name, sub_term, at, context)
    end
  end

  defp included_one(row, stored_row, name, sub_term, at, context) do
    reference = Table.reference_field(name)
    id = Map.fetch!(row, reference)
    entry = newer_entry(context, sub_term.entity, id, at)

    cond do
      id == nil ->
        nil

      entry != nil ->
        [entry]
        |> visible_rows(context)
        |> List.first()
        |> embed(sub_term.include, %{}, at, context)

      stored_row != nil and Map.fetch!(stored_row, reference) == id ->
        kept_included(Map.fetch!(stored_row, name), sub_term, at, context)

      true ->
        run(%{by_id_term(sub_term.entity, id) | include: sub_term.include}, context)
    end
  end

  defp included_inverse(row, stored_row, name, inverse, sub_term, at, context) do
    unless local?(sub_term), do: throw(:needs_postgres)

    reference = Table.reference_field(inverse.forward)
    filter = Stage.normalized_filter([{reference, :==, row.id} | sub_term.filter])
    of_row = %{sub_term | cardinality: :set, filter: filter}

    rows =
      if stored_row == nil do
        run(of_row, context)
      else
        stored =
          stored_row
          |> Map.fetch!(name)
          |> List.wrap()

        newer = newer_than(Map.get(context.held, sub_term.entity, []), at)

        # Which row comes after the last one kept isn't known here.
        if newer != [] and (sub_term.take != nil or sub_term.skip != nil),
          do: throw(:needs_postgres)

        newer_ids = MapSet.new(newer, & &1.id)
        kept = Enum.reject(stored, &MapSet.member?(newer_ids, &1.id))

        %{of_row | include: %{}, skip: nil, take: nil}
        |> Interpreter.run(database(sub_term, kept ++ visible_rows(newer, context)))
        |> embed(sub_term.include, Map.new(stored, &{&1.id, &1}), at, context)
      end

    if inverse.to_many?, do: rows, else: List.first(rows)
  end

  # Pairs aren't buffered, so a row PostgreSQL doesn't have has none.
  defp included_pairs(row, stored_row, name, sub_term, at, context) do
    entry =
      context.held
      |> Map.get(row.__struct__, [])
      |> Enum.find(&(&1.id == row.id))

    cond do
      stored_row != nil and newer_than(Map.get(context.held, sub_term.entity, []), at) == [] ->
        kept_included(Map.fetch!(stored_row, name), sub_term, at, context)

      stored_row == nil and entry != nil and entry.change == :create ->
        []

      true ->
        throw(:needs_postgres)
    end
  end

  defp kept_included(included, %{include: include}, _at, _context) when include == %{},
    do: included

  defp kept_included(nil, _sub_term, _at, _context), do: nil

  defp kept_included(included, sub_term, at, context) do
    stored =
      included
      |> List.wrap()
      |> Map.new(&{&1.id, &1})

    embed(included, sub_term.include, stored, at, context)
  end

  defp newer_entry(context, entity_type, id, at) do
    context.held
    |> Map.get(entity_type, [])
    |> newer_than(at)
    |> Enum.find(&(&1.id == id))
  end

  # Whether the row alone says if it's in the list and where.
  defp local?(%Query{entity: entity_type} = term) do
    term.source == nil and Enum.all?(term.filter, &local_clause?(&1, entity_type)) and
      Enum.all?(term.sort, fn {name, _direction} ->
        local_name?(name, entity_type) and not Entity.sequence_attribute?(name)
      end)
  end

  defp local_clause?({:or, alternatives}, entity_type) do
    Enum.all?(alternatives, fn clauses -> Enum.all?(clauses, &local_clause?(&1, entity_type)) end)
  end

  defp local_clause?({name, _operator, {:attribute, other}}, entity_type),
    do: local_name?(name, entity_type) and local_name?(other, entity_type)

  defp local_clause?({name, _operator, _value}, entity_type) do
    local_name?(name, entity_type) and not Entity.sequence_attribute?(name)
  end

  defp local_clause?(_clause, _entity_type), do: false

  defp local_name?(name, entity_type),
    do: is_atom(name) and not Derived.declared?(entity_type, name)

  # ---- rules ----

  # A rule reading a related row finds it as the rest of the session does, in SQLite first.
  defp match_rule(session_id, rule, row, actor_id) do
    Evaluator.rule_matches?(rule, row, actor_id, fn
      {:related, names}, from, _actor_id ->
        follow(session_id, from, names)

      {:via, operation, chain}, from, actor_id ->
        via?(session_id, follow(session_id, from, chain), operation, actor_id)

      _needs_more, _from, _actor_id ->
        throw(:unjudged)
    end)
  catch
    :unjudged -> :unknown
  end

  defp via?(_session_id, nil, _operation, _actor_id), do: false

  defp via?(session_id, %entity_type{} = related, operation, actor_id) do
    rules = Map.get(Policy.build(entity_type), operation, [])

    case judge(session_id, rules, related, actor_id) do
      :yes -> true
      :no -> false
      :unknown -> throw(:unjudged)
    end
  end

  defp follow(session_id, row, names) do
    Enum.reduce_while(names, row, fn name, %entity_type{} = from ->
      if Table.relationship_kind(entity_type, name) != :to_one, do: throw(:unjudged)

      id = Map.fetch!(from, Table.reference_field(name))

      case id && current_row(session_id, Entity.related_type(entity_type, name), id) do
        nil -> {:halt, nil}
        related -> {:cont, related}
      end
    end)
  end

  # ---- cache ----

  # A page's render reads PostgreSQL as it is now, as what it carries to the browser has to be as new as the
  # log position it's sent with.
  defp cached_read(term, reader, not_before) do
    if Carry.active?(),
      do: {stored_read(term, reader), Cache.now()},
      else: Cache.fetch({reader, term}, not_before, fn -> stored_read(term, reader) end)
  end

  defp stored_read(term, :trusted), do: QueryRunner.run(term, DB.mapping())

  defp stored_read(term, {:user, user_id}),
    do: QueryRunner.run_policied(term, DB.mapping(), user_id)
end
