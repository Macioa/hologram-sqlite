defmodule Hologram.DB.Adapter.SQLite do
  @moduledoc false

  # Puts a SQLite database in memory, one per signed-in user and node, between the server code working for
  # the user and PostgreSQL. PostgreSQL is where the data is kept and what the nodes of a cluster share,
  # and a write reaches it behind the answer, on the node's bus.
  #
  #   * A write goes into the user's SQLite and is answered (Writer, Writes, Session).
  #   * A read is answered from SQLite, then the node's cache, then PostgreSQL (QueryRunner, Reader). A
  #     page's render reads PostgreSQL as it is now under the user's rows, as the browser is told how far
  #     in the log they go.
  #   * A browser's batch goes into the user's SQLite and is answered from there (WriteBatch).
  #   * The bus lands the writes through the app's Ecto repo, in bulk (Bus, Bulk, Repo). One PostgreSQL
  #     refuses after all is taken back, and the user's pages are told (see save_failed_channel/1).
  #
  # The modules below call a user's buffer a session. Hologram says who a call is for, and not from which
  # browser.
  #
  # Nothing here is a second set of rules. A write only PostgreSQL can judge isn't buffered, and neither
  # is one this module can tell would be refused: both take the path they would take without it, after
  # what the user wrote before them, so a refusal is the same refusal.
  #
  # To use it, an app sets
  #
  #     config :hologram, db_adapter: Hologram.DB.Adapter.SQLite
  #     config :hologram, Hologram.DB.Adapter.SQLite, repo: MyApp.Repo
  #
  # and starts this module in its own supervision tree, before its endpoint. Where it isn't started,
  # everything goes to PostgreSQL as it would without the adapter. `config :hologram,
  # Hologram.DB.Adapter.SQLite` takes the options in @defaults.
  #
  # What Hologram does past its adapter isn't seen here: DB.transaction, DB.sql, role grants and jobs. Code
  # that uses one of them for a signed-in user wraps it in direct/1.

  use Supervisor

  alias Hologram.Auth.Context
  alias Hologram.DB
  alias Hologram.DB.Adapter.SQLite.Bus
  alias Hologram.DB.Adapter.SQLite.Cache
  alias Hologram.DB.Adapter.SQLite.Session
  alias Hologram.DB.Adapter.SQLite.Table
  alias Hologram.DB.Adapter.SQLite.Telemetry
  alias Hologram.DB.Connection
  alias Hologram.Server

  @config_key {__MODULE__, :config}

  @defaults %{
    # How many results the node's cache holds, and how old one can get.
    cache_max_entries: 10_000,
    cache_ttl_ms: 5_000,
    # How long a write waits on the bus for others to share its transaction.
    flush_interval_ms: 10,
    # How long what can't be answered from SQLite waits for what its session wrote before it.
    flush_timeout_ms: 10_000,
    # How many writes the bus lands at once.
    max_chunk_size: 1_000,
    # How many changes a session may have on their way before its writes wait for them.
    max_pending: 1_000,
    # How many connections the bus has, beside the app's pool. With :max, all the server has free when the
    # node starts, short of a few.
    pool_size: 8,
    # How many rows of each type of the user's own a session's SQLite starts with, 0 for none.
    preload_rows: 200,
    # The app's Ecto repo, on Hologram.DB's database, which the bus writes through.
    repo: nil,
    # How long after its last write a session's SQLite is closed.
    session_idle_ms: 60_000,
    telemetry_interval_ms: 10_000,
    telemetry_retention_days: 7
  }

  @mapping_key {__MODULE__, :mapping}

  @doc false
  @spec start_link(keyword) :: Supervisor.on_start()
  def start_link(_opts), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  # In this order so that a stopping node closes the sessions first, while the bus can still land what
  # they hold.
  @impl Supervisor
  def init(nil) do
    configure()

    children = [Cache] ++ Bus.children() ++ Session.children() ++ [Telemetry]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  Returns the given setting.
  """
  @spec config(atom) :: any
  def config(name) do
    @config_key
    |> :persistent_term.get(@defaults)
    |> Map.fetch!(name)
  end

  @doc """
  Reads the settings from the app's config.
  """
  @spec configure() :: :ok
  def configure do
    config =
      :hologram
      |> Application.get_env(__MODULE__, [])
      |> Map.new()

    case Map.keys(config) -- Map.keys(@defaults) do
      [] ->
        :persistent_term.put(@config_key, Map.merge(@defaults, config))

      unknown ->
        raise ArgumentError, "unknown #{inspect(__MODULE__)} options: #{inspect(unknown)}"
    end
  end

  @doc """
  Runs the given function once PostgreSQL has what the calling session wrote, and makes the session read
  anew what the function may have changed. For what uses PostgreSQL past the adapter, like DB.sql/2 and
  DB.transaction/2.
  """
  @spec direct((-> result)) :: result when result: any
  def direct(fun) do
    settle()
    result = fun.()
    written()

    result
  end

  @doc """
  Returns true when the adapter is started.
  """
  @spec running?() :: boolean
  def running?, do: Process.whereis(__MODULE__) != nil

  @doc """
  Returns the channel a user hears of failed saves on, given their id or a server struct, to give to
  `put_subscription/2` in a page's or component's `init/3`.

  A write made in a session is answered before PostgreSQL has it. When PostgreSQL refuses it later, the
  write is undone and the subscribers get a `:save_failed` action with these params:

    * `:operation` - `:create`, `:update` or `:delete`.
    * `:entity_type` and `:id` - what the write was of.
    * `:reason` - the violations the verb would have returned, `:entity_not_found`,
      `:access_denied`, or `:failed` for anything else, which is logged.
    * `:attempted` - the entity a create gave, the changes an update gave, or nil.
    * `:entity` - the row PostgreSQL has, as far as the user may read it, or nil.
  """
  @spec save_failed_channel(Server.t() | String.t()) :: tuple
  def save_failed_channel(%Server{user_id: user_id}), do: save_failed_channel(to_string(user_id))

  def save_failed_channel(user_id), do: {:hologram_save_failed, user_id}

  @doc """
  Returns the id of the session the calling process buffers for, or nil when it has none or is inside a
  transaction, which the buffer can't be part of.
  """
  @spec session_id() :: String.t() | nil
  def session_id do
    if not Connection.in_transaction?(), do: owner_id()
  end

  @doc """
  Returns once PostgreSQL has answered what the calling process's session wrote.
  """
  @spec settle() :: :ok
  def settle do
    session_id = owner_id()

    if session_id != nil and Cache.dirty?(session_id, :any),
      do: Session.flush(session_id),
      else: :ok
  end

  @doc """
  Notes that the calling process's session may have written to PostgreSQL past the buffer, so that it
  doesn't read what was cached before.
  """
  @spec written() :: :ok
  def written do
    session_id = owner_id()

    if session_id, do: Cache.mark_written(session_id), else: :ok
  end

  defp owner_id do
    user_id = Context.actor_entity_id()

    if user_id != nil and running?() and not Connection.sandboxed?() do
      if Hologram.env() == :dev, do: follow_model()

      user_id
    end
  end

  # A live reload can change the data model under what is held for it.
  defp follow_model do
    mapping = DB.mapping()

    case :persistent_term.get(@mapping_key, nil) do
      ^mapping ->
        :ok

      held ->
        :persistent_term.put(@mapping_key, mapping)

        if held != nil do
          Session.close_all()
          Table.reset()
          Cache.clear()
        end
    end
  end
end
