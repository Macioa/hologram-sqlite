defmodule HologramSQLite.MixProject do
  use Mix.Project

  def project do
    [
      app: :hologram_sqlite,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:hologram, path: "../.."},
      {:ecto, "~> 3.0"},
      {:ecto_sql, "~> 3.0"},
      {:exqlite, "~> 0.44"}
    ]
  end
end
