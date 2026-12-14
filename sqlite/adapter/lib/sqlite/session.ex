defmodule Hologram.DB.Adapter.SQLite.Session do
  @moduledoc false

  # One session's buffer: a SQLite database in memory, and the process that owns it. It starts at the
  # session's first write, since a session that writes nothing has nothing of its own to read.
  #
  # A write is applied to SQLite, put on the bus and answered, without waiting for PostgreSQL. The
  # process keeps the change until the bus says what became of it:
  #
  #   * saved - the row stays as the session's copy for as long as a cached one would, and after that
  #     PostgreSQL's is read again.
  #   * refused - the row goes back to PostgreSQL's, the changes made to it since are applied again on
  #     top, and the session is told (see
  #     Hologram.DB.Adapter.SQLite.save_failed_channel/1).
  #
  # The process closes when the session ends: nothing was asked of it for a while, or
  # the node stops. It then takes no more writes, waits until PostgreSQL has answered every create,
  # update and delete, and only then closes SQLite, which frees all of it at once.

  use GenServer, restart: :temporary, shutdown: 15_000

  require Logger

  alias Exqlite.Sqlite3
  alias Hologram.Auth
  alias Hologram.DB
  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.SQLite.Bus
  alias Hologram.DB.Adapter.SQLite.Cache
  alias Hologram.DB.Adapter.SQLite.Table
  alias Hologram.DB.QueryCache
  alias Hologram.DB.QueryRunner
  alias Hologram.Entity
  alias Hologram.Query.Stage
  alias Hologram.Realtime

  @registry Module.concat(__MODULE__, Registry)
  @supervisor Module.concat(__MODULE__, Supervisor)

  # What's left of the time the supervisor gives, after the last change may have had to wait.
  @drain_ms 14_000

  @attempts 50

  # SQLite's own journal stays, in memory, as it's what lets a statement fail without leaving half of
  # itself behind.
  @pragmas """
  PRAGMA journal_mode=MEMORY;
  PRAGMA synchronous=OFF;
  PRAGMA temp_store=MEMORY;
  PRAGMA locking_mode=EXCLUSIVE;
  PRAGMA cache_size=-256;
  """

  # How a stored row is marked: PostgreSQL's, the session's and not answered yet, or PostgreSQL's and
  # nothing the session wrote.
  @clean 0
  @dirty 1
  @preloaded 2

  @type id :: String.t()

  @typedoc """
  A row the session wrote, or nil for one it deleted. The change is the first one PostgreSQL hasn't
  answered, or nil when it answered them all, and `:at` when it did.
  """
  @type entry :: %{
          at: integer,
          change: :create | :update | :delete | nil,
          id: Entity.id(),
          row: struct | nil
        }

  @doc """
  Returns the children the sessions need.
  """
  @spec children() :: list(Supervisor.child_spec() | {module, keyword})
  def children do
    [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
    ]
  end

  @doc false
  @spec start_link(id) :: GenServer.on_start()
  def start_link(session_id) do
    GenServer.start_link(__MODULE__, session_id, name: {:via, Registry, {@registry, session_id}})
  end

  @doc """
  Returns the session's own row: `{:row, row, stored?}`, where the flag tells whether PostgreSQL has
  the row already, `:deleted` when the session deleted it and PostgreSQL hasn't answered yet, or
  `:miss` when the session holds nothing newer than PostgreSQL.
  """
  @spec fetch(id, module, Entity.id()) :: {:row, struct, boolean} | :deleted | :miss
  def fetch(session_id, entity_type, id) do
    case whereis(session_id) do
      nil -> :miss
      _pid -> call(session_id, {:fetch, entity_type, id}, :miss)
    end
  end

  @doc """
  Returns the rows of the given types the session wrote, by type, or :none when it has no buffer. A
  row PostgreSQL answered is among them for as long as a cached result can be older than that.
  """
  @spec held(id, list(module)) :: %{module => list(entry)} | :none
  def held(session_id, entity_types), do: call(session_id, {:held, entity_types}, :none)

  @doc """
  Returns the given row as the given change leaves it, or nil when that deletes it.
  """
  @spec apply_change(map, struct | nil) :: struct | nil
  def apply_change(%{kind: :create, row: row}, _row), do: row
  def apply_change(%{kind: :delete}, _row), do: nil
  def apply_change(%{kind: :update}, nil), do: nil
  def apply_change(%{kind: :update} = change, row), do: updated(change, row)

  @doc """
  Applies a change to the session's SQLite and puts it on the bus. The given row is what the change
  is applied to when the session holds none. Returns the row as the change leaves it, or :gone when the session deleted a row it's about.
  """
  @spec write(id, Bus.change(), struct | nil) :: {:ok, struct | nil} | :gone
  def write(session_id, change, given) do
    case call(session_id, {:write, change, given}, :start) do
      {:ok, row, pending} ->
        if pending > SQLite.config(:max_pending), do: Bus.hurry(session_id)

        {:ok, row}

      :gone ->
        :gone
    end
  end

  @doc """
  Returns the answer the session gave the browser batch with the given key, or nil.
  """
  @spec batch_answer(id, tuple) :: map | nil
  def batch_answer(session_id, key), do: call(session_id, {:batch_answer, key}, nil)

  @doc """
  Keeps the answer given to the browser batch with the given key, for as long as the session lasts.
  """
  @spec put_batch_answer(id, tuple, map) :: :ok
  def put_batch_answer(session_id, key, answer),
    do: call(session_id, {:put_batch_answer, key, answer}, :start)

  @doc """
  Returns once PostgreSQL has answered every change the session made so far. Raises when it doesn't
  within the configured time.
  """
  @spec flush(id) :: :ok
  def flush(session_id) do
    call(session_id, :flush, :ok)

    if whereis(session_id) == nil, do: Cache.forget_dirty(session_id)

    :ok
  end

  @doc """
  Ends the session's buffer once its changes are in PostgreSQL, without waiting for it.
  """
  @spec close(id) :: :ok
  def close(session_id) do
    with pid when is_pid(pid) <- whereis(session_id), do: GenServer.cast(pid, :close)

    :ok
  end

  @doc """
  Ends every session's buffer on this node, and returns once their changes are in PostgreSQL.
  """
  @spec close_all() :: :ok
  def close_all do
    pids = for {_id, pid, _type, _modules} <- children_of_supervisor(), is_pid(pid), do: pid
    refs = Enum.map(pids, &Process.monitor/1)

    Enum.each(pids, &GenServer.cast(&1, :close))

    Enum.each(refs, fn ref ->
      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      after
        @drain_ms -> Process.demonitor(ref, [:flush])
      end
    end)
  end

  @doc """
  Returns how many sessions have a buffer on this node.
  """
  @spec count() :: non_neg_integer
  def count, do: length(children_of_supervisor())

  @impl GenServer
  def init(session_id) do
    # So that the node stopping is a close like any other (see terminate/2).
    Process.flag(:trap_exit, true)

    {:ok, conn} = Sqlite3.open(":memory:")
    :ok = Sqlite3.execute(conn, @pragmas)

    state = %{
      batches: %{},
      closing?: false,
      conn: conn,
      deferred: [],
      flushes: [],
      id: session_id,
      next_ref: 1,
      pending: %{},
      preloaded?: false,
      statements: %{},
      tables: MapSet.new(),
      # When PostgreSQL answered each row's delete.
      tombstones: %{},
      used_at: Cache.now()
    }

    {:ok, check_idle_later(state)}
  end

  @impl GenServer
  def handle_call({:write, _change, _row}, from, %{closing?: true} = state) do
    {:noreply, %{state | deferred: [from | state.deferred]}}
  end

  def handle_call({:write, change, given_row}, _from, state) do
    case write_row(change, given_row, state) do
      :gone ->
        {:reply, :gone, state}

      {change, new_row, state} ->
        state = send_off(state, change)

        {:reply, {:ok, new_row, map_size(state.pending)}, state}
    end
  end

  def handle_call({:batch_answer, key}, _from, state) do
    {:reply, Map.get(state.batches, key), state}
  end

  def handle_call({:put_batch_answer, key, answer}, _from, state) do
    {:reply, :ok, %{state | batches: Map.put(state.batches, key, answer)}}
  end

  def handle_call({:held, entity_types}, _from, state) do
    {entries, state} =
      Enum.reduce(entity_types, {%{}, state}, fn entity_type, {entries, state} ->
        {of_type, state} = entries(state, entity_type)

        {Map.put(entries, entity_type, of_type), state}
      end)

    {:reply, entries, %{state | used_at: Cache.now()}}
  end

  def handle_call({:fetch, entity_type, id}, _from, state) do
    {held, state} = held(state, entity_type, id)

    {:reply, held, %{state | used_at: Cache.now()}}
  end

  def handle_call(:flush, from, state) do
    if state.pending == %{} do
      {:reply, :ok, state}
    else
      Bus.hurry(state.id)

      {:noreply, %{state | flushes: [{from, state.next_ref - 1} | state.flushes]}}
    end
  end

  @impl GenServer
  def handle_cast(:close, state) do
    Bus.hurry(state.id)

    stop_when_drained(%{state | closing?: true})
  end

  @impl GenServer
  def handle_info({:bus, outcomes}, state) do
    state
    |> settle_all(outcomes)
    |> answer_flushes()
    |> stop_when_drained()
  end

  def handle_info({:preloaded, at, rows}, state) do
    {:noreply, Enum.reduce(rows, state, &put_preloaded(&2, &1, at))}
  end

  def handle_info(:check_idle, state) do
    idle? = Cache.now() - state.used_at > SQLite.config(:session_idle_ms) * 1_000

    if idle? do
      handle_cast(:close, state)
    else
      pruned = prune(state)

      {:noreply, check_idle_later(pruned)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A close sends the process here with nothing left to wait for, and the node stopping with whatever
  # there is. A failure waits for nothing: the changes are on the bus and land without this process.
  @impl GenServer
  def terminate(reason, state) do
    drained =
      if reason in [:normal, :shutdown] or match?({:shutdown, _why}, reason) do
        if state.pending != %{}, do: Bus.hurry(state.id)

        drain(state, System.monotonic_time(:millisecond) + @drain_ms)
      else
        %{state | pending: %{}}
      end

    if drained.pending != %{} do
      Logger.error(
        "Hologram: #{map_size(drained.pending)} changes of a session didn't reach PostgreSQL before the node stopped"
      )
    end

    Enum.each(drained.statements, fn {_sql, statement} ->
      Sqlite3.release(drained.conn, statement)
    end)

    Sqlite3.close(drained.conn)
  end

  # A process that ends between being found and answering is one that closed, so the call is made
  # again, of a new process when it's a write.
  defp call(session_id, message, if_none, attempts \\ @attempts) do
    pid = whereis(session_id) || if(if_none == :start, do: start(session_id))

    result =
      try do
        if pid, do: GenServer.call(pid, message, SQLite.config(:flush_timeout_ms)), else: if_none
      catch
        :exit, {:timeout, {GenServer, :call, _args}} ->
          raise DBConnection.ConnectionError,
                "PostgreSQL didn't answer the session's buffered writes in time"

        :exit, {reason, {GenServer, :call, _args}}
        when reason in [:noproc, :normal, :shutdown] ->
          :closed
      end

    if result == :closed do
      if attempts == 0 do
        raise DBConnection.ConnectionError, "the session's write buffer is closing"
      end

      Process.sleep(2)
      call(session_id, message, if_none, attempts - 1)
    else
      result
    end
  end

  defp children_of_supervisor do
    if Process.whereis(@supervisor), do: DynamicSupervisor.which_children(@supervisor), else: []
  end

  defp start(session_id) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, session_id}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  defp whereis(session_id) do
    case Registry.lookup(@registry, session_id) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  defp answer_flushes(state) do
    oldest =
      state.pending
      |> Map.keys()
      |> Enum.min(fn -> state.next_ref end)

    {done, waiting} = Enum.split_with(state.flushes, fn {_from, ref} -> ref < oldest end)

    Enum.each(done, fn {from, _ref} -> GenServer.reply(from, :ok) end)

    %{state | flushes: waiting}
  end

  defp updated(change, row) do
    moved =
      Map.new(change.deltas, fn {name, amount} -> {name, Map.fetch!(row, name) + amount} end)

    values = Map.merge(change.values, moved)
    meta = row.__meta__

    # As PostgreSQL will store them: never below what's there.
    revisions =
      Map.new(values, fn {name, _value} ->
        {name, max(change.stamp, Map.get(meta.revisions, name, 0) + 1)}
      end)

    written_at = DateTime.from_unix!(change.stamp, :microsecond)

    updated_at =
      if DateTime.after?(row.updated_at, written_at), do: row.updated_at, else: written_at

    row
    |> Map.merge(values)
    |> Map.merge(%{
      __meta__: %{
        meta
        | revisions: Map.merge(meta.revisions, revisions),
          waiting: Map.delete(meta.waiting, :server_updated_seq)
      },
      server_updated_at: written_at,
      server_updated_seq: nil,
      updated_at: updated_at
    })
  end

  defp check_idle_later(state) do
    Process.send_after(self(), :check_idle, max(div(SQLite.config(:session_idle_ms), 2), 1))

    state
  end

  defp drain(%{pending: pending} = state, _deadline) when pending == %{}, do: state

  defp drain(state, deadline) do
    receive do
      {:bus, outcomes} ->
        state
        |> settle_all(outcomes)
        |> drain(deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> state
    end
  end

  # The session's row as SQLite has it, when it's one PostgreSQL hasn't answered yet or is as fresh as
  # a cached one would have to be.
  defp held(state, entity_type, id) do
    changes = changes_of(state, entity_type, id)

    cond do
      match?([_first | _rest], changes) and List.last(changes).kind == :delete ->
        {:deleted, state}

      changes == [] and tombstone?(state, entity_type, id) ->
        {:deleted, state}

      not MapSet.member?(state.tables, entity_type) ->
        {:miss, state}

      true ->
        table = Table.fetch(entity_type)
        {rows, state} = run(state, table.get, [Table.encode_id(id)])

        case rows do
          [[@dirty, _at | values]] ->
            stored? = not Enum.any?(changes, &(&1.kind == :create))
            {{:row, Table.decode_row(table, values), stored?}, state}

          [[_clean_or_preloaded, at | values]] ->
            if at >= oldest_clean(state),
              do: {{:row, Table.decode_row(table, values), true}, state},
              else: {:miss, state}

          [] ->
            {:miss, state}
        end
    end
  end

  # A row the session holds is one it never has to ask PostgreSQL for, so its own rows are looked up for
  # as long as a session can be idle: out-of-date data is accepted. A list is laid over only the newer
  # ones, so that it doesn't copy every row the session ever wrote.
  defp oldest_clean(_state), do: Cache.now() - SQLite.config(:session_idle_ms) * 1_000

  defp oldest_listed, do: Cache.now() - SQLite.config(:cache_ttl_ms) * 1_000

  # The changes of one row PostgreSQL hasn't answered, in the order they were made.
  defp changes_of(state, entity_type, id) do
    for %{entity_type: ^entity_type, id: ^id} = change <- pending_changes(state), do: change
  end

  defp pending_changes(%{pending: pending}) do
    pending
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp entries(state, entity_type) do
    changes =
      for %{entity_type: ^entity_type} = change <- pending_changes(state),
          reduce: %{} do
        acc -> Map.update(acc, change.id, {change.kind, change.kind}, &{elem(&1, 0), change.kind})
      end

    deleted =
      for {id, {first, :delete}} <- changes, do: %{at: 0, change: first, id: id, row: nil}

    oldest = oldest_listed()

    gone =
      for {{^entity_type, id}, at} <- state.tombstones,
          at >= oldest and not is_map_key(changes, id),
          do: %{at: at, change: nil, id: id, row: nil}

    {rows, state} = held_rows(state, entity_type, oldest)

    held =
      for {at, row} <- rows do
        change = with {first, _last} <- Map.get(changes, row.id), do: first

        %{at: at, change: change, id: row.id, row: row}
      end

    {deleted ++ gone ++ held, state}
  end

  defp held_rows(state, entity_type, oldest) do
    if MapSet.member?(state.tables, entity_type) do
      table = Table.fetch(entity_type)
      {rows, state} = run(state, table.held, [oldest])

      {Enum.map(rows, fn [_dirty, at | values] -> {at, Table.decode_row(table, values)} end),
       state}
    else
      {[], state}
    end
  end

  defp tombstone?(state, entity_type, id) do
    case state.tombstones do
      %{{^entity_type, ^id} => at} -> at >= oldest_clean(state)
      _none -> false
    end
  end

  defp write_row(change, given_row, state) do
    {held, state} = held(state, change.entity_type, change.id)

    if held == :deleted do
      :gone
    else
      row =
        case held do
          {:row, held_row, _stored?} -> held_row
          :miss -> given_row
        end

      # What the row says its columns were based on, before this change moves them.
      based_change = put_revisions(change, row)
      new_row = apply_change(change, row)

      {based_change, new_row, store(state, change.entity_type, change.id, new_row, @dirty)}
    end
  end

  defp send_off(state, change) do
    Cache.mark_dirty(state.id, change.entity_type)
    Bus.push(state.id, state.next_ref, change)

    preload(
      %{
        state
        | next_ref: state.next_ref + 1,
          pending: Map.put(state.pending, state.next_ref, change),
          used_at: Cache.now()
      },
      change.actor
    )
  end

  # The rows of the session's user, read once beside the session's first write and not waited for. They
  # serve its reads by id and its updates as a cached row would, for as long as one would.
  defp preload(%{preloaded?: true} = state, _actor), do: state

  defp preload(state, actor) do
    limit = SQLite.config(:preload_rows)
    user_id = Auth.canonical_id(actor)

    if limit > 0 and user_id != nil do
      session = self()

      Task.start(fn ->
        for {entity_type, fields} <- Table.owned_types(QueryCache.synced_types()) do
          at = Cache.now()
          send(session, {:preloaded, at, owned_rows(entity_type, fields, user_id, limit)})
        end
      end)
    end

    %{state | preloaded?: true}
  end

  defp owned_rows(entity_type, fields, user_id, limit) do
    term = Stage.normalize(entity_type)

    filter =
      case fields do
        [field] -> [{field, :==, user_id}]
        _several -> Stage.normalized_filter([{:or, Enum.map(fields, &[{&1, :==, user_id}])}])
      end

    QueryRunner.run(%{term | filter: filter, take: limit}, DB.mapping())
  end

  defp put_preloaded(state, %entity_type{id: id} = row, at) do
    {held, state} = held(state, entity_type, id)

    if held == :miss and at >= oldest_clean(state) do
      Cache.mark_held(state.id, entity_type, at)
      store(state, entity_type, id, row, @preloaded, at)
    else
      state
    end
  end

  # What's too old to be read goes, so that a long session doesn't keep every row it ever wrote.
  defp prune(state) do
    oldest = oldest_clean(state)
    tombstones = Map.reject(state.tombstones, fn {_key, at} -> at < oldest end)

    Enum.reduce(state.tables, %{state | tombstones: tombstones}, fn entity_type, state ->
      {_rows, state} = run(state, Table.fetch(entity_type).prune, [oldest])

      state
    end)
  end

  defp put_revisions(%{kind: :update} = change, row) do
    names = Map.keys(change.values) ++ Map.keys(change.deltas)

    Map.put(change, :revisions, Map.take(row.__meta__.revisions, names))
  end

  defp put_revisions(change, _row), do: change

  defp settle_all(state, outcomes) do
    Enum.reduce(outcomes, state, fn {ref, outcome}, state ->
      {change, pending} = Map.pop!(state.pending, ref)
      state = settle(%{state | pending: pending}, change, outcome)

      # Last, so that a reader told the change is settled finds the row it left.
      Cache.mark_clean(state.id, change.entity_type)

      state
    end)
  end

  defp settle(state, %{entity_type: entity_type, id: id}, :ok) do
    if changes_of(state, entity_type, id) == [] do
      {row, state} = stored_row(state, entity_type, id)

      if row,
        do: store(state, entity_type, id, row, @clean),
        else: put_tombstone(state, entity_type, id)
    else
      state
    end
  end

  defp settle(state, change, {:reload, stored}), do: go_back(state, change, stored)

  defp settle(state, change, {:failed, reason, stored, visible}) do
    notify(state, change, reason, Map.get(visible, {change.entity_type, change.id}))

    go_back(state, change, stored)
  end

  defp go_back(state, %{entity_type: entity_type, id: id}, stored) do
    changes = changes_of(state, entity_type, id)

    cond do
      stored == :unknown ->
        store(state, entity_type, id, nil, @clean)

      changes == [] and stored[{entity_type, id}] == nil ->
        state
        |> store(entity_type, id, nil, @clean)
        |> put_tombstone(entity_type, id)

      true ->
        row = Enum.reduce(changes, stored[{entity_type, id}], &apply_change/2)
        store(state, entity_type, id, row, if(changes == [], do: @clean, else: @dirty))
    end
  end

  defp put_tombstone(state, entity_type, id),
    do: %{state | tombstones: Map.put(state.tombstones, {entity_type, id}, Cache.now())}

  defp stored_row(state, entity_type, id) do
    table = Table.fetch(entity_type)

    # A session can delete a row it never held, so there may be no table yet.
    with true <- MapSet.member?(state.tables, entity_type),
         {[[_dirty, _at | values]], state} <- run(state, table.get, [Table.encode_id(id)]) do
      {Table.decode_row(table, values), state}
    else
      _none -> {nil, state}
    end
  end

  # A broadcast to a session with no page open reaches nobody.
  defp notify(state, change, reason, visible) do
    params = %{
      attempted: attempted(change),
      entity: Entity.strip_server_only_deep(visible),
      entity_type: change.entity_type,
      id: change.id,
      operation: change.kind,
      reason: describe(reason)
    }

    state.id
    |> SQLite.save_failed_channel()
    |> Realtime.broadcast_action(:save_failed, params)
  rescue
    error -> Logger.warning("Hologram: couldn't tell of a failed save: #{inspect(error)}")
  end

  defp attempted(%{kind: :create, row: row}), do: Entity.strip_server_only_deep(row)

  defp attempted(%{kind: :update} = change) do
    server_only =
      for {name, _type, opts} <- change.entity_type.__attributes__(), opts[:server_only], do: name

    change.values
    |> Map.merge(change.deltas)
    |> Map.drop(server_only)
  end

  defp attempted(%{kind: :delete}), do: nil

  # An exception's own text can name tables and hold values, so the browser gets only its kind.
  defp describe(%Hologram.AccessDeniedError{}), do: :access_denied

  defp describe(error) when is_exception(error) do
    Logger.error("Hologram: a buffered write failed: #{Exception.message(error)}")

    :failed
  end

  defp describe(reason), do: reason

  defp stop_when_drained(%{closing?: true, pending: pending} = state) when pending == %{} do
    # Given up before the answers, so that a write made again finds no process and starts a new one.
    Registry.unregister(@registry, state.id)
    Enum.each(state.deferred, &GenServer.reply(&1, :closed))

    {:stop, :normal, %{state | deferred: []}}
  end

  defp stop_when_drained(state), do: {:noreply, state}

  defp store(state, entity_type, id, row, mark, at \\ nil)

  defp store(state, entity_type, id, nil, _mark, _at) do
    if MapSet.member?(state.tables, entity_type) do
      {_rows, state} = run(state, Table.fetch(entity_type).delete, [Table.encode_id(id)])
      state
    else
      state
    end
  end

  defp store(state, entity_type, _id, row, mark, at) do
    table = Table.fetch(entity_type)
    state = ensure_table(state, table)
    values = [mark, at || Cache.now() | Table.encode_row(table, row)]
    {_rows, state} = run(state, table.put, values)

    state
  end

  defp ensure_table(state, table) do
    if MapSet.member?(state.tables, table.entity_type) do
      state
    else
      :ok = Sqlite3.execute(state.conn, table.ddl)
      %{state | tables: MapSet.put(state.tables, table.entity_type)}
    end
  end

  # Each statement is prepared once for the life of the connection.
  defp run(state, sql, args) do
    {statement, state} =
      case state.statements do
        %{^sql => statement} ->
          {statement, state}

        statements ->
          {:ok, statement} = Sqlite3.prepare(state.conn, sql)
          {statement, %{state | statements: Map.put(statements, sql, statement)}}
      end

    :ok = Sqlite3.bind(statement, args)
    {:ok, rows} = Sqlite3.fetch_all(state.conn, statement)
    :ok = Sqlite3.reset(statement)

    {rows, state}
  end
end
