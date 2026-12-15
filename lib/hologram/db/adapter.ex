defmodule Hologram.DB.Adapter do
  @moduledoc false

  # Lets another database answer the Hologram.DB verbs, a page's queries and a browser's batch of
  # writes. `use Hologram.DB.Adapter, Hologram.DB.Writer` is `alias Hologram.DB.Writer`, unless an
  # adapter is configured:
  #
  #     config :hologram, db_adapter: MyAdapter
  #
  # The name is then an alias for the adapter's module of the same last name, so MyAdapter.Writer,
  # MyAdapter.QueryRunner and MyAdapter.WriteBatch, each with the functions in the behaviour of that
  # name below. The choice is made when Hologram compiles, so without an adapter the compiled code is
  # what the plain alias gives, and an app that changes it runs `mix deps.compile hologram --force`.
  #
  # Sync, auth, jobs, migrations, DB.transaction and DB.sql don't go through here: they always use
  # PostgreSQL.

  @adapter Application.compile_env(:hologram, :db_adapter)

  defmodule Writer do
    @moduledoc false

    @callback create(struct) :: {:ok, struct} | {:error, map}

    @callback delete(struct) :: :ok | {:error, any}

    @callback delete(module, String.t()) :: :ok | {:error, any}

    @callback update(struct, keyword) :: {:ok, struct | nil} | {:error, :entity_not_found | map}

    @callback update(module, String.t(), map | keyword, keyword) ::
                {:ok, struct | nil} | {:error, :entity_not_found | map}
  end

  defmodule QueryRunner do
    @moduledoc false

    @type result :: list(struct) | struct | integer | nil

    @doc """
    Reads the given query term with no access rules: a trusted term, or any outside a session.
    """
    @callback run(Hologram.Query.t(), map) :: result

    @doc """
    Reads the given query term as the given user may see it.
    """
    @callback run_policied(Hologram.Query.t(), map, any) :: result
  end

  defmodule WriteBatch do
    @moduledoc false

    @doc """
    Applies a browser's batch of writes. One that raises is answered with an error, and the browser
    keeps the batch and sends it again.
    """
    @callback run(map, Hologram.Server.t()) :: {:ok, map} | {:invalid, String.t()}
  end

  defmacro __using__(module), do: alias_for(module, @adapter)

  @doc """
  Returns the code that aliases the given module, or the given adapter's module in its place.
  """
  @spec alias_for(Macro.t(), module | nil) :: Macro.t()
  def alias_for(module, nil) do
    quote do
      alias unquote(module)
    end
  end

  def alias_for({:__aliases__, _meta, segments}, adapter) do
    name = List.last(segments)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    replacement = Module.concat(adapter, name)

    # An app's adapter compiles after Hologram.
    quote do
      @compile {:no_warn_undefined, unquote(replacement)}
      alias unquote(replacement), as: unquote({:__aliases__, [], [name]})
    end
  end
end
