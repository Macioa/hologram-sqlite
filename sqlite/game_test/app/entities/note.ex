defmodule HologramApp.Note do
  use Hologram.Entity

  attribute :title, :string, max_length: 200
  attribute :body, :string, optional: true
  attribute :slug, :string, unique: true, optional: true
  attribute :likes, :integer, default: 0
  attribute :shared, :boolean, default: false

  relationship :owner, HologramApp.User
  relationship :folder, HologramApp.Folder, optional: true

  allow :create, when: owner_id == user_id()
  allow :read, when: owner_id == user_id() or shared == true
  allow :update, when: owner_id == user_id() or shared == true
  allow :delete, when: owner_id == user_id()
end
