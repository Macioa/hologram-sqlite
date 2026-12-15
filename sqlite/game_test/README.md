# Swarm

A Hologram app that compares native Hologram.DB with the SQLite adapter in `../adapter`. Swarm, at `/game`, saves every kill, gem and shot. There is a notes page at `/notes`.

## Run it

It needs PostgreSQL on this computer (settings in `config/dev.exs`).

```
cd sqlite/game_test
mix setup
mix holo.db.reset
HOLOGRAM_DB_PASSTHROUGH=false mix holo
```

`mix setup` and `mix holo.db.reset` run on native Hologram.DB, since the adapter needs Hologram's tables to be there when it starts. `HOLOGRAM_DB_PASSTHROUGH=false` turns the adapter on; without it, the app runs on native Hologram.DB.

The results are in `../test_report`.
