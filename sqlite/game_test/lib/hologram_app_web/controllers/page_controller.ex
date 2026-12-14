defmodule HologramAppWeb.PageController do
  use HologramAppWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
