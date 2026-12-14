defmodule HologramApp.Repo do
  use Ecto.Repo,
    otp_app: :hologram_app,
    adapter: Ecto.Adapters.Postgres
end
