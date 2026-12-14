defmodule Hologram.DB.Adapter.SQLite.Writer do
  @moduledoc false

  # The writes server code makes. One of a signed-in user's session goes into the session's SQLite and is
  # answered. One only PostgreSQL can judge, one that would be refused, and any outside a session or inside
  # a transaction goes to Hologram.DB.Writer, after what the session wrote before it.

  @behaviour Hologram.DB.Adapter.Writer

  alias Hologram.Auth.Context
  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.SQLite.Reader
  alias Hologram.DB.Adapter.SQLite.Session
  alias Hologram.DB.Adapter.SQLite.Table
  alias Hologram.DB.Adapter.SQLite.Writes
  alias Hologram.DB.Authority
  alias Hologram.DB.Writer
  alias Hologram.Entity.Metadata

  @impl Hologram.DB.Adapter.Writer
  def create(entity) do
    with session_id when session_id != nil <- SQLite.session_id(),
         {:ok, change} <- Writes.create(entity, session_id),
         {:ok, row} <- Session.write(session_id, change, nil) do
      {:ok, row}
    else
      _not_buffered -> SQLite.direct(fn -> Writer.create(entity) end)
    end
  end

  @impl Hologram.DB.Adapter.Writer
  def delete(entity) do
    if buffer_delete(entity, entity.id) == :direct,
      do: SQLite.direct(fn -> Writer.delete(entity) end),
      else: :ok
  end

  @impl Hologram.DB.Adapter.Writer
  def delete(entity_type, id) do
    if buffer_delete(struct(entity_type), id) == :direct,
      do: SQLite.direct(fn -> Writer.delete(entity_type, id) end),
      else: :ok
  end

  @impl Hologram.DB.Adapter.Writer
  def update(entity, opts) do
    %Metadata{attribute_ops: ops, relationship_ops: edges} = entity.__meta__

    values = for {name, {:put, value}} <- ops, into: %{}, do: {name, value}
    deltas = for {name, {:increment, amount}} <- ops, into: %{}, do: {name, amount}

    result = if edges == %{}, do: buffer_update(entity, entity.id, values, deltas), else: :direct

    if result == :direct, do: SQLite.direct(fn -> Writer.update(entity, opts) end), else: result
  end

  @impl Hologram.DB.Adapter.Writer
  def update(entity_type, id, changes, opts) do
    result =
      if is_map(changes) or Keyword.keyword?(changes),
        do: buffer_update(struct(entity_type), id, Map.new(changes), %{}),
        else: :direct

    if result == :direct,
      do: SQLite.direct(fn -> Writer.update(entity_type, id, changes, opts) end),
      else: result
  end

  # A struct in hand isn't trusted for what the row holds: it can have come from a browser. Only the
  # changes it records are taken, and they're applied to the server's own copy.
  defp buffer_update(entity, id, values, deltas) do
    with session_id when session_id != nil <- SQLite.session_id(),
         %{} = row <- current_row(session_id, entity.__struct__, id),
         {:ok, change} <- Writes.update(entity, row, values, deltas, session_id),
         {:ok, %{} = new_row} <- Session.write(session_id, change, row) do
      {:ok, read_back(session_id, change.claim, new_row)}
    else
      _not_buffered -> :direct
    end
  end

  defp buffer_delete(entity, id) do
    with session_id when session_id != nil <- SQLite.session_id(),
         %{} = row <- current_row(session_id, entity.__struct__, id),
         {:ok, change} <- Writes.delete(entity, row, session_id),
         {:ok, nil} <- Session.write(session_id, change, row) do
      :ok
    else
      _not_buffered -> :direct
    end
  end

  defp current_row(session_id, entity_type, id) do
    if is_binary(id) and Table.fetch(entity_type) != :direct,
      do: Reader.current_row(session_id, entity_type, id)
  end

  # What an update answers with, which is what reading the row would: nil when the change takes the
  # user's own read access away.
  defp read_back(session_id, claim, row) do
    if Authority.resolve(claim) == :rules,
      do: Reader.visible_stored(session_id, row, {:user, Context.actor_user_id()}),
      else: row
  end
end
