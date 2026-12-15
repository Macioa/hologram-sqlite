defmodule Hologram.DB.Adapter.Stub do
  @moduledoc false

  # An adapter that logs every call and answers it in the right shape, without storing or reading
  # anything. It's a template for a real one too. To use it:
  #
  #     config :hologram, db_adapter: Hologram.DB.Adapter.Stub

  require Logger

  defmodule Writer do
    @moduledoc false

    @behaviour Hologram.DB.Adapter.Writer

    alias Hologram.DB.Adapter.Stub
    alias Hologram.Entity.Metadata

    @impl Hologram.DB.Adapter.Writer
    def create(entity), do: Stub.log("create", entity.__struct__, {:ok, clean(entity)})

    @impl Hologram.DB.Adapter.Writer
    def delete(entity), do: Stub.log("delete", entity.__struct__, :ok)

    @impl Hologram.DB.Adapter.Writer
    def delete(entity_type, _id), do: Stub.log("delete", entity_type, :ok)

    @impl Hologram.DB.Adapter.Writer
    def update(entity, _opts), do: Stub.log("update", entity.__struct__, {:ok, clean(entity)})

    @impl Hologram.DB.Adapter.Writer
    def update(entity_type, id, changes, _opts) do
      Stub.log("update", entity_type, {:ok, struct(%{struct(entity_type) | id: id}, changes)})
    end

    defp clean(entity), do: %{entity | __meta__: %Metadata{}}
  end

  defmodule QueryRunner do
    @moduledoc false

    @behaviour Hologram.DB.Adapter.QueryRunner

    alias Hologram.DB.Adapter.Stub

    @impl Hologram.DB.Adapter.QueryRunner
    def run(term, _mapping), do: Stub.log("run", term.entity, empty(term))

    @impl Hologram.DB.Adapter.QueryRunner
    def run_policied(term, _mapping, _user_id),
      do: Stub.log("run_policied", term.entity, empty(term))

    defp empty(%{cardinality: :count}), do: 0

    defp empty(%{cardinality: :one}), do: nil

    defp empty(_term), do: []
  end

  defmodule WriteBatch do
    @moduledoc false

    @behaviour Hologram.DB.Adapter.WriteBatch

    # Never an answer: the browser drops its only copy of a batch that was confirmed or refused.
    @impl Hologram.DB.Adapter.WriteBatch
    @spec run(map, Hologram.Server.t()) :: no_return
    def run(_raw, _server_struct), do: raise("the stub database adapter stores no writes")
  end

  @doc """
  Logs the given call and returns the given result.
  """
  @spec log(String.t(), module, result) :: result when result: any
  def log(call, entity_type, result) do
    Logger.info("Hologram.DB stub: #{call} #{inspect(entity_type)}")
    result
  end
end
