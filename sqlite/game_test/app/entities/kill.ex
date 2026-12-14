defmodule HologramApp.Kill do
  use Hologram.Entity

  attribute :kind, :string
  attribute :x, :integer
  attribute :y, :integer

  relationship :owner, HologramApp.User
  relationship :run, HologramApp.Run

  allow :create, when: owner_id == user_id()
  allow :read, when: owner_id == user_id()
end
