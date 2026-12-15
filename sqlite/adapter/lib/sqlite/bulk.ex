defmodule Hologram.DB.Adapter.SQLite.Bulk do
  @moduledoc false

  # Lands a chunk of the bus's writes with a few statements for all of them, where Hologram.DB.Writer
  # takes several for each.
  #
  # Nothing Writer does is left out, it's done for the chunk at once. The rows the writes are about and
  # the ones they refer to are read and locked together. Each write is then judged by the same rules,
  # validated, and merged by the same revisions as Writer would, in order and on the rows as the writes
  # before it leave them. What they leave is written with one statement for each table and kind of
  # change, and the log gets the entry of every single write, numbered as if they'd come one by one, so
  # every browser hears of them.
  #
  # Only a write that passes all of that cleanly lands in a chunk. One that would be refused or lose to a
  # newer edit is left, with the later ones of its session, for settle/1, which lands it alone and gives
  # the answer Writer would have given. What PostgreSQL itself refuses fails the whole chunk, and the bus
  # tries the halves.
  #
  # Every statement goes through the bus's Ecto repo, in the Ecto transaction the bus has open: the rows
  # are read with Repo.all/2, written with Repo.insert_all/3 (an update as an upsert of the locked row)
  # and deleted with Repo.delete_all/2. A write this module can't judge isn't buffered at all (see
  # bufferable?/1), so nothing here needs Writer.

  import Ecto.Query, only: [from: 2]

  alias Hologram.AccessDeniedError
  alias Hologram.Auth
  alias Hologram.Auth.Context
  alias Hologram.DB
  alias Hologram.DB.Adapter.SQLite.Postgres
  alias Hologram.DB.Adapter.SQLite.Repo
  alias Hologram.DB.Adapter.SQLite.Table
  alias Hologram.DB.Authority
  alias Hologram.DB.Clock
  alias Hologram.DB.Codec
  alias Hologram.DB.EntityOperations
  alias Hologram.DB.Mapper
  alias Hologram.DB.Merge
  alias Hologram.DB.Revisions
  alias Hologram.DB.SetLock
  alias Hologram.Entity
  alias Hologram.Entity.Derived
  alias Hologram.Entity.Metadata
  alias Hologram.Policy
  alias Hologram.Policy.Evaluator

  @type job :: tuple

  @quantifiers [:all, :any, :none]

  @doc """
  Lands what it can of the given jobs in the caller's transaction, and returns the ones that landed and
  the ones left, both in their order. The jobs of the given blocked sessions are left, as an earlier job
  of theirs was.
  """
  @spec run(list(job), MapSet.t(pid)) :: {list(job), list(job)}
  def run(jobs, blocked) do
    planned = Enum.map(jobs, &{&1, operations(&1)})
    state = load(planned)

    {state, landed, left, _blocked} =
      Enum.reduce(planned, {state, [], [], blocked}, fn {job, operations}, acc ->
        {state, landed, left, blocked} = acc

        with false <- MapSet.member?(blocked, owner(job)),
             {:ok, state} <- apply_all(operations, state) do
          {state, [job | landed], left, blocked}
        else
          _not_clean -> {state, landed, [job | left], block(blocked, job)}
        end
      end)

    if landed != [], do: write(state)

    {Enum.reverse(landed), Enum.reverse(left)}
  end

  @doc """
  Lands the given job alone, in a transaction of its own, and returns how it ended as Writer would
  answer it: :ok, :moved when a value lost to a newer edit and the rest landed, or {:error, reason}
  with the violations, :entity_not_found, the reference that refused a delete, or the exception.
  A change sent again before, whose transaction may have committed, is looked for first.
  """
  @spec settle(job) :: :ok | :moved | {:error, any}
  def settle({:change, _pid, _ref, change, retried?} = job) do
    Repo.transaction(fn ->
      case operations(put_elem(job, 4, false)) do
        :left -> {:error, %ArgumentError{message: "a write the bus can't judge"}}
        [operation] -> settle_one(operation, change, retried?)
      end
      |> case do
        {:error, _reason} = refused -> Repo.rollback(refused)
        landed -> landed
      end
    end)
  end

  @doc """
  Returns true when the bus can judge and land the given change of a session, which is what lets the
  session answer it. One it can't, like a write some rule reads a whole set for, goes to PostgreSQL
  through Writer at once.
  """
  @spec bufferable?(map) :: boolean
  def bufferable?(change) do
    case checked([of_change(change, writer(change.actor, change.claim))]) do
      [operation] -> judgeable?(operation)
      :left -> false
    end
  end

  @doc """
  Returns the row with the given id as PostgreSQL has it, read on the bus's repo, or nil.
  """
  @spec stored_row(module, String.t()) :: struct | nil
  def stored_row(type, id), do: type |> rows([id], nil) |> List.first()

  @doc """
  Returns the process whose jobs have to land in order.
  """
  @spec owner(job) :: pid
  def owner({:change, pid, _ref, _change, _retried?}), do: pid

  @doc """
  Returns the given blocked sessions with the one of the given job.
  """
  @spec block(MapSet.t(pid), job) :: MapSet.t(pid)
  def block(blocked, job), do: MapSet.put(blocked, owner(job))

  # ---- what the jobs ask for ----

  # A change sent again may have landed already, which Writer's path looks for.
  defp operations({:change, _pid, _ref, _change, true = _retried?}), do: :left

  defp operations({:change, _pid, _ref, change, _retried?}) do
    # A browser's write keeps the batch it came in, which the log names so that the browser knows the row
    # it's sent holds the write.
    writer =
      change.actor
      |> writer(change.claim)
      |> Map.merge(Map.get(change, :batch, %{replica_id: nil, write_batch_seq: nil}))

    checked([of_change(change, writer)])
  end

  defp checked(operations) do
    if Enum.all?(operations, &(&1 != :left and bulkable?(&1))), do: operations, else: :left
  end

  defp writer(user_id, claim) do
    Context.with_actor(user_id, fn ->
      %{
        actor_id: Codec.encode(Context.actor_entity_id(), :id),
        authority: Authority.resolve(claim),
        user_id: Auth.canonical_id(Context.actor_user_id())
      }
    end)
  end

  defp of_change(%{kind: :create} = change, writer), do: create(change.entity, writer)

  defp of_change(%{kind: :update} = change, writer) do
    %{
      base: Map.get(change, :revisions, %{}),
      deltas: change.deltas,
      id: change.id,
      op: :update,
      stamp: change.stamp,
      type: change.entity_type,
      values: change.values,
      writer: writer
    }
  end

  defp of_change(%{kind: :delete} = change, writer) do
    %{
      base: nil,
      id: change.id,
      op: :delete,
      stamp: nil,
      type: change.entity_type,
      values: %{},
      writer: writer
    }
  end

  defp create(entity, writer) do
    filled = Entity.fill_server_only(entity)

    %{
      entity: filled,
      id: entity.id,
      op: :create,
      stamp: entity.__meta__.stamp,
      type: entity.__struct__,
      values: Map.from_struct(filled),
      writer: writer
    }
  end

  # What is left whatever the rows hold: a type that isn't buffered, a row whose creator gets roles with
  # it, one with a place in a set some rule reads whole (see Hologram.DB.SetLock), a rule that reads the
  # row after the change, and a delete that takes edges along.
  defp bulkable?(%{type: type} = operation) do
    Table.fetch(type) != :direct and
      SetLock.row_owners(Policy.locked_set_links(), type, operation.values) == [] and
      bulkable_op?(operation)
  end

  defp bulkable_op?(%{op: :create, entity: entity, type: type}) do
    meta = entity.__meta__

    meta.attribute_ops == %{} and meta.relationship_ops == %{} and
      not Enum.any?(type.__roles__(), fn {_name, opts} -> opts[:granted_to] == :creator end) and
      Entity.server_only_placeholder_field(type, entity) == nil and Entity.validate(entity) == :ok
  end

  defp bulkable_op?(%{op: :update, deltas: deltas, type: type, values: values}) do
    table = Table.fetch(type)
    names = Map.keys(values) ++ Map.keys(deltas)

    names != [] and names == Enum.uniq(names) and Enum.all?(names, &(&1 in table.settable)) and
      Enum.all?(deltas, fn {name, amount} -> name in table.integers and is_integer(amount) end) and
      not Policy.judges_change?(type, Policy.changed_field_names(type, names)) and
      Entity.server_only_placeholder_field(type, values) == nil and
      Entity.validate(type, values) == :ok
  end

  defp bulkable_op?(%{op: :delete, type: type}) do
    Map.fetch!(DB.mapping(), type).join_tables == []
  end

  # ---- the rows ----

  # The rows to change are locked as Writer locks them, and the ones referred to as the foreign key
  # checks do, so what is judged here still holds when it's written. In one order, so that two lanes
  # after the same rows wait for each other rather than deadlock.
  defp load(planned) do
    operations = for {_job, [_first | _rest] = operations} <- planned, op <- operations, do: op

    created = for %{op: :create} = op <- operations, into: MapSet.new(), do: {op.type, op.id}

    changed =
      for %{op: kind} = op <- operations,
          kind != :create,
          key = {op.type, op.id},
          not MapSet.member?(created, key),
          into: MapSet.new(),
          do: key

    referred =
      for op <- operations,
          key <- references(op.type, op.values),
          not MapSet.member?(created, key) and not MapSet.member?(changed, key),
          into: MapSet.new(),
          do: key

    state = %{
      deleted: MapSet.new(),
      effects: [],
      grants: %{},
      locks: %{},
      position: 0,
      rows: %{},
      writes: %{}
    }

    state
    |> lock(changed, :update)
    |> lock(referred, :key_share)
  end

  defp lock(state, keys, mode) do
    keys
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.reduce(state, fn {type, ids}, state ->
      found = Map.new(rows(type, ids, mode), &{{type, &1.id}, &1})
      keys = Enum.map(ids, &{type, &1})

      %{
        state
        | locks: Map.merge(state.locks, Map.new(keys, &{&1, mode})),
          rows: Map.merge(state.rows, Map.new(keys, &{&1, found[&1]}))
      }
    end)
  end

  defp rows(type, ids, mode) do
    names = Enum.map(EntityOperations.persisted_columns(type), &String.to_atom(&1.name))
    ids = Enum.map(ids, &Codec.encode(&1, :id))

    query =
      from(r in table_name(type), where: r.id in ^ids, order_by: r.id, select: map(r, ^names))

    query =
      case mode do
        nil -> query
        :key_share -> from(r in query, lock: "FOR KEY SHARE")
        :share -> from(r in query, lock: "FOR SHARE")
        :update -> from(r in query, lock: "FOR UPDATE")
      end

    query
    |> then(&Repo.run(fn repo -> repo.all(&1, prefix: Mapper.data_schema()) end))
    |> Enum.map(fn found -> EntityOperations.decode_row(type, Enum.map(names, &found[&1])) end)
  end

  defp references(type, values) do
    for {name, target, _opts} <- type.__relationships__(),
        not is_list(target),
        id = Map.get(values, Table.reference_field(name)),
        id != nil,
        do: {target, id}
  end

  # ---- one write after the other ----

  defp apply_all(:left, _state), do: :left

  defp apply_all(operations, state) do
    Enum.reduce_while(operations, {:ok, state}, fn operation, {:ok, state} ->
      case apply_one(operation, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        _left -> {:halt, :left}
      end
    end)
  end

  defp apply_one(%{op: :create} = operation, state) do
    key = {operation.type, operation.id}

    with nil <- state.rows[key],
         false <- MapSet.member?(state.deleted, key),
         true <- referred?(operation, state),
         {:yes, state} <- allowed(operation, operation.entity, state) do
      stamp = operation.stamp || Clock.stamp()
      now = at(stamp)
      server_now = if operation.stamp, do: at(Clock.stamp()), else: now
      settable = Table.fetch(operation.type).settable

      row = %{
        operation.entity
        | __meta__: %Metadata{revisions: Map.new(settable, &{&1, stamp})},
          created_at: now,
          server_created_at: server_now,
          server_created_seq: nil,
          server_updated_at: server_now,
          server_updated_seq: nil,
          updated_at: now
      }

      write = %{created: state.position, last: state.position, names: MapSet.new(), op: :insert}

      {:ok,
       state
       |> put_row(key, row)
       |> put_in([:writes, key], write)
       |> put_effect(Postgres.create_effect(row), operation)}
    else
      _not_clean -> refusal(operation, operation.entity, state)
    end
  end

  defp apply_one(%{op: :update} = operation, state) do
    key = {operation.type, operation.id}

    with %{} = row <- state.rows[key],
         false <- refers_to_deleted?(row, state),
         true <- referred?(operation, state),
         stored = row.__meta__.revisions,
         {values, []} <- Merge.resolve(operation.values, operation.base, operation.stamp, stored),
         moved =
           Map.new(operation.deltas, fn {name, by} -> {name, Map.fetch!(row, name) + by} end),
         :ok <- Entity.validate(operation.type, moved),
         {:yes, state} <- allowed(operation, row, state) do
      {:ok, put_update(state, key, row, Map.merge(values, moved), operation)}
    else
      {:error, violations} -> {:left, violations}
      _not_clean -> refusal(operation, state.rows[key], state)
    end
  end

  defp apply_one(%{op: :delete} = operation, state) do
    key = {operation.type, operation.id}

    case state.rows[key] do
      # As Writer has it, deleting what isn't there is nothing to do.
      nil ->
        {:ok, state}

      row ->
        with false <- refers_to_deleted?(row, state),
             {:yes, state} <- allowed(operation, row, state) do
          {:ok, put_delete(state, key, row, operation)}
        else
          _not_clean -> refusal(operation, row, state)
        end
    end
  end

  defp put_update(state, key, row, values, operation) do
    written_at = at(operation.stamp)
    server_updated_at = at(Clock.stamp())
    stored = row.__meta__.revisions

    # As the statement of a single update has it: neither a revision nor updated_at ever goes back.
    revisions =
      Map.new(values, fn {name, _value} -> {name, max(operation.stamp, stored[name] + 1)} end)

    later =
      if DateTime.compare(row.updated_at, written_at) == :gt, do: row.updated_at, else: written_at

    new_row =
      Map.merge(
        row,
        Map.merge(values, %{server_updated_at: server_updated_at, updated_at: later})
      )

    new_row = %{new_row | __meta__: %Metadata{revisions: Map.merge(stored, revisions)}}

    moved_from =
      for {name, target, _opts} <- operation.type.__relationships__(),
          not is_list(target),
          field = Table.reference_field(name),
          Map.has_key?(values, field) and values[field] != Map.fetch!(row, field),
          into: %{},
          do: {field, Map.fetch!(row, field)}

    effect = %{
      entity_id: row.id,
      entity_type: operation.type,
      new_data: values,
      old_data: if(moved_from != %{}, do: moved_from),
      op: :update,
      server_written_at: server_updated_at,
      written_at: written_at
    }

    write = Map.get(state.writes, key, %{created: nil, names: MapSet.new(), op: :update})
    names = MapSet.union(write.names, MapSet.new(Map.keys(values)))

    state
    |> put_row(key, new_row)
    |> put_in([:writes, key], Map.merge(write, %{last: state.position, names: names}))
    |> put_effect(effect, operation)
  end

  # A row the chunk itself created never gets to PostgreSQL, and the log has both its entries.
  defp put_delete(state, key, row, operation) do
    now = Clock.stamp()

    effect =
      row
      |> Postgres.delete_effect()
      |> Map.merge(%{server_written_at: at(now), written_at: at(operation.stamp || now)})

    writes =
      case state.writes[key] do
        %{op: :insert} -> Map.delete(state.writes, key)
        _stored -> Map.put(state.writes, key, %{op: :delete})
      end

    %{state | deleted: MapSet.put(state.deleted, key), writes: writes}
    |> put_row(key, nil)
    |> put_effect(effect, operation)
  end

  defp put_row(state, key, row) do
    %{state | locks: Map.put(state.locks, key, :update), rows: Map.put(state.rows, key, row)}
  end

  defp put_effect(state, effect, operation) do
    %{
      state
      | effects: [Map.merge(effect, operation.writer) | state.effects],
        position: state.position + 1
    }
  end

  # Deletes are written last, so a write that could only follow the delete of a row its own row still
  # refers to, which PostgreSQL would have refused, isn't let in front of it.
  defp refers_to_deleted?(row, state) do
    row.__struct__
    |> references(row)
    |> Enum.any?(&MapSet.member?(state.deleted, &1))
  end

  defp referred?(operation, state) do
    operation.type
    |> references(operation.values)
    |> Enum.all?(&(&1 == {operation.type, operation.id} or state.rows[&1] != nil))
  end

  # ---- one write alone ----

  defp settle_one(%{op: :create} = operation, _change, retried?) do
    state = load([{nil, [operation]}])
    key = {operation.type, operation.id}

    if retried? and present?(key) do
      :ok
    else
      land_one(operation, state)
    end
  end

  # As Writer merges a write that waited: what lost to a newer edit is dropped, and an amount sent before
  # isn't added again.
  defp settle_one(%{op: :update} = operation, change, retried?) do
    state = load([{nil, [operation]}])

    case state.rows[{operation.type, operation.id}] do
      nil ->
        {:error, :entity_not_found}

      row ->
        stored = row.__meta__.revisions
        {values, lost} = Merge.resolve(operation.values, operation.base, operation.stamp, stored)

        deltas =
          if retried?,
            do: Map.reject(operation.deltas, fn {name, _by} -> stored[name] == change.stamp end),
            else: operation.deltas

        result =
          if values == %{} and deltas == %{},
            do: :ok,
            else: land_one(%{operation | values: values, deltas: deltas}, state)

        if result == :ok and lost != [], do: :moved, else: result
    end
  end

  defp settle_one(%{op: :delete} = operation, _change, _retried?) do
    land_one(operation, load([{nil, [operation]}]))
  end

  defp land_one(operation, state) do
    case apply_one(operation, state) do
      {:ok, state} ->
        write(state)
        :ok

      {:left, reason} ->
        {:error, reason}
    end
  rescue
    error in Postgrex.Error -> {:error, refused_by_postgres(operation, error)}
  end

  defp present?({type, id}) do
    from(r in table_name(type), where: r.id == ^Codec.encode(id, :id), select: 1)
    |> then(&Repo.run(fn repo -> repo.all(&1, prefix: Mapper.data_schema()) end))
    |> Kernel.!=([])
  end

  # Why a write is left, in Writer's words and its order: the rules first, then the values.
  defp refusal(operation, row, state) do
    allowed =
      if row == nil and operation.op != :create,
        do: {:yes, state},
        else: allowed(operation, row, state)

    case allowed do
      {:yes, state} ->
        case missing_references(operation, state) do
          [] -> {:left, %ArgumentError{message: "the write can't land on the row as it is"}}
          missing -> {:left, Map.new(missing, &{&1, [:not_found]})}
        end

      _refused ->
        {:left,
         %AccessDeniedError{
           message:
             "not allowed to #{operation.op} #{inspect(operation.type)} #{inspect(operation.id)}"
         }}
    end
  end

  defp missing_references(operation, state) do
    for {name, target, _opts} <- operation.type.__relationships__(),
        not is_list(target),
        field = Table.reference_field(name),
        id = Map.get(operation.values, field),
        id != nil and id != operation.id and state.rows[{target, id}] == nil,
        do: field
  end

  # A row another row refers to can't go, and a reference to a row that went meanwhile is a value
  # violation, as Writer answers them.
  defp refused_by_postgres(operation, %Postgrex.Error{postgres: %{code: code} = postgres} = error)
       when code in [:foreign_key_violation, :restrict_violation] do
    constraint = postgres[:constraint]
    %{columns: columns} = Map.fetch!(DB.mapping(), operation.type)

    case {operation.op, Mapper.referencing_relationship(DB.mapping(), constraint)} do
      {:delete, {entity_type, relationship}} ->
        {:referenced_by, %{entity_type: entity_type, relationship: relationship}}

      _other ->
        case Enum.find(columns, &(&1[:fk_constraint] == constraint)) do
          %{source: {:relationship, name}} -> %{Table.reference_field(name) => [:not_found]}
          _no_match -> error
        end
    end
  end

  defp refused_by_postgres(_operation, error), do: error

  # Whether every rule the write is judged by can be judged here: on the row, the rows its to-one
  # references lead to and the grants, and on no set of rows.
  defp judgeable?(%{writer: %{authority: :rules}} = operation) do
    policy = Policy.build(operation.type)

    rules =
      case operation.op do
        :update ->
          operation.type
          |> Policy.changed_field_names(Map.keys(operation.values) ++ Map.keys(operation.deltas))
          |> Enum.flat_map(&Policy.field_rules(policy, &1))

        name ->
          Map.get(policy, name, [])
      end

    Enum.all?(rules, &plain_rule?(operation.type, &1, MapSet.new()))
  end

  defp judgeable?(_operation), do: true

  defp plain_rule?(type, rule, seen) do
    Enum.all?(rule.predicates, &plain_clause?(type, &1, seen)) and
      case rule[:via] do
        nil -> true
        {operation, chain} -> plain_via?(type, operation, chain, seen)
      end
  end

  defp plain_via?(type, operation, chain, seen) do
    with true <- to_one_chain?(type, chain),
         target = Entity.path_target(type, chain),
         false <- MapSet.member?(seen, {target, operation}) do
      seen = MapSet.put(seen, {target, operation})

      target
      |> Policy.build()
      |> Map.get(operation, [])
      |> Enum.all?(&plain_rule?(target, &1, seen))
    else
      # A cycle of delegations reads nothing new.
      true -> true
      false -> false
    end
  end

  defp plain_clause?(type, {:or, alternatives}, seen),
    do:
      Enum.all?(alternatives, fn clauses -> Enum.all?(clauses, &plain_clause?(type, &1, seen)) end)

  defp plain_clause?(_type, {:logged_in}, _seen), do: true

  defp plain_clause?(type, {:has_role, {_roles, chain}}, _seen), do: to_one_chain?(type, chain)

  defp plain_clause?(type, {:can, {operation, chain}}, seen),
    do: plain_via?(type, operation, chain, seen)

  defp plain_clause?(_type, {quantifier, _set}, _seen) when quantifier in @quantifiers, do: false

  defp plain_clause?(type, {name, _operator, {:attribute, other}}, _seen),
    do: plain_name?(type, name) and plain_name?(type, other)

  defp plain_clause?(type, {name, _operator, _value}, _seen), do: plain_name?(type, name)

  defp plain_clause?(_type, _clause, _seen), do: false

  defp plain_name?(type, name) when is_atom(name), do: not Derived.declared?(type, name)

  defp plain_name?(type, [_first | _rest] = path) do
    {hops, [name]} = Enum.split(path, -1)

    to_one_chain?(type, hops) and plain_name?(Entity.path_target(type, hops), name)
  end

  defp plain_name?(_type, _name), do: false

  defp to_one_chain?(type, chain) do
    Enum.reduce_while(chain, type, fn name, from ->
      if is_atom(name) and not Derived.declared?(from, name) and
           Table.relationship_kind(from, name) == :to_one,
         do: {:cont, Entity.related_type(from, name)},
         else: {:halt, false}
    end) != false
  end

  # ---- the rules ----

  defp allowed(%{writer: %{authority: :rules} = writer} = operation, row, state) do
    policy = Policy.build(operation.type)

    case operation.op do
      :update ->
        names = Map.keys(operation.values) ++ Map.keys(operation.deltas)

        operation.type
        |> Policy.changed_field_names(names)
        |> Enum.map(&Policy.field_rules(policy, &1))
        |> Enum.uniq()
        |> Enum.reduce_while({:yes, state}, fn rules, {:yes, state} ->
          case judge(rules, row, writer.user_id, state) do
            {:yes, state} -> {:cont, {:yes, state}}
            refused -> {:halt, refused}
          end
        end)

      name ->
        policy
        |> Map.get(name, [])
        |> judge(row, writer.user_id, state)
    end
  end

  defp allowed(_operation, _row, state), do: {:yes, state}

  # The evaluator is Hologram's own. What it needs beyond the row is read once for the chunk, share-locked
  # as Writer reads it: a rule that meets something not read yet is judged again once it is.
  defp judge(rules, row, user_id, state) do
    {if(Enum.any?(rules, &matches?(&1, row, user_id, state)), do: :yes, else: :no), state}
  catch
    {:needs_row, key} -> judge(rules, row, user_id, lock(state, [key], :share))
    {:needs_grant, grant} -> judge(rules, row, user_id, read_grant(state, grant))
    :unjudged -> {:unknown, state}
  end

  defp matches?(rule, row, user_id, state) do
    Evaluator.rule_matches?(rule, row, user_id, &requirement(&1, &2, &3, state))
  end

  defp requirement({:related, names}, row, _user_id, state), do: follow(row, names, state)

  defp requirement({:via, operation, names}, row, user_id, state) do
    case follow(row, names, state) do
      nil ->
        false

      %type{} = related ->
        type
        |> Policy.build()
        |> Map.get(operation, [])
        |> Enum.any?(&matches?(&1, related, user_id, state))
    end
  end

  defp requirement({:global, roles}, _row, user_id, state),
    do: grant(user_id, :global, roles, state)

  defp requirement({:own, roles}, %type{id: id}, user_id, state),
    do: grant(user_id, {:own, type, id}, roles, state)

  defp requirement({:type, type, roles}, _row, user_id, state),
    do: grant(user_id, {:type, type}, roles, state)

  defp requirement({:rel, names, roles}, row, user_id, state) do
    {hops, [last]} = Enum.split(names, -1)

    with %type{} = holder <- follow(row, hops, state),
         id when id != nil <- reference(holder, last) do
      grant(user_id, {:instance, Entity.related_type(type, last), id}, roles, state)
    else
      nil -> false
    end
  end

  # The rows of a set, which only PostgreSQL can tell.
  defp requirement(_set, _row, _user_id, _state), do: throw(:unjudged)

  defp follow(row, names, state) do
    Enum.reduce_while(names, row, fn name, %type{} = from ->
      case reference(from, name) do
        nil ->
          {:halt, nil}

        id ->
          key = {Entity.related_type(type, name), id}

          if state.locks[key] not in [:share, :update], do: throw({:needs_row, key})

          case state.rows[key] do
            nil -> {:halt, nil}
            related -> {:cont, related}
          end
      end
    end)
  end

  defp reference(%type{} = row, name) do
    if Table.relationship_kind(type, name) != :to_one, do: throw(:unjudged)

    Map.fetch!(row, Table.reference_field(name))
  end

  defp grant(nil, _scope, _roles, _state), do: false

  defp grant(user_id, scope, roles, state) do
    grant = {user_id, scope, roles}

    case state.grants do
      %{^grant => held?} -> held?
      _not_read -> throw({:needs_grant, grant})
    end
  end

  defp read_grant(state, {user_id, scope, roles} = grant) do
    put_in(state, [:grants, grant], Postgres.hold_grant?(user_id, scope, roles))
  end

  # ---- the statements ----

  defp write(state) do
    if state.effects != [] do
      numbers = List.to_tuple(Postgres.take_seqs(state.position))

      writes = Enum.group_by(state.writes, fn {{type, _id}, write} -> {write.op, type} end)
      types = parents_first(for {{_op, type}, _writes} <- writes, uniq: true, do: type)

      for type <- types,
          do: insert(type, Map.get(writes, {:insert, type}, []), state.rows, numbers)

      for type <- types,
          do: update(type, Map.get(writes, {:update, type}, []), state.rows, numbers)

      for type <- Enum.reverse(types), do: delete(type, Map.get(writes, {:delete, type}, []))

      state.effects
      |> Enum.reverse()
      |> Enum.with_index(fn effect, position ->
        Map.put(effect, :seq, elem(numbers, position))
      end)
      |> Postgres.append_all()
    end
  end

  # So that a row goes in after the ones it refers to, and out before them.
  defp parents_first(types) do
    {ordered, _seen} = Enum.reduce(Enum.sort(types), {[], MapSet.new()}, &visit(&1, &2, types))

    Enum.reverse(ordered)
  end

  defp visit(type, {ordered, seen}, types) do
    if MapSet.member?(seen, type) do
      {ordered, seen}
    else
      parents =
        for {_name, target, _opts} <- type.__relationships__(), target in types, do: target

      {ordered, seen} =
        Enum.reduce(parents, {ordered, MapSet.put(seen, type)}, &visit(&1, &2, types))

      {[type | ordered], seen}
    end
  end

  defp insert(_type, [], _rows, _numbers), do: :ok

  defp insert(type, writes, rows, numbers) do
    %{columns: columns} = Map.fetch!(DB.mapping(), type)

    writes
    |> Enum.map(fn {key, write} ->
      row = %{
        rows[key]
        | server_created_seq: elem(numbers, write.created),
          server_updated_seq: elem(numbers, write.last)
      }

      column_values(row, columns)
    end)
    |> Postgres.insert_all(Mapper.data_schema(), table_name(type))
  end

  defp column_values(row, columns) do
    Map.new(columns, &{String.to_atom(&1.name), inserted_value(row, &1, columns)})
  end

  # A column as old as the row isn't listed, as in a single create.
  defp inserted_value(row, %{source: :revisions}, columns) do
    created = DateTime.to_unix(row.created_at, :microsecond)

    for column <- columns,
        Revisions.settable?(column),
        revision = row.__meta__.revisions[Postgres.field_name(column)],
        revision != created,
        into: %{},
        do: {column.name, revision}
  end

  defp inserted_value(row, column, _columns), do: Postgres.encode_column(row, column)

  # One statement for each set of columns changed, so that a column nobody changed is never written.
  defp update(type, writes, rows, numbers) do
    writes
    |> Enum.group_by(fn {_key, write} -> write.names end)
    |> Enum.each(fn {names, writes} -> update(type, names, writes, rows, numbers) end)
  end

  # The row is locked, so its upsert always meets it, and sets only the columns the writes changed.
  defp update(type, names, writes, rows, numbers) do
    %{columns: columns} = Map.fetch!(DB.mapping(), type)

    changed = Enum.filter(columns, &changed?(&1, names))
    system = ["updated_at", "server_updated_at", "server_updated_seq", "$revisions"]

    replaced =
      Enum.map(changed, &String.to_atom(&1.name)) ++
        for name <- system, column(columns, name), do: String.to_atom(name)

    writes
    |> Enum.map(fn {key, write} ->
      column_values(%{rows[key] | server_updated_seq: elem(numbers, write.last)}, columns)
    end)
    |> Postgres.insert_all(Mapper.data_schema(), table_name(type),
      conflict_target: [:id],
      on_conflict: {:replace, Enum.uniq(replaced)}
    )
  end

  defp changed?(column, names) do
    cond do
      Mapper.derived?(column) -> MapSet.member?(names, elem(column.source, 1))
      Revisions.settable?(column) -> MapSet.member?(names, Postgres.field_name(column))
      true -> false
    end
  end

  defp delete(_type, []), do: :ok

  defp delete(type, writes) do
    ids = for {{_type, id}, _write} <- writes, do: Codec.encode(id, :id)

    from(r in table_name(type), where: r.id in ^ids)
    |> then(&Repo.run(fn repo -> repo.delete_all(&1, prefix: Mapper.data_schema()) end))

    :ok
  end

  defp column(columns, name), do: Enum.find(columns, &(&1.name == name))

  defp table_name(type), do: Map.fetch!(DB.mapping(), type).table

  defp at(stamp), do: DateTime.from_unix!(stamp, :microsecond)
end
