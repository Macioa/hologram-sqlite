defmodule Hologram.DB.AdapterTest do
  use Hologram.Test.BasicCase, async: true
  use Hologram.DB.Adapter, Hologram.DB.Writer

  import Hologram.DB.Adapter

  describe "alias_for/2" do
    setup do
      [module: quote(do: Hologram.DB.Writer)]
    end

    test "gives the plain alias without an adapter", %{module: module} do
      code = alias_for(module, nil)

      assert Macro.to_string(code) == "alias Hologram.DB.Writer"
    end

    test "gives the adapter's module of the same last name", %{module: module} do
      code = alias_for(module, MyAdapter)

      assert Macro.to_string(code) ==
               "@compile {:no_warn_undefined, MyAdapter.Writer}\nalias MyAdapter.Writer, as: Writer"
    end
  end

  test "no adapter is configured by default" do
    assert Writer == Hologram.DB.Writer
  end
end
