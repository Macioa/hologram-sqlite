# Checks of the SQLite session adapter against a real PostgreSQL. Not part of `mix test`, whose sandbox
# rolls every test back: the adapter commits on connections of its own.
#
#   HOLOGRAM_START=1 HOLOGRAM_DB_PASSTHROUGH=false mix run test/adapter/sqlite_adapter_check.exs

ExUnit.start(autorun: false, timeout: 60_000, seed: 0, max_cases: 1)

defmodule HologramApp.SQLiteAdapterCheck do
  use ExUnit.Case, async: false
  use Hologram.DB

  alias Hologram.Auth.Context
  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.SQLite.Cache
  alias Hologram.DB.Adapter.SQLite.Session
  alias Hologram.DB.Adapter.SQLite.Table
  alias Hologram.DB.Adapter.SQLite.Telemetry
  alias Hologram.DB.Connection
  alias Hologram.DB.EntityOperations
  alias Hologram.DB.Merge
  alias Hologram.DB.Writer
  alias Hologram.Entity.Metadata
  alias HologramApp.Folder
  alias HologramApp.Note
  alias HologramApp.User

  setup do
    configure([])
    Session.close_all()
    Cache.clear()
    Connection.query!("DELETE FROM hologram_data.note")
    Connection.query!("DELETE FROM hologram_data.folder")

    n = Hologram.Entity.generate_id()
    {:ok, ann} = User.new(name: "ann#{n}") |> DB.create()
    {:ok, bob} = User.new(name: "bob#{n}") |> DB.create()

    %{ann: ann, bob: bob, sid: ann.id}
  end

  # Long enough that nothing reaches PostgreSQL unless something asks for it.
  defp slow_bus, do: configure(flush_interval_ms: 1_500)

  # For what must not wait for PostgreSQL at all.
  defp stalled_bus, do: configure(flush_interval_ms: 60_000)

  defp pick(list), do: Enum.random(list)

  defp plain(rows) when is_list(rows), do: Enum.map(rows, &plain/1)

  defp plain(%Note{} = note) do
    folder = with %Folder{name: name} <- note.folder, do: name
    {note.id, note.title, note.body, note.likes, note.shared, note.folder_id, folder}
  end

  defp plain(other), do: other

  defp queries(folder_id) do
    [
      Note,
      Note |> sort(title),
      Note |> sort(likes: :desc) |> take(4),
      Note |> sort(title) |> skip(2) |> take(3),
      Note |> filter(likes > 2) |> sort(created_at: :desc),
      Note |> filter(shared == true or starts_with(title, "t1")),
      Note |> filter(folder_id == ^folder_id) |> include(folder),
      Note |> include(folder) |> sort(title) |> take(5),
      Note |> filter(title in ["t1", "t2", "t3"]) |> count(),
      Note |> count(),
      Note |> sort(title: :desc) |> take(1),
      Folder |> count()
    ]
  end

  defp write_something(user, mine, folder_ids) do
    case :rand.uniform(4) do
      kind when kind == 1 or mine == [] ->
        more = [likes: :rand.uniform(5), folder_id: pick(folder_ids)]
        {:ok, row} = DB.create(note(user, "t#{:rand.uniform(9)}", more))
        [row | mine]

      2 ->
        values = [title: "t#{:rand.uniform(9)}", folder_id: pick(folder_ids)]
        {:ok, _note} = DB.update(Note, pick(mine).id, values)
        mine

      3 ->
        {:ok, _note} = mine |> pick() |> increment(:likes, 1) |> DB.update()
        mine

      4 ->
        row = pick(mine)
        :ok = DB.delete(Note, row.id)
        List.delete(mine, row)
    end
  end

  defp configure(opts) do
    Application.put_env(:hologram, SQLite, Keyword.put(opts, :repo, HologramApp.Repo))
    SQLite.configure()
  end

  defp as(_sid, user, fun) do
    Context.with_actor(user && user.id, fun)
  end

  defp note(user, title, more \\ []), do: Note.new([title: title, owner_id: user.id] ++ more)

  defp titles(query \\ Note), do: query |> DB.read() |> Enum.map(& &1.title) |> Enum.sort()

  defp pg_titles do
    %{rows: rows} = Connection.query!("SELECT title FROM hologram_data.note ORDER BY title")
    List.flatten(rows)
  end

  defp pg(id), do: Note |> filter(id: ^id) |> one() |> DB.read()

  defp until(fun, tries \\ 200) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && until(fun, tries - 1)
    end
  end

  defp subscribe(sid) do
    topic = Hologram.Realtime.channel_topic(SQLite.save_failed_channel(sid))
    Phoenix.PubSub.subscribe(Hologram.PubSub, topic)
  end

  test "the adapter is the one configured" do
    assert SQLite.running?()
    assert is_map(Table.fetch(Note))
    assert Table.fetch(User) == :direct
  end

  test "a create is answered before PostgreSQL has it, read back by its session, and then saved",
       c do
    slow_bus()

    as(c.sid, c.ann, fn ->
      {:ok, created} = DB.create(note(c.ann, "one"))
      assert pg_titles() == []
      assert %{title: "one", likes: 0, shared: false} = DB.read(Note, created.id)
    end)

    assert until(fn -> pg_titles() == ["one"] end)
  end

  test "a write doesn't wait for PostgreSQL", c do
    slow_bus()

    as(c.sid, c.ann, fn ->
      {us, {:ok, created}} = :timer.tc(fn -> DB.create(note(c.ann, "fast")) end)
      assert us < 1_000_000
      assert pg_titles() == []

      # By id, so from SQLite and with no wait.
      {us, read} = :timer.tc(fn -> DB.read(Note, created.id) end)
      assert us < 500_000
      assert read.title == "fast"
      assert pg_titles() == []
    end)
  end

  test "every stored value comes back from SQLite as PostgreSQL gives it", c do
    slow_bus()

    {held, id} =
      as(c.sid, c.ann, fn ->
        {:ok, folder} = DB.create(Folder.new(name: "f", owner_id: c.ann.id))

        {:ok, created} =
          DB.create(
            note(c.ann, "žluť 'x'", body: "b", likes: 7, shared: true, folder_id: folder.id)
          )

        {DB.read(Note, created.id), created.id}
      end)

    as(c.sid, c.ann, fn -> Session.flush(c.sid) end)
    stored = pg(id)

    drop = [
      :__meta__,
      :server_created_at,
      :server_updated_at,
      :server_created_seq,
      :server_updated_seq
    ]

    assert Map.drop(held, drop) == Map.drop(stored, drop)
    assert held.__meta__.revisions == stored.__meta__.revisions
  end

  test "a list and a count hold the session's writes without waiting for PostgreSQL", c do
    {:ok, kept} = DB.create(note(c.ann, "kept"))
    {:ok, doomed} = DB.create(note(c.ann, "doomed"))
    stalled_bus()

    as(c.sid, c.ann, fn ->
      assert titles() == ["doomed", "kept"]
      {:ok, _note} = DB.create(note(c.ann, "a"))
      {:ok, _note} = DB.update(Note, kept.id, title: "renamed")
      :ok = DB.delete(Note, doomed.id)

      {us, read} = :timer.tc(fn -> titles() end)
      assert read == ["a", "renamed"]
      assert us < 500_000
      assert Note |> count() |> DB.read() == 2
      assert [%{title: "renamed"}] = Note |> sort(title: :desc) |> take(1) |> DB.read()
    end)

    assert pg_titles() == ["doomed", "kept"]
  end

  # What SQLite and the cache answer while nothing reaches PostgreSQL has to be what PostgreSQL answers
  # once it has everything.
  test "what is answered before the writes land is what PostgreSQL answers after", c do
    :rand.seed(:exsss, {1, 2, 3})

    for round <- 1..25 do
      configure([])
      Session.close_all()
      Cache.clear()
      {:ok, folder} = DB.create(Folder.new(name: "f#{round}", owner_id: c.ann.id))

      stored =
        for i <- 1..12 do
          more = [likes: :rand.uniform(5), shared: i in [1, 2], folder_id: pick([nil, folder.id])]
          owner = pick([c.ann, c.ann, c.bob])
          more = if owner == c.bob, do: Keyword.delete(more, :folder_id), else: more
          {:ok, row} = DB.create(note(owner, "t#{:rand.uniform(9)}", more))
          row
        end

      stalled_bus()

      as(c.sid, c.ann, fn ->
        # So that some of what follows is laid over cached rows and some over fresh ones.
        if rem(round, 2) == 0, do: Enum.each(queries(folder.id), &DB.read/1)

        {:ok, new_folder} = DB.create(Folder.new(name: "new#{round}", owner_id: c.ann.id))

        Enum.reduce(1..15, Enum.filter(stored, &(&1.owner_id == c.ann.id)), fn _i, mine ->
          write_something(c.ann, mine, [nil, folder.id, new_folder.id])
        end)

        before = Enum.map(queries(folder.id), &plain(DB.read(&1)))
        assert Cache.dirty?(c.sid, :any), "a read waited for PostgreSQL in round #{round}"

        Session.flush(c.sid)

        # A transaction's reads are PostgreSQL's.
        {:ok, as_stored} =
          DB.transaction(fn -> {:ok, Enum.map(queries(folder.id), &plain(DB.read(&1)))} end)

        [queries(folder.id), before, as_stored]
        |> Enum.zip()
        |> Enum.each(fn {query, left, right} ->
          assert left == right,
                 "round #{round}, #{inspect(query)}:\n#{inspect(left)}\n#{inspect(right)}"
        end)
      end)
    end
  end

  test "a row the rules hide stays hidden in a list answered from SQLite", c do
    {:ok, row} = DB.create(note(c.ann, "shared", shared: true))
    stalled_bus()

    as(c.sid, c.bob, fn ->
      assert titles() == ["shared"]
      # Takes bob's own read access away.
      assert {:ok, nil} = DB.update(Note, row.id, shared: false)
      assert titles() == []
      assert Note |> count() |> DB.read() == 0
    end)
  end

  test "a session starts with its user's rows", c do
    {:ok, mine} = DB.create(note(c.ann, "mine"))
    {:ok, bobs} = DB.create(note(c.bob, "bob's"))
    stalled_bus()

    as(c.sid, c.ann, fn ->
      {:ok, _folder} = DB.create(Folder.new(name: "f", owner_id: c.ann.id))
      assert until(fn -> match?({:row, _row, true}, Session.fetch(c.sid, Note, mine.id)) end)
      assert Session.fetch(c.sid, Note, bobs.id) == :miss
      assert titles() == ["mine"]
    end)
  end

  test "a deleted row is gone before PostgreSQL drops it and doesn't come back", c do
    {:ok, row} = DB.create(note(c.ann, "doomed"))
    slow_bus()

    as(c.sid, c.ann, fn ->
      assert DB.read(Note, row.id).title == "doomed"
      assert titles() == ["doomed"]
      assert :ok = DB.delete(Note, row.id)
      assert DB.read(Note, row.id) == nil
      assert pg_titles() == ["doomed"]
      assert titles() == []
      assert DB.read(Note, row.id) == nil
      assert {:error, :entity_not_found} = DB.update(Note, row.id, title: "x")
    end)

    assert pg_titles() == []
  end

  test "create, update, increment and delete land in order", c do
    as(c.sid, c.ann, fn ->
      {:ok, a} = DB.create(note(c.ann, "a"))
      {:ok, a2} = DB.update(Note, a.id, title: "a2")
      assert a2.title == "a2"
      {:ok, a3} = a2 |> increment(:likes, 2) |> DB.update()
      {:ok, a4} = a3 |> increment(:likes, 3) |> DB.update()
      assert a4.likes == 5
      {:ok, b} = DB.create(note(c.ann, "b"))
      :ok = DB.delete(b)
      Session.flush(c.sid)
      assert %{title: "a2", likes: 5} = DB.read(Note, a.id)
    end)

    assert pg_titles() == ["a2"]
    assert [%{likes: 5}] = DB.read(Note)
  end

  test "closing a session first lands its pending create, update and delete, then frees SQLite",
       c do
    {:ok, keep} = DB.create(note(c.ann, "keep"))
    {:ok, drop} = DB.create(note(c.ann, "drop"))
    slow_bus()

    as(c.sid, c.ann, fn ->
      {:ok, _note} = DB.create(note(c.ann, "new"))
      {:ok, _note} = DB.update(Note, keep.id, title: "kept")
      :ok = DB.delete(Note, drop.id)
    end)

    assert Session.count() == 1
    assert pg_titles() == ["drop", "keep"]

    [{_id, pid, _type, _modules}] =
      DynamicSupervisor.which_children(Module.concat(Session, Supervisor))

    ref = Process.monitor(pid)
    Session.close(c.sid)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    # Read at once after the process ended: everything had to be there by then.
    assert pg_titles() == ["kept", "new"]
    assert Session.count() == 0
  end

  test "a write made while the session closes isn't lost", c do
    slow_bus()
    as(c.sid, c.ann, fn -> {:ok, _note} = DB.create(note(c.ann, "before")) end)
    Session.close(c.sid)
    as(c.sid, c.ann, fn -> {:ok, _note} = DB.create(note(c.ann, "during")) end)
    Session.close_all()
    assert pg_titles() == ["before", "during"]
  end

  test "a stopping node lands what its sessions hold", c do
    slow_bus()
    as("one", c.ann, fn -> {:ok, _note} = DB.create(note(c.ann, "1")) end)
    as("two", c.ann, fn -> {:ok, _note} = DB.create(note(c.ann, "2")) end)
    assert pg_titles() == []

    :ok = Supervisor.terminate_child(HologramApp.Supervisor, SQLite)
    assert pg_titles() == ["1", "2"]
    {:ok, _pid} = Supervisor.restart_child(HologramApp.Supervisor, SQLite)
  end

  test "writes wait out a lost PostgreSQL connection", c do
    slow_bus()

    as(c.sid, c.ann, fn ->
      {:ok, a} = DB.create(note(c.ann, "a"))
      {:ok, _note} = a |> increment(:likes, 1) |> DB.update()
    end)

    # The bus's own connections, as a restarting server would close them.
    Connection.query!(
      "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'hologram_bus'"
    )

    assert until(fn -> pg_titles() == ["a"] end, 800)
    assert [%{likes: 1}] = DB.read(Note)
  end

  test "an idle session is closed", c do
    configure(session_idle_ms: 100)
    as(c.sid, c.ann, fn -> {:ok, _note} = DB.create(note(c.ann, "idle")) end)
    assert Session.count() == 1
    assert until(fn -> Session.count() == 0 end)
    assert pg_titles() == ["idle"]
  end

  test "one bad write in a group is undone alone, and the session is told", c do
    slow_bus()
    subscribe(c.sid)

    as(c.sid, c.ann, fn ->
      {:ok, good} = DB.create(note(c.ann, "good"))
      # No such folder, which only PostgreSQL can tell.
      {:ok, bad} = DB.create(note(c.ann, "bad", folder_id: Hologram.Entity.generate_id()))
      {:ok, _note} = DB.create(note(c.ann, "good too"))
      assert DB.read(Note, bad.id).title == "bad"
      assert titles() == ["bad", "good", "good too"]

      Session.flush(c.sid)
      assert titles() == ["good", "good too"]
      assert DB.read(Note, bad.id) == nil
      assert DB.read(Note, good.id).title == "good"

      id = bad.id
      assert_receive message
      assert {:save_failed, params} = save_failed(message)
      assert %{operation: :create, entity_type: Note, id: ^id, entity: nil} = params
      assert %{folder_id: _violations} = params.reason
      assert params.attempted.title == "bad"
    end)
  end

  test "a refused update goes back to PostgreSQL's copy", c do
    {:ok, row} = DB.create(note(c.ann, "original"))
    slow_bus()
    subscribe(c.sid)

    as(c.sid, c.ann, fn ->
      {:ok, changed} =
        DB.update(Note, row.id, title: "changed", folder_id: Hologram.Entity.generate_id())

      assert changed.title == "changed"
      Session.flush(c.sid)
      assert DB.read(Note, row.id).title == "original"
      assert_receive message

      assert {:save_failed, %{operation: :update, entity: %{title: "original"}}} =
               save_failed(message)
    end)
  end

  test "what the rules refuse is refused as it is without the buffer", c do
    {:ok, row} = DB.create(note(c.ann, "ann's"))

    as(c.sid, c.bob, fn ->
      assert DB.read(Note, row.id) == nil
      assert_raise Hologram.AccessDeniedError, fn -> DB.create(note(c.ann, "forged")) end
      assert_raise Hologram.AccessDeniedError, fn -> DB.update(Note, row.id, title: "mine") end
      assert_raise Hologram.AccessDeniedError, fn -> DB.delete(Note, row.id) end
      # The owner forged on a struct in hand counts for nothing.
      forged = %{row | owner_id: c.bob.id}

      assert_raise Hologram.AccessDeniedError, fn ->
        forged |> put_attribute(:title, "mine") |> DB.update()
      end
    end)

    assert pg_titles() == ["ann's"]
  end

  test "invalid and unique writes are answered by PostgreSQL's path", c do
    as(c.sid, c.ann, fn ->
      assert {:error, %{title: _violations}} = DB.create(note(c.ann, String.duplicate("x", 201)))
      {:ok, _note} = DB.create(note(c.ann, "slug", slug: "s1"))
      assert {:error, %{slug: _violations}} = DB.create(note(c.ann, "again", slug: "s1"))
    end)

    assert pg_titles() == ["slug"]
  end

  test "one user's cached rows never answer another", c do
    {:ok, _note} = DB.create(note(c.ann, "private"))

    as("sa", c.ann, fn -> assert titles() == ["private"] end)
    as("sb", c.bob, fn -> assert titles() == [] end)
    as("sn", nil, fn -> assert titles() == [] end)
    as("sa", c.ann, fn -> assert titles() == ["private"] end)
  end

  test "a cached read is served from the cache, and expires", c do
    configure(cache_ttl_ms: 300)
    {:ok, _note} = DB.create(note(c.ann, "a"))
    as(c.sid, c.ann, fn -> assert titles() == ["a"] end)
    {:ok, _note} = DB.create(note(c.ann, "b"))
    as(c.sid, c.ann, fn -> assert titles() == ["a"] end)
    Process.sleep(350)
    as(c.sid, c.ann, fn -> assert titles() == ["a", "b"] end)
  end

  test "two users changing different fields of a row both keep their change", c do
    {:ok, row} = DB.create(note(c.ann, "t", shared: true))
    slow_bus()
    as("sa", c.ann, fn -> {:ok, _note} = DB.update(Note, row.id, title: "ann's title") end)
    as("sb", c.bob, fn -> {:ok, _note} = DB.update(Note, row.id, body: "bob's body") end)
    Session.close_all()
    assert %{title: "ann's title", body: "bob's body"} = pg(row.id)
  end

  test "of two changes to one field the later one stays, whichever lands first", c do
    {:ok, row} = DB.create(note(c.ann, "t", shared: true))
    slow_bus()
    as("early", c.ann, fn -> {:ok, _note} = DB.update(Note, row.id, title: "early") end)
    Process.sleep(5)
    # Straight to PostgreSQL, so it lands before the earlier one.
    {:ok, _note} = DB.update(Note, row.id, title: "late")
    Session.flush(c.sid)
    assert pg(row.id).title == "late"
    as("early", c.ann, fn -> assert DB.read(Note, row.id).title == "late" end)
  end

  test "a transaction and SQL find what the session wrote before them", c do
    slow_bus()

    as(c.sid, c.ann, fn ->
      {:ok, a} = DB.create(note(c.ann, "a"))

      assert {:ok, :done} =
               SQLite.direct(fn ->
                 DB.transaction(fn ->
                   assert DB.read(Note, a.id).title == "a"
                   {:ok, _note} = DB.create(note(c.ann, "in tx"))
                   {:ok, :done}
                 end)
               end)

      assert titles() == ["a", "in tx"]

      {:ok, _note} = DB.create(note(c.ann, "c"))

      assert %{rows: [[3]]} =
               SQLite.direct(fn -> DB.sql!("SELECT count(*)::int FROM hologram_data.note") end)
    end)
  end

  test "a task carrying the session reads its writes", c do
    slow_bus()

    as(c.sid, c.ann, fn ->
      {:ok, created} = DB.create(note(c.ann, "mine"))

      read = Hologram.Auth.as_current_user(fn -> DB.read(Note, created.id) end)
      assert Task.await(Task.async(read)).title == "mine"
    end)
  end

  test "many sessions at once lose nothing", c do
    1..100
    |> Task.async_stream(
      fn i ->
        {:ok, user} = DB.create(User.new(name: "many#{i} of #{c.ann.name}"))

        as(user.id, user, fn ->
          for j <- 1..5, do: {:ok, _note} = DB.create(note(user, "#{i}/#{j}"))
        end)
      end,
      max_concurrency: 100,
      timeout: 60_000
    )
    |> Stream.run()

    Session.close_all()
    assert length(pg_titles()) == 500
    assert Session.count() == 0
  end

  # ---- chunks against one write at a time ----

  # What one session sends the bus: creates, updates, increments and deletes of its own rows, some
  # of them ones PostgreSQL, the rules or a newer edit refuse.
  defp random_changes(user, other, start, clean?) do
    {changes, _rows, _folders} =
      Enum.reduce(1..40, {[], [], []}, fn n, {changes, rows, folders} ->
        stamp = start + n * 1_000
        base = %{actor: user.id, claim: nil}

        case :rand.uniform(if clean?, do: 8, else: 10) do
          kind when kind <= 4 or rows == [] ->
            folder_id = if folders != [] and :rand.uniform(2) == 1, do: pick(folders)

            entity =
              note(user, "t#{n}", likes: n, folder_id: folder_id, body: pick([nil, "ünï'"]))

            entity = %{entity | __meta__: %{entity.__meta__ | stamp: stamp}}

            change =
              Map.merge(base, %{entity: entity, entity_type: Note, id: entity.id, kind: :create})

            {[change | changes], [entity.id | rows], folders}

          5 ->
            entity = Folder.new(name: "f#{n}", owner_id: user.id)
            entity = %{entity | __meta__: %{entity.__meta__ | stamp: stamp}}

            change =
              Map.merge(base, %{entity: entity, entity_type: Folder, id: entity.id, kind: :create})

            {[change | changes], rows, [entity.id | folders]}

          6 ->
            values = %{title: "u#{n}", folder_id: pick([nil | folders])}
            {[update_change(base, pick(rows), values, %{}, stamp) | changes], rows, folders}

          7 ->
            change = update_change(base, pick(rows), %{shared: true}, %{likes: n}, stamp)
            {[change | changes], rows, folders}

          8 ->
            id = pick(rows)

            {[Map.merge(base, %{entity_type: Note, id: id, kind: :delete}) | changes],
             if(clean?, do: List.delete(rows, id), else: pick([rows, List.delete(rows, id)])),
             folders}

          9 when folders != [] ->
            # Refused when a note is still in it.
            change = Map.merge(base, %{entity_type: Folder, id: pick(folders), kind: :delete})
            {[change | changes], rows, folders}

          _refused ->
            bad =
              case :rand.uniform(3) do
                1 ->
                  update_change(base, pick(rows), %{title: "old"}, %{}, start)

                2 ->
                  gone = Hologram.Entity.generate_id()
                  update_change(base, pick(rows), %{folder_id: gone}, %{}, stamp)

                3 ->
                  forged = note(other, "forged")

                  Map.merge(base, %{
                    entity: forged,
                    entity_type: Note,
                    id: forged.id,
                    kind: :create
                  })
              end

            {[bad | changes], rows, folders}
        end
      end)

    Enum.reverse(changes)
  end

  defp update_change(base, id, values, deltas, stamp) do
    Map.merge(base, %{
      deltas: deltas,
      entity_type: Note,
      id: id,
      kind: :update,
      revisions: %{},
      stamp: stamp,
      values: values
    })
  end

  # Puts each session's changes on one lane of the bus, from a process of its own, and returns how each
  # ended.
  defp land(sessions) do
    configure(flush_interval_ms: 300)
    lane = Module.concat(SQLite.Bus, Lane0)

    sessions
    |> Enum.map(fn changes ->
      Task.async(fn ->
        for {change, ref} <- Enum.with_index(changes),
            do: GenServer.cast(lane, {:push, {:change, self(), ref, change, false}})

        outcomes = outcomes(length(changes), %{})
        for ref <- 0..(length(changes) - 1), do: elem_or_self(outcomes[ref])
      end)
    end)
    |> Task.await_many(60_000)
  end

  # What Hologram's own Writer makes of each session's changes, one write at a time and without the bus,
  # merged as a write that waited is.
  defp land_natively(sessions) do
    sessions
    |> Enum.map(fn changes ->
      Task.async(fn -> Enum.map(changes, &natively/1) end)
    end)
    |> Task.await_many(120_000)
  end

  defp natively(change) do
    case Context.with_actor(change.actor, fn -> write_natively(change) end) do
      :ok -> :ok
      :moved -> :reload
      {:ok, _entity} -> :ok
      {:error, reason} -> {:failed, reason}
    end
  rescue
    error -> {:failed, error}
  end

  defp write_natively(%{kind: :create} = change), do: Writer.create(change.entity)

  defp write_natively(%{kind: :update} = change) do
    case EntityOperations.get(change.entity_type, change.id) do
      nil ->
        {:error, :entity_not_found}

      row ->
        {values, lost} =
          Merge.resolve(change.values, change.revisions, change.stamp, row.__meta__.revisions)

        ops =
          Map.merge(
            Map.new(values, fn {name, value} -> {name, {:put, value}} end),
            Map.new(change.deltas, fn {name, by} -> {name, {:increment, by}} end)
          )

        result =
          if ops == %{},
            do: :ok,
            else:
              Writer.update(%{
                struct(change.entity_type)
                | id: change.id,
                  __meta__: %Metadata{
                    attribute_ops: ops,
                    claim: change.claim,
                    stamp: change.stamp
                  }
              })

        if result == :ok and lost != [], do: :moved, else: result
    end
  end

  defp write_natively(%{kind: :delete} = change) do
    Writer.delete(%{
      struct(change.entity_type)
      | id: change.id,
        __meta__: %Metadata{claim: change.claim}
    })
  end

  defp outcomes(0, outcomes), do: outcomes

  defp outcomes(left, outcomes) do
    receive do
      {:bus, settled} -> outcomes(left - length(settled), Enum.into(settled, outcomes))
    after
      30_000 -> flunk("#{left} changes never landed")
    end
  end

  defp elem_or_self({:failed, reason, _stored, _visible}), do: {:failed, reason}
  defp elem_or_self({:reload, _stored}), do: :reload
  defp elem_or_self(other), do: other

  # Everything PostgreSQL has of the changes, short of the node's clock and the numbers themselves.
  defp everything(after_seq) do
    rows =
      for table <- ["note", "folder"] do
        Connection.query!("""
        SELECT (to_jsonb(t) - 'server_created_at' - 'server_updated_at' - 'server_created_seq'
                - 'server_updated_seq')::text,
               (SELECT max(seq) FROM hologram_system.oplog WHERE entity_id = t.id AND seq > #{after_seq})
                 = t.server_updated_seq,
               (SELECT min(seq) FROM hologram_system.oplog WHERE entity_id = t.id AND seq > #{after_seq})
                 = t.server_created_seq
        FROM hologram_data.#{table} t ORDER BY id
        """).rows
      end

    log =
      Connection.query!("""
      SELECT entity_id, op::text, entity_type::text, new_data::text,
             (old_data - 'server_created_at' - 'server_updated_at')::text,
             actor_id, authority::text, replica_id, write_batch_seq, data_model_id,
             CASE WHEN op = 'delete' AND replica_id IS NULL THEN NULL ELSE written_at END
      FROM hologram_system.oplog WHERE seq > #{after_seq} ORDER BY entity_id, seq
      """).rows

    {rows, log}
  end

  defp empty do
    Connection.query!("DELETE FROM hologram_data.note")
    Connection.query!("DELETE FROM hologram_data.folder")
    Hologram.DB.Oplog.last_serial()
  end

  @tag timeout: 400_000
  test "the bus leaves what Hologram's Writer leaves one write at a time, and the same log", c do
    for round <- 1..20 do
      start = Hologram.DB.Clock.stamp() - 60_000_000

      sessions =
        for {user, other} <- [{c.ann, c.bob}, {c.bob, c.ann}, {c.ann, c.bob}, {c.bob, c.ann}],
            do: random_changes(user, other, start, rem(round, 2) == 0)

      after_seq = empty()
      {slow, expected_outcomes} = :timer.tc(fn -> land_natively(sessions) end)
      expected = everything(after_seq)

      after_seq = empty()
      {fast, outcomes} = :timer.tc(fn -> land(sessions) end)
      IO.puts("Writer one at a time #{div(slow, 1000)} ms, Ecto bus #{div(fast, 1000)} ms")

      assert outcomes == expected_outcomes, "round #{round}"
      assert everything(after_seq) == expected, "round #{round}"
      {rows, _log} = expected
      assert Enum.all?(List.flatten(rows), &(&1 != false))
    end
  end

  # What reaches PostgreSQL from the bus, as Ecto reports it: one bulk statement for many rows.
  test "the bus writes through the app's Ecto repo, in bulk", c do
    me = self()
    id = {:bus_statements, make_ref()}

    :telemetry.attach(
      id,
      [:hologram_app, :repo, :query],
      fn _event, _measure, meta, _config ->
        if meta.repo == HologramApp.Repo and is_pid(meta[:options][:pid] || self()),
          do: send(me, {:statement, meta.query})
      end,
      nil
    )

    configure(flush_interval_ms: 300)

    as(c.sid, c.ann, fn ->
      for n <- 1..200, do: {:ok, _note} = DB.create(note(c.ann, "e#{n}"))
      Session.flush(c.sid)
    end)

    :telemetry.detach(id)
    statements = collect_statements([])

    inserts =
      Enum.filter(statements, &String.starts_with?(&1, ~s|INSERT INTO "hologram_data"."note"|))

    assert length(pg_titles()) == 200
    assert inserts != [] and length(inserts) < 10, inspect(inserts, limit: 3)

    assert Enum.any?(
             statements,
             &String.starts_with?(&1, ~s|INSERT INTO "hologram_system"."oplog"|)
           )

    IO.puts("200 creates reached PostgreSQL in #{length(inserts)} Ecto insert_all statement(s)")
  end

  defp collect_statements(acc) do
    receive do
      {:statement, query} -> collect_statements([query | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  test "clean writes land in a chunk, and only what isn't is left", c do
    start = Hologram.DB.Clock.stamp() - 60_000_000
    base = %{actor: c.ann.id, claim: nil}

    create = fn n, values ->
      entity = note(c.ann, "n#{n}", values)
      entity = %{entity | __meta__: %{entity.__meta__ | stamp: start + n}}
      Map.merge(base, %{entity: entity, entity_type: Note, id: entity.id, kind: :create})
    end

    creates = for n <- 1..300, do: create.(n, [])

    updates =
      for {change, n} <- Enum.with_index(creates),
          do: update_change(base, change.id, %{title: "x"}, %{likes: 1}, start + 1_000 + n)

    bad = create.(5_000, folder_id: Hologram.Entity.generate_id())
    other = spawn(fn -> :ok end)

    jobs =
      for(change <- creates ++ updates, do: {:change, self(), make_ref(), change, false}) ++
        [{:change, other, make_ref(), bad, false}]

    {landed, left} = SQLite.Repo.transaction(fn -> SQLite.Bulk.run(jobs, MapSet.new()) end)

    assert length(landed) == 600
    assert [{:change, ^other, _ref, ^bad, false}] = left

    assert %{rows: [[300, 300]]} =
             Connection.query!(
               "SELECT count(*), count(*) FILTER (WHERE title = 'x' AND likes = 1) FROM hologram_data.note"
             )
  end

  test "a chunk PostgreSQL refuses is tried in halves", c do
    configure(flush_interval_ms: 300)
    {:ok, taken} = DB.create(note(c.ann, "taken"))
    base = %{actor: c.ann.id, claim: nil}

    changes =
      for n <- 1..20 do
        entity = note(c.ann, "n#{n}")
        # An id that's taken is only found out by the insert.
        entity = if n == 13, do: %{entity | id: taken.id}, else: entity
        stamp = Hologram.DB.Clock.stamp()
        entity = %{entity | __meta__: %{entity.__meta__ | stamp: stamp}}
        Map.merge(base, %{entity: entity, entity_type: Note, id: entity.id, kind: :create})
      end

    [outcomes] = land([changes])

    assert {:failed, _reason} = Enum.at(outcomes, 12)
    assert outcomes |> List.delete_at(12) |> Enum.all?(&(&1 == :ok))
    assert length(pg_titles()) == 20
  end

  test "telemetry comes from PostgreSQL into a partition of its own" do
    Connection.query!("DROP SCHEMA IF EXISTS hologram_telemetry CASCADE")
    :ok = SQLite.Repo.transaction(&Telemetry.collect/0)

    %{rows: rows} =
      Connection.query!(
        "SELECT DISTINCT source, tableoid::regclass::text FROM hologram_telemetry.telemetry_events ORDER BY 1"
      )

    today = "hologram_telemetry.telemetry_events_" <> Date.to_iso8601(Date.utc_today(), :basic)
    assert ["pg_stat_activity", today] in rows
    assert ["pg_stat_database", today] in rows
    assert ["pg_stat_user_tables", today] in rows

    count = fn ->
      Connection.query!("SELECT count(*) FROM hologram_telemetry.telemetry_events").rows
    end

    before = count.()
    # Another node a moment later.
    :ok = SQLite.Repo.transaction(&Telemetry.collect/0)
    assert count.() == before
  end

  defp save_failed({:broadcast_action, _channel, :save_failed, params, _excluded}),
    do: {:save_failed, params}
end

%{failures: failures} = ExUnit.run()
System.halt(if failures == 0, do: 0, else: 1)
