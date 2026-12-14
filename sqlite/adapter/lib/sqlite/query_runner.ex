defmodule Hologram.DB.Adapter.SQLite.QueryRunner do
  @moduledoc false

  # What a signed-in user reads, server code or a page's render, is answered from their session's SQLite,
  # then the node's cache, then PostgreSQL. A render skips the cache and reads PostgreSQL as it is under
  # the session's rows (see Hologram.DB.Adapter.SQLite.Reader): the page tells the browser how far in the
  # log its rows go, and an older cached row would never be brought up to date.

  @behaviour Hologram.DB.Adapter.QueryRunner

  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.SQLite.Reader
  alias Hologram.DB.QueryRunner

  @impl Hologram.DB.Adapter.QueryRunner
  def run(term, mapping) do
    read(term, :trusted, fn -> QueryRunner.run(term, mapping) end)
  end

  @impl Hologram.DB.Adapter.QueryRunner
  def run_policied(term, mapping, user_id) do
    read(term, {:user, user_id}, fn -> QueryRunner.run_policied(term, mapping, user_id) end)
  end

  defp read(term, reader, from_postgres) do
    if session_id = SQLite.session_id() do
      Reader.read(session_id, term, reader)
    else
      from_postgres.()
    end
  end
end
