defmodule HologramApp.GamePage do
  use Hologram.Page

  alias HologramApp.Game

  route "/game"

  layout HologramApp.GameLayout

  def template do
    ~HOLO"""
    <Game cid="game" />
    """
  end
end
