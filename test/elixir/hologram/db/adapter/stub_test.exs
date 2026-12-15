defmodule Hologram.DB.Adapter.StubTest do
  use Hologram.Test.BasicCase, async: true

  alias Hologram.DB.Adapter.Stub.QueryRunner
  alias Hologram.DB.Adapter.Stub.WriteBatch
  alias Hologram.DB.Adapter.Stub.Writer
  alias Hologram.Query
  alias Hologram.Server
  alias Hologram.Test.Fixtures.Entity.Module1

  test "answers writes as if they were made" do
    entity = Module1.new()

    assert {:ok, %Module1{id: id}} = Writer.create(entity)
    assert id == entity.id

    assert {:ok, %Module1{id: ^id}} = Writer.update(entity, return: :entity)
    assert {:ok, %Module1{id: ^id}} = Writer.update(Module1, id, %{}, return: :entity)
    assert Writer.delete(entity) == :ok
    assert Writer.delete(Module1, id) == :ok
  end

  test "answers reads as if nothing was stored" do
    assert QueryRunner.run(%Query{entity: Module1}, %{}) == []
    assert QueryRunner.run_policied(%Query{entity: Module1, cardinality: :one}, %{}, nil) == nil
    assert QueryRunner.run_policied(%Query{entity: Module1, cardinality: :count}, %{}, nil) == 0
  end

  test "never answers a browser's batch, so the browser keeps it" do
    assert_raise RuntimeError, "the stub database adapter stores no writes", fn ->
      WriteBatch.run(%{}, %Server{})
    end
  end
end
