defmodule HologramApp.Run do
  use Hologram.Entity

  attribute :kills, :integer, default: 0
  attribute :gems, :integer, default: 0
  attribute :shots, :integer, default: 0
  attribute :seconds, :integer, default: 0
  attribute :x, :integer, default: 0
  attribute :y, :integer, default: 0

  relationship :owner, HologramApp.User

  allow :create, when: owner_id == user_id()
  allow :read
  allow :update, when: owner_id == user_id()
end
