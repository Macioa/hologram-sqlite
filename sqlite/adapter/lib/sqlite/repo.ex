defmodule Hologram.DB.Adapter.SQLite.Repo do
  @moduledoc false

  # The Ecto side of the bus. The app names its Ecto repo with
  #
  #     config :hologram, Hologram.DB.Adapter.SQLite, repo: MyApp.Repo
  #
  # and the bus starts an instance of it of its own, with as many connections as it has lanes, so that
  # its transactions never wait for the app's requests. The repo has to be on the database Hologram.DB
  # uses: the bus writes into Hologram's tables.
  #
  # Everything the bus writes goes through this instance, in Ecto transactions: rows with
  # Repo.insert_all/3 and Repo.delete_all/2, the log with Repo.insert_all/3.

  alias Hologram.DB
  alias Hologram.DB.Adapter.SQLite

  @name Module.concat(__MODULE__, Instance)

  @doc """
  Returns the child spec of the bus's instance of the app's repo.
  """
  @spec child_spec(pos_integer) :: Supervisor.child_spec()
  def child_spec(pool_size) do
    opts = [
      after_connect: {DB, :apply_session_settings, []},
      log: false,
      name: @name,
      parameters: [application_name: "hologram_bus"],
      pool_size: pool_size,
      # The size of an insert_all/3 changes with every chunk, so a statement kept prepared would rarely
      # be used again.
      prepare: :unnamed
    ]

    %{id: @name, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @doc false
  @spec start_link(keyword) :: Supervisor.on_start()
  def start_link(opts) do
    with {:ok, pid} <- repo().start_link(opts) do
      check_database()
      {:ok, pid}
    end
  end

  @doc """
  Returns the app's repo module.
  """
  @spec repo() :: module
  def repo do
    case SQLite.config(:repo) do
      nil -> raise ArgumentError, "config :hologram, #{inspect(SQLite)} needs repo: YourApp.Repo"
      repo -> repo
    end
  end

  @doc """
  Runs the given function in an Ecto transaction on the bus's instance and returns what it returns. One
  PostgreSQL aborted as a deadlock victim is run again, as the other side of the cycle commits.
  """
  @spec transaction((-> result)) :: result when result: any
  def transaction(fun) do
    run(fn repo ->
      case repo.transaction(fun, timeout: 60_000) do
        {:ok, result} ->
          result

        {:error, {__MODULE__, :rolled_back, result}} ->
          result

        {:error, :rollback} ->
          raise DBConnection.ConnectionError, "the bus's transaction was rolled back"
      end
    end)
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :deadlock_detected,
        do: transaction(fun),
        else: reraise(error, __STACKTRACE__)
  end

  @doc """
  Ends the calling process's transaction (see transaction/1) without committing it, which then returns
  the given result.
  """
  @spec rollback(any) :: no_return
  def rollback(result), do: repo().rollback({__MODULE__, :rolled_back, result})

  @doc """
  Runs the given function with the bus's instance as the calling process's repo, and gives it the repo
  module.
  """
  @spec run((module -> result)) :: result when result: any
  def run(fun) do
    repo = repo()
    outer = repo.put_dynamic_repo(@name)

    try do
      fun.(repo)
    after
      repo.put_dynamic_repo(outer)
    end
  end

  @doc """
  Runs a statement on the bus's instance, for what isn't a row: the log's numbers, a notify and the
  telemetry.
  """
  @spec query!(String.t(), list) :: Postgrex.Result.t()
  def query!(statement, params \\ []), do: run(& &1.query!(statement, params))

  # Writes into another database would fail one by one, long after the node started.
  defp check_database do
    %{rows: [[found?]]} = query!("SELECT to_regclass('hologram_system.oplog') IS NOT NULL")

    if not found? do
      raise ArgumentError,
            "#{inspect(repo())} isn't on Hologram.DB's database, which the SQLite adapter's bus writes to"
    end
  rescue
    # PostgreSQL may be away while the node starts, which the bus waits out like any other time.
    _error in DBConnection.ConnectionError -> :ok
  end
end
