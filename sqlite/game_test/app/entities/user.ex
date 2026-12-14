defmodule HologramApp.User do
  use Hologram.Entity, user: true

  attribute :name, :string, unique: true

  allow :read, when: id == user_id()
end
