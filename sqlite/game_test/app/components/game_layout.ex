defmodule HologramApp.GameLayout do
  use Hologram.Component

  alias Hologram.UI.Runtime

  def template do
    ~HOLO"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Swarm</title>
        <style>
          body \{ margin: 0; background: #020617; color: #e2e8f0; font: 16px system-ui; }
          canvas \{ display: block; }
          aside \{ padding: 16px 32px; }
          button \{ font: inherit; padding: 8px 20px; }
          ol \{ padding-left: 20px; }
        </style>
        <Runtime />
      </head>
      <body>
        <slot />
      </body>
    </html>
    """
  end
end
