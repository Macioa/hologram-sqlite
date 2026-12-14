defmodule HologramApp.Game do
  @moduledoc """
  A wizard against 3,000 monsters, and what its fight costs the database. The loop is in game.mjs, and
  everything that happens in it is saved here: a row for each kill and each gem, one deleted for each gem
  picked up, and the run's totals. The same code runs with and without the SQLite adapter.
  """

  use Hologram.Component
  use Hologram.JS
  use Hologram.DB

  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.Stub
  alias HologramApp.GamePage
  alias HologramApp.Gem
  alias HologramApp.Kill
  alias HologramApp.Run
  alias HologramApp.User

  js_import from: "./game.mjs", as: :game

  prop :current_user, User, from_context: {Hologram, :user}

  state :mode, :string
  state :run_id, :string, default: nil

  derived :best, [Run], fn ->
    Run |> sort(kills: :desc) |> take(5)
  end

  def init(_props, component, _server) do
    put_state(component, :mode, mode())
  end

  def template do
    ~HOLO"""
    <main>
      <canvas id="arena" width="1280" height="720"></canvas>
      <aside>
        <h1>Swarm</h1>
        <p>{@mode}</p>
        {%if @current_user}
          <button id="start" $click="start">Start</button>
        {%else}
          <button id="enter" $click="enter">Play</button>
        {/if}
        <p>Move with WASD or the arrow keys. The wizard shoots by itself.</p>
        <label><input type="checkbox" id="steer" $change="steer" /> I'll steer</label>
        <label><input type="checkbox" id="local" $change="save_locally" /> Save in the browser first, to play offline</label>
        <h2>Best runs</h2>
        <ol id="best">
          {%for run <- @best}
            <li>{run.kills} kills, {run.gems} gems</li>
          {/for}
        </ol>
      </aside>
    </main>
    """
  end

  def action(:enter, _params, component), do: put_command(component, :enter)

  def action(:entered, _params, component), do: put_page(component, GamePage)

  def action(:steer, params, component) do
    JS.call(:game, :steer, [params.event.value])
    component
  end

  def action(:save_locally, params, component) do
    JS.call(:game, :saveLocally, [params.event.value])
    component
  end

  def action(:start, _params, component) do
    if JS.call(:game, :local, []) do
      {:ok, run} = DB.create(Run.new(owner_id: component.props.current_user.id))
      put_action(component, :started, run_id: run.id)
    else
      put_command(component, :start)
    end
  end

  def action(:started, params, component) do
    JS.call(:game, :start, [params.run_id, component.state.mode])
    put_state(component, :run_id, params.run_id)
  end

  def action(:strike, params, component), do: put_command(component, :strike, params)

  # The same writes made in the browser, which Hologram keeps and sends when there's a connection. A
  # command needs one, so a fight saved by :strike stops being saved when the connection drops.
  def action(:strike_local, params, component) do
    save_writes(params, component.props.current_user.id)
    JS.call(:game, :saved, [0, []])
    component
  end

  def action(:saved, params, component) do
    JS.call(:game, :saved, [params.us, params.calls])
    component
  end

  # Written in the browser, and sent on by Hologram. The row is the server's, so there's nothing to write to
  # until the browser has heard of it.
  def action(:checkpoint, params, component) do
    DB.update(Run, params.run_id, x: params.x, y: params.y, seconds: params.seconds)
    component
  end

  def action(:finish, params, component), do: put_command(component, :finish, params)

  def action(:finished, params, component) do
    JS.call(:game, :finished, [params.summary])
    component
  end

  def command(:enter, _params, server) do
    name = "player-" <> Hologram.Entity.generate_id()
    {:ok, user} = [name: name] |> User.new() |> trust() |> DB.create()

    server
    |> put_user_id(user.id)
    |> put_action(:entered)
  end

  def command(:start, _params, server) do
    {:ok, run} = DB.create(Run.new(owner_id: server.user_id))

    put_action(server, :started, run_id: run.id)
  end

  # What a fight of a tenth of a second and more did, and what a game reads on the way: its own run, whose
  # totals include the kills, and the best runs. Every call is timed on its own.
  def command(:strike, params, server) do
    {us, calls} =
      :timer.tc(fn ->
        # One Postgres transaction per request is the native comparison's mode. With the SQLite adapter on,
        # every save goes to SQLite and the bus.
        if params.together and not SQLite.running?() do
          {:ok, calls} =
            SQLite.direct(fn ->
              DB.transaction(fn -> {:ok, save(params, server.user_id)} end)
            end)

          calls
        else
          save(params, server.user_id)
        end
      end)

    put_action(server, :saved, us: us, calls: calls)
  end

  def command(:finish, params, server) do
    put_action(server, :finished, summary: summary(params.run_id))
  end

  defp save_writes(params, user_id) do
    owned = [owner_id: user_id, run_id: params.run_id]

    for [kind, x, y] <- params.kills do
      {:ok, _kill} = DB.create(Kill.new([kind: kind, x: x, y: y] ++ owned))
    end

    for [id, value] <- params.gems do
      {:ok, _gem} = DB.create(Gem.new([id: id, value: value] ++ owned))
    end

    for id <- params.picks, do: :ok = DB.delete(Gem, id)

    {:ok, _run} =
      Run
      |> DB.read(params.run_id)
      |> increment(:kills, length(params.kills))
      |> increment(:gems, length(params.picks))
      |> increment(:shots, params.shots)
      |> DB.update()
  end

  defp save(params, user_id) do
    run_id = params.run_id
    owned = [owner_id: user_id, run_id: run_id]

    kills =
      for [kind, x, y] <- params.kills do
        timed("create", fn -> DB.create(Kill.new([kind: kind, x: x, y: y] ++ owned)) end)
      end

    gems =
      for [id, value] <- params.gems do
        timed("create", fn -> DB.create(Gem.new([id: id, value: value] ++ owned)) end)
      end

    picks = for id <- params.picks, do: timed("delete", fn -> DB.delete(Gem, id) end)

    totals =
      timed("update", fn ->
        Run
        |> DB.read(run_id)
        |> increment(:kills, length(params.kills))
        |> increment(:gems, length(params.picks))
        |> increment(:shots, params.shots)
        |> DB.update()
      end)

    reads = [
      timed("read", fn -> DB.read(Run, run_id) end),
      timed("list", fn -> Run |> sort(kills: :desc) |> take(5) |> DB.read() end)
    ]

    kills ++ gems ++ picks ++ [totals] ++ reads
  end

  defp timed(name, fun) do
    {us, result} = :timer.tc(fun)

    [name, us, if(match?({:error, _reason}, result), do: 1, else: 0)]
  end

  # What PostgreSQL itself has of the run, once what the session wrote before is there.
  defp summary(run_id) do
    %{rows: [[kills, total, gems_left, gems, shots]]} =
      SQLite.direct(fn ->
        DB.sql!(
          """
          SELECT (SELECT count(*) FROM hologram_data.kill WHERE run_id = r.id), r.kills,
                 (SELECT count(*) FROM hologram_data.gem WHERE run_id = r.id), r.gems, r.shots
          FROM hologram_data.run r WHERE r.id = $1
          """,
          [run_id]
        )
      end)

    %{gems: gems, gems_left: gems_left, kills: kills, shots: shots, total: total}
  end

  defp mode do
    cond do
      SQLite.running?() -> "SQLite adapter"
      Application.get_env(:hologram, :db_adapter) == Stub -> "Stubs"
      true -> "Native Hologram.DB"
    end
  end
end
