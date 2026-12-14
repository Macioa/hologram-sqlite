defmodule HologramApp.Folder do
  use Hologram.Entity

  attribute :name, :string

  relationship :owner, HologramApp.User

  allow :create, when: owner_id == user_id()
  allow :read, when: owner_id == user_id()
  allow :delete, when: owner_id == user_id()
end
