<h1>Swarm: the same fight on native Hologram.DB and on the SQLite adapter</h1>

<section><h2>Overview</h2>
<p>I was evaluating hologram for potential inclusion in a project of mine when I found out its Local-First functionality doesn't presently support Ecto. So I ran the following experiment:</p>
<ol>
<li>I created a plugin-style adapter for Hologram's native db layer</li>
<li>I created a server-side SQLite (in-memory db) buffer adapter with the following features:
<ol>
<li>Requests run through SQLite first, only querying Ecto when data is not found</li>
<li>An eventually consistent bus, mirroring Hologram's last-write-wins local-first, transfers data to Ecto with batch writes.</li>
<li>Postgres reads are cached in SQLite</li>
<li>A "session" like tracking system that clears SQLite data after client idling and bus transfer completion - avoiding buffer overload from prolonged use.</li>
</ol></li>
<li>I vibe-coded an SVG-based game where a character blasts thousands of entities - all db synced.</li>
</ol>
<h3>Results:</h3>
<p><b>Benefits:</b></p>
<ul>
<li>Allows direct Local-First compatibility with Ecto</li>
<li>7x faster query time, 2.8x more writes per second, 28-53x smaller write queue, 7.6x fewer Postgres transactions</li>
</ul>
<p><b>Drawbacks:</b></p>
<ul>
<li>Without extra handling or cooldowns, a server crash or overload means data loss</li>
<li>Inherited SQLite limitations for data types, constraints, foreign keys. These must fall back to Postgres, eliminating the performance optimizations for advanced queries</li>
<li>Significant complexity for handling invalid requests: the server has already replied before data can be validated. Additional pub-sub is required for reporting failed requests client side and, once again, performance optimizations are eliminated.</li>
<li>This simple implementation creates a unique server-side SQLite instance for each user. This creates unnecessary overhead and reduces the effectiveness of the caching. For a production implementation, a per-node database with columns inspired by Rust's ownership model could improve the effectiveness and reduce limitations.</li>
</ul>
<p>It's essentially a Tim-Sort for database queries.</p>
</section>

<section><h2>Test overview</h2>
<ul>
<li>A wizard against 3,000 monsters for 30 seconds.</li>
<li>Autopilot and a fixed seed make every run the same fight: 7,750 kills and 17,200 shots.</li>
<li>Every kill and gem is saved as a row, up to 120 at a time.</li>
<li>The next request waits for the answer to the last.</li>
</ul>
</section>

<table><thead><tr><th></th><th>Whole fight in Postgres after</th><th>Typical server answer</th></tr></thead><tbody><tr><th>Native</th><td>85.3 s</td><td>814 ms</td></tr><tr><th>SQLite adapter</th><td>30.3 s</td><td>108 ms</td></tr></tbody></table>

<h2>Videos</h2>
<p>Grey ghosts are kills the server hasn't saved yet. Recording slows the browser, so the numbers on this page come from runs that weren't recorded.</p>

<b>Native Hologram.DB</b>

https://github.com/user-attachments/assets/3ee87921-8ae4-441e-9841-d3f143168783

<b>SQLite adapter</b>

https://github.com/user-attachments/assets/39948475-0b63-4360-97e8-2dab29256f85

<a href="https://macioa.github.io/hologram-sqlite/sqlite/test_report/report.html"><img src="sqlite/test_report/charts/1_writes_waiting_to_be_saved.png" alt="Writes waiting to be saved"></a>

<a href="https://macioa.github.io/hologram-sqlite/sqlite/test_report/report.html"><img src="sqlite/test_report/charts/2_how_long_each_answer_took.png" alt="How long each answer took"></a>

<a href="https://macioa.github.io/hologram-sqlite/sqlite/test_report/report.html"><img src="sqlite/test_report/charts/3_where_the_time_of_a_request_goes.png" alt="Where the time of a request goes"></a>

<a href="https://macioa.github.io/hologram-sqlite/sqlite/test_report/report.html"><img src="sqlite/test_report/charts/4_time_of_one_database_call.png" alt="Time of one database call"></a>

<a href="https://macioa.github.io/hologram-sqlite/sqlite/test_report/report.html"><img src="sqlite/test_report/charts/5_commits_in_postgres_for_one_fight.png" alt="Commits in Postgres for one fight"></a>

<section><h2>Rejected or lost requests (SQLite adapter)</h2><p>From the same evaluation: 3 runs of each test.</p><table><thead><tr><th>Test</th><th>Rejected</th><th>Lost</th></tr></thead><tbody>
<tr><th>Notes reads and writes, 1 to 1,000 users</th><td>0</td><td>0</td></tr>
<tr><th>Game fights, timed and recorded</th><td>0 errors</td><td>0: every kill, gem and shot reached Postgres</td></tr>
<tr><th>Game fights while connected and while cut off</th><td>0</td><td>0: each kill, gem and shot reached Postgres exactly once</td></tr>
<tr><th>A like whose answer was lost three times</th><td>&mdash;</td><td>Failed 3 of 3: not counted exactly once</td></tr>
<tr><th>A server command sent while offline</th><td>&mdash;</td><td>Lost 3 of 3, the same on native: Hologram doesn't queue commands offline</td></tr>
<tr><th>A deleted note staying deleted; both browsers matching Postgres</th><td>&mdash;</td><td>Failed 2 of 3, also 2 of 3 on native</td></tr>
</tbody></table></section>

<section><h2>All numbers</h2><p>Lowest to highest over 3 runs each.</p><table><thead><tr><th></th><th>Native</th><th>SQLite adapter</th></tr></thead><tbody><tr><th>Answer, median</th><td>804 ms to 823 ms</td><td>106 ms to 118 ms</td></tr><tr><th>Answer, 95th percentile</th><td>919 ms to 1,171 ms</td><td>150 ms to 159 ms</td></tr><tr><th>Slowest answer</th><td>1,141 ms to 1,506 ms</td><td>194 ms to 443 ms</td></tr><tr><th>Whole fight in Postgres after</th><td>84.6 s to 85.4 s</td><td>30.2 s to 30.3 s</td></tr><tr><th>Writes answered a second</th><td>142 to 144</td><td>407 to 408</td></tr><tr><th>Most writes waiting</th><td>7,804 to 7,906</td><td>149 to 279</td></tr><tr><th>Postgres commits</th><td>19,069 to 19,379</td><td>2,504 to 2,736</td></tr><tr><th>Rows Postgres wrote</th><td>24,334 to 24,448</td><td>24,076 to 24,609</td></tr><tr><th>Rows Postgres fetched</th><td>352,780 to 375,137</td><td>142,041 to 148,511</td></tr><tr><th>Postgres log written</th><td>10.9 MB to 11.1 MB</td><td>9.8 MB to 10.2 MB</td></tr><tr><th>Frame, median</th><td>14 ms</td><td>7.0 ms</td></tr><tr><th>Frame, 99th percentile</th><td>28 ms</td><td>14 ms</td></tr></tbody></table></section>

<section><h2>How to read this</h2><ul>
<li><b>Same data in the end:</b> all 6 runs left the same 7,750 kills, 2,012 picked gems and 17,200 shots in Postgres, and 0 calls were refused.</li>
<li><b>The adapter answers before Postgres has the write.</b> A crash loses what is still on its way, and a refused write is undone afterwards. Native has saved it when it answers.</li>
<li><b>No counting in this fight.</b> The game takes its kill total from the run's own row. An earlier version counted the kill rows on every request, which took the adapter about 104 ms and native about 2 ms. The adapter still counts that slowly.</li>
<li><b>One request at a time is the game's choice,</b> so this shows what waiting for each answer costs, not the most Postgres can take. Native would probably save more a second with several requests in parallel, which wasn't measured.</li>
<li><b>Frames are the browser's work.</b> They're slower where more ghosts are waiting to be drawn.</li>
<li><b>One player, one laptop,</b> with browser, server and Postgres on the same machine.</li>
</ul></section>
