defmodule Hologram.DB.Adapter.SQLite.WriteBatch do
  @moduledoc false

  # A browser's batch goes into the server's SQLite, the session of the user who sent it, and is answered
  # from there. The bus then lands it in PostgreSQL through Ecto, as it lands server code's writes, and a
  # write PostgreSQL refuses after all is taken back in SQLite and the user's pages are told (see
  # Hologram.DB.Adapter.SQLite.save_failed_channel/1).
  #
  # A batch is all or nothing in the browser: a refused one is taken back whole. So the batch is first
  # judged write by write against the session's rows as the batch's earlier writes leave them, and only
  # when every write can go into SQLite does any of them. When one can't, the whole batch goes to
  # PostgreSQL through Hologram.WriteBatch, after what the session wrote before it, and is judged there
  # as it would be without the adapter. That is a batch:
  #
  #   * from a visitor, who has no session;
  #   * built against another model of the app, which Hologram rewrites first;
  #   * holding a write SQLite can't take: a grant, an edge, a cancel, a unique field, a type or a rule
  #     only PostgreSQL can judge, or one the rules or validations refuse, or that refers to a row that
  #     isn't there;
  #   * holding a write that loses to a newer edit, whose answer names what won;
  #   * with a stamp too far ahead of the server's clock.
  #
  # The answer of a batch that went into SQLite is kept by the session, so the same batch sent again is
  # answered from it and not applied twice.

  @behaviour Hologram.DB.Adapter.WriteBatch

  alias Hologram.Auth.Context
  alias Hologram.Auth.RoleGrant
  alias Hologram.DB.Adapter.SQLite
  alias Hologram.DB.Adapter.SQLite.Reader
  alias Hologram.DB.Adapter.SQLite.Session
  alias Hologram.DB.Adapter.SQLite.Table
  alias Hologram.DB.Adapter.SQLite.Writes
  alias Hologram.DB.Merge
  alias Hologram.Entity.Model
  alias Hologram.Sync.FinalSeq
  alias Hologram.WriteBatch
  alias Hologram.WriteBatch.Envelope
  alias Hologram.WriteBatch.Write

  # As Hologram.WriteBatch allows.
  @clock_allowance_ms 300_000

  @impl Hologram.DB.Adapter.WriteBatch
  def run(raw, server) do
    Context.with_actor(server.user_id, fn ->
      with session_id when session_id != nil <- SQLite.session_id(),
           {:ok, envelope} <- envelope(raw) do
        key = {envelope.replica_id, envelope.seq, envelope.batch_id}

        case Session.batch_answer(session_id, key) do
          nil -> buffer(envelope, key, session_id)
          answer -> {:ok, answer}
        end
      else
        _not_buffered -> :postgres
      end
    end)
    |> case do
      :postgres -> in_postgres(raw, server)
      answered -> answered
    end
  end

  defp in_postgres(raw, server) do
    Context.with_actor(server.user_id, &SQLite.settle/0)
    answer = WriteBatch.run(raw, server)
    Context.with_actor(server.user_id, &SQLite.written/0)

    answer
  end

  defp envelope(raw) do
    with {:ok, digest} <- Envelope.data_model_digest(raw),
         true <- digest == Model.digest(),
         {:ok, envelope} <- Envelope.parse(raw),
         true <- envelope.writes != [] and Enum.all?(envelope.writes, &plain?/1) do
      {:ok, envelope}
    else
      _other -> :postgres
    end
  end

  defp plain?(%Write{} = write) do
    write.op in [:create, :update, :delete] and write.entity_type != RoleGrant and
      not write.same_call and write.made_for == nil and is_integer(write.stamp) and
      write.stamp <= System.os_time(:microsecond) + @clock_allowance_ms * 1_000
  end

  defp buffer(envelope, key, session_id) do
    batch = %{replica_id: envelope.replica_id, write_batch_seq: envelope.seq}

    with {:ok, changes} <- judge(envelope.writes, session_id),
         :ok <- apply_all(Enum.map(changes, &Map.put(&1, :batch, batch)), session_id) do
      answer = confirmed()
      Session.put_batch_answer(session_id, key, answer)

      {:ok, answer}
    else
      # Nothing of the batch is in SQLite yet.
      :postgres -> :postgres
    end
  end

  # Each write's change, judged against the rows as the batch's earlier writes leave them, or :postgres
  # when one of them can't go into SQLite.
  defp judge(writes, session_id) do
    writes
    |> Enum.reduce_while({:ok, [], %{}}, fn write, {:ok, changes, rows} ->
      key = {write.entity_type, write.entity_id}

      row =
        Map.get_lazy(rows, key, fn ->
          Reader.current_row(session_id, write.entity_type, write.entity_id)
        end)

      case refers_to_rows?(write, rows, session_id) && change(write, row, session_id) do
        {:ok, change, new_row} -> {:cont, {:ok, [change | changes], Map.put(rows, key, new_row)}}
        _postgres -> {:halt, :postgres}
      end
    end)
    |> case do
      {:ok, changes, _rows} -> {:ok, Enum.reverse(changes)}
      :postgres -> :postgres
    end
  end

  # Whether every row the write refers to is there, in SQLite, in the batch or in PostgreSQL. One that
  # isn't is refused by PostgreSQL before the browser is answered, as the bus would refuse it after.
  defp refers_to_rows?(%Write{op: :delete}, _rows, _session_id), do: true

  defp refers_to_rows?(write, rows, session_id) do
    Enum.all?(write.entity_type.__relationships__(), fn
      {_name, target, _opts} when is_list(target) ->
        true

      {name, target, _opts} ->
        case Map.get(write.new_data, Table.reference_field(name)) do
          nil ->
            true

          id ->
            case Map.fetch(rows, {target, id}) do
              {:ok, row} -> row != nil
              :error -> Reader.current_row(session_id, target, id) != nil
            end
        end
    end)
  end

  defp change(%Write{op: :create} = write, nil, session_id) do
    case Writes.create(Write.to_entity(write), session_id) do
      {:ok, change} -> {:ok, change, change.row}
      :direct -> :postgres
    end
  end

  defp change(%Write{op: :update} = write, %{} = row, session_id) do
    deltas = for {name, {:increment, by}} <- write.attribute_ops, into: %{}, do: {name, by}

    with {values, []} <-
           Merge.resolve(
             write.new_data,
             write.base_revisions,
             write.stamp,
             row.__meta__.revisions
           ),
         true <- values != %{} or deltas != %{},
         {:ok, change} <- Writes.update(Write.to_entity(write), row, values, deltas, session_id) do
      {:ok, %{change | stamp: write.stamp}, moved(row, values, deltas)}
    else
      _other -> :postgres
    end
  end

  defp change(%Write{op: :delete} = write, %{} = row, session_id) do
    with :delete <-
           Merge.resolve_delete(write.base_revisions, write.stamp, row.__meta__.revisions),
         {:ok, change} <- Writes.delete(Write.to_entity(write), row, session_id) do
      {:ok, change, nil}
    else
      _other -> :postgres
    end
  end

  # A create of a row that's there, or a change to one that isn't.
  defp change(_write, _row, _session_id), do: :postgres

  defp moved(row, values, deltas) do
    row
    |> Map.merge(values)
    |> Map.merge(Map.new(deltas, fn {name, by} -> {name, Map.fetch!(row, name) + by} end))
  end

  # Each change goes into SQLite and on its way to the bus. One whose row went meanwhile, which only
  # another request of the same user does, is left to the bus to answer: the browser is told when it is.
  defp apply_all(changes, session_id) do
    Enum.each(changes, fn change ->
      given =
        if change.kind != :create,
          do: Reader.current_row(session_id, change.entity_type, change.id)

      Session.write(session_id, change, given)
    end)
  end

  defp confirmed do
    answer = %{"status" => "confirmed", "overridden_values" => %{}, "replacement_values" => %{}}

    case FinalSeq.sync_tokens_digest() do
      nil -> answer
      digest -> Map.put(answer, "sync_tokens_digest", digest)
    end
  end
end
