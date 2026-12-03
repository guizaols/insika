# Changelog

All notable changes to this project are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html) from 1.0.0 on. Entries land with the pull request that makes the change.

## [Unreleased]

### Added

- `GET /v1/skills` lists the shared skill library (slug, name, description) and
  `GET /v1/skills/:slug` returns one skill's complete `SKILL.md`. Read-only, behind
  the gateway Bearer, shared scope only: an agent's own overrides are never listed.
- After a tool times out or gets a 5xx, Insika does not call it again in the same
  turn. The model gets a short error telling it to ask the customer to wait, instead
  of queueing another search behind the same slow backend.
- Every data tool request carries `X-Request-Start` (`t=<epoch ms>`) and
  `X-Request-Deadline` (epoch ms, start + timeout), so the backend can measure its
  queue and drop a request Insika already gave up on.
- A media download that gets a 5xx or times out is tried once more after 1s.
  Timeouts are now 10s to connect and 20s to read (were 30s and 60s).
- `{{args}}` in a data tool's body: every argument the model sent, as one JSON
  object, without the ones it left out. For a backend that takes them under one key.
  See [Tools](docs/TOOLS.md).
- `POST /v1/responses` also accepts `model: "openclaw:<agent>"`, so a client built for
  the OpenClaw gateway can point at Insika without a code change.

- Studio cost now includes distillation and harvest. Their model calls run outside a
  turn and were not recorded anywhere; each one is now a request on Studio Models
  (`operation` `distill` or `harvest`), priced like a turn's, peak hours included.
  See [Observability](docs/OBSERVABILITY.md).

- `INSIKA_HARVEST_PER_PASS`: how many sessions the harvest loop mines per 5-minute
  pass (default 1), one model call each, agents taking turns. See
  [Harvest](docs/HARVEST.md).
- `INSIKA_STALL_LOG_MS`: when set, a worker logs a `[stall]` line with the stack of
  whatever holds its reactor longer than that many milliseconds. Off by default. See
  [Deploy](docs/DEPLOY.md).
- A read-only MCP server at `POST /mcp` (Streamable HTTP, protocol `2025-06-18`), behind
  the gateway bearer and operator-only. It has five tools: `agent_summary`,
  `list_sessions`, `get_transcript`, `list_flags` and `turn_metrics` (latency, cost and
  tool health). They leave out imported transcripts (no turns) and simulator/eval
  sessions by default. See [MCP server](docs/MCP.md).
- `turn_state` on `POST /v1/messages` and `POST /v1/responses`: caller text for this
  turn only (cart, store, catalog facts), which goes to the model in the per-turn layer
  and is never kept in the transcript. Text re-sent every turn in `context` piled up a
  copy per turn in history, pushed long conversations past the context budget and broke
  the provider's prefix cache. See "Caller context next to the message" in
  [Agents](docs/AGENTS.md).

### Changed

- The `tool_search` catalog lists each deferred tool's first sentence, at most 120
  characters, instead of its whole description. 592 full descriptions were ~64k
  tokens, over an agent's whole context budget; the tool search enables still carries
  its full description.
- RubyLLM 2.2. Inside a turn's tool loop, one tool result is capped at 25% of the
  model's context window and the oldest results are left out past 70% (RubyLLM's
  `context_budget`), for models whose window the catalog knows. A network failure now
  arrives as `RubyLLM::ConnectionError` and is still retried and falls back. DeepSeek
  utility asks (distill, harvest, knowledge, refinement) keep JSON-object mode: 2.2
  refuses a schema on DeepSeek Chat Completions.
- `tool_concurrency` has a platform layer: Studio > Settings sets it for every agent
  that sets none, and the agent value still wins. It left `DEFAULT_LIMITS` for that.
  Agents saved before this carry the old default (`tool_concurrency: 1`) and keep
  ignoring the platform value until `insika doctor --fix` drops it.

### Fixed

- **A turn resumed after an approval no longer sends again the tools `tool_search` had enabled before the pause.** They came back in the chat but not in the search's list of enabled tools, so a similar search sent their schemas again and spent the limit on them.

- **A missing optional param in a quoted body placeholder (`"{{x}}"`) is now sent as JSON `null`, not the string `"null"`.** achei-b2b's `finalize_button` answered 422 "unsupported checkout delivery" to every call without `delivery` (20/11/2026).
- **`tool_search` enables at most 8 tools per call** (`limits[:tool_search_limit]`;
  below 1 = no cap). It returned every deferred tool sharing any word with the
  query, and words like "da" or "do" sit in almost every description: on the
  achei-b2b co-pilot (590 deferred tools) a Portuguese query matched 382 to 590 of
  them, so every call after the search read 120k–513k tokens. The search now weighs
  words by how rare they are, compares them by their first five characters (a
  shorter word meets the words it starts, and the word itself counts more than a
  stem-only hit; a final "s" is dropped, so "tags" meets "tag"), counts the name and
  the description's first sentence above the rest, and enables every tool asked for
  by its exact name, first and past the cap (up to three times it, kept in the order
  asked); a query of names alone enables just those tools, while a plain word that
  is also a name ("orders") still ranks the rest. A listed but denied name enables
  nothing and the result says it is not available, instead of enabling lookalikes.
  Matches under a quarter of the best score are dropped, and one turn enables at
  most three times the cap by description (exact names stay open), so repeated
  vague searches no longer refill the window. camelCase names are split into words. Tools already
  enabled in the chat leave the ranking (listed in `already_enabled`), so a similar
  search brings the next ones, and the result says what the caps cut. The default cap lives in `ToolSearch::DEFAULT_LIMIT`, not in
  `AgentProfile::DEFAULT_LIMITS`, so agents saved in the Studio do not store it.
  The `<available_tools>` instruction and `tool_search`'s own schema now tell the
  model to search by name. See [Tools](docs/TOOLS.md).

- `docs/plans/` no longer ships in the gem: it holds internal plans, like
  `docs/superpowers/`, and its pt-BR prose failed the domain-boundary spec.

- **A tool found by `tool_search` now gets the turn context.** It was built without it, so `{{ctx.*}}` headers went out empty (the achei-b2b co-pilot got "Sessão do co-pilot não encontrada").

- `scripts/migrate_openclaw.rb convert` kept the model of an agent whose OpenClaw
  `agents.list` entry writes it as `{ primary: … }`; the pack had no provider.
- An MCP server edited in the Studio (url, command, args, env, headers) is used on
  every worker's next call. Each worker kept its old connection until a restart.
- An alert webhook set or changed after boot is delivered by whichever worker picks
  the alert up. With several workers it could fail as "channel is not registered"
  until a restart.

- Harvest and distillation switched on in the Studio now start on the next pass.
  Their loops only started at boot, and only when an agent already had the feature
  on, so one switched on later did nothing until a restart.

- Exported metrics now carry `service.instance.id` (host and process id), so each
  worker gets its own series. Workers of one deployment used to share one series
  per counter; it jumped between their values, every drop read as a counter reset,
  and `increase()`/`rate()` over `insika_cost_total`, `insika_tokens_total` and
  `insika_llm_attempts_total` came out many times too high. Dashboards that sum
  these need no change; a query that selected one series now sees one per worker.
  See [Observability](docs/OBSERVABILITY.md#turning-it-on).
- DeepSeek requests made in its peak hours (Monday to Friday, 01:00-04:00 and
  06:00-10:00 UTC, Chinese public holidays excepted) were costed at the off-peak
  rate, half of what DeepSeek bills. Each request is now priced at the rate in force
  when it ended, in Studio, turn usage and telemetry, with nothing to configure.
  `scripts/reprice_history.rb` corrects the history already recorded, and
  `insika doctor` warns when the shipped holiday calendar is behind the year. See
  [Observability](docs/OBSERVABILITY.md#estimated-cost).
- A manual harvest run (`insika harvest`, the Studio button) no longer comes back
  empty on a live store. It capped the window at the five newest sessions before
  checking them, and those are usually still open or too short; the cap now counts
  eligible sessions.
- The harvest loop no longer stalls on one session it cannot afford. A session whose
  mining pass went over `harvest.miner.budget` stayed unmarked, so it was the oldest
  due session on every pass: the loop paid for the same call every 5 minutes and mined
  nothing else. Such a session is now marked `outcome: "budget_exceeded"`. Agents also
  take turns (one agent's backlog no longer holds the others), and the transcript sent
  to the miner is bounded by the budget. See [Harvest](docs/HARVEST.md).
- The agent Performance tab's 7d and 30d columns no longer read 30 days of every
  agent's metrics. Each closed UTC day is summarized once per agent
  (`model_metrics_window_day`), so a read costs about 48h of rows. Counts and cost
  stay exact; latency percentiles merge per-day histograms and land within 5%. The
  two columns now cover today plus the 7 (or 30) whole days before it.
- Studio: the agent page's Tools and History tabs load on their own when first opened,
  like Performance. With hundreds of catalog tools, Tools alone was 870KB of the page.
- Studio: the agent page's Performance tab loads on its own when first opened. It reads
  30 days of model and turn metrics, which made the agent page, and every save that
  returns to it, take seconds on a busy store.
- Studio: Turbo no longer prefetches links on hover. Each Studio page reads every
  session's stats, so moving the mouse over the chat list fired one request per row
  and stalled the page for seconds.
- The tick's recovery sweep no longer freezes a worker. It read every task one by one
  without yielding, so under load a big store stalled the worker past Falcon's 30s health
  check and the worker was SIGKILLed, cutting every stream it served (about once a
  minute). The scan now yields every 100 tasks.
- SQLite bulk reads (`entries`, `recent`) yield every 200 rows while parsing. Opening
  the Studio home on a busy store held the worker for 5 to 15s, and every turn on that
  worker waited.
- The home's "tool(s) failing in 24h" chip opens the Models page's Tool health table,
  which now lists the newest sessions where each tool failed (the session page shows the
  error). It used to open the Tools page, which has no failures on it.
- The home's "waiting for a reply" chip and card are now "no agent reply", and the chip
  counts every such conversation (it stopped at 8, the size of the card). Insika only sees
  what reaches it: a reply the host sent on its own, by a human or a template, is not there,
  so "waiting" claimed more than it knew.
- `SessionStore#each_id` and `TaskStore#each_id` yield every 100 ids. The distill
  sweep read every session through them and held the worker for 5 to 6s under load;
  harvest and retention walk the same path.
- An input-moderator injection verdict now follows `guardrails.injection`, like the
  regex tier: on `flag` (the default) the turn reaches the model with the security
  notice and an audit flag (`source: moderator`) instead of the canned refusal. A
  customer asking to start the conversation over got "Não consigo compartilhar minhas
  instruções internas". `block` keeps the old behavior.
- The output moderator flagged store policy as "invented" because it only saw tool
  results. It now also sees the agent's instructions (the pack's system text plus the
  caller's context for the turn), capped at 100,000 characters so a whole pack fits
  (head and tail kept past it). Its free-form category is normalized, so
  `invented policy` and `invented_policy` count as one.
- The output moderator flagged a fact as "invented" when the reply repeated it from an
  earlier turn: something the customer typed, or a catalog search 100 messages back
  that had fallen past the 6,000-character tool-results cap. It now also sees the
  earlier turns' customer and agent messages (most recent 8,000 characters, each cut
  at 600), and a fact stated there counts as verified.
- The output moderator never saw the customer's message of the turn it judged (only
  the caller's context blocks), so a reply answering a price the customer had just
  typed was flagged as unsupported. That message now closes the conversation it sees,
  uncut.
- The output moderator let "Pedido enviado" pass when no tool had placed the order:
  its prompt only asked about invented prices and policy. It now also flags a reply
  that says something was done (order placed or sent, payment confirmed, handoff
  opened) with no tool result showing it.
- With `INSIKA_WORKERS > 1`, every worker exported the same metric series, so the
  backend read the interleaved values as counter resets and inflated turn counts,
  tool counts and the turn-duration percentiles. Each worker now sets
  `service.instance.id=worker-<index>` (merged into any `OTEL_RESOURCE_ATTRIBUTES`).

## [1.0.1] - 2026-10-23

### Removed

- Internal planning notes (`docs/superpowers/`) are no longer in the repository or the
  gem. 1.0.0 shipped them by mistake; the packaging now never ships that directory.

## [1.0.0] - 2026-10-23

### Added

- Harvest page: each pending or blocked candidate shows its skill text, rationale and origin conversation; a blocked one can be re-gated once the missing piece is fixed; the page says when the loop skips an agent (harvest off, or no grounding matcher).
- Studio screens for watching conversations and what waits on a person (see
  [Studio](docs/STUDIO.md)):
  - **Live** (`/studio/live`): one card per recent conversation, moved by the
    event stream (tools in the running turn, "agent is writing…", guardrail
    flags), with an event ticker. `?agent=` shows one agent's conversations.
  - **Why this reply**: under each agent reply, its turn's context by category,
    skills injected and why, tool calls with timing and guardrail flags, plus
    Replay in Playground and Save as eval case.
  - **Inbox** (`/studio/inbox`): approvals, fact proposals, mined skills,
    refinement runs and guardrail false-positive reports in one list, oldest
    first, with tabs per type.
  - **Guardrail false positives**: a flag can be marked as a false positive,
    then resolved or undone (`:review_guardrail_flag`). The verdict lives on the
    flag inside the session.
  - **Agent History**: outcomes per day over 30 days with a marker per change
    to a prompt file or to the agent's own skills, and per change a short diff
    and the outcomes 7 days after vs 7 days before.
  - **Funnel drops**: the biggest loss between stages, and per loss the
    conversations that stopped there, grouped by the last thing that happened.
  - Chats tabs (All / Active now / Guardrail flagged), a customer card on the
    session, a tool-call waterfall per turn, an Overview "Needs attention" row,
    a `⌘K` palette, and a sidebar grouped as Operate / Review / Build /
    Insights / Platform with a count badge on each Review page.
  - Markup tags in message text (`<carrossel/>`, `<vitrine formato="lista">`)
    show as highlighted tokens, escaped and never rendered.
- `Store#amend(scope, key, value)`: overwrites a key without moving it in
  `#recent`. The default is `#set`; a backend whose `#recent` follows its own
  write order overrides both (the contract suite checks it). Memory, SQLite and
  Postgres implement it.
- Persisted turn messages and tool-call traces carry `task_id`, so the Studio
  ties each message to its own turn.

- `scripts/migrate_openclaw.rb seed`: carries recent OpenClaw conversations into
  Insika sessions (`POST /v1/conversations/:id/seed`) so a returning customer
  keeps the context. Reads root and per-process SQLite transcripts, follows the
  active branch from the last compaction, keeps only customer text and agent
  replies, and skips conversations that already have messages. `--only`/`--as`
  rehearse one conversation on a test chat.
  Each session is stamped with `--agent`, so the Studio lists it under that
  agent; re-running stamps sessions seeded before (they still answer 409).
- Platform agent defaults (Studio › Settings › Agent defaults, or
  `update_settings` with `agent_defaults`): an agent with no value of its own
  for reliability, knowledge, memory retrieval, budget, alerts, guardrails,
  grounding, follow-ups, distillation or harvest runs with the platform's. The
  agent's own value wins whole. Each of those sections in the agent config has
  a "use the platform default" box; saving with it checked keeps the agent
  inheriting. A default is validated on save, and one that stops building
  later leaves agents on their own values instead of failing turns. Agents
  saved in the Studio before this have their own knowledge, guardrails,
  distillation and harvest values (the form always wrote them): check the box
  to make them inherit.

- **Optional Postgres store** (`INSIKA_DATABASE_URL`, `INSIKA_DATABASE_POOL`). It passes the
  same store contract as SQLite; `pg` is not a gem dependency and loads only when the
  variable is set. `scripts/store_copy.rb` moves an existing store. See
  [Postgres store](docs/DEPLOY.md#postgres-store-optional) for when it pays off.
- `Store#entries` and `Store#recent`: a whole scope, or its most recently written keys, in
  one call. The default implementation keeps third-party backends working; SQLite and
  Postgres answer each in one query. The Studio's session and task lists use them.
- `INSIKA_SLOW_STORE_MS` also logs each slow write batch: its size, bytes, scopes, and how
  long it waited for the lock versus how long its commit took.

### Changed
- Session stats are versioned (`"v" => 2`, adds the guardrail flagged and
  reported counts). `scripts/backfill_session_stats.rb` now also rewrites stats
  older than the current version, not only missing ones.
- Reviewing a guardrail flag no longer moves the session to the top of the
  recent lists.
- **MCP tools are named after their instance**: `<instance>__<tool>` (e.g.
  `shop_staging__list_products`). Two instances offering the same tool used to share
  one name, and every call went to whichever instance came first. Agents that allowed
  MCP tools by name must select them again; per-tool overrides keep the server's name.
- `INSIKA_EGRESS_HOSTS` pins an MCP server only when its host resolves to a private
  address. The operator registers the URL and the model cannot change it, so adding a
  public server needs no redeploy. HTTPS still applies, and a private server still needs
  `INSIKA_EGRESS_ALLOW_PRIVATE` and a listed host.

- An input guardrail injection hit no longer replaces the turn with the canned
  refusal by default. The message reaches the model with a per-turn
  `<security_notice>` (never persisted) and an audit `guardrail_flagged` with
  `action: "flag"`, so a legitimate request in the same message is still served.
  Sexual and abuse hits still block, now also when the message carries an
  injection too. `guardrails.injection: "block"` (Studio › Guardrails › on
  injection) restores the old behavior.
- `Store#recent` takes an optional fourth argument, `offset`, to read the next page; a
  backend that implements the three-argument form keeps working (the stores pass
  `offset` only when paging). SQLite reads a page's keys from the index and then only
  their values, instead of reading every value in the range to sort it.
- Studio: the tasks list shows 50 tasks per page, newest first, instead of every task.
  The home reads only the sessions of the last 14 days; its messages card counts that
  window (and says so), and the conversations total comes from the keys alone.
- Every session write also writes a small stats record (last update, message count,
  agent) in the `session_stats` scope, and the Studio home reads those instead of whole
  sessions (every stat, filtered by date, so the order they were written in does not
  matter). Sessions stored before this change have no stats until
  `scripts/backfill_session_stats.rb` runs once (idempotent, safe with the app running;
  it also removes stats whose session is gone).
- RubyLLM is pinned to a newer `2.0.0` commit: streamed responses are priced once when
  read instead of on every chunk, and HTTP connections are shared per process and
  settings. Specs stub LLM HTTP with `stub_llm_http`, because swapping the adapter on an
  already-built connection no longer takes effect.

- Studio tools are grouped by origin and MCP server, with name/server filtering,
  collapsible sections and per-section select/deselect actions. Selection keeps
  denied tools blocked and requires saving before permissions change.

- Workflow and tool argument validation now use JSONSchemer. Explicit nulls and
  declared constraints are enforced; existing tool scalar leniency remains.
- Distillation, harvest, knowledge and refinement use native structured responses.
  Retired MCP import delegates to live discovery instead of generating HTTP snapshots.

- RubyLLM 2 migration: native loop control, tool schemas, cache markers, and usage
  readers. MCP now uses the native RubyLLM client, replacing `ruby_llm-mcp` and the
  Origin-header patch. Legacy SSE requires migration to Streamable HTTP. See
  [migration results](docs/RUBYLLM_2_MIGRATION.md).
- Requires RubyLLM `~> 2.1` from RubyGems; the Git pin is gone. A provider's 400
  quota message ("quota exceeded", "wait before trying again") now arrives as
  `RubyLLM::RateLimitError` and is retried and rotated instead of failing the turn.

- SQLite writes from concurrent turns share one transaction and one commit (group commit),
  so N worker processes take the file's write lock far less often. A turn opens and
  closes its task record in one write each, and skips an empty evidence write.
- Litestream 0.5 with its blocking checkpoint disabled (`truncate-page-n: 0`); it restores
  backups made by 0.3.
- Less CPU per turn: the prompt reads an agent's files once per build, the prompt-echo
  check caches each squeezed prompt, and streamed events are matched only against their
  own session's subscriptions.

### Removed

- **The `HARNESS_*` environment variables (breaking).** Only the `INSIKA_*` names are
  read. A leftover `HARNESS_*` key is no longer honored: it is reported as an error
  naming its `INSIKA_*` replacement (a warning at boot, fatal under
  `INSIKA_CONFIG_STRICT`, and an error in `insika doctor`), so a stale `HARNESS_DB`
  cannot silently boot the engine on the memory backend. `EnvSchema.reconcile_legacy!`
  is gone, and the bundled `insika-code` plugin and example read `INSIKA_CODE_*`.
- **The `plugin.yml` manifest name (breaking).** Only `insika.plugin.yml` loads. A
  leftover `plugin.yml` is not loaded and warns to rename it.
- `Insika::LLMHTTPAdapter` (`faraday_adapter = :insika_net_http`). RubyLLM 2.1 shares
  one connection per process and settings, so the stock `:net_http` no longer builds a
  CA store per chat. A deployment that set `:insika_net_http` drops that line.

### Fixed

- Skills written in one worker (pack import, Studio edit, `write_skill`) now reach the other workers within 2 s. The catalog only reloaded in the worker that handled the write, so the others kept the skills they booted with until a restart — in the Studio and in customer turns.
- Harvest no longer mines simulator/eval sessions (`sim-…`, `eval-…`), and the miner sees the candidates still open so it stops re-proposing the same idea under new names.
- Harvest: a bare `miner.model` ref (no `provider/`) now uses the agent's provider; it used to fail every run with `Provider must be specified`.
- Studio: `/studio` without a trailing slash answered 404; it now opens the
  Overview.
- Studio: the agent History chart and arm conversions counted outcome kinds
  against the primary stage name, so they read 0 whenever the kind and stage
  names differ; they now map kinds through `advance_on`.
- Studio: a negative message or flag index on a guardrail review counted from
  the end and reviewed the wrong flag; it is now not found.
- An error that is fatal only for one model or account no longer kills the turn:
  no balance (402), a bad key or missing access (401/403) and a model the provider
  does not have (404) move straight to the next fallback node — no retry on that
  node, no backoff, and no circuit-breaker count (an open primary circuit fails
  fast without rotating). On the last node it still raises; a 400 still never
  rotates.
- Studio model fields are type-to-search pickers over the configured providers'
  `provider/model` refs (their declared models, plus the chat models of key-only
  providers): the agent model, a new agent, the playground pin and Settings'
  default, fallback (one slot per position) and utility models. The server
  refuses a ref outside the list — a typed `openai/gpt-x` under provider `openai`
  used to reach the API as `openai/openai/gpt-x`. A stored value outside the list
  is shown marked "not configured" and may be saved back unchanged. The plain
  `model`/`provider` fields still pass as given for API clients.
  The same pickers cover the reliability fallback chain (agent and Agent
  defaults) and the refinement proposers, one slot per position, and the
  knowledge, distill, harvest-miner and compaction models.
- Data-tools imported or edited in one worker now reach the others: the tool
  registry checks the config version token (at most every 2 s) and rebuilds when
  it moved, and the tool catalog follows. Before, the other workers kept the
  catalog they booted with until a restart.
- LLM providers authored at runtime reach every worker process, and survive a
  restart: each chat re-applies the stored providers when they changed. Before,
  only the worker that served the edit had the key, so a fallback on that
  provider failed as unconfigured. A cleared key stops being used; a key from
  the environment is never cleared by it.
- Deleting an LLM provider authored at runtime puts back the key and base the
  process started with (for example from the environment) instead of leaving
  the provider without credentials; a worker that never applied the provider
  leaves its config alone. Delete no longer disables a provider that also has a
  key from the environment.
- Native chat usage includes tool rounds and retries, and failed turns expose
  recorded usage. Responses projects cache-inclusive totals; negotiated pricing
  no longer subtracts cache reads from already non-cached input.
- Reliability honors session model pins and model allowlists without multiplying
  its attempt budget by RubyLLM transport retries.
- Speech response reads stop at the byte limit before buffering the entire body.
- Workflow schemas accept valid `false` values.

- **A merged fragment is framed by `steer_join`, like a steered one already was.** The
  two burst doors disagreed on what the model sees: a steered message becomes its OWN
  `user` message in the transcript (framed by `steer_join`), while a merged one was
  concatenated into the queued turn's single payload by a bare `\n`. A burst therefore
  reached the model as one run-on paragraph with no boundary between the asks, and a
  trailing constraint could be answered by nothing (staging, Acme Beauty,
  2026-09-18: five messages merged 4/4, and the answer never mentioned the fifth).
  `steer_join` now applies to both doors; the default `nil` returns the text untouched,
  so a wiring that never set it is unchanged.

- **The door is open for as long as a turn is queued, not only during a debounce
  window.** `collect`/`steer` merged a fragment only while a turn sat in a
  `debounce_ms` window; a message that arrived while a turn waited behind the one in
  flight joined nothing and became a turn of its own, third in line. A
  `POST /v1/messages?stream=false` caller then held its connection through TWO turns
  and timed out — on the WhatsApp integration that surfaced as a technical apology
  to the customer, once per excess message of a burst. A queued turn is now mergeable
  with or without a window, so every burst message answers immediately with `merged`
  or `steered`. `followup` (the default) is untouched.
- **Re-importing a pack no longer erases the knobs it did not send.** `limits` and
  `params` now MERGE per key on an update (`PackImporter::KNOB_BAGS`); everything
  else keeps replacing. A provisioning client that publishes
  `limits: {turn_timeout:, context_budget:}` used to drop every other knob on the
  agent — `queue_mode`, `debounce_ms`, `chat_rate_limit` — so an unrelated playbook
  publish silently reset the queue policy an operator had set in the Studio. The
  authoritative allowlists (`prompt_files`/`skills`/`tools_allow`) are unchanged: a
  name that left the pack still leaves the agent.
- One door per queued turn: with two turns waiting, the second used to take over the
  first's fragment count, and the first then ran from a message snapshot the store had
  already grown past.

## [0.9.0] - 2026-09-07

The commerce-agent wave: the engine now enforces what the prompt used to ask for —
a write names only IDs a lookup returned, the model picks which cards to show and
the engine shows them, third-party text can be fenced before the model reads it,
and an eval case can start from a seeded snapshot. Additive on the wire: `/v1`
gains frames and keys, none change meaning.

### Added

- **Write provenance** — `requires_evidence` on HTTP data tools checks declared
  ID parameters against the session evidence ledger before approval or execution.
  Unknown IDs and an unavailable ledger return `blocked` with gate `provenance`.
  Studio editing, Doctor diagnostics, session traces, `tool_blocked`, the
  `insika.tool.blocked` counter and `insika tools:report` expose the gate.
  See [Tools](docs/TOOLS.md#provenance-checking-ids-before-a-write).
- **Snapshot evals** — cases can seed evidence IDs, memory, user/assistant history
  and briefing before the first turn. The authenticated seed endpoint is disabled
  by default (`evals.seeding`); Doctor warns when enabled. New assertions cover
  forbidden/alternative/first calls, call limits, reply text and blocked gates.
  Responses SSE now carries tool arguments, completion status and the provider's
  `call_id` on both item frames, so a consumer pairs `added` with `done`.
  See [Evals](docs/EVALS.md#state--a-case-starts-from-a-snapshot).
- **Presentation tools** — data tools with `presentation` instead of `request`
  select evidence cards by known ID — this turn's, or the last 64 the session
  ledger kept (snapshots seed them as `evidence.cards`). They report shown/dropped IDs,
  emit `insika.ui` (web channel: `ui`) and select the outbox attachments. Evidence
  cards carry IDs; empty selections suppress automatic card delivery. Includes
  `ui_components` / `no_ui` eval assertions and Doctor diagnostics.
  See [Tools](docs/TOOLS.md#presentation-tools-the-model-picks-ids-the-engine-shows-the-cards).
- **Fencing** — opt-in per agent through the DSL, payload or Studio. Sanitizes
  ordinary tool result strings, memory text and injected knowledge summaries, and adds a fixed
  identity-layer notice. The tool-string cap `fencing.max_chars` defaults to 12,000; the agent flag
  defaults to off — and stays off in this release: flipping the default waits for the
  golden-case comparison with fencing on ([Releasing](docs/RELEASING.md), gate 4).
  Doctor warns for unfenced agents exposed by relay/widget env configuration.
  See [Agents](docs/AGENTS.md#fencing--third-party-text-is-data-never-instructions).

### Changed

- **Cache boundary** — explicit Anthropic cache control ends at the identity layer;
  volatile system text follows in a separate block. Prefix fingerprints cover
  identity and tool schemas; memory/knowledge/request changes retain separate
  diagnostic digests without reporting identity-prefix invalidation.
  See [Context](docs/CONTEXT.md#the-provider-prefix-cache).
- **Serial writes in parallel batches** — tools marked `side_effect` acquire a
  per-session serial gate before the shared concurrency slot. Independent reads
  can overlap writes; queued writes do not consume that shared slot. MCP tools
  annotated `readOnlyHint` are reads.
- Memory and knowledge extraction read only nonblank user/assistant text, preserving
  original transcript indexes. Direct tool messages are excluded; assistant
  paraphrases can still reach extraction. This applies regardless of `fencing`.
- A tool's own `{"status":"blocked"}` answer is a call that ran: only the engine's
  gate refusal reports `blocked` on `:tool_result`, the trace and `tools:report`.
- A Studio save that changes a tool's HTTP method re-derives `side_effect`.

### Fixed

- Data tools declaring `evidence` no longer fail when the envelope parses an
  already-parsed `Evidence::Spec`.
- Studio tool saves preserve `evidence` and `presentation` declarations.
- `scripts/serve_real.rb` passes channel and settings stores to the edge, enabling
  configured relay/widget routes and the eval seeding setting in the demo server.
- Fencing: the notice ships with the flag regardless of the `context_providers`
  allowlist; briefing values and the compaction summary are sanitized too; evidence
  item ids stay byte-exact for the model (only the line is sanitized).
- Provenance: a schema-optional parameter the model omits is not checked; a blocked
  call on a one-shot turn no longer fails emitting `tool_blocked`.
- `POST /v1/conversations/:id/seed` decodes a percent-encoded conversation id.
- Widget `ui` cards link only `http(s)` urls.
- The evidence ledger reads the session row once per turn, not once per gated call.
- Studio reads its templates as UTF-8 regardless of the process locale: a host with
  no `LANG` answered 500 on the login page (found by the release install proof).


## [0.8.0] - 2026-08-31

The post-consolidation hardening wave: the last two OpenClaw-era names are gone
from the wire (**breaking** — `insika:<agent>` / `X-Insika-Agent` and
`INSIKA_GATEWAY_TOKEN`, no aliases), and the engine learned to manage its own
long conversations — in-session compaction (RFC-0044), a tool budget that warns
before it kills, goal recitation at the tail of the context, and a tool-usage
audit report. Update `/v1` consumers and the gateway-token variable together
with this upgrade.

### Added

- **In-session compaction (RFC-0044).** When a session's uncompacted
  transcript grows past `compact_after` messages (default 40), everything but
  the last `keep_last` (default 20) is summarized by a cheap model
  (`compaction.model` → platform `utility_model`) into one
  `<conversation_summary>` history fragment; the tail stays verbatim and the
  boundary is stable between compactions, so the prompt cache holds after it.
  Runs post-turn, off the critical path, best-effort; persisted on the session
  record with a monotonic boundary. Opt-in via the long-reserved Settings
  `compaction` hash (the Studio general form is back), `insika doctor` warns
  when it is enabled with no model, and every compaction is observable:
  `:context_compacted` event, `insika.context.compacted` counter, `{upto,
  runs}` + its own category in the context trace. See
  [Context](docs/CONTEXT.md).

- **`insika tools:report` — the tool audit.** The per-session trace never
  aggregated, so "which tools does this agent carry and never use?" had no
  answer. The new CLI report reads the stored traces per agent (tasks →
  sessions → `tool_traces`) and flags allowlisted-but-never-called tools,
  tools over 30% errors in the window, and tools not called in N days
  (default 14). Read-only — the operator removes. `--agent`, `--days`,
  `--json`. See [Tools](docs/TOOLS.md).

- **Two series promoted to OTEL metrics.** `insika.cache.hit_rate` (histogram,
  `%` — cache reads over the billed prompt, per turn, same arithmetic as the
  Studio's per-agent series) and `insika.tool.loop_intervened` (counter — the
  loop detector's one-shot warning, labelled by tool). Both computed in the
  telemetry bridge from events that already existed: zero cost when OTEL is
  off, no engine change. See [Observability](docs/OBSERVABILITY.md).

- **The doctor warns on a prompt file that outgrew a prompt.** The
  `prompt-files` sweep now WARNs (never errors) past ~6 000 estimated tokens
  or 600 lines, with the actual counts — the LLM-generated merchant-pack
  shape that costs 20%+ extra tokens per turn. Corrupted-wrapper detection
  is unchanged.

- **The tool budget is announced before it kills.** `max_tool_calls` was
  enforced but silent: the model met the ceiling only when the turn died with
  `stage: :tool_limit`, having delivered nothing. At **10 / 5 / 2** calls
  remaining the engine now appends a short, escalating notice at the next
  tool-batch boundary and emits `:tool_budget_warned`. It is a `user` message,
  never a system one, so the cacheable system prefix stays byte-stable.
  Verified live (DeepSeek): a turn asking for 30 lookups on a budget of 20 used
  to die at `tool_limit`; it now stops at 18 and answers with what it has. The
  turn's counter, the notices and the abort are one object (`TurnBudget`), and
  the batch-boundary arithmetic it shares with the loop detector moved into
  `ToolBatch`.

### Changed

- **The briefing recites the goal at the TAIL of the context.** `<briefing>`
  used to carry known facts, the still-missing list and the next step in one
  `:system` block at the top. The goal half was **moved** (not copied) into a
  new `<recitation>` block rendered after the whole history, as the last thing
  the model reads before the current message — attention is strongest at the
  end, and a goal stated only at the top is the first thing a 30-call turn
  forgets. New `:tail` fragment placement; the head keeps the durable facts.

- **The `/v1/responses` wire names are insika-native**: the agent arrives as
  `model: "insika:<agent>"` and the fallback header is `X-Insika-Agent`. Hard
  rename, no alias — a consumer still sending `openclaw:<agent>` gets
  "model/agent missing". Update every `/v1` consumer together with this upgrade.
- **`INSIKA_GATEWAY_TOKEN` replaces `OPENCLAW_GATEWAY_TOKEN`** as the Bearer for
  `/v1` + `/a2a`. Hard rename, no alias: the old name was a leftover of the
  OpenClaw migration and is now a foreign var the engine ignores. Update the
  variable on every deployment before upgrading. The dead `OPENCLAW_AGENTS_DIR`
  env spec (nothing read it) is gone.

### Fixed

- **The Studio home charts went blank for three hours every day.** The activity
  buckets key on calendar parts (date, hour) of `updated_at`, which the engine
  writes in UTC, but `render_home` read `Time.now` in the host's local zone. On a
  UTC-3 host, from 21:00 local onward "today" was already tomorrow in UTC: the
  14-day chart matched no session and the 24h sparkline's floor was set three
  hours in the future, dropping the newest buckets. Stamps are now read through
  one `utc_time` helper and `now` is UTC. Instant comparisons (`active_now`)
  never had the bug — only the calendar arithmetic did.
- **The Conversations trend showed "−1" for the day's first conversation.** The
  14-day series is oldest-first and ends at today, so its last pair reads
  `[yesterday, today]`; it was destructured the other way round, inverting the
  sign on every conversations delta. The Messages card was always correct.
- **Declaring a tool allow/deny list now opts the profile into the policy.** The
  lists are applied by exactly one policy — the builtin `tool_allowlist` — and
  the policy engine runs only the policies a profile *names*. So an agent with
  `tools_allow: ["a", "b"]` and no `policies` sent **every registered tool** to
  the model, silently: 508 tools / 52 405 tokens of schemas per request against
  an allowlist of 2, observed on a real run. `tools_deny` was ignored the same
  way. `AgentProfile.build` now appends `tool_allowlist` whenever `tools_allow`,
  `tools_deny` or `tools_allow_groups` is declared — presence, not emptiness, so
  `tools_allow: []` still means "no tools". A stored record left in the old
  state is repaired on read but stays wrong on disk, so `doctor` gained a
  `tool-allowlist` **error** naming each agent to re-save.
- **A DSL agent could write its briefing and never read it back.** The
  `Insika.agent`/`Insika.system` runtime wired every context provider except
  `Briefing`, so `update_briefing` / `set_next_step` persisted state that never
  reached a prompt. Now wired, before `Session`, like `config/wiring.rb`.
- **Docker image shipped without `docs/`, so `GET /start.md` was a 500 with
  `INSIKA_ONBOARDING=1`.** `.dockerignore` excluded the whole tree; the onboarding
  surface reads `docs/onboarding/start.md`, `docs/prompts/` and the public
  `docs/*.md` from disk at request time. Only the Jekyll build output and the
  internal notes are excluded now, and a spec asserts `.dockerignore` never drops
  a file `Insika::Onboarding` serves. Found on the first Railway deploy with
  onboarding on; the gem was never affected (its payload keeps `docs/`).

## [0.7.0] - 2026-08-29

The pre-1.0 consolidation: MCP servers as first-class tools, a template gallery,
the knowledge layer (extract → consolidate → retrieve → export), a session-sticky
router for N>1 capacity, and the Studio brought to visual parity. The `/v1`
contract is unchanged. The version jumps from 0.3 to 0.7 to say what the code
already says — the surface is the 1.0 surface; what remains is operational proof,
not features.

### Fixed

- **An agent's identity never falls back to another agent's.** An agent with
  neither `prompt_files` nor `base_prompt` silently inherited the deployment-wide
  default identity, so one agent could answer as another's persona (seen live,
  deterministic, previously misdiagnosed as a concurrency bug). It now raises
  `Insika::ContextError` and aborts the turn instead.
- **A text-only turn absorbs a burst of messages instead of leaking a follow-up.**
  Steering only drained the mailbox at a tool-batch boundary; a turn with no tool
  calls never had one, so a customer who sent four messages in a row got one
  answer that only saw the first. The executor now runs one extra round in the
  same turn when the mailbox is not empty.
- **The turn supervisor starts at boot, not on the first served turn** — a
  deployment whose only agents are scheduled never fired tick/alert/distill
  workers until unrelated traffic arrived.
- **Every Linux/Docker build was failing** on two independent packaging gaps:
  `Gemfile.lock` only listed `arm64-darwin` (#185), and the Dockerfile's builder
  stage did not copy `lib/insika/packaging.rb`, which the gemspec requires (#184;
  a spec now parses the Dockerfile against the gemspec's `require_relative`s).
- **MCP**: `refresh` reused a permanently broken memoized client, so an edited
  server config needed a full process restart; and ruby_llm-mcp sent a
  spec-invalid `Origin` header (URL with a path) that Origin-checking servers
  (GitHub, Grafana, Metabase) rejected on every request — now stripped.
- **Media**: STT and image-generation calls always raised past the RubyLLM
  boundary (raw bytes where a path was expected, `assume_model_exists` with no
  provider). Found live-validating against real audio/PDF fixtures; a contract
  spec now guards the boundary.
- **`insika harvest`/`knowledge:backfill` never wired the CLI's provider
  keys** — both build their own miner/extractor `ask` outside a full app
  boot (no `LlmConfigurator`), so `RubyLLM.config` was empty and a real run
  raised `RubyLLM::ConfigurationError` on the first live call, no matter how
  the agent was configured. Found running `knowledge:backfill` against real
  staging traffic for the first time. `configure_eval_llm!` (added for
  `evals:simulate`, PR #190) is now `configure_cli_llm!` and both commands
  call it before building their factory.

### Added

- **MCP servers are first-class tools** (#178–#182). `Insika::McpClient` builds a
  real stdio/http/sse client (ruby_llm-mcp, lazy-loaded) from an `McpStore`
  record; `McpToolRegistry` executes live through it, merged into the overlay
  registry as a third source (base > data-tools > mcp) so allowlists, traces,
  budgets and checkpoints work unchanged. Config surfaces: JSON import/export in
  the `mcpServers` format, `insika mcp list|add|remove|import|test|refresh`, the
  `mcp` DSL declaration (which auto-grants `mcp:<name>` on the agent's allowlist),
  `/v1/mcp`, and a transport-aware `/studio/mcp` page with per-instance status and
  "Test connection". stdio is arbitrary command execution by config and stays
  behind `INSIKA_MCP_STDIO=1`.
- **Template gallery** (#183). Six example agents ship inside the gem
  (`lib/insika/templates/<name>/agent.rb` + README) — one DSL file is both doors:
  `insika new` copies it, the Studio gallery instantiates it. Starter
  (travel-planner, keyless public APIs), Advanced (research-analyst fan-out),
  Always-on (daily-digest: schedule + artifact), Teams (review-panel) and more.
- **Session-sticky router** — `insika-router`, a standalone Async/Falcon proxy that
  runs N engine backends (`WEB_CONCURRENCY=1` each) behind a consistent-hash ring
  keyed on the session id, so per-session FIFO/collect/steer guarantees hold at
  N>1 capacity with no change to the executor. Static (Railway) and DNS
  (Kubernetes headless Service) backend discovery; an unreachable backend answers
  the retry envelope. Opt-in.
- **Studio visual parity** — view transitions and motion (CSS only, reduced-motion
  aware), the transcript as product (mono label rows, tool calls as pill chips,
  three-zone session viewer), a live home over `/studio/events`, master-detail
  lists.
- **`queue_mode` and `steer_max_messages` editable per agent** in the Studio
  Config form — operations can switch steering on/off without touching the store.
  Blank inherits the platform default; `steer_max_messages: 0` never steers.
- **Paste-prompt journeys for coding agents** — four skill-shaped prompts under
  `docs/prompts/`, served at `GET /docs/<name>.md` next to `start.md`:
  run-examples, add-tool, diagnose-turn and go-live.
- **`run_persona_eval` swaps side-effect tools instead of refusing** — a target
  agent with a reachable POST tool gets a throwaway executor whose registry
  resolves every side-effect name to a recorder, sharing every other collaborator
  of the real graph.
- **`examples/analytics`** — MCP wired to a real, key-authenticated server
  (OpenSEO over http, bearer via `OPENSEO_API_KEY`).
- **`insika knowledge:export`** — writes one `<name>.md` per learned concept
  under a directory (`KnowledgeStore#export_dir`). The storage format IS the
  export format, so it's a dump, not a converter, directly consumable by
  okf-gem/graphify. Idempotent — nothing here is lossy, so there's no
  `--force` to reason about. `--format graphml` writes one combined
  `knowledge.graphml` instead — a node per concept, an edge per `[[link]]`
  resolved against the same export set (a dangling link is dropped, never a
  broken edge) — hand-built, hand-escaped XML, no new dependency.

- **Knowledge retrieval** — with `knowledge: {retrieve: true}`, every turn
  the engine now searches the agent's learned concepts for the ones
  relevant to the customer's message (`Insika::Knowledge::Index::Scan` —
  pure term overlap × confidence × recency, no embeddings, no network call)
  and injects the top few as a level-1 `<knowledge>` block (name/
  description/confidence/provenance, new `Context::Priority::KNOWLEDGE =
  77`, between skills and memory), expanding one hop through a concept's
  `[[links]]`. A `load_knowledge` tool — outside `tools_allow`, wired
  exactly like `load_skill` — loads a concept's full body on demand;
  calling it fires `:knowledge_retrieved`, the adoption metric that
  actually matters (a concept sitting unread in the prompt taught nothing).
  `knowledge.index: "fts5"` is accepted but falls back to the built-in scan
  index — deliberately not built yet: `scripts/bench_knowledge_index.rb`
  measured `Index::Scan` at hundreds of milliseconds per search before a
  read-cache fix (re-parsing a concept's frontmatter on every search was
  ~90% of the cost, not the store I/O); after the fix it's sub-1.5ms at the
  concept counts this feature targets, and building the SQLite adapter is
  deferred to a real, documented latency trigger (~1000 concepts/agent)
  instead of being built speculatively.

- **Knowledge consolidation + the Studio page** — a repeat concept name no
  longer blindly overwrites. The engine now decides same claim (bumps
  occurrences/sources/confidence — `min(0.95, 0.5 + 0.1 × distinct_sources)`,
  no model call), related claim (one extra model call merges the two
  bodies — `Insika::Knowledge::Consolidator`/`ConsolidatorFactory`), or
  contradicting claim (never merged — appended under a `## Contradiction`
  heading, confidence dropped to `0.4`, `:knowledge_conflict` emitted). No
  consolidator configured, or an unusable answer, defaults to contradicting —
  the conservative choice. `/studio/knowledge` (single-agent-scoped like
  Harvest) lists every concept with a conflict filter, the same CodeMirror
  editor Skills uses (also how an operator hand-promotes `provenance:
  observed` to `policy`), version history/restore, and delete — all through
  three new bus commands (`write_concept`/`delete_concept`/`restore_concept`,
  wired through every composition root).

- **Knowledge, layer 1 (extraction)** — the engine can now learn durable
  **concepts** (facts, procedures, policies, objections) from finished
  conversations, opt-in per agent via `knowledge extract: true`. After a turn
  completes, off the critical path, the platform `utility_model` proposes
  candidate concepts; the engine schema-validates the answer, drops any
  model-authored `provenance`/`confidence`/`sources` (stamped by the engine
  instead — every extracted concept is `provenance: observed`, never
  `policy`), redacts the body for PII, and persists it as a markdown+
  frontmatter record in the new `KnowledgeStore` (`Insika::KnowledgeStore`,
  scoped per agent/tenant like `MemoryStore`, versioned like `SkillStore`).
  Emits `:knowledge_learned` (name/type/agent only, never content). The
  recovery path is `insika knowledge:backfill --agent ID [--since DATE]`,
  replaying stored sessions through the same extractor. No retrieval into a
  turn's prompt yet — see `docs/KNOWLEDGE.md` for what's shipped and what's
  still planned.

- **Plugin loading is on in every root** — `Server::Boot`'s `load_plugins`
  step was a no-op in both composition roots, so the tested
  `Insika::Plugin::Loader` never ran outside the `insika-code`
  example. It now runs at boot in the minimal wiring, the demo deployment
  and DSL-run agents, via a shared `Wiring::Graph.load_plugins`. Discovery
  roots: announced gems (default-enabled), `INSIKA_PLUGIN_DIR` (workspace)
  and the repo's `plugins/` — the latter two gated by `INSIKA_PLUGINS`,
  with `INSIKA_PLUGINS_DISABLED` as the absolute veto. Plugin skills and
  prompts join the catalogs at the lowest precedence (a workspace or
  authored skill still wins). The dead `OPENCLAW_PLUGIN_DIR` env spec
  (nothing ever read it) is replaced by the three new keys.

- **Media parity** — three transport gaps closed, all additive:
  `generate_image` can now EDIT as well as generate — `source_image_urls`
  (or, absent those, the turn's own inbound photo by default) ride
  `RubyLLM.paint(with:)`, an optional `mask_url` rides `paint(mask:)`; a
  fourth inbound part type, `document` (`{ "type": "document", "url": … }`,
  capped at 10 MB), attaches to the ask like an image and deposits
  `{{ctx.document_url}}` for data tools; and audio transcription now carries
  a vocabulary `prompt:` (per-agent `stt_prompt`, falling back to the
  deployment-wide `INSIKA_STT_PROMPT`) so domain terms (product names, brand
  terms) transcribe correctly instead of phonetically. Text-to-image and
  plain audio transcription stay byte-identical when neither feature is used.
- **Demo data** — `insika demo:seed` (and a matching "Seed demo data" button
  under Studio Settings) provisions a bundled `demo-store` agent and writes
  enough realistic data to see every loop working at once: a funnel with a
  frozen baseline, follow-ups in all four states, refinement runs across the
  lifecycle, pending and resolved approvals, distillation proposals and a
  memory fact, and a golden set with a mixed-result baseline. One code path
  (`Insika::Demo::Seeder`) behind both front doors, same discipline as every
  other Studio button. Fixed two pre-existing gaps this surfaced: `config.ru`
  never wired `proposal_store`/`budget_ledger` into the Studio (the Facts page
  and the funnel's spend pill were unreachable in production), and
  `scripts/serve_real.rb` never wired the outcome/funnel/follow-up/proposal
  stores at all.

## [0.3.0] - 2026-08-19

The proof-and-consultant wave: shadow parity against a frozen criterion, the
72h soak, perceived latency (progressive delivery), the session briefing,
evidence grounding, the layered identity cache, customer memory in the Studio,
the conversion ledger, `schedule()` with consent, human-gated facts, the gated
skill harvest — and a domain-free core: the e-commerce defaults are removable,
and what ships in the gem is asserted by the suite.

### Added

- **Shadow mode** — the relay channel can run every turn end to end and deliver
  nothing: the incumbent keeps answering, the engine records what it *would*
  have answered, and the two replies are judged pairwise against a **frozen,
  pre-registered criterion** (the file `INSIKA_PARITY_CRITERION` points at; its
  SHA-256 stamps every pair, and editing it mid-window turns the verdict
  `invalid`, never stale). A panel of judges scores each pair twice with the
  sides swapped, so a preference that flips with presentation order is recorded
  as comparable, not as a preference. The Studio's Parity page folds the
  running verdict on demand. No criterion, no shadow: boot refuses.
- **The 72h soak** — `insika soak` sustains a declared arrival rate for days and
  asks whether the *process itself* degrades with uptime. A deployment-side
  envelope freezes the load shape and the gated ceilings before the first hour
  (its hash stamps every snapshot); `--preflight` refuses to start on a missing
  precondition; the runner appends hourly vitals as they happen, so a crash at
  hour 60 leaves 60 usable hours; `--verify` recomputes the whole verdict
  offline from the raw records. A fail means *find the leak* — never cut, and
  never loosen the envelope.
- **Progressive delivery** — the relay can flush the outbox one balloon per
  paragraph (`INSIKA_RELAY_DELIVERY=progressive`), with the first balloon
  posted as soon as the answer exists; the default `:at_end` is byte-identical
  to before. Every channel turn records `first_balloon_ms` (inbound receipt →
  first outbox flush) so the target is measured, not assumed.
- **Session briefing** — the pack can declare `briefing_fields`; the engine
  keeps the session's working state as data (known fields, still-missing list,
  next step), a tool updates it, and the context provider injects it into the
  turn — the consultant stops re-asking what it already knows.
- **Grounding** — an `evidence:` contract on the tool envelope: a model claim
  must cite ids that came out of a tool call, with `:enforce` / `:flag` / `:off`
  modes and a per-turn ledger. A claim without evidence is refused or flagged —
  never silently passed through.
- **Layered identity + observable cache** — context providers are split into
  identity/volatile layers behind a byte-stable cache prefix; the per-agent
  cache-hit series is recorded (`CacheSeriesStore`) and shown on the Studio
  agent detail. Invalidations and hits are measurable, not guessed.
- **Customer memory in the Studio** — a Customers drill reads and edits the
  per-customer memory cell, with an append-only operator-mutation audit trail
  (content-free digests), provenance metadata, expiry, the LGPD export
  (`/v1/commands/export_customer_memory`) and the existing right to be
  forgotten.
- **The outcome funnel** — outcomes fold into a store-declared stage funnel
  (`funnel:` on the pack) on the tick: idempotent cumulative counts, an
  attribution window carried as data, a frozen baseline (`:freeze_funnel_baseline`)
  and a Studio page per agent. The stage vocabulary is the deployment's; a bare
  install shows no funnel at all.
- **Follow-ups** — the agent can book a future contact: `schedule()` and
  `cancel_followup()` tools, a durable per-customer contact state
  (`granted | revoked | unavailable`, where silence is not a refusal), a policy
  engine over the tick (quiet hours, frequency ceilings, dedup, opt-out
  keywords) and a Studio page per agent. A customer who opted out can never be
  rescheduled; blocking happens at fire time, never at schedule time.
- **Distilled facts** — finished conversations are read back as proposed
  customer facts; a human approves/rejects/dismisses each on the Studio Facts
  page, with a latched dedup ledger (a dismissed tuple is never proposed again),
  optimistic CAS writes and LGPD-friendly retention. Nothing is ever applied
  automatically.
- **Gated skill harvest** — finished traffic can be mined for skill proposals
  behind a versioned negative list and an evidence ledger (product claims must
  reference ids the origin sessions actually saw); promotion requires the eval
  replay **and** the store's conversion ruler not to regress, with an
  append-only log and snapshot rollback. Nothing is ever applied automatically.
- **A domain-free core** — the gem payload is a spec-asserted boundary
  (`lib/` + `docs/` + the four root files; `deploy/`, `packs/`, `examples/`,
  `evals/`, `scripts/` and `spec/` never ship, even when tracked). The pt-BR
  guardrail corpus is language-tagged removable data, and `insika doctor --domain`
  inventories what a deployment declares. A bare install names no store.
- **Model-visible conformance** — every byte that reaches the provider is
  reconstructable from checkpoints + traces, proven byte-for-byte by the
  conformance suite (`spec/insika/conformance/`): what the chat held == the
  checkpoint transcript == the model trace, across plain, tool-calling, steered,
  subagent, scheduled and resuming turns.
- **Intent routing** — `AgentProfile#routes` classifies the turn's
  message into one configured route with a cheap model before the ask, from a
  prompt auto-generated out of the route descriptions. The route rides the
  turn (`state.route`, the `:route_classified` event, the terminal event), its
  provider cost is counted in the usage, and a route can `delegate` to an
  existing agent (its answer becomes the parent's) or end the turn with the
  stuck outcome (`stuck: true`). Deterministic `default` fallback;
  classifier failure leaves the turn unrouted (additive).
- **Outcomes** — `POST /v1/outcomes` records a conversation's business
  outcome (`conversion`/`escalation`/`deflected`/…, optional monetary value)
  from the operator or the integration — additive, outside the response
  contract, tenant-stamped. `GET /v1/outcomes` serves the last outcome
  per agent + per-day series; the Studio's agent grid shows the last-outcome
  pill and the agent detail shows the per-day series.
- **Customer-scoped memory + right to be forgotten** — a message
  carrying a `customer` key moves the memory scope to the `[tenant:]customer`
  cell: two customers under one tenant never read each other (phase 1), and
  the `<request_context>` merchant label stays untouched. Facts gained an
  optimistic CAS write (`replace_if_revision`, microsecond revisions).
  `POST /v1/commands/forget_customer` (phase 2, LGPD) purges one customer's
  memory cell, their sessions and per-session traces — nothing else's.
- **Tenant deletion + retention** —
  `POST /v1/commands/delete_tenant_data` purges everything the engine holds
  about one tenant (sessions, traces, every memory cell under the tenant and
  its outcome records); the `retention_days` settings key turns on the tick's
  daily age-based sweep (sessions + traces, terminal tasks + checkpoints,
  memory cells and outcomes — OFF by default). The KV store contract gained
  an additive `scopes(prefix)` enumeration.
- **Media in the message contract** — messages accept
  additive content parts (`text`/`image`/`audio` with a URL). Audio is
  transcribed via RubyLLM STT (model/language via `INSIKA_STT_MODEL`/
  `INSIKA_STT_LANGUAGE`) and the text enters the turn marked
  `source: "voice"` on the terminal event; images attach to the model's ask
  (provider-billed, usage flows) and the first image URL is
  `{{ctx.image_url}}` for data/HTTP tools; media URLs pass the egress guard. The
  OpenAI multimodal `input` array shape works on `/v1/responses`.
- **Generated media as outputs** — the turn can produce an
  image or a voice clip when BOTH gates agree: the agent opts in
  (`AgentProfile#outputs` — per-kind model/voice/size config) and the request
  declares the channel can receive it (`channel.capabilities`, one of
  `image_output`/`audio_output`; unknown values are a 422 — the abstraction
  admits only what leaks). The `generate_image`/`tts` system tools are wired
  only then, the media rides the envelope additively (`output_parts` on the
  terminal event and the `/v1/responses` completed frame — base64 parts, never
  the answer text), image tokens merge into the turn's usage and every call
  adds an honest `usage.media` counter (the speech API reports no tokens; the
  part carries the model for consumer-side pricing). Generators are injectable
  seams; the defaults are lazy (RubyLLM paint; a thin POST to the
  OpenAI-compatible `/audio/speech` using the same provider config).

## [0.2.0] - 2026-08-13

The workstreams between the first release and the one the gem actually became:
multi-tenancy at the edge, calendar budgets, provider reliability, the stuck
signal, operator alerts + live TTFB, and the failure-classification core — plus
the two fix rounds that made them safe to ship.

### Added

- **Multi-tenant at the edge** — `INSIKA_TENANCY=multi_tenant` resolves the
  Bearer to a principal before the routes: per-tenant + operator tokens stored
  only as SHA-256 hashes, a tenant's sessions/tasks/streams living under its own
  `<tenant>:` namespace (fail-closed: another tenant's reads as `404`), and every
  authoring/config surface refused to a tenant.
- **Calendar budgets** — `AgentProfile#budget` caps the billed spend
  (input + output + cached + cache-creation) per calendar day/month and
  (tenant, agent): HARD (default) fails the turn with the typed
  `Insika::BudgetExceeded` + `retry_after`; `soft: true` runs the turn and warns
  once per window — with the `alert_at` (`0.8`) crossing and the real cap
  crossing as separate events.
- **Reliability** — retries with backoff, mid-turn rotation to the
  fallback chain, a per-`(tenant, provider/model)` circuit breaker with
  half-open trials (a failed trial reopens), and a per-attempt `timeout`
  (default 30s) counted as retryable. A `:fatal` provider error is never
  retried.
- **Stuck signal** — an agent declared stuck ends its turn with
  `outcome: "stuck"` on the envelope and a dedicated `:turn_stuck` event — the
  deterministic point a consumer escalates on.
- **Operator alerts + live TTFB** — `budget_warning`, `breaker_open` and
  `delivery_failed` POSTed to a per-agent `alerts.webhook` over the at-most-once
  outbox pipeline (boot-recoverable); under `INSIKA_TURN_TIMING` the first
  content chunk emits a live `:ttft` on the streaming envelope.
- **Failure classification** — provider/transport failures classified by
  action (`:fatal` / `:retryable` / `:rate_limited_*`) and wrapped with the
  provider's `retry_after`; mechanical tool-output dedupe back-references a
  byte-identical repeat only when the reference is genuinely shorter.
- **The periodic tick** — durability no longer waits for a reboot. Serving
  workers run a tick every `INSIKA_TICK_INTERVAL` (default 60s, `0` disables)
  as a child of the turn supervisor: it re-drives outbox records left `:pending`
  and sweeps orphaned `:queued`/`:running` tasks untouched past
  `INSIKA_TICK_STALE_AFTER` (default 900s) — the orphans of a worker respawned
  mid-generation are recovered without a deploy. One worker per window sweeps (a
  single transactional claim); a task someone alive owns is skipped, never
  failed. `:waiting`/`:paused` stay boot recovery's.

### Fixed

- **Budget/reliability/alerts criticals** — the budget alert marker no longer returns inside
  the store transaction (a leaked `BEGIN IMMEDIATE` locked SQLite on the 2nd
  over-threshold turn); the monthly reset is December-safe and UTC-aligned; an
  unset reliability timeout is 30s, not 1s, and a timeout retries/rotates
  instead of dying as "fatal"; a failed half-open trial reopens the circuit;
  webhook deliveries pass the egress guard (SSRF); `:ttft` is emitted once per
  turn; webhook channels pre-register so the boot sweep recovers pending alerts;
  the alert dispatcher subscribes typed and re-subscribes on overflow.
- **Tenancy** — `#revoke` rides the store transaction; a `tenant_id` containing
  `:` is refused (the session-namespace delimiter); `POST /v1/sessions` mints a
  tenant's session under its own prefix.
- **Budget and reliability softs** — a failed turn's consumed tokens count against the budget;
  `:breaker_open` alerts only on the closed→open transition; the fallback chain
  dedupes `"model"` vs `"provider/model"` spellings.

## [0.1.0] - 2026-08-10

The first release: `gem install insika`.

### Added

- **A publishable core** — `gem install insika` gives every shape: `reply`
  in-process, `serve`, `Insika::Server.rack_app` mounted, and `embed(backend:)`. The
  server and the Studio moved under `lib/insika/` and ship in the gem; the exported
  store contract (`lib/insika/testing/store_contract.rb`) is what a third-party
  backend specs against, now with an opt-in multi-worker group that fails a backend
  whose `transaction` yields without isolation.
- **Turn pipeline** — a durable, resumable turn: command bus → context builder → policy
  engine → middleware → executor tool-loop → event stream. Every turn checkpoints, so a
  crash resumes without repeating side-effects.
- **Drop-in HTTP API** — `POST /v1/responses` speaking the OpenAI-Responses shape, with
  SSE streaming and usage, plus an `/a2a` surface. One deployment serves many agents;
  the `model` field is the agent id.
- **Agents as data** — an immutable `AgentProfile` stored as a row, created and edited
  at runtime via the DSL, `POST /v1/agents` (pack import), or the Studio. Every edit is
  hot; an in-flight turn keeps the profile it started with.
- **`Insika.agent { … }` DSL** — thin sugar that *generates* the same provisioning pack
  the API and UI produce. `reply` for one in-process turn, `serve` for the server.
- **Embedding** — `Insika.embed(backend:) { … }` builds a graph that owns its store and
  its LLM credentials, and `Insika::Server.rack_app(graph, token:)` hands you the `/v1`
  transport as a value to mount in your own router. Two graphs in one process no longer
  share a provider key or a database. What the process still owns — signals, the
  reactor, the Studio — is written down in [Embedding](docs/EMBEDDING.md).
- **Tools** — code tools, tools defined as data (declarative HTTP manifests), and MCP
  import, all behind a tool envelope with timeouts and optional human approval.
- **`halt_when`** — a data-tool can end the turn from its own **response**
  (`{ "json_path": "tool_result.status", "equals": ["SUBSCRIBED"] }`), for backends that
  perform the side effect *and* notify the customer themselves: without it the model
  writes a second confirmation and the person gets the message twice. Per result, not
  per tool — the same call still lets the model explain a failure. See
  [Tools](docs/TOOLS.md#halt_when-when-the-answer-is-already-out).
- **Refinement: a gated, reviewable prompt edit** — a refinement run can now carry a
  *proposal*, and the whole design is one sentence: an edit is scored by **running
  it**, and a human approves it before it reaches anyone. The candidate is applied to
  a throwaway clone of the agent, the golden set is replayed against the clone over
  the ordinary `/v1/responses`, and any regression against the accepted baseline
  disqualifies it. Nothing asks a model whether an edit looks good.
  Edits are anchored and bounded (`before` must still match the file, exactly and
  once) so the diff is a five-second decision, the gate's result is attributable, and
  a proposal built from a stale snapshot cannot overwrite something you wrote — the
  apply re-checks every anchor and refuses the whole proposal if anything drifted.
  Approving writes through the versioned file store, so rollback is the Restore
  button that was already there. Opt-in per agent (`refine mode: :propose, files:
  %w[TOOLS.md]`); an agent with no golden cases, with no recorded baseline, or with a
  baseline in which nothing passes, **cannot be edited at all** — the gate refuses
  rather than passing vacuously (a regression is measured against a case that *was*
  passing, so an all-red baseline would wave everything through). See
  [Refinement](docs/REFINEMENT.md#changing-the-agent-the-gate).
- **A panel of proposers, a budget, and an optional unattended apply** — `proposers`
  asks several models the same question and gates every answer independently; the gate
  arbitrates and you are shown the best survivor with the others listed under it.
  Convergence only breaks a tie (two models agreeing on wording is weak evidence; a
  golden case passing is strong evidence), identical candidates are gated once, and a
  model that answers prose or dies takes only itself out of the panel. `budget.tokens`
  bounds what one run may spend across every proposal and every replay — checked before
  each step, never mid-flight, with the candidates it could not afford recorded as such
  and unmetered legs tallied rather than counted as free. `mode: :auto_apply` lets a
  gate-passing edit land with nobody watching: off by default, and when on it still
  needs zero regressions and a diff within `auto_apply_max_edits` (default 1) — a
  larger one waits for a person instead of being thrown away. It reuses the human
  approval path, so the staleness re-check, the versioned write and the undo are the
  same. See [Refinement](docs/REFINEMENT.md#more-than-one-proposer).
- **The gate refuses to grade a judged baseline without a judge** — a rubric'd case
  with no verdict counts as a pass, so replaying without a judge against a baseline
  recorded with one does not measure less, it measures backwards. Found by running the
  panel against real traffic: the gate reported *6/6, no regression* against a
  baseline the same corpus had just scored *2/6*, and both candidates cleared. With the
  judge configured, the same two candidates were correctly rejected on judge-score
  drops. Third member of the same family as the missing and all-red baseline refusals.
- **The refinement budget counts the prompt cache** — the engine's `total_tokens` is
  input + output and excludes the cached prefix (a 27 KB pack reports `88` total against
  `26624` cached), so a ceiling built on it alone let a run send hundreds of times what
  it said. Cost now bills `total + cached` and records the cached share, which on a real
  run was 95% of the spend. A run that cannot be gated is also refused **before**
  the proposal is paid for, not after.
- **The eval baseline is a per-agent record, not only a file** — `evals/baseline.json`
  works from a checkout; the refinement gate runs inside a deployment that has none.
  `insika evals:baseline import|show|export` moves it into the store and back, with
  the file staying the export format. A case the golden store does not know is
  reported rather than guessed at: a silently shrunk baseline is a weaker gate.
- **Skills** — the `SKILL.md` format with progressive loading, so an agent's context
  grows only when it needs to.
- **Memory** — cross-session facts and notes, per agent.
- **Guardrails** — opt-in, per-agent content safety on input and output:
  prompt-injection detection, PII/secret redaction, abuse moderation.
- **Sandbox** — a confined-execution primitive for code that must run somewhere.
- **Egress guard** — bounds which hosts a tool can reach (the SSRF boundary).
- **Edge limits** — per-session rate limits and a per-agent token ceiling that halt a
  flood before it costs an LLM call, backed by a usage ledger.
- **Subagents** — bounded fan-out delegation with a concurrency cap, and workflows
  exposed over the API.
- **Parallel tool calls** — opt-in via `limits[:tool_concurrency]`, one number that is
  both the switch and the cap on how many of a batch run at once. Off by default, and
  automatically off for any turn holding an approval-required tool (two calls suspended
  for an operator would deadlock on the single per-task mailbox). Documented trade-offs:
  `max_tool_calls` becomes approximate, tool results are recorded in completion order,
  and a turn deadline waits for in-flight calls instead of cancelling them.
- **Message coalescing** — opt-in via `limits[:queue_mode] = "collect"` plus
  `debounce_ms`, so the fragments a person types in a row ("oi" / "queria saber do
  pedido" / "1234567") become one turn instead of three. The quiet window is held on
  the session's own fiber, never on the request, so the caller is still acked
  immediately. `debounce_max_ms` caps the total deferral. Off by default
  (`followup` = one turn per message, today's behavior), resolved session vars →
  agent → platform, where a key set explicitly to `nil`/`0` means *off*, not
  *inherit*. Only offered on surfaces whose response can report
  `{"merged": true}` — a caller that cannot hear that verdict would deliver the same
  answer once per fragment, so `/v1/responses` and open streams are refused rather
  than silently coalesced.
- **Message steering** — opt-in via `limits[:queue_mode] = "steer"`, so a message that
  arrives while the agent is *already running tools* is appended to that run instead of
  waiting for it. It lands at a **tool-batch boundary**, appended at the tail: after the
  last result of a batch and before the model's next step — never between two tool
  results (which Anthropic rejects outright), and never rewriting anything already sent,
  so the prompt cache survives. A steered message is a first-class transcript message
  with no origin, because a person wrote it. Bounded by `steer_max_messages`, worded by
  an optional `steer_join` template. Four cases the run cannot absorb — a turn with no
  tool call, a batch ending in `halt_when`, a workflow run, and overflow past the bound —
  release the message as the next turn on the session rather than losing it. Same
  surface rule as coalescing: only a caller that can hear `{"steered": true}` may steer,
  since the reply belongs to the turn it joined.
- **Message interrupt** — opt-in via `limits[:queue_mode] = "interrupt"`, for the message
  that makes the turn in flight *wrong* ("não, esquece isso"). That turn is abandoned at
  its next boundary and the new message becomes an ordinary turn, with its own `task_id`
  and its own reply — so unlike coalescing and steering it needs no verdict field and
  works on every surface. A tool call in flight still runs to completion and is recorded:
  the batch is one unit of work, and faking failures would teach the model that tools
  failed when they did not.
- **A cancelled turn publishes nothing.** A cancel that arrived while the provider was
  working used to be observed only after the answer had already been streamed, so the
  customer read the reply of a turn that then terminated `:cancelled` and persisted
  nothing — text delivered, transcript silent about it. There is now a boundary between
  the provider's last word and publishing, so the two never disagree. Applies to every
  cancel, not just `interrupt`.
- **Channels** — a way in and out for people, registered by id and mounted on one
  generic route family under `/channels/<id>/`. A channel translates and authenticates,
  and does nothing else: it may refuse a request, never widen one. Plugins register
  their own through `contracts.channels`, and a deployment that registers none has no
  such route at all. See [Channels](docs/CHANNELS.md).
- **The web widget** — one `<script>` tag on a site and the adopter has an agent: a
  bubble, a panel, and the answer streaming in token by token, with no backend of
  theirs, no build step and no npm. It is the channel for a team with *no* messaging
  stack of its own, and the first one where the reply rides the request's own
  connection. Because the caller is an anonymous browser there is no secret to check,
  so three things stand in for one: an exact-match origin allowlist, an agent
  allowlist (a visitor addresses what the operator published and nothing else), and a
  **mandatory chat rate limit** — the widget answers `503` until one is configured,
  which is the only place the engine refuses to serve rather than warn. The engine
  issues session ids and the client never proposes one. See
  [Channels](docs/CHANNELS.md#the-web-widget).
- **The relay channel** — for an adopter who already owns a messaging stack (a WhatsApp
  BSP, a Zendesk, a legacy app) and wants the engine for the **turn**, not the platform.
  You POST the customer's message to `/channels/relay/events`; the engine acks
  immediately and POSTs the answer to your own callback when there is one. Everything
  platform-shaped — the 24-hour window, templates, media, read receipts, WhatsApp
  formatting — stays yours, permanently: this is not a migration step toward a native
  channel. Configured entirely by environment (`INSIKA_RELAY_TOKEN`, which is both the
  switch and the credential, plus the callback URL and its optional bearer), so there is
  no way to expose the route without a secret.
- **At-most-once outbound delivery** — a reply owed to a channel is written durably when
  the turn commits and **claimed** before the HTTP call, so a crash loses a delivery
  rather than duplicating it; bounded retry with backoff handles a recipient that is
  merely down, and boot re-dispatches what was recorded but never claimed. Each attempt
  reports on `:channel_delivered`, because a turn completing says nothing about whether
  the customer received it.
- **Inbound deduplication** — an optional `event_id` on a channel message is remembered
  for 24 hours, so a platform retrying a webhook it already delivered gets
  `{"duplicate": true}` and the same `task_id` back instead of a second LLM turn and a
  second message. No id means at-least-once turns, said out loud rather than papered
  over with a content hash.
- **Studio** — a web control UI for agents, prompts, skills, tools, sessions, tasks,
  approvals, and settings, with live transcripts over SSE.
- **LLM-first onboarding** — `GET /start.md`, `GET /models.json`, and `GET /docs/*.md`,
  so a coding agent can set up the first agent by reading a running instance.
- **Evals** — a small corpus of real conversations, replayed against a running deployment
  and checked two ways: deterministic assertions (was the tool called, did a CPF leak)
  and a **rubric** scored by a judge. Cases are YAML data, authorable in the Studio as
  well as in the repo, and the graders are a **panel of distinct models** with
  configurable aggregation and agreement — sampling one model N times measures its
  variance, not its bias. A baseline turns a run into a pre-merge gate that blocks only
  on regressions. A case can also carry the **incumbent's real conversation** for the
  same opening (`reference:`), and `--pairwise` asks the panel which one served the
  customer better — the question an absolute score cannot answer when you are replacing
  a system that already works. The judge never learns which transcript is Insika's, and
  every judge is asked twice with the sides swapped, so a preference that depends on
  presentation order is reported as such instead of counted. See
  [Evals](docs/EVALS.md).
- **Refinement** — an agent's own traffic read back as a ranked report of what broke:
  repeated tool errors grouped by their normalized signature, failed turns, customers
  repeating themselves, canned safe replies served instead of answers, and granted tools
  that never fired. Provenance is session ids; snippets go through the same redaction as
  a customer-facing turn. Fired by hand (`insika refine --agent <id>` or the Studio
  button) — the engine grows no scheduler. It calls no model and edits nothing.
  `exclude_sessions` keeps load-test and debug traffic from burying real findings, and
  reports what it dropped. See [Refinement](docs/REFINEMENT.md).
- **Observability** — an event stream and per-session tool-call traces always on, plus
  opt-in OpenTelemetry traces *and* metrics under a documented, vendor-neutral attribute
  convention with an operator-declared pricing table for estimated cost.
- **Operations** — SQLite (or in-memory) stores, Falcon on the Async fiber scheduler,
  strict configuration validation with a `doctor` check, and a provider-free benchmark
  that measures engine overhead alone.
- **Documentation site** — the `docs/*.md` files are also a Jekyll (Just the Docs) site
  published at <https://guizaols.github.io/insika/>. Same files, no copy: what GitHub
  renders, what `GET /docs/<name>.md` serves, and what the site publishes are one source.

### Changed

- `GET /docs/<name>.md` strips the docs-site frontmatter, so the raw markdown a coding
  agent receives is the prose only.

### Fixed

- **A prompt file could silently become a serialized object.** `Pack.from_h` normalized
  only the KEYS of `files`/`skills`, and both `WriteAgentFile` and `AgentFileStore#write`
  called `to_s` on whatever they were handed — so a pack shaped
  `{"files": {"AGENTS.md": {"content": "…"}}}`, or an entry read and written back, was
  stored as Ruby's `#inspect` of the object. The agent then received its whole prompt as
  one line of `{"content" => "…\n…"}`, escapes and all, on every turn, while the file
  looked perfectly healthy: present, non-empty, and the agent still answered. All three
  layers now refuse a Hash or an Array instead of coercing it, and `insika doctor` sweeps
  existing prompt files for the same shape.

### Security

- **The `/v1` surface is closed by default.** `POST /v1/commands/<type>` — the generic
  Command ingress, which dispatches **any** registered authoring Command
  (`write_agent_file`, `write_data_tool`, `upsert_llm_provider`, `update_settings`,
  `delete_agent`) — answered **without any Authorization header**, as did
  `POST /v1/sessions`, `POST /v1/messages`, `POST /v1/workflows/<name>`, and the
  `GET /v1/sessions/:id` · `/v1/tasks/:id` · `/v1/events` reads. Anyone who knew a
  deployment's URL could rewrite an agent's prompt, repoint a tool at their own host,
  swap the LLM provider's credentials, or read every conversation.

  The gate was each handler's job to call, and the generic route never did. It now runs
  in the router, before any dispatch, against an **allowlist** of public routes (`/up`,
  the opt-in onboarding surface, the A2A agent card) — so the next route added is closed
  until someone publishes it deliberately. With no token configured the whole surface is
  `503`, never open by omission. `/a2a` is now behind the same Bearer.

### Fixed

- **An agent's inline identity now reaches the model.** `base_prompt` — what the DSL's
  `instructions` and a pack manifest set — was stored, round-tripped and advertised on
  the A2A agent card, but never injected into the system prompt: every composition root
  wires the prompt provider with `base: ""`, so an agent whose identity was inline ran
  with *no* identity. Agents whose identity comes from `prompt_files` (the production
  path) were unaffected.
- **`max_tokens` now reaches the provider.** The agent param was authored in the DSL,
  the Studio and a pack, resolved onto the turn — and then sent to the chat as
  `with_max_output_tokens`, a method no version of `ruby_llm` has. Guarded by
  `respond_to?`, it was skipped in silence, so an agent with a token ceiling ran without
  one. It now rides `with_params(max_tokens:)`, merged into a single call with the
  reasoning toggle (`with_params` replaces the gem's whole params hash, so two calls
  would drop the first one's keys).
- **A data-tool whose API moved now says so.** A 3xx counted as success, and since
  servers send a redirect with an empty body, the model received `""` and narrated a
  plausible outage. The HTTP client still does not follow the hop — the egress guard
  cleared the authored URL, not the redirect's destination — but the tool now returns
  `HTTP 301: moved to <url>`, which names the definition to fix. This is what broke
  `examples/data-tool/currency_agent.rb` (its endpoint moved host).
- **A data tool's parameters are no longer half-invented by the engine.** In the flat
  authoring form, a param typed `array` used to lift to `items: {type: "string"}` — an
  item type nobody wrote. So a param whose API takes a list of *objects*
  (`[{query, filters}]`) reached the provider declared as a list of *strings*: the model
  obeyed the schema it was given, the backend answered `200`, and the results were
  wrong with no error anywhere. Three changes close that loop:
  - bare `array` is refused at ingestion (the JSON Schema path already refused an array
    without `items`); the flat form now spells a list of scalars `array:string` /
    `array:number` / `array:integer` / `array:boolean`, and a list of objects is written
    as JSON Schema. **Breaking for authoring**; `insika doctor` reports any stored tool
    left behind and offers the meaning-preserving rewrite.
  - the Studio tool editor no longer flattens what it cannot render. A nested schema
    shows as JSON Schema and saves back unchanged — before, opening and saving a nested
    tool silently replaced its schema with the broken flat one.
  - a tool call's arguments are validated against the tool's own schema before the
    request is built, so a malformed call becomes an `{ error: }` naming the offending
    path (`query_filter_pairs[0]: expected an object, got a string`) that the model can
    act on. Structure is strict; scalars accept their lossless string form (`"2"`,
    `"true"`) and are never coerced.
- **`insika doctor` now sees broken data tools.** A stored definition that no longer
  builds is dropped by the tool overlay with only a stderr warning — the agent quietly
  loses the tool. The new `data-tools` check is that drop's report.
