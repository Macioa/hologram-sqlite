defmodule HologramApp.Gem do
  use Hologram.Entity

  attribute :value, :integer

  relationship :owner, HologramApp.User
  relationship :run, HologramApp.Run

  allow :create, when: owner_id == user_id()
  allow :read, when: owner_id == user_id()
  allow :delete, when: owner_id == user_id()
end
