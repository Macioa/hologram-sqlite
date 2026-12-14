defmodule Hologram.DB.Adapter.SQLite.Telemetry do
  @moduledoc false

  # Collects telemetry from PostgreSQL about PostgreSQL: on an interval, the bus runs one statement, on
  # its Ecto repo,
  # that reads the server's own statistics and stores them as events. Nothing is measured in the node,
  # so a session's reads and writes pay nothing for it.
  #
  # The events are in a schema of their own, in a table with a partition per day, so that old ones go
  # by dropping a table. Of a cluster's nodes, the one that gets the lock collects, and only when the
  # last collection is an interval old, so more nodes don't mean more events.

  use GenServer

  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.SQLite.Bus
  alias Hologram.DB.Adapter.SQLite.Repo

  @lock_key 4_851_947_302_116

  @setup [
    "CREATE SCHEMA IF NOT EXISTS hologram_telemetry",
    """
    CREATE TABLE IF NOT EXISTS hologram_telemetry.telemetry_events (
      at timestamptz NOT NULL,
      source text NOT NULL,
      name text NOT NULL,
      measurements jsonb NOT NULL
    ) PARTITION BY RANGE (at)
    """,
    "CREATE INDEX IF NOT EXISTS telemetry_events_source_at ON hologram_telemetry.telemetry_events (source, at)"
  ]

  @database """
  INSERT INTO hologram_telemetry.telemetry_events (at, source, name, measurements)
  SELECT now(), 'pg_stat_database', datname, to_jsonb(s) - 'datid' - 'datname'
  FROM pg_stat_database s WHERE datname = current_database()
  UNION ALL
  SELECT now(), 'pg_stat_user_tables', schemaname || '.' || relname, to_jsonb(t) - 'relid' - 'schemaname' - 'relname'
  FROM pg_stat_user_tables t WHERE schemaname <> 'hologram_telemetry'
  UNION ALL
  SELECT now(), 'pg_stat_activity', COALESCE(NULLIF(application_name, ''), 'unnamed'),
         jsonb_build_object('connections', count(*), 'active', count(*) FILTER (WHERE state = 'active'))
  FROM pg_stat_activity WHERE datname = current_database() GROUP BY application_name
  """

  @statements """
  INSERT INTO hologram_telemetry.telemetry_events (at, source, name, measurements)
  SELECT now(), 'pg_stat_statements', queryid::text,
         jsonb_build_object('calls', calls, 'rows', rows, 'total_ms', total_exec_time, 'mean_ms', mean_exec_time)
  FROM pg_stat_statements
  WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database()) AND queryid IS NOT NULL
  ORDER BY total_exec_time DESC LIMIT 50
  """

  @doc false
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Collects once, in the calling process's transaction. Does nothing when another node is collecting
  or has just done it.
  """
  @spec collect() :: :ok
  def collect do
    %{rows: [[locked?]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock($1)", [@lock_key])

    if locked? do
      Enum.each(@setup, &Repo.query!/1)

      if due?() do
        today = Date.utc_today()
        Enum.each([today, Date.add(today, 1)], &create_partition/1)
        drop_old_partitions(today)

        Repo.query!(@database)
        if statements_available?(), do: Repo.query!(@statements)
      end
    end

    :ok
  end

  @impl GenServer
  def init(nil), do: {:ok, nil, {:continue, :schedule}}

  @impl GenServer
  def handle_continue(:schedule, state) do
    interval = SQLite.config(:telemetry_interval_ms)
    if interval != :infinity, do: Process.send_after(self(), :collect, interval)

    {:noreply, state}
  end

  @impl GenServer
  def handle_info(:collect, state) do
    Bus.run(&collect/0)

    {:noreply, state, {:continue, :schedule}}
  end

  # Half an interval, as two nodes' timers drift apart by any amount.
  defp due? do
    %{rows: [[due?]]} =
      Repo.query!(
        "SELECT NOT EXISTS (SELECT 1 FROM hologram_telemetry.telemetry_events WHERE source = 'pg_stat_database' AND at > now() - $1::int8 * interval '1 millisecond')",
        [div(SQLite.config(:telemetry_interval_ms), 2)]
      )

    due?
  end

  # sobelow_skip ["SQL.Query"]
  defp create_partition(day) do
    Repo.query!(
      "CREATE TABLE IF NOT EXISTS hologram_telemetry.#{partition(day)} PARTITION OF hologram_telemetry.telemetry_events FOR VALUES FROM ('#{day} 00:00:00+00') TO ('#{Date.add(day, 1)} 00:00:00+00')"
    )
  end

  # sobelow_skip ["SQL.Query"]
  defp drop_old_partitions(today) do
    oldest =
      today
      |> Date.add(-SQLite.config(:telemetry_retention_days))
      |> partition()

    %{rows: rows} =
      Repo.query!(
        "SELECT tablename::text FROM pg_tables WHERE schemaname = 'hologram_telemetry' AND tablename ~ '^telemetry_events_[0-9]{8}$' AND tablename < $1",
        [oldest]
      )

    Enum.each(rows, fn [name] -> Repo.query!("DROP TABLE hologram_telemetry.#{name}") end)
  end

  defp partition(day), do: "telemetry_events_#{Date.to_iso8601(day, :basic)}"

  # Both, since the extension can be created on a server that doesn't load its library, and reading the
  # view is then an error.
  defp statements_available? do
    %{rows: [[available?]]} =
      Repo.query!(
        "SELECT to_regclass('pg_stat_statements') IS NOT NULL AND current_setting('pg_stat_statements.max', true) IS NOT NULL"
      )

    available?
  end
end
