%{rows: rows} = Hologram.DB.Connection.query!("SELECT title FROM hologram_data.note WHERE title LIKE 'killed%'")
IO.puts("ROWS=" <> Enum.map_join(rows, ",", &hd/1) <> ";")
System.stop(0)
