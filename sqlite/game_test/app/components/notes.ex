defmodule HologramApp.Notes do
  use Hologram.Component
  use Hologram.DB

  alias Hologram.DB.Adapter.SQLite
  alias HologramApp.Note
  alias HologramApp.NotesPage
  alias HologramApp.User

  prop :current_user, User, from_context: {Hologram, :user}

  state :message, :string, default: ""
  state :save_failed, :string, default: ""
  state :server_titles, :list, default: []

  derived :notes, [Note], fn ->
    Note |> sort(title)
  end

  # With the SQLite adapter a server write can be refused after it was answered, and is then undone.
  def init(_props, component, server) do
    {component, put_subscription(server, SQLite.save_failed_channel(server))}
  end

  def template do
    ~HOLO"""
    <h1>Notes</h1>
    {%if @current_user}
      <p id="user">{@current_user.name}</p>
      <button id="logout" $click="logout">Log out</button>
    {%else}
      <form id="login" $submit="login">
        <input name="name" />
        <button type="submit">Log in</button>
      </form>
    {/if}

    <form id="browser-add" $submit="browser_add">
      <input name="title" />
      <button type="submit">Add in browser</button>
    </form>
    <form id="server-add" $submit="server_add">
      <input name="title" />
      <button type="submit">Add on server</button>
    </form>

    <button id="browser-bad" $click="browser_bad">Add a bad note in browser</button>
    <button id="server-mixed" $click="server_mixed">Add a group with a bad note</button>
    <button id="change-and-logout" $click="change_and_logout">Change notes and log out</button>

    <p id="message">{@message}</p>
    <p id="save-failed">{@save_failed}</p>
    <p id="server-titles">{Enum.join(@server_titles, ",")}</p>

    <ul id="notes">
      {%for note <- @notes}
        <li data-title={note.title}>
          <span class="title">{note.title}</span>
          <span class="body">{note.body}</span>
          <span class="likes">{note.likes}</span>
          <button class="edit" $click={:edit, id: note.id}>Edit body</button>
          <button class="like" $click={:like, id: note.id}>Like</button>
          <button class="share" $click={:share, id: note.id}>Share</button>
          <button class="delete" $click={:delete, id: note.id}>Delete</button>
          <button class="server-like" $click={command: :server_like, params: %{id: note.id}}>Like on server</button>
          <button class="server-delete" $click={command: :server_delete, params: %{id: note.id}}>Delete on server</button>
        </li>
      {/for}
    </ul>
    """
  end

  def action(:login, params, component) do
    put_command(component, :login, name: params.event["name"])
  end

  def action(:logout, _params, component), do: put_command(component, :logout)

  def action(:server_mixed, _params, component), do: put_command(component, :server_mixed)

  def action(:change_and_logout, _params, component),
    do: put_command(component, :change_and_logout)

  def action(:save_failed, params, component) do
    put_state(component, :save_failed, "#{params.operation} #{params.attempted.title}")
  end

  def action(:session_changed, _params, component), do: put_page(component, NotesPage)

  def action(:browser_add, params, component) do
    note = Note.new(title: params.event["title"], owner_id: component.props.current_user.id)
    put_state(component, :message, outcome(DB.create(note)))
  end

  # Its folder doesn't exist, which only PostgreSQL can tell.
  def action(:browser_bad, _params, component) do
    note =
      Note.new(
        title: "browser bad",
        owner_id: component.props.current_user.id,
        folder_id: Hologram.Entity.generate_id()
      )

    put_state(component, :message, outcome(DB.create(note)))
  end

  def action(:server_add, params, component) do
    put_command(component, :server_add, title: params.event["title"])
  end

  def action(:edit, params, component) do
    put_state(component, :message, outcome(DB.update(Note, params.id, body: "edited in browser")))
  end

  def action(:like, params, component) do
    note = DB.read(Note, params.id)
    put_state(component, :message, outcome(note |> increment(:likes, 1) |> DB.update()))
  end

  def action(:share, params, component) do
    put_state(component, :message, outcome(DB.update(Note, params.id, shared: true)))
  end

  def action(:delete, params, component) do
    put_state(component, :message, outcome(DB.delete(Note, params.id)))
  end

  def action(:server_done, params, component) do
    put_state(component, message: params.message, server_titles: params.titles)
  end

  def command(:login, params, server) do
    user =
      case User |> filter(name: ^params.name) |> one() |> trust() |> DB.read() do
        nil ->
          {:ok, user} = [name: params.name] |> User.new() |> trust() |> DB.create()
          user

        user ->
          user
      end

    server
    |> put_user_id(user.id)
    |> put_action(:session_changed)
  end

  def command(:logout, _params, server) do
    server
    |> delete_user_id()
    |> put_action(:session_changed)
  end

  def command(:server_add, params, server) do
    server_done(server, DB.create(Note.new(title: params.title, owner_id: server.user_id)))
  end

  # The second note's folder doesn't exist.
  def command(:server_mixed, _params, server) do
    {:ok, _note} = DB.create(Note.new(title: "mixed 1", owner_id: server.user_id))

    bad_note =
      Note.new(
        title: "mixed bad",
        owner_id: server.user_id,
        folder_id: Hologram.Entity.generate_id()
      )

    result = DB.create(bad_note)
    {:ok, _note} = DB.create(Note.new(title: "mixed 2", owner_id: server.user_id))

    put_action(server, :server_done, message: "server: " <> outcome(result), titles: [])
  end

  # Expects the notes "change me" and "delete me".
  def command(:change_and_logout, _params, server) do
    changed = Note |> filter(title: "change me") |> one() |> DB.read()
    deleted = Note |> filter(title: "delete me") |> one() |> DB.read()

    {:ok, _note} = DB.create(Note.new(title: "created last", owner_id: server.user_id))
    {:ok, _note} = DB.update(Note, changed.id, title: "changed last")
    :ok = DB.delete(Note, deleted.id)

    command(:logout, %{}, server)
  end

  def command(:server_like, params, server) do
    note = DB.read(Note, params.id)
    server_done(server, note |> increment(:likes, 1) |> DB.update())
  end

  def command(:server_delete, params, server) do
    server_done(server, DB.delete(Note, params.id))
  end

  # Reads right after the write, so what the session reads back is what it wrote.
  defp server_done(server, result) do
    titles = Enum.map(Note |> sort(title) |> DB.read(), & &1.title)
    put_action(server, :server_done, message: "server: " <> outcome(result), titles: titles)
  end

  defp outcome(:ok), do: "ok"

  defp outcome({:ok, _entity}), do: "ok"

  defp outcome({:error, _reason}), do: "error"
end
