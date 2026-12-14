defmodule HologramApp.Migrations.Draft do
  @moduledoc false

  use Hologram.Migration

  create_entity_type HologramApp.Gem do
    add_attribute :value, :integer
    add_relationship :owner, HologramApp.User
    add_relationship :run, HologramApp.Run
  end

  create_entity_type HologramApp.Kill do
    add_attribute :kind, :string
    add_attribute :x, :integer
    add_attribute :y, :integer
    add_relationship :owner, HologramApp.User
    add_relationship :run, HologramApp.Run
  end

  create_entity_type HologramApp.Run do
    add_attribute :gems, :integer, default: 0
    add_attribute :kills, :integer, default: 0
    add_attribute :seconds, :integer, default: 0
    add_attribute :shots, :integer, default: 0
    add_attribute :x, :integer, default: 0
    add_attribute :y, :integer, default: 0
    add_relationship :owner, HologramApp.User
  end
end
