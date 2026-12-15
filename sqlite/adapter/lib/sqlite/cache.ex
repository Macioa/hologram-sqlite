defmodule Hologram.DB.Adapter.SQLite.Cache do
  @moduledoc false

  # The node's cache of what PostgreSQL answered, and the marks telling a reader what its session has
  # written. Both are ETS tables read straight from the reading process.
  #
  # An entry is served until it's older than the configured time, and nothing tells one node of
  # another's writes: out-of-date data is accepted. But a session reads its own writes. Its SQLite rows are
  # laid over an entry where they can be (see Hologram.DB.Adapter.SQLite.Reader). Where they can't, its
  # marks hold when each entity type it wrote last reached PostgreSQL, and an entry read before that isn't
  # served to it.
  #
  # What a user may read is part of the result, so the key holds who asked.

  use GenServer

  alias Hologram.DB.Adapter.SQLite

  @entries __MODULE__
  @marks Module.concat(__MODULE__, Marks)

  # A longer list is read from PostgreSQL each time, as copying it out of the table costs about as much.
  @max_rows 1_000

  # Below every moment the monotonic clock gives.
  @never -0x7FFFFFFFFFFFFFFF

  @type session_id :: String.t()

  @type types :: list(module) | :any

  @doc false
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Empties the cache.
  """
  @spec clear() :: :ok
  def clear do
    if :ets.whereis(@entries) != :undefined, do: :ets.delete_all_objects(@entries)

    :ok
  end

  @doc """
  Returns true when the session has changes of one of the given types on their way to PostgreSQL.
  """
  @spec dirty?(session_id, types) :: boolean
  def dirty?(session_id, :any), do: dirty_mark?(session_id, :any)

  def dirty?(session_id, entity_types) do
    dirty_mark?(session_id, :any) and Enum.any?(entity_types, &dirty_mark?(session_id, &1))
  end

  @doc """
  Returns the cached result for the key when it was read after the given moment, and otherwise runs
  the function and keeps what it returns. Answers with the moment it was
  read at, too.
  """
  @spec fetch(any, integer, (-> result)) :: {result, integer} when result: any
  def fetch(key, not_before, fun) do
    oldest = max(not_before, now() - SQLite.config(:cache_ttl_ms) * 1_000)

    case :ets.lookup(@entries, key) do
      [{_key, at, result}] when at >= oldest ->
        {result, at}

      _none_or_old ->
        # Taken before the read, so it doesn't claim more than the read saw.
        at = now()
        result = fun.()

        if keep?(result), do: :ets.insert(@entries, {key, at, result})

        {result, at}
    end
  end

  @doc """
  Takes back the counts of a session whose process is gone, keeping that it wrote.
  """
  @spec forget_dirty(session_id) :: :ok
  def forget_dirty(session_id) do
    :ets.match_delete(@marks, {{session_id, :_}, :_, :_})
    mark_written(session_id)
  end

  @doc """
  Marks that a change counted by mark_dirty/2 has been answered by PostgreSQL.
  """
  @spec mark_clean(session_id, module) :: :ok
  def mark_clean(session_id, entity_type) do
    settle(session_id, entity_type)
    settle(session_id, :any)
  end

  @doc """
  Marks that the session has a change of the given type on its way to PostgreSQL.
  """
  @spec mark_dirty(session_id, module) :: :ok
  def mark_dirty(session_id, entity_type) do
    count(session_id, entity_type, 1)
    count(session_id, :any, 1)
  end

  @doc """
  Marks that the session's SQLite holds rows of the given type read at the given moment.
  """
  @spec mark_held(session_id, module, integer) :: :ok
  def mark_held(session_id, entity_type, at) do
    :ets.insert_new(@marks, {{session_id, entity_type}, 0, at})

    :ok
  end

  @doc """
  Marks that the session wrote to PostgreSQL without the buffer, which can have changed any type.
  """
  @spec mark_written(session_id) :: :ok
  def mark_written(session_id) do
    :ets.insert(@marks, {{session_id, :all}, 0, now()})

    :ok
  end

  @doc """
  Returns the moment now, as entries and marks hold it.
  """
  @spec now() :: integer
  def now, do: System.monotonic_time(:microsecond)

  @doc """
  Returns when a write of the session to one of the given types last reached PostgreSQL.
  """
  @spec written_at(session_id, types) :: integer
  def written_at(session_id, entity_types) do
    all = mark_time(session_id, :all)
    any = mark_time(session_id, :any)

    if any == @never or entity_types == :any do
      max(all, any)
    else
      Enum.reduce(entity_types, all, &max(mark_time(session_id, &1), &2))
    end
  end

  @doc """
  Returns true when the session wrote to the given type lately enough for its SQLite to matter.
  """
  @spec wrote?(session_id, module) :: boolean
  def wrote?(session_id, entity_type), do: :ets.member(@marks, {session_id, entity_type})

  @impl GenServer
  def init(nil) do
    opts = [:named_table, :public, :set, read_concurrency: true, write_concurrency: true]
    :ets.new(@entries, opts)
    :ets.new(@marks, opts)

    {:ok, nil, {:continue, :schedule}}
  end

  @impl GenServer
  def handle_continue(:schedule, state) do
    Process.send_after(self(), :sweep, max(SQLite.config(:cache_ttl_ms), 1_000))

    {:noreply, state}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    oldest = now() - SQLite.config(:cache_ttl_ms) * 1_000

    :ets.select_delete(@entries, [{{:_, :"$1", :_}, [{:<, :"$1", oldest}], [true]}])
    :ets.select_delete(@marks, [{{:_, 0, :"$1"}, [{:<, :"$1", oldest}], [true]}])

    {:noreply, state, {:continue, :schedule}}
  end

  defp count(session_id, name, amount) do
    key = {session_id, name}
    :ets.update_counter(@marks, key, {2, amount}, {key, 0, @never})

    :ok
  end

  defp dirty_mark?(session_id, name) do
    case :ets.lookup(@marks, {session_id, name}) do
      [{_key, count, _at}] -> count > 0
      [] -> false
    end
  end

  # No row isn't kept: it can be created the next moment, and a write acts on it not being there. A
  # full cache keeps what it has until entries get old.
  defp keep?(nil), do: false
  defp keep?(result) when is_list(result), do: room?() and length(result) <= @max_rows
  defp keep?(_result), do: room?()

  defp mark_time(session_id, name) do
    case :ets.lookup(@marks, {session_id, name}) do
      [{_key, _count, at}] -> at
      [] -> @never
    end
  end

  defp room?, do: :ets.info(@entries, :size) < SQLite.config(:cache_max_entries)

  # The time goes first, so no reader finds the count at 0 with the old time beside it.
  defp settle(session_id, name) do
    :ets.update_element(@marks, {session_id, name}, {3, now()})
    count(session_id, name, -1)
  end
end
