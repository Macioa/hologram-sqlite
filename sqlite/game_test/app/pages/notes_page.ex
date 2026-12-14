defmodule HologramApp.NotesPage do
  use Hologram.Page

  alias HologramApp.Notes

  route "/notes"

  layout HologramApp.Layout

  def template do
    ~HOLO"""
    <Notes cid="notes" />
    """
  end
end
