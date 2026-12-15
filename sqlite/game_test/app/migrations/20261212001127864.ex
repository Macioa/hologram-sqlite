defmodule HologramApp.Migrations.V20261212001127864 do
  @moduledoc false

  use Hologram.Migration

  create_entity_type HologramApp.Folder do
    add_attribute :name, :string
    add_relationship :owner, HologramApp.User
  end

  create_entity_type HologramApp.Note do
    add_attribute :body, :string, optional: true
    add_attribute :likes, :integer, default: 0
    add_attribute :shared, :boolean, default: false
    add_attribute :slug, :string, optional: true, unique: true
    add_attribute :title, :string, max_length: 200
    add_relationship :folder, HologramApp.Folder, optional: true
    add_relationship :owner, HologramApp.User
  end

  create_entity_type HologramApp.User do
    add_attribute :name, :string, unique: true
  end

  set_user_entity_type HologramApp.User
end
