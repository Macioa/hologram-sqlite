defmodule Hologram.DB.Adapter.SQLite.Bus do
  @moduledoc false

  # What carries the node's writes to PostgreSQL, behind the answers the sessions' SQLite gave: the
  # changes server code made. It has a few lanes, each a process with a
  # connection's worth of work, and a session always uses the same one, so what it wrote lands in the
  # order it wrote it. A lane takes whatever gathered while it was busy, from any session, and lands it
  # as one chunk.
  #
  # Hologram.DB.Adapter.SQLite.Bulk lands the chunk in one Ecto transaction, with a few bulk statements
  # (see Hologram.DB.Adapter.SQLite.Repo), judged, merged and logged as Hologram.DB.Writer would. A chunk
  # PostgreSQL refuses is tried again in halves, down to the write it refused.
  #
  # What Bulk leaves, a write that would be refused or lose to a newer edit, lands alone in an Ecto
  # transaction of its own (Bulk.settle/1), which answers it as Writer would, so that the session can
  # take it back and tell the user.

  use GenServer

  require Logger

  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.SQLite.Bulk
  alias Hologram.DB.Adapter.SQLite.Reader
  alias Hologram.DB.Adapter.SQLite.Repo
  alias Hologram.DB.Config
  alias Hologram.DB.Connection
  alias Hologram.Sync

  @max_retry_ms 5_000

  @lanes_key {__MODULE__, :lanes}

  # What :max leaves free on the server: for this node's own connections beside its pools, for a person
  # at a console, for a migration, and for another node to start.
  @spare_connections 30

  @min_connections 4

  @type change :: %{
          :actor => any,
          :kind => :create | :update | :delete,
          optional(atom) => any
        }

  # What a change that didn't land as the session applied it leaves: the rows it was about as PostgreSQL
  # has them, or :unknown when they couldn't be read, and as the user may read them.
  @type outcome ::
          :ok
          | {:reload, stored}
          | {:failed, reason :: any, stored, visible :: %{{module, String.t()} => struct | nil}}

  @type stored :: %{{module, String.t()} => struct | nil} | :unknown

  @doc """
  Returns the children the bus is made of.
  """
  @spec children() :: list(Supervisor.child_spec())
  def children do
    :persistent_term.put(@lanes_key, connections(SQLite.config(:pool_size)))

    pool = Repo.child_spec(lane_count())

    lanes =
      for index <- 0..(lane_count() - 1) do
        %{id: {__MODULE__, index}, start: {__MODULE__, :start_link, [index]}}
      end

    [pool | lanes]
  end

  @doc false
  @spec start_link(non_neg_integer) :: GenServer.on_start()
  def start_link(index), do: GenServer.start_link(__MODULE__, nil, name: lane(index))

  @doc """
  Puts a session's change on the bus. The calling process is sent
  `{:bus, list({ref, outcome})}` once PostgreSQL has answered it.
  """
  @spec push(String.t(), reference | integer, change) :: :ok
  def push(session_id, ref, change) do
    session_id
    |> lane_of()
    |> GenServer.cast({:push, {:change, self(), ref, change, false}})
  end

  @doc """
  Makes the session's lane land what it holds without waiting for more.
  """
  @spec hurry(String.t()) :: :ok
  def hurry(session_id) do
    session_id
    |> lane_of()
    |> GenServer.cast(:hurry)
  end

  @doc """
  Runs the given function in a transaction of its own on one of the lanes, without waiting for it.
  """
  @spec run((-> any)) :: :ok
  def run(fun) do
    0
    |> lane()
    |> GenServer.cast({:push, {:run, fun}})
  end

  @impl GenServer
  def init(nil) do
    {:ok, %{jobs: :queue.new(), retry_ms: 0, timer: nil}}
  end

  @impl GenServer
  def handle_cast({:push, job}, state), do: {:noreply, enqueue(state, job)}

  def handle_cast(:hurry, state), do: land_now(state)

  # A timer cancelled after it fired leaves its message behind, which finds another timer or none.
  @impl GenServer
  def handle_info(:land, state), do: {:noreply, land(%{state | timer: nil})}

  # Someone waits for what the lane holds.
  defp land_now(state) do
    if state.timer != nil and state.retry_ms == 0 do
      Process.cancel_timer(state.timer)
      {:noreply, land(%{state | timer: nil})}
    else
      {:noreply, state}
    end
  end

  defp enqueue(state, job) do
    schedule(%{state | jobs: :queue.in(job, state.jobs)}, SQLite.config(:flush_interval_ms))
  end

  defp schedule(%{timer: nil} = state, delay) do
    if :queue.is_empty(state.jobs),
      do: state,
      else: %{state | timer: Process.send_after(self(), :land, delay)}
  end

  defp schedule(state, _delay), do: state

  defp land(state) do
    {jobs, rest} = take_group(state.jobs, SQLite.config(:max_chunk_size), [])

    case land_chunk(jobs) do
      :ok ->
        schedule(%{state | jobs: rest, retry_ms: 0}, 0)

      {:unreachable, kept} ->
        retry_ms = min(max(state.retry_ms * 2, 200), @max_retry_ms)

        jobs =
          kept
          |> :queue.from_list()
          |> :queue.join(rest)

        schedule(%{state | jobs: jobs, retry_ms: retry_ms}, retry_ms)
    end
  end

  # A function runs alone, so that it can't fail what is grouped with it.
  defp take_group(jobs, room, taken) do
    case :queue.peek(jobs) do
      {:value, {:run, _fun} = job} when taken == [] ->
        {[job], :queue.drop(jobs)}

      {:value, {:run, _fun}} ->
        {Enum.reverse(taken), jobs}

      {:value, job} ->
        if room > 0 do
          take_group(:queue.drop(jobs), room - 1, [job | taken])
        else
          {Enum.reverse(taken), jobs}
        end

      :empty ->
        {Enum.reverse(taken), jobs}
    end
  end

  defp land_chunk([{:run, fun}]) do
    Repo.transaction(fun)

    :ok
  rescue
    error ->
      Logger.warning("Hologram: work on the database bus failed: #{Exception.message(error)}")

      :ok
  end

  defp land_chunk(jobs) do
    case land_bulk(jobs, MapSet.new()) do
      {:ok, left} -> land_one_by_one(left)
      {:unreachable, kept} -> {:unreachable, kept}
    end
  end

  # Returns what has to land one write at a time.
  defp land_bulk(jobs, blocked) do
    {landed, left} = Repo.transaction(fn -> Bulk.run(jobs, blocked) end)

    answer(Enum.map(landed, &{&1, :ok}))

    {:ok, left}
  rescue
    error ->
      cond do
        unreachable?(error) -> keep_for_later(jobs, error)
        match?([_job], jobs) -> {:ok, jobs}
        true -> land_halves(jobs, blocked)
      end
  end

  defp land_halves(jobs, blocked) do
    {first, second} = Enum.split(jobs, div(length(jobs), 2))

    with {:ok, left} <- land_bulk(first, blocked) do
      case land_bulk(second, Enum.reduce(left, blocked, &Bulk.block(&2, &1))) do
        {:ok, more} -> {:ok, left ++ more}
        {:unreachable, kept} -> {:unreachable, left ++ kept}
      end
    else
      {:unreachable, kept} -> {:unreachable, kept ++ second}
    end
  end

  defp land_one_by_one([]), do: :ok

  defp land_one_by_one([job | jobs]) do
    case land_one(job) do
      :ok -> land_one_by_one(jobs)
      {:unreachable, kept} -> {:unreachable, kept ++ jobs}
    end
  end

  defp land_one(job) do
    answer([{job, Bulk.settle(job)}])
  rescue
    error ->
      if unreachable?(error),
        do: keep_for_later([job], error),
        else: answer([{job, {:error, error}}])
  end

  # Whether the group landed isn't known when the connection was lost at its commit, so a change kept
  # for another try is marked and looks for itself first.
  defp keep_for_later(jobs, error) do
    Logger.warning(
      "Hologram: the database bus can't reach PostgreSQL, trying again: #{Exception.message(error)}"
    )

    kept =
      Enum.map(jobs, fn {:change, pid, ref, change, _retried?} ->
        {:change, pid, ref, change, true}
      end)

    {:unreachable, kept}
  end

  defp answer(outcomes) do
    outcomes
    |> Enum.group_by(
      fn {{:change, pid, _ref, _change, _retried?}, _outcome} -> pid end,
      fn {{:change, _pid, ref, change, _retried?}, outcome} -> {ref, settle(change, outcome)} end
    )
    |> Enum.each(fn {pid, settled} -> send(pid, {:bus, settled}) end)
  end

  # What the session goes back to, read after the write's transaction ended.
  defp settle(change, {:error, reason}) do
    key = {change.entity_type, change.id}

    {stored_rows(change), %{key => Reader.read_as(change.actor, change.entity_type, change.id)}}
    |> then(fn {stored, visible} -> {:failed, reason, stored, visible} end)
  rescue
    _error -> {:failed, reason, :unknown, %{}}
  end

  defp settle(change, :moved) do
    {:reload, stored_rows(change)}
  rescue
    _error -> {:reload, :unknown}
  end

  defp settle(_change, :ok), do: :ok

  defp stored_rows(%{entity_type: entity_type, id: id}),
    do: %{{entity_type, id} => Bulk.stored_row(entity_type, id)}

  defp unreachable?(%DBConnection.ConnectionError{}), do: true

  defp unreachable?(%Postgrex.Error{postgres: %{code: code}}) do
    code in [:admin_shutdown, :crash_shutdown, :cannot_connect_now, :too_many_connections]
  end

  defp unreachable?(_error), do: false

  defp lane(index), do: Module.concat(__MODULE__, "Lane#{index}")

  defp lane_count, do: :persistent_term.get(@lanes_key)

  defp connections(count) when is_integer(count) and count > 0, do: count

  # Connections made before this node started are others', and its own pools may not be open yet, so those
  # are counted by their size.
  defp connections(:max) do
    {uptime_ms, _since_last} = :erlang.statistics(:wall_clock)

    statement = """
    SELECT
      current_setting('max_connections')::int4
        - current_setting('superuser_reserved_connections')::int4
        - (SELECT count(*)::int4 FROM pg_stat_activity
           WHERE "backend_type" = 'client backend'
             AND "backend_start" < now() - $1::int8 * interval '1 millisecond')
    """

    %Postgrex.Result{rows: [[free]]} = Connection.query!(statement, [uptime_ms])

    database =
      :hologram
      |> Application.get_env(:database, [])
      |> Config.resolve!(Hologram.env())

    own = database[:pool_size] + Sync.Pool.size()

    max(free - own - @spare_connections, @min_connections)
  end

  defp lane_of(session_id) do
    session_id
    |> :erlang.phash2(lane_count())
    |> lane()
  end
end
