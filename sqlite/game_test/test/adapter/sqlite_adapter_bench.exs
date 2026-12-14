# Times Hologram.DB as one setting of the toggle runs it. Run once with each:
#
#   HOLOGRAM_START=1 HOLOGRAM_DB_PASSTHROUGH=true  mix run test/adapter/sqlite_adapter_bench.exs
#   HOLOGRAM_START=1 HOLOGRAM_DB_PASSTHROUGH=false mix run test/adapter/sqlite_adapter_bench.exs

defmodule HologramApp.SQLiteAdapterBench do
  use Hologram.DB

  alias Hologram.Auth.Context
  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.SQLite.Session
  alias Hologram.DB.Connection
  alias HologramApp.Note
  alias HologramApp.User

  def run do
    Logger.configure(level: :none)
    IO.puts("adapter: #{if(SQLite.running?(), do: "SQLite", else: "native")}")

    IO.puts(
      "sessions | operation | median ms | p95 ms | total ops/s | until in PostgreSQL, ops/s | refused"
    )

    for sessions <- [1, 100, 1_000], do: run(sessions)
  end

  defp run(count) do
    Connection.query!("DELETE FROM hologram_data.note")

    sessions =
      1..count
      |> Task.async_stream(
        fn i ->
          {:ok, user} =
            DB.create(User.new(name: "bench-#{Hologram.Entity.generate_id()}"))

          {:ok, note} = DB.create(Note.new(title: "seed", owner_id: user.id))
          %{id: "bench-#{count}-#{i}", user: user, note: note}
        end,
        max_concurrency: 5,
        timeout: 120_000
      )
      |> Enum.map(fn {:ok, session} -> session end)

    report(count, "create", sessions, fn s, n ->
      {:ok, _note} = DB.create(Note.new(title: "n#{n}", owner_id: s.user.id))
    end)

    report(count, "update one row", sessions, fn s, n ->
      {:ok, _note} = DB.update(Note, s.note.id, title: "t#{n}")
    end)

    report(count, "read by id, own write", sessions, fn s, _n -> DB.read(Note, s.note.id) end)

    Process.sleep(200)

    report(count, "list, nothing pending", sessions, fn s, _n ->
      DB.read(Note |> filter(owner_id: ^s.user.id) |> sort(title))
    end)

    report(count, "create then list", sessions, fn s, n ->
      {:ok, _note} = DB.create(Note.new(title: "m#{n}", owner_id: s.user.id))
      DB.read(Note |> filter(owner_id: ^s.user.id) |> sort(title))
    end)
  end

  # Every session at once, each doing its operations one after the other, as its requests would.
  defp report(count, name, sessions, fun) do
    started = System.monotonic_time(:microsecond)

    results =
      sessions
      |> Task.async_stream(&work(&1, fun, writes(count)),
        max_concurrency: count,
        timeout: 300_000
      )
      |> Enum.flat_map(fn {:ok, times} -> times end)

    times =
      results
      |> Enum.reject(&(&1 == :refused))
      |> Enum.sort()

    answered = System.monotonic_time(:microsecond)

    if SQLite.running?(), do: settle(sessions)

    landed = System.monotonic_time(:microsecond)
    total = length(times)

    IO.puts(
      Enum.join(
        [
          count,
          name,
          ms(Enum.at(times, div(total, 2))),
          ms(Enum.at(times, div(total * 95, 100))),
          rate(total, answered - started),
          rate(total, landed - started),
          length(results) - total
        ],
        " | "
      )
    )
  end

  # Fewer at 1,000 sessions, which is 3,000 operations at once.
  defp writes(1_000), do: 3
  defp writes(_count), do: 10

  defp work(session, fun, writes) do
    Context.with_actor(session.user.id, fn ->
      for n <- 1..writes, do: timed(fn -> fun.(session, n) end)
    end)
  end

  # The app's pool drops what waits in its queue for too long, which is a result and not a fault here.
  defp timed(fun) do
    {us, result} =
      :timer.tc(fn ->
        try do
          fun.()
        rescue
          _error in [Hologram.DatabaseError, DBConnection.ConnectionError] -> :refused
        end
      end)

    if result == :refused, do: :refused, else: us
  end

  defp settle(sessions) do
    sessions
    |> Task.async_stream(&flush(&1.user.id), max_concurrency: 1_000, timeout: 600_000)
    |> Stream.run()
  end

  # A backlog longer than flush_timeout_ms takes more than one wait.
  defp flush(session_id) do
    Session.flush(session_id)
  rescue
    _error in DBConnection.ConnectionError -> flush(session_id)
  end

  defp ms(nil), do: "-"
  defp ms(us), do: Float.round(us / 1_000, 3)

  defp rate(count, us), do: round(count * 1_000_000 / us)
end

HologramApp.SQLiteAdapterBench.run()
System.stop(0)
