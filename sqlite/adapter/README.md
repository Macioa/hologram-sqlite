# Hologram.DB SQLite adapter

A Hologram.DB adapter that puts an in-memory SQLite database, one per signed-in user, in front of PostgreSQL. Reads and writes are answered from SQLite, and a bus moves the writes to PostgreSQL through the app's Ecto repo, in bulk.

To use it, an app depends on it and sets

```elixir
config :hologram, db_adapter: Hologram.DB.Adapter.SQLite
config :hologram, Hologram.DB.Adapter.SQLite, repo: MyApp.Repo
```

then starts `Hologram.DB.Adapter.SQLite` in its supervision tree, before its endpoint. `../game_test` is an app that runs on it.
