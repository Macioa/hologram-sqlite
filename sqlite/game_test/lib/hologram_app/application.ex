defmodule HologramApp.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    adapter =
      if Application.get_env(:hologram_app, :sqlite_adapter?, false),
        do: [Hologram.DB.Adapter.SQLite],
        else: []

    children = [
      HologramAppWeb.Telemetry,
      HologramApp.Repo,
      {DNSCluster, query: Application.get_env(:hologram_app, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: HologramApp.PubSub},
      # Start a worker by calling: HologramApp.Worker.start_link(arg)
      # {HologramApp.Worker, arg},
      # Before the endpoint, so that it stops after the last request and saves what it holds
      adapter,
      # Start to serve requests, typically the last entry
      HologramAppWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: HologramApp.Supervisor]
    Supervisor.start_link(List.flatten(children), opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    HologramAppWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
