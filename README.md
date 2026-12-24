<p align="center">
  <img src="assets/logo.svg" width="128" height="128" alt="ask-agent.nvim">
</p>

# ask-agent.nvim

<p align="center">
  <a href="https://github.com/huayue5201/ask-agent.nvim/actions/workflows/ci.yml"><img src="https://github.com/huayue5201/ask-agent.nvim/actions/workflows/ci.yml/badge.svg" alt="ci"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT"></a>
  <img src="https://img.shields.io/badge/neovim-0.10%2B-57A143.svg" alt="Neovim 0.10+">
</p>

Write a question in a floating window and send it — together with a precise anchor
(cwd, tab, file, line, repository and branch, cursor-line diagnostics, visual
selection, and the text of an unsaved buffer) — to an external coding agent
running outside Neovim: a `pi` instance in another terminal, a Claude Code session in
a tmux pane, anything you can reach over a socket or a command line.

The point is the *anchor*: agents launched outside Neovim only see disk snapshots.
`ask-agent.nvim` hands them "the thing you are looking at right now".

```
        ┌── nvim ────────────────┐        ┌── pi / claude / tmux ──┐
  :AskAgent                      │        │                        │
  ──────────────►  floating ask  ─── socket/cmd ───►  agent session│
                   + anchor      │        │                        │
        └────────────────────────┘        └────────────────────────┘
```

## Screenshots

| The dashboard: every agent, its state, its turns | The viewer: the agent live, inside Neovim |
| ------------------------------------------------ | ----------------------------------------- |
| ![dashboard](assets/dashboard.png)               | ![viewer](assets/viewer.png)              |

The left half is Neovim (source, LSP, and the ask-agent sidebar); on the right
the same agent is mirrored into a float, terminal mode, `<C-q>` to close.

## Features

- **Floating ask window** — no buffers, no temp files, no window churn. `<C-s>` sends.
- **Batch questions** — queue several anchored questions while you browse, each shown as
  a marker + virtual text in the source buffer, then send them all at once or one by one
  (`:AskAgentBatchSend [ids]`). Each question travels with its own anchor.
- **Per-question routing** — route queue entries to different agent instances
  (`:AskAgentBatchList` → route to an agent, or `ask.batch_route()`); a routed entry's
  marker shows `[3→reviewer]` in that agent's color, and a batch send delivers each
  entry to its own agent.
- **Commands only, no keymaps** — the plugin never touches your mappings; you bind
  `:AskAgent*` commands however you like.
- **Works out of the box** — `default = "auto"`: setup registers built-in terminal
  agents (Claude Code, Codex, OpenCode, Gemini CLI, Aider, Crush) discovered from
  tmux panes and uses the first available matching instance with no config.
  Companion files (pi extension, Claude hook) are deployed automatically into
  existing `~/.pi/agent` / `~/.claude` directories; `:AskAgentHealth` reports and
  repairs them.
- **Anchor capture** — `cwd`, tab, `file:line`, visual selection, `modified`, plus the
  code around the line and the diagnostics on it; the agent gets them as a structured
  `<nvim-context>` block (see "What a question carries").
- **Multiple agents, disambiguated** — when several agents can take the question you get
  a picker that spans **every backend at once**: terminal agents in your panes and desktop
  apps with no pane of their own are all candidates, no "switch backend first" step. Every
  instance gets a stable color, so the same agent is the same color in list and map. Give
  instances names with `:AskAgentRename` (or `R` in the dashboard).
- **Two pickers** — a **map** of your terminal split layout (pick the agent by the pane
  it lives in; it draws the window nvim lives in, and agents with no pane at all — a desktop
  app — get a **rail** row under the canvas with the same letters) and a plain **list**
  (works across tabs/windows — use it for agents outside the current window). `<Tab>`
  flips between them. Every row shows the agent's state: `●` idle, `◐` working (the question is queued
  behind the running task, same as typing into pi while it works), `⚠` waiting for you,
  `✓` finished, `✗` failed, `○` not running (process gone, socket missing, pane fell
  back to the shell). `show_stale = false` hides the exited ones from the list
  picker; the dashboard drops them itself, right after the poll says so.
- **A sidebar for every agent** — `:AskAgentDashboard` opens a tree: agents on top
  (most urgent first: permission > question > finished > error > working > idle), their
  tasks below — the questions still queued for that agent (`◐`) and the turns already
  sent (`spinner` running, `✓` done, `✗` failed). `<CR>` on an agent opens it in a
  viewer float (rex, tmux, herdr, or any viewer you register); on a task another tool
  dispatched, it jumps to the code anchor that task carries, and on a turn of your own
  it opens the agent (see `v` for the diff). Blocked transitions, finished turns, failures and
  an agent exiting mid-turn are reported through `vim.notify`; `ask_agent.statusline()`
  puts the counts (`⠹ 2 ⚠ 1 ? 1 ✓ 3`) where you want them.
- **View an agent without leaving Neovim** — `<CR>` on an agent in the sidebar opens
  a float that shows the *same* agent, live, in the terminal you already run it in
  (rex, tmux, herdr). A second display, not a copy: the agent keeps its session,
  pane and process, and closing the float only detaches. The float opens in
  terminal mode, so you type into the agent immediately; `<C-q>` closes it and
  `<Esc>` still goes to the agent (that is how you interrupt a turn).
- **Status another plugin can act on** — `ask.agents()`, `ask.on("done"|"blocked")`,
  `ask.wait()` and a `correlation` tag that travels with a send and comes back with the
  event, so a task list can own the work and the agent only owns the conversation.
- **Optional RPC bridge** — lets the agent pull *live* Neovim context back (unsaved
  buffers, diagnostics, quickfix, project overview) instead of reading stale files.
- **Change review** — `:AskAgentDiff` shows what an agent actually changed. The plugin
  captures a git tree at the turn boundaries (before the send, when the turn ends) and
  diffs the two: an immutable interval you can re-run with plain `git diff <a> <b>`, not
  a heuristic. Rendered by whichever viewer you already have
  ([diffbandit.nvim](https://github.com/CoreyKaylor/diffbandit.nvim), Neovim 0.12's
  builtin `nvim.difftool`, [codediff.nvim](https://github.com/esmuellert/codediff.nvim)),
  with a dependency-free diff buffer as the fallback.
- **Question history** — every question the plugin delivers is recorded with its
  anchor, target and text, across sessions. `:AskAgentHistory` searches it (full text,
  path, label), then re-asks, copies, or jumps back to the exact line — even after a
  restart. Answers stay in the agent; this is a ledger of questions, not a transcript.
  With `results = true` (off by default) the agent hands its final answer back for
  the task it was given, so `o` in the dashboard re-reads the exchange without
  scrolling the agent's terminal — one task, not a transcript.
- **Prompt library** — reusable templates with placeholders (`{{file}}`, `{{line}}`,
  `{{selection}}`, `{{cwd}}`, `{{diagnostics}}`…) that are filled from the anchor at
  ask time. Keep them globally, or commit them as `.ask-agent/prompts.json` so a
  team shares the same review prompts.
- **Extensible backends** — a backend is four fields; a tmux-based agent (Claude Code, codex,
  opencode, aider…) is a five-line `generic.tmux(...)` call, busy state included.

## Requirements

- Neovim 0.10+ (uses `vim.json`, `vim.uv`).
- List mode prefers [**ui-menu.nvim**](https://github.com/huayue5201/ui-menu.nvim) when
  it is installed: that is what makes the list screen-centered, animates the
  spinner, and gives a real `<Tab>` round-trip
  back to the map. It is recommended but **not required** — without it (or with
  `list_impl = "vim_ui"`) the list goes through `vim.ui.select`, so whichever
  plugin overrides it (dropbar, telescope, fzf-lua, snacks, mini.pick …) is what
  you get. Float menus are centered and glyphs are colored on a best-effort basis;
  `<Tab>` is only added when the implementation does not use it.
- Optional: a *layout adapter* for the split-layout map view — `rex` ships built in, and
  `layouts/generic.lua` has a tmux factory; anything else can be plugged in (see
  [Layout adapters](#layout-adapters)).
- At least one agent backend (see [Backends](#backends)).
- Optional: [`git`](https://git-scm.com) for change review ([Change review](#change-review)). Without a
  repository the feature is unavailable, and every other feature keeps working.

## Install

`vim.pack` (Neovim 0.12+):

```lua
vim.pack.add({ "https://github.com/huayue5201/ask-agent.nvim" })
require("ask_agent").setup()
```

lazy.nvim:

```lua
{
  "huayue5201/ask-agent.nvim",
  config = function()
    require("ask_agent").setup()
  end,
}
```

Recommended companion (optional, not required):
[ui-menu.nvim](https://github.com/huayue5201/ui-menu.nvim) — screen-centered list,
animated spinner and a real `<Tab>` round-trip between the map and the list.

```lua
{ "huayue5201/ui-menu.nvim" }
```

## Usage

| Command | Description |
| --- | --- |
| `:AskAgent [text]` | Ask with the cursor anchor (`:AskAgent` opens the ask window, `[text]` prefills it) |
| `:AskAgentCancel` | Cancel the running turn (backends that can, e.g. `deck`) |
| `:AskAgentTarget [id]` | Pin the target instance (`!` clears) |
| `:AskAgentRename` | Name an instance (`!` clears the name) |
| `:AskAgentDashboard` | Sidebar tree: agents + their queued/sent tasks (jump / send / flush / ack) |
| `:AskAgentBatch [text]` | Queue a question at the cursor instead of sending it now |
| `:AskAgentBatchSend [ids]` | Send queued questions (all, or e.g. `3,5-7`) to their agents |
| `:AskAgentBatchList` | List queued questions (send / route / jump / edit / delete) |
| `:AskAgentDiff [id\|head]` | Review what changed: newest turn, a turn id, or `head` = whole worktree since HEAD |
| `:AskAgentHistory [query]` | Search questions sent before (re-ask / copy / jump / delete) |
| `:AskAgentNotify [query]` | View recent notifications in full (filter by text or level) |
| `:AskAgentPrompt[!] [name]` | Use a prompt template, rendered against the current anchor (`!` = include the selection) |
| `:AskAgentPromptSave[!] <name>` | Save the selection/current line as a prompt (`!` = project file) |
| `:AskAgentHealth` | Deploy/repair missing companions and open `:checkhealth ask_agent` |

Visual selection is part of the anchor when the call happens in visual mode — the
commands above take no separate `Visual` variant; the multi-candidate picker
default (`map`/`list`) is the `picker` setup option, and `<Tab>` switches between
them live.

No keymaps are installed: the plugin only defines commands. Map them yourself, e.g.

```lua
vim.keymap.set({ "n", "v" }, "<leader>aq", function()
	require("ask_agent").ask({ visual = vim.fn.mode() ~= "n" })
end, { desc = "Ask agent" })
vim.keymap.set({ "n", "v" }, "<leader>ab", function()
	require("ask_agent").batch_ask({ visual = vim.fn.mode() ~= "n" })
end, { desc = "Ask agent: queue" })
vim.keymap.set("n", "<leader>aB", "<cmd>AskAgentBatchSend<cr>", { desc = "Ask agent: send queue" })
vim.keymap.set("n", "<leader>ai", "<cmd>AskAgentRename<cr>", { desc = "Ask agent: rename" })
```

In the **ask window**: `<C-s>` sends, `<Esc>`/`<C-c>` cancels, `<CR>` is a newline.
In the **map**: letter picks that agent, a digit (`1`–`9`) switches to that window's tab,
`h/j/k/l` moves the highlight, `<Tab>` switches to the list, `<Esc>` cancels. Agents with
no pane (a desktop app) sit on a rail row under the canvas and are picked by the same letters.
In the **list**: number (or `<M-a>` for items past 9) picks, `<Tab>` goes back to the map.
Each entry carries its live status, colored by state: `●` idle, a spinner while busy (your question is
delivered immediately but pi processes it after the current turn — you get a notice
saying so), `⚠` blocked (a send would sit unread), `✓` done, `✗` error, `○` not
running. In the map the status is a colored badge after the pane letter, so the
agent glyph stays visible; a running turn animates that badge. Choosing a `○` entry
only warns — nothing is sent.

Busy rows animate when the picker implementation supports it: the plugin passes
`tick = 90` in the `vim.ui.select` opts and uses `frame` in `format_item(item, frame)`,
the contract `ui-menu.nvim` honours (it re-renders every tick while waiting for a key).
telescope/fzf-lua/snacks/dropbar ignore `tick`, so there you see the first spinner frame
as a static icon.

## What a question carries

The anchor is captured *before* any UI opens (a float or a picker would change the
window), so it is the thing you were looking at when you pressed the key:

| Field | Meaning |
| --- | --- |
| `cwd`, `tab` | the working directory of this tab (each tab can have its own via `:tcd`) and its number |
| `root`, `rel`, `branch` | repository root, the file relative to it (what `git grep`/an editor wants), and the branch |
| `path`, `line`, `col` | the file (relative to `cwd`, `~` folded) and the cursor position |
| `filetype`, `modified` | for the code fence, and to warn that the file on disk is not what is on screen |
| `diagnostics` | the error/warning on the cursor line (max 3), because that is often the question |
| `context` | the source around the cursor, **only** for buffers whose content the agent cannot read from disk: unsaved (`modified`) or pathless (a diff buffer) |
| `visual` | in visual mode: the line range plus the selected text |
| `virtual`, `snapshot` | a plugin buffer (`codediff://…`) travels as a name only; a copy inside an extracted diff tree is marked "read it, don't edit it" |
| `digest` | the project overview, see below |

Two things ride along, and they answer different questions: the **digest** says *what
this project is*, the **anchor** says *where in it the question was asked*.

The digest comes from [project-overview.nvim](https://github.com/huayue5201/project-overview.nvim)
(structure, size, build entry, conventions — no source). It is fetched when the question
is **sent**, cached per root for five minutes, and never fails a question: no plugin, a
broken collect or `enabled = false` simply means the block is absent. It buys the agent
a round of `find`/`grep` — a few hundred tokens instead of a few thousand.

```lua
require("ask_agent").setup({
	project = {
		enabled = true, -- attach the digest when project-overview.nvim is installed
		wait_ms = 1500, -- how long a cold first collect may take; after that it is cached
		full = false, -- also include deps / conventions / size detail
		ttl = 300, -- seconds a digest is reused
	},
})
```

A text-only backend (a TUI you paste into, tmux `send-keys`, the Claude email file) gets
the question and this block as one string — exactly what a human would have typed:

    why does this loop skip the last item?

    <nvim-context src/parser.rs:42 · branch main · tab 1 · unsaved>
    cwd: /home/me/proj
    root: /home/me/proj
    diagnostics:
      rust-analyzer:42: error: mismatched types
    context (lines 22-62):
    ```rust
    ...
    ```
    </nvim-context>

Inlining is deliberately narrow: a saved file is readable through `path`, so copying
it would only cost tokens and go stale. An unsaved buffer is a different file on disk,
so it travels with its text — that is the case the anchor exists for. Selections are
capped (200 lines / 8 KB by default, with a `(clipped)` marker) and the snippet is
`context_lines` each side of the cursor:

```lua
require("ask_agent").setup({
	context_lines = 20, -- lines of source around the cursor, 0 turns it off
	max_selection = 200, -- lines of selected text that travel inline
	max_selection_bytes = 8192,
})
```

The journal keeps the coordinate, not the source: `anchor` fields `context`,
`diagnostics`, `digest` and `visual.lines` are dropped before a task is recorded, so
`journal.json` and `history.json` stay small and a jump still lands on the line.

### The anchor is a protocol field, not prose

`pi` receives the question in `text` and the anchor as JSON:

```json
{
  "text": "why does this loop skip the last item?",
  "task_id": "1763031057113-42",
  "anchor": {
    "cwd": "/home/me/proj",
    "root": "/home/me/proj",
    "rel": "src/parser.rs",
    "line": 42,
    "branch": "main",
    "tab": 1,
    "modified": true,
    "diagnostics": [
      {
        "line": 42,
        "severity": "error",
        "source": "rust-analyzer",
        "message": "mismatched types"
      }
    ],
    "context": {
      "start_line": 22,
      "end_line": 62,
      "lines": [
        "…"
      ]
    }
  }
}
```

The extension renders the `<nvim-context>` block itself (`renderBlock` in
`extensions/nvim-context.ts`, the same layout as `message.block` in Lua), so the
question stays clean everywhere it is shown: the agent's transcript, the history
ledger, the `o` answer float, a yanked task. Backends without `anchor_payload = true`
keep receiving `message.render` output, block included — nothing breaks, and an older
pi extension still parses the legacy `{prompt, anchor}` payload.

## Setup

```lua
require("ask_agent").setup({
	-- "exact" (default) = only instances whose cwd equals yours; "related" also allows
	-- parent/child directories; "single" = if only one instance exists, use it
	matching = "exact",

	-- "map" (split-layout map, default) or "list"
	picker = "map",

	-- map canvas and labels: the size is a share of the editor clamped to a range of
	-- cells, and only the selected cell is widened into the agent's name
	map = {
		width = 0.25, -- share of the editor width
		min_width = 12, -- clamp, in cells (a 12x3 map is still readable)
		max_width = 32,
		height = 0.20, -- share of the editor height
		min_height = 3,
		max_height = 9,
		name = true, -- false keeps the map to letters only
		name_min = 3, -- fewest columns a shortened name may take
		name_over_badge = true, -- drop the state badge rather than cut the name to nothing
		fit = true, -- grow the canvas to fit a dense layout (panes get real cells)
	},

	-- list implementation: "auto" (ui-menu if installed, else vim.ui.select),
	-- "ui_menu" (require it), or "vim_ui". ui-menu gives centering, spinner
	-- animation and <Tab> back to the map; it is recommended, not required.
	list_impl = "auto",

	-- layout adapter for the map picker (default: the first usable one, see "Layouts")
	layout = nil,

	-- rebind (or unbind, with false) any dashboard key: `keys = { rename = "R" }`
	keys = {},

	-- also list exited instances in the list picker as "not running" (default true)
	show_stale = true,

	-- frames for the busy icon (default: a 10-frame braille spinner). Point it at the
	-- spinner your picker already uses, e.g. require("ui_menu").frames, and both the
	-- list and the map animate with the same glyphs.
	spinner = { "⠋", "⠙", "⠹", "⠸" },

	-- animation interval for the busy icon, in ms (default 90); match your picker's tick
	tick = 90,

	-- how often the state layer polls every backend, in ms (default 2000)
	state_interval = 2000,

	-- report finished/blocked agents through vim.notify (default true)
	state_notify = true,

	-- notification house style: bold text in the level's diagnostic colour
	-- (default true; a notification plugin such as nvim-notify keeps its own look)
	notify_style = true,

	-- allow agent state notifications to sound (default false); user actions
	-- (rename, pin, cancel, command errors) never ring; per-state sound selects
	-- which states ring; the plugin's own switches are the mute, so Neovim's
	-- default `belloff=all` does not silence it
	notify_sound = false,
	-- play this instead of the terminal bell (most terminals are silent by default)
	notify_sound_cmd = { "afplay", "/System/Library/Sounds/Glass.aiff" },
	-- the same agent makes one sound across every nvim watching it (default true);
	-- only the first instance to see the change rings
	notify_dedupe = true,
	-- show state notifications as a small card in the corner (default false):
	-- a cmdline line is redrawn away by the next keystroke, a card is not
	notify_popup = false, -- this block shows the defaults; set true for the corner card
	notify_popup_ms = 3000,

	-- per-state notification copy, level and bell (see "Notification copy");
	-- a state set to false is silent, a string replaces only the text
	notify = {
		done = { text = "[{backend}] {name} finished{msg}", sound = true },
		blocked = { text = "[{backend}] {name} is waiting for you{msg}" },
		permission = { text = "[{backend}] {name} needs your permission{msg}" },
		question = { text = "[{backend}] {name} is waiting for your answer{msg}" },
		auth = { text = "[{backend}] {name} is waiting for credentials{msg}" },
		error = { text = "[{backend}] {name} failed{msg}", level = "ERROR" },
		gone = { text = "[{backend}] {name} exited while {was}" },
	},

	-- minimum ms between two `done`/`error`/`gone` notifications for one agent
	-- (default 30000; a blocked transition is never throttled)
	notify_gap = 30000,

	-- draw │ ├ └ between an agent and its tasks (default true); sidebars
	-- narrower than 20 columns fall back to plain indentation
	tree_lines = true,

	-- light the path from an agent to the task running right now: "dash"
	-- (default; bright cells march down it), "pulse" (one bright cell with a
	-- trailing mid shade), "static" (dim→bright), or "off". Without
	-- truecolor it degrades to a single flat green.
	running_line = "dash",

	-- task rows shown per agent before the "… N older tasks" row (default 5;
	-- false shows every stored task)
	task_limit = 5,

	-- split the list into "needs you" / "working" / "idle & done" sections with
	-- a heading and a count (default true; needs a sidebar of 40+ columns)
	groups = true,

	-- the 2-column state rail down the left edge (default true; needs 56+)
	rail = true,

	-- the muted second line under every agent (model · tokens · cost · changes);
	-- fields can be turned off individually, and details_format(rec) replaces it
	details = { model = true, tokens = true, cost = true, changes = true },
	-- details_format = function(rec) return rec.meta and rec.meta.model or "" end,

	-- colours for the rail, the state column and the glyph of each state
	hl = {
		blocked = "DiagnosticWarn",
		working = "DiagnosticInfo",
		done = "DiagnosticOk",
		error = "DiagnosticError",
		idle = "Comment",
	},

	-- drop finished tasks older than this from the journal, in ms (default 24h);
	-- the newest task of every agent always stays. Saves merge with the journal,
	-- so a second Neovim quitting never erases tasks it did not record itself
	task_ttl = 24 * 3600 * 1000,

	-- turn snapshots for change review; `false` disables the feature entirely.
	-- Every sent question (and, with trigger_state, every working→done turn) records
	-- two git trees under the cache dir. keep = newest turns retained,
	-- ttl = max age in ms. Trees are immutable, so review always works offline.
	snapshots = { enabled = true, keep = 50, ttl = 7 * 24 * 3600 * 1000, trigger_state = true },

	-- how :AskAgentDiff renders: "auto" picks the best installed viewer
	-- (diffbandit → nvim.difftool → codediff → builtin). include_unsaved folds
	-- modified buffers into the end side, so an in-flight edit is reviewable too.
	review = { backend = "auto", include_unsaved = true },

	-- `:AskAgentDashboard` <CR> opens the agent in a float; readonly refuses input
	-- (tmux -r, the rex mirror drops stdin). width/height are fractions of the
	-- editor and cap a viewer that knows the agent's own grid (an agent bigger
	-- than the screen gets this share of it; 1 fills the screen). auto_view opens
	-- the mirror automatically when an agent becomes blocked and closes it when
	-- the agent leaves blocked; false only notifies, and you open it yourself.
	view = { readonly = false, width = 0.85, height = 0.75, auto_view = false },

	-- delivered questions, newest 200, with their anchors; `false` records nothing.
	-- path moves the journal; max_text caps one record (a huge paste is truncated).
	history = { enabled = true, keep = 200, max_text = 20000 },

	-- true also keeps the agent's final answer on the record (`o` in the dashboard,
	-- ask.answer()). Off by default: the ledger promises questions, not a transcript.
	-- pi quotes the task id back live; hooks can drop JSON into the results mailbox.
	results = false,

	-- prompt templates: global_path is the user file, project_file is looked up under
	-- the git root (or the nearest ancestor with .ask-agent) and may be committed.
	prompts = {
		global_path = vim.fn.stdpath("cache") .. "/ask-agent/prompts.json",
		project_file = ".ask-agent/prompts.json", -- relative to the project root
	},

	-- what the agent learns about the code you are looking at: how many lines of a
	-- dirty buffer travel with the question, and the caps on a visual selection
	context_lines = 20,
	max_selection = 200,
	max_selection_bytes = 8192,

	-- the <project-overview> digest that rides along with every question (see
	-- "What a question carries"); set `enabled = false` to send coordinates only
	project = { enabled = true, wait_ms = 1500, full = false, ttl = 300 },

	-- keep tasks and unread marks across restarts (default true);
	-- persist = { path = ".../journal.json", enabled = false } moves or disables it
	persist = true,

	-- companion deployment: pi extension + Claude hook go into existing agent dirs,
	-- idempotently and without clobbering user files; false disables the whole pass
	integrations = { enabled = true, auto_install = true, pi = true, claude = true },

	-- default backend id: "auto" picks the first available backend with a target
	default = "auto",

	-- extra backends declared inline (see Backends); they are registered at setup time
	extra = {},

	-- every glyph in the plugin: a flat key is an agent icon (backend or instance id),
	-- the `ui` group styles the interface. This block is the default, verbatim.
	icons = {
		pi = "π",
		claude = "✻",
		generic = "󰄠",
		fallback = "󰚩", -- unknown agents
		ui = {
			header = "󰚩", -- dashboard winbar / notification prefix
			state = {
				blocked = "⚠",
				done = "✓",
				error = "✗",
				working = "◐",
				idle = "●",
				unknown = "◌",
				gone = "○",
			},
			task = { queued = "◐", done = "✓", error = "✗" },
			tree = {
				collapsed = "▸",
				expanded = "▾",
				leaf = "·",
				vertical = "│",
				branch = "├",
				corner = "└",
				horizontal = "─",
			},
			spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
		},
	},

	-- brand colors, keyed like agent icons
	icon_colors = { claude = "#d97757" },

	-- instance names live here by default
	aliases = { file = vim.fn.stdpath("cache") .. "/ask-agent/aliases.json" },

	-- live-context RPC bridge; `false` disables it entirely
	bridge = { dir = vim.fn.stdpath("cache") .. "/pi-ctx" },
})
```

### Icons

Everything drawn by the plugin comes from `lua/ask_agent/icons.lua`: agent glyphs,
state marks (`⚠ ✓ ✗ ◐ ● ◌ ○`), task marks in the dashboard tree, the tree folds,
the busy spinner and the header. Override them in one place:

```lua
require("ask_agent").setup({
	icons = {
		claude = "", -- agent icon
		fallback = "", -- unknown agent
		ui = {
			header = "", -- dashboard / notifications
			state = { done = "" }, -- only the keys you want to change
			task = { queued = "…" },
			tree = { collapsed = "▸" },
			spinner = { "1", "2", "3" }, -- a frame list replaces the default entirely
		},
	},
	icon_colors = { claude = "#d97757" }, -- brand colors
})
```

`icons.all()` returns the active registry (glyphs + `ui`), and `icons.ui(group, key)`
/ `icons.spin(frame)` / `icons.header()` are the read accessors other plugins can use.
A top-level `spinner` setup option still wins over `icons.ui.spinner` (it exists so the
picker can share its own animation frames).

## Backends

A backend is a table; the contract lives in `lua/ask_agent/backends/init.lua`:

```lua
---@class ask_agent.Backend
---@field id string                unique id, e.g. "pi"
---@field label string             shown in prompts
---@field icon? string             glyph override
---@field targets fun(): table[]   live instances
---@field send fun(target: table, text: string): boolean, string?
---@field available? fun(): boolean, string?
---@field status? fun(): boolean, string?
```

Each target is one instance:

```lua
{
  id = "12345",            -- stable within its lifetime (pid, socket, tmux pane id…)
  label = "pid 12345",
  cwd = "/path/to/project",
  ts = 1730000000,         -- start time; used for ordering, alias staleness and colors
  sock = "/tmp/12345.sock",-- optional: where to deliver
  rex = { session = "dev", block = "b2" }, -- optional: which terminal pane it lives in
  icon = "",               -- optional: per-instance glyph
  avoid = "reply only shows up in its host UI", -- optional: warn before sending
}
```

### Porting it to another agent (5 minutes)

If the agent runs in a tmux pane, the bundled factory is all you need — no new
file, no plugin change:

```lua
local generic = require("ask_agent.backends.generic")

require("ask_agent").setup({
	extra = {
		generic.tmux({
			id = "claude",
			label = "Claude Code",
			-- which panes host it (command name, Lua pattern)
			panes = generic.tmux_panes_by_cmd("claude"),
			-- optional: a different key than Enter, e.g. "C-m" or "Escape"
			keys_after = "Enter",
			-- optional: how to know it is mid-turn (see below)
			busy = generic.state_file("~/.cache/ask-agent/claude", { field = "cwd" }),
		}),
	},
})
```

The factory already implements `targets()` (from the pane list), `send()` (tmux
`load-buffer` → `paste-buffer` → `keys_after`, so multi-line text never turns into
several Enters and nothing goes through shell quoting) and `probe()` (pane alive,
not dead, still running the agent). Everything else — picker, status dots, batch
queue, aliases, the map — comes from the core.

That covers: Claude Code, codex, opencode, gemini-cli, aider, or anything else
that reads typed input from a TTY. Agents that only accept a socket/HTTP call
(pi, its ACP cousins) need a module: return the table from the contract above and
register it with `setup({ extra = { mod } })` or
`require("ask_agent.backends").register(mod)`.

### Busy / idle, the one non-obvious part

tmux can tell you a pane exists but not whether the agent is thinking. Two ways,
both without touching the plugin:

1. **Agent-side hooks writing a marker file** (recommended, accurate):

   ```sh
   # ~/.cache/ask-agent/claude/_Users_me_proj.json  <- written by the hook
   {"busy": true}
   ```

   ```lua
   busy = generic.state_file("~/.cache/ask-agent/claude", { field = "cwd" })
   ```

   `generic.state_file(dir, opts)` resolves `<dir>/<slug(key)>.json`, treats
   missing/invalid markers as "unknown" (never blocks sending), and a marker older
   than `opts.ttl` (default one hour) as unknown too, so a crashed session cannot
   look busy forever. `generic.slug()` is the same escaping a shell hook can
   reproduce (`tr -c '[:alnum:]._-' '_'`).

   Claude Code is wired up already: `extensions/claude-ask-agent-state.sh` writes
   the marker. `setup()` links it to `~/.claude/ask-agent-state.sh` and idempotently
   merges these hooks into `~/.claude/settings.json` whenever `~/.claude` exists
   (a `.ask-agent.bak` is written before the first change, existing hooks are kept,
   user files are never overwritten):

   ```
   UserPromptSubmit -> sh ~/.claude/ask-agent-state.sh busy
   Stop             -> sh ~/.claude/ask-agent-state.sh idle
   SessionStart     -> sh ~/.claude/ask-agent-state.sh idle
   SessionEnd       -> sh ~/.claude/ask-agent-state.sh idle
   ```

   `integrations = { claude = false }` turns this off; `:AskAgentHealth` retries a
   missing install and reports conflicts. With the hook in place the picker shows
   `●` idle, a spinner while busy, and tells you the question will be queued. Same
   pattern works for any agent with lifecycle hooks (codex/opencode plugins): write
   `{"busy":true}` on submit, `{"busy":false}` on stop.

2. **Screen scraping** — match on the pane's visible text (`capture-pane`) for a
   spinner or an "esc to interrupt" hint and pass that as `busy`. Zero agent-side
   setup, but it breaks when the UI changes; that is why it is not built in.

Providing `busy` is entirely optional: without it every live target is shown as
idle and delivery goes straight to the pane, which is what the agent's own input
buffer is for.

The marker may carry more than a boolean — anything that speaks OSC 7501 can report
the same state the terminal would display, and `blocked`/`done` then behave exactly
like rex-reported ones (unread marks and notifications):

```json
{
  "state": "blocked",
  "kind": "permission",
  "msg": "run the test suite?"
}
```

```sh
# from inside the agent's wrapper, for any agent that can emit an OSC sequence
printf '\033]7501;state=blocked;kind=permission;msg=run%%20the%%20tests%%3F;app=codex\007'
```

Either form is picked up by `probe()` and overridden only by rex, which reports the
same data with full metadata.

### Non-tmux discovery

`generic.tmux_panes(match)` is the low-level version of the filter: it hands you
`{ id, command, cwd, title }` for every pane and takes a predicate, which is what
you want when the agent runs under a wrapper (`node`, `bun`, `python`) or you can
only tell panes apart by title. For zellij/wezterm/kitty or an embedded terminal,
write the panes function yourself — it only has to return
`{ { id=, label=, cwd=, <how to deliver>= } }`.

`tests/backends.lua` (run it from the repo root with
`nvim --headless --clean -l tests/backends.lua`) is the reference: a hand-written
backend, the generic factory with a stubbed tmux, hook-written busy markers, and
the pane helpers.

Bundled backends (registered by `setup()` unless overridden via `extra` or `default`):

- `pi` — reads `~/.cache/pi-agent/ask/<pid>.json` registrations written by the pi
  extension in [`extensions/nvim-context.ts`](extensions/nvim-context.ts), talks to the
  instance's unix socket. The extension rewrites that file every 30 seconds, and a
  live socket whose file is missing or unreadable is still listed (by pid) instead of
  dropping out of the picker.
- `generic` — the tmux factory above, plus `tmux_panes(match)`,
  `tmux_panes_by_cmd(pattern)` and `state_file(dir, opts)` for hook-written busy markers.
- `claude` — Claude Code in tmux (command or pane title), busy state read from the
  marker files its hooks write:

  ```lua
  require("ask_agent").setup({ extra = { require("ask_agent.backends.claude").new() } })
  ```

  `new()` takes `{ id, label, command (default "claude"), command_pattern, state_dir,
  field, ttl, keys_after }`. It is registered by default and shows up in every
  picker (no switching).
- `tmux_agents` — built-in discovery for `codex`, `opencode`, `gemini`, `aider` and
  `crush`: any tmux pane whose command or title matches is a target. Registered by
  default; no setup needed.
- `herdr` — the agents [herdr](https://herdr.dev) recognizes in its panes, with the
  state herdr already tracks (`idle`, `working`, `blocked`, `done`). Not registered
  by default, because an agent running under herdr is often visible through another
  backend too:

  ```lua
  require("ask_agent").setup({ extra = { require("ask_agent.backends.herdr") } })
  ```

  One `herdr agent list` per polling pass feeds every target and their `probe()`, so
  `blocked` costs nothing to detect; `send` goes through `herdr agent prompt`, and
  the viewer (`herdr agent attach`) and `J` (`herdr agent focus`) are built in —
  a target is `{ herdr = { agent = "<name>" } }` (a pane id works too). Restrict
  what shows up with `local h = require("ask_agent.backends.herdr"); h.filter =
  function(agent) return agent.workspace == "wV" end` before registering.

## The map picker

When a layout adapter says which terminal pane an agent lives in, `ask-agent.nvim` draws
your split layout as a small map and puts a letter in each pane that hosts an agent. Every
window of the session becomes a **tab** on that canvas: a one-row strip names them
(`1 dev  2 logs`), `1`–`9` switch the drawn window, the active tab is highlighted, and a dot
marks a tab that has a busy agent. Letters are assigned once over the whole candidate list and
never reassigned, so `c` is the same agent on every tab — switching a tab only changes which
cells are drawn. Digits never pick an agent: picking is always a letter, `<CR>` or a click.
The tab the picker opens on is always the window nvim itself lives in, even when that window
holds no agent — the map is a complete picture of the tab you are in, so panes without an agent
are drawn too, with the highlight resting inside the layout instead of on the strip. Agents in
other windows are one digit away; it is not remembered between opens. With one window
there is no strip and digits do nothing, so the map looks exactly as it did before. Zoom does
not collapse
the map: it always uses the full split tree, so an agent in a zoomed-away pane still gets a cell. Panes covered by a floating window are shown but never get the letter — the
label moves to a visible cell of that pane instead, so the map never paints over
whatever is floating on top. Agents that belong to no window of this session (another
session, another host) stay list-only, reachable with `<Tab>`.

Colors, icons and letters: each instance has a stable color derived from its `id:ts`,
used both in the map and in the list, plus its agent glyph. The letter is bold.
The map itself is compact (blocks touch) and centered on screen. The lines between panes
are drawn (`│` for a vertical split, `─` for a horizontal one), so the tab's split tree is
visible even where no agent sits; a floating pane gets a full box instead, because it
covers a boundary that is still there underneath.

Only the cell under the cursor is asked for a name: the selected pane shows its agent
name (the same name as in the list and the winbar) instead of the letter, shortened with
`…` when the visible part of the pane is narrow, and left as a plain letter when even
three columns do not fit. Every other cell keeps its one-character letter, so long names
never crowd the map or move its cells around.

The canvas is a quarter of the editor clamped to 12–32 columns and 3–9 rows, and it grows on
its own to fit a dense layout (three columns per split band, so a wide row of panes still gets
readable cells); a tab strip adds one row, so the layout keeps the rows it would have had. All
of it is configurable through `map` in `setup()`:

| key | default | meaning |
| --- | --- | --- |
| `width` / `height` | `0.25` / `0.20` | share of the editor |
| `min_width` / `max_width` | `12` / `32` | column clamp |
| `min_height` / `max_height` | `3` / `9` | row clamp |
| `name` | `true` | selected cell shows the name instead of the letter |
| `name_min` | `3` | fewest columns a shortened name may take, below it the letter stays |
| `name_over_badge` | `true` | drop the state badge when it is what squeezes the name |
| `fit` | `true` | grow the canvas to fit the layout instead of rounding panes into shared cells |

Pane edges are rounded to cells, not pane sizes: adjacent panes therefore share the exact same
boundary, so a 30/70 split never leaves a one-cell gap and proportions cannot drift as the
canvas shrinks. When that is still not enough — more bands than cells, or a pane whose visible
remainder is a single row and column — the first row says `clipped N` instead of letting those
agents disappear silently.

A `width`/`height` share that lands outside its clamp is pulled back inside, and a
`max_*` smaller than its `min_*` is ignored, so a hand-written `map` block cannot make
the canvas vanish.

No adapter is required. The map is the primary picker even for a single locatable
candidate; only when no candidate can be placed in the layout (or there is no
adapter) does it fall back to the list, where `<Tab>` goes back to the map.

## Layout adapters

Where does each agent live on screen? That is multiplexer-specific, so it is an adapter:

```lua
{
  id = "zellij",                                    -- unique id
  available = function() return true end,           -- ok, reason?
  window = function() return win, data end,         -- "the window nvim is in" (opaque)
  windows = function(data) return {                 -- optional: every window, as tabs
    { id = "w1", label = "dev", panes = { ... } },
  } end,
  panes = function(win) return {                    -- normalised 0..1 rects, y from the top,
    { id = "p1", rect = { 0, 0, 0.5, 1 }, kind = "tiled" },  -- later entries paint on top
  } end,
  match = function(target) return target.pane end,  -- which pane hosts this instance
  cursor = function() return "p1" end,              -- optional: where nvim is focused
}
```

Register it with `require("ask_agent").register_layout(adapter)` (or `setup({ layout = "zellij" })`
to pick the default). A backend then stamps the locator the adapter expects — for the
tmux adapter that is `target.layout = { pane = "%3" }`, for rex it is
`target.rex = { session = "dev", block = "b2" }`.

Two adapters ship with the plugin:

- `rex` (`lua/ask_agent/layouts/rex.lua`) — registers itself, reads
  `rex session inspect <session> --json`.
- tmux factory (`lua/ask_agent/layouts/generic.lua`):

```lua
require("ask_agent").register_layout(require("ask_agent.layouts.generic").tmux())
```

Don't see your multiplexer? Open an issue with its geometry command and the adapter is
usually a 30-line file.

## Instance names

`:AskAgentRename` (or `R` in the dashboard) names an instance; the name is used
in lists, the ask window title and the "sent" notification. Without a name the
directory basename is shown instead of `pid 123`, then the agent's title/label.

Names are stored in `<cache>/ask-agent/aliases.json` per instance (backend +
instance id, plus its start time when the backend provides one). A name belongs
to that running instance only: when the process exits its name, tasks and journal
entry are removed immediately, and a restarted agent starts unnamed. Names are
never inherited through a directory slot. Duplicate names are numbered
(`name ·1`, `name ·2`) so the list stays readable. That numbering covers the
whole panel, not just one directory: two unnamed agents in the same project both
fall back to the directory name, and an alias can collide with somebody else's
default, so a name claimed more than once is numbered in list order (it changes
only if those agents come and go). `:AskAgentRename!` clears the name.

## RPC bridge (live context for the agent)

`setup()` starts a Neovim RPC socket and writes a registration file, so an external
agent can ask Neovim what it is looking at *right now* — including unsaved buffers,
visual selection, LSP diagnostics and the quickfix list — instead of reading disk.

Call it one-shot, no client state needed:

```sh
nvim --server \
  'v:lua.require("ask_agent.bridge").handle("<base64(json)>")' <sock >--remote-expr
```

Requests: `state`, `buffer`, `diagnostics`, `quickfix`, `list`, `project`,
`agents` (`{state?}` filter), `ask` (`{text, backend?, target?}`), `task`
(`{key}`) and `status` — the last four make the
whole control plane reachable from a terminal agent, not just from your own Lua
config.
Every handler returns a JSON string; failures are `{"ok":false,"error":…}` and never
throw. Register your own actions from your config:

```lua
require("ask_agent.bridge").extend("project", function(req)
	return { ok = true, text = my_project_summary(req.root) }
end)
```

`project` has no implementation on purpose — it depends on the project tooling of the
host config.

For `pi`, `setup()` links [`extensions/nvim-context.ts`](extensions/nvim-context.ts) into
`~/.pi/agent/extensions/` when `~/.pi/agent` exists (idempotent; a user-owned file is
reported as a conflict and left untouched). Restart `pi` after the first install; the
extension writes the registration JSON (with protocol version `1`) and exposes the
`state`/`buffer`/`diagnostics`/`quickfix` tools to the agent. Disable with
`integrations = { pi = false }` or link it by hand if your pi dir lives elsewhere.

### MCP server

`bin/ask-agent-mcp` exposes the same plane as an MCP server, so a client that only
speaks MCP (Claude Desktop, another agent) gets tools without any Lua:

```json
{
  "mcpServers": {
    "ask-agent": {
      "command": "/path/to/ask-agent.nvim/bin/ask-agent-mcp"
    }
  }
}
```

Tools: `agents`, `ask`, `task`, `status` — the same actions as the
bridge, forwarded to the nvim instance working in the current directory (or
`$ASK_AGENT_SOCK`). It is python3 + `nvim` only; nothing to install.

## Confirming an agent (mirror its own prompt)

Everything else is one direction: you send a question, the agent works. When the
agent stops to ask *you* — "run this command?", "which file did you mean?" — the
confirmation belongs to the agent's own terminal UI. The plugin mirrors that
terminal into a float; you press the same keys there that you would in the
pane, and the agent receives the answer directly. There is no separate prompt
card, no answer file, and no key-to-answer translation to guess wrong.

A blocking prompt is detected as `blocked` (for `pi`, its `ui_prompt_start` /
`ui_prompt_end` events; for rex, OSC 7501; otherwise the terminal state or a
backend hook). The sidebar and statusline show it. `<CR>` in the dashboard opens
the terminal mirror — the agent stays in its own session/pane, the float is a
second display, and it closes itself when the agent leaves `blocked`. `q` /
`<C-q>` closes the float without answering.

`view.auto_view = true` opens the mirror by itself the moment an agent becomes
blocked, and closes it once the agent leaves `blocked`. Default is `false`: the
notification tells you who needs you, and you open the mirror yourself.

Guarantees worth relying on:

- **The agent's own UI decides** — the prompt, its options and its keys are the
  terminal's, never reconstructed from a message.
- **One mirror per agent** — opening again focuses the existing float.
- **No stale float** — the mirror closes when the agent exits or is no longer
  blocked (including an automatic mirror opened by `auto_view`).
- **Nothing injected** — the plugin never types an answer for you; closing the
  float is not an answer.

For `pi`, [`extensions/nvim-context.ts`](extensions/nvim-context.ts) still gates
destructive `bash` calls (`rm -rf`, `git reset --hard`, `sudo`, `curl … | sh`,
`DROP TABLE`, …) with pi's own TUI confirmation dialog. When it opens, pi writes
`waiting` to the registry, the agent shows as `blocked`, and you confirm in the
terminal mirror (opened with `<CR>` or automatically with `auto_view`).
`ASK_AGENT_PERM=off` turns the gate off; outside the TUI it fails open rather
than blocking work nobody can approve.

## API

```lua
local ask = require("ask_agent")

ask.setup(opts)
ask.ask(opts)                 -- ask ({ visual = true })
ask.batch_ask(opts)           -- queue instead of send ({ visual = true })
ask.batch_send(opts)          -- send queued ({ ids = "3,5-7" }; nil = all), route-aware
ask.batch_route(ids, opts)    -- route queued entries to an agent ({ clear = true } clears)
ask.batch_list()              -- list queued questions (send/route/jump/edit/delete)
ask.batch_clear() / ask.batch_count()
ask.send(text, opts)          -- send without the ask window ({ correlation = { plugin, key }, anchor = a })
                              -- pick = true asks which instance first (a sole one goes straight out)
ask.task(key)                 -- newest task handed to that agent
ask.agents(opts)              -- every instance, most urgent first ({ state, backend, correlation })
ask.on(event, fn)             -- "state" | "update" | "done" | "blocked" | "error"; returns unsubscribe
ask.wait(key, want, ms, cb)   -- cb(rec) once that instance reaches a state (cb(nil) on timeout)
ask.statusline(opts)          -- "⠹ 2 ⚠ 1 ? 1 ✓ 3"; empty when no agent is up
                              -- { animated = true, idle = false }
ask.dashboard(opts)           -- open the sidebar ({ pos = "right", width = 40 }; pos = "left" moves it)
ask.goto_anchor(a)            -- jump to a captured anchor (false + reason if gone)
ask.jump(target)              -- bring the agent's own window to the front (false + reason)
ask.register_jump(adapter)    -- { id, can(target), focus(target), priority? } — rex/tmux built in
ask.jumps()                   -- the registered jump adapters
ask.diff(opts)                -- review changes ({ id = turn, head = true, backend, cwd })
ask.snapshot(id)              -- start (nil) or close ("last", an id) a manual interval
ask.turns(cwd)                -- recorded turns, newest first ({ id, start, finish, ... })
ask.history(opts)             -- delivered questions, newest first ({ query, cwd, backend, limit })
ask.answer(task_id)           -- the agent's final answer to that task (results = true), or nil
ask.show_answer(task)         -- that question + answer in a float (dashboard `o`)
ask.prompts(cwd)              -- prompt templates visible from a directory
ask.prompt(name, opts)        -- ask with a template rendered against the anchor
ask.prompt_save(name, text, opts) / ask.prompt_remove(name, opts)
ask.use(id) / ask.current()   -- fallback backend for sends that name none (pickers use all)
ask.list() / ask.targets(id)  -- backends / instances
ask.list_impl(value)          -- read (nil) or set "auto" | "ui_menu" | "vim_ui" at runtime
ask.pin(id) / ask.pinned()    -- pin a target
ask.alias(target, name) / ask.alias_of(target)
ask.picker("map" | "list")
ask.layout(id)                -- active layout adapter (nil/"auto" = first usable)
ask.generic                   -- tmux backend factory; also
                              -- generic.tmux_panes(match), generic.tmux_panes_by_cmd(pat),
                              -- generic.state_file(dir, opts), generic.slug(s)
ask.register(mod)             -- register a backend at runtime
ask.register_layout(mod)      -- register a layout adapter at runtime
ask.view(target, opts)        -- show an agent in a viewer float ({ readonly, close_on_unblocked })
ask.register_view(mod)        -- register a viewer provider (rex/tmux/herdr built in)
ask.views()                   -- registered providers, highest priority first
```

## Agent status

`ask_agent.state` is the single truth about every instance: it polls the backends
every `state_interval` ms (default 2000), and the picker, the dashboard, the
statusline and other plugins all read from it, so they cannot disagree.

A source that knows the real thing wins: rex reports each block's
[OSC 7501](https://www.superlogical.com/rex/docs/build/program-status.md) program
status (`working` / `blocked` with `kind` / `done` / `error` metadata), which is
used when the target carries `rex = { session, block }`. Otherwise the backend's
probe decides (`busy` → working, else idle, no probe → unknown, `running = false`
→ gone).

`pi` reports one thing more. Its extension listens to pi's own
`ui_prompt_start` / `ui_prompt_end` events and writes
`waiting = { kind, title, since }` into the registry while a blocking `ctx.ui`
dialog is open — pi's picker, another extension's form, the project-trust prompt.
The probe turns that into `blocked`, because `busy` alone cannot tell "the agent
is asking which plan to take" from "a tool is running": both look identical from
the outside. `confirm` maps to `permission`, every other kind to `question`. An
idle `select`/`input` is assumed to be your own picker (`/model`, `/sessions`)
and is not announced.

When a turn ends while we know we sent something into it, the state
becomes `done` with `unread = true`; that survives later polls that only know
`idle`, until you acknowledge it.

States: `idle`, `working`, `blocked` (`kind` = `permission` / `question` /
`auth`), `done`, `error`, `unknown`, `gone`. `blocked` is reported on every
transition into it; `done` and `error` are throttled to one per 30 s per instance,
and a finished turn is not reported while its local terminal is the current
window. `done` and `blocked` stay in the dashboard and count in the statusline
until `a` (acknowledge) or `d` (dismiss) — the CLI stays the place where work is
accepted.

### What the statusline shows

`ask.statusline()` returns one plain-text chunk, most urgent first, with no
highlight groups — put it in `vim.o.statusline`, a lualine section or anything
else that takes a string:

```
⠹ 2 ⚠ 1 ? 1 ✓ 3 ✗ 1 ● 2
│   │   │   │   │   └ idle agents (only when nothing above is happening)
│   │   │   │   └ failed
│   │   │   └ finished turns you have not looked at yet
│   │   └ waiting for an answer to a question
│   └ waiting for your confirmation or credentials
└ working, spinner animated at `tick` ms
```

- The spinner only runs while something is working, and it only exists to make the
  statusline redraw (the frame is derived from the clock). Quiet means zero wakeups.
- `⚠` and `?` are separate because they ask different things of you: a yes/no versus
  an answer. A source that reports `blocked` without a `kind` counts as `⚠`.
- `✓` disappears when you acknowledge (`a`) or dismiss (`d`) the turn — it counts
  what you have not seen, not what finished.
- `●` is the fallback: it appears only when the other segments are empty, so an idle
  fleet of three reads `● 3` and nothing else. Pass `idle = false` to hide it,
  `idle = true` to keep it next to the others, `animated = false` for a static `◐`.

```lua
-- a lualine/statusline expression: evaluated on every draw, nothing else needed
{ function() return require("ask_agent").statusline() end }
```

If you compose the string once (`vim.o.statusline = ...` and rebuild it only when
something changes — the fast way, and what this plugin's docs assume elsewhere),
listen for `User AskAgentStatuslineTick`: it fires ~8 times a second while an agent
works, and only the spinner frame changes. Both hooks are cheap: the plugin's timer
stops as soon as nothing is working.

```lua
vim.api.nvim_create_autocmd("User", {
	pattern = "AskAgentStatuslineTick",
	callback = function()
		vim.o.statusline = build()
	end, -- or rebuild only the AI segment
})
```

Where an observation came from is kept as `rec.source` — `rex` (the agent reported
itself), `probe` (the backend's own hook/pane probe), or `heuristic` (nobody said
"done", the turn simply stopped looking busy; the sidebar labels those `inferred`).

A blocked agent is reported and confirmed in its own terminal UI: the sidebar and
statusline show `blocked` (with the agent's own message), `<CR>` opens a terminal
mirror float (and closes it when the agent leaves `blocked`), and
`view.auto_view = true` opens that mirror automatically and closes it once the
agent is unblocked. Permission prompts, choices and passwords are answered inside
that mirror — the plugin never guesses or injects an answer on your behalf.

Journal: the tasks and unread marks are written to
`stdpath("cache")/ask-agent/journal.json` (1 s debounce, tasks older than a week
dropped on load), so restarting Neovim does not lose who is waiting for you. Turn
it off with `persist = false`.

Events instead of polling: when a target lives in a rex block, the state layer
streams `rex events -s SESSION --json` and reacts to
`terminal.program_status_changed` / `_removed` within milliseconds; the 2 s poll
stays as the fallback for everything else.

```lua
local ask = require("ask_agent")

ask.agents({ state = "blocked" }) -- what needs me right now
ask.wait("pi:91841", "done", 600000, function(rec)
	if rec then
		print("done:", rec.msg)
	end
end)
ask.on("done", function(rec) -- or: react without polling
	local c = rec.dispatch and rec.dispatch.correlation
	if c and c.plugin == "todo2" then
		require("todo2").complete_by_key(c.key)
	end
end)
require("lua-line").add(ask.statusline)
```

Correlation is opaque: `ask.send(text, { correlation = { plugin, key } })`
stores it on the instance's record, `:AskAgent` and batch sends do not set one, and
`rec.dispatch = { text, ts, correlation, anchor, task_id }` is handed back with every event.

Pass `pick = true` when a plugin asks on the user's behalf and you do not want to
guess the instance: a sole candidate in the current project is sent to directly,
anything ambiguous opens the picker, and `on_sent(ok, err)` tells you what
happened (`err == "no target chosen"` when the picker was cancelled).

Every send is also appended to `rec.tasks` (newest first, last 20): `{ text, ts,
status = "running" | "done" | "error", correlation, anchor, task_id, turn_id,
has_answer }` — that is what the sidebar shows under each agent. `task_id` is the
opaque id the agent was sent with (so an answer can be attached), `turn_id` is the
snapshot turn the send opened (what `v` diffs), and `has_answer` is set when the
agent handed the answer back. Tasks finish when the instance reports `done` /
`error`, or when a turn ends after we sent something.

### Notification copy and the bell

Every state change that matters reaches `vim.notify` with copy you can rewrite:
`done`, `blocked` (plus its kinds `permission` / `question` / `auth`), `error`,
and `gone` (an agent disappeared while it still owed you something). `working`,
`idle` and `unknown` are silent on purpose — they are poll noise.

```lua
require("ask_agent").setup({
	notify = {
		done = "✅ {name} 完成{msg}",
		blocked = { text = "⏸ {name} 等你 ({kind}){msg}", sound = true },
		error = { text = "💥 {name} 失败{msg}", level = "ERROR", sound = true },
		gone = false, -- never report exits
	},
	notify_gap = 10000,
})
require("ask_agent.state").configure({ messages = { done = "…" } }) -- or at runtime
```

Placeholders: `{backend}`, `{name}` (the instance name), `{msg}` (already prefixed
with `": "`, or empty), `{state}`, `{kind}`, `{was}` (what a vanished agent was
doing — translate it with `was = { blocked = "在等你", working = "在干活" }` inside
the same `notify` table). `level` is a `vim.log.levels` key as a string (`"INFO"`, `"WARN"`,
`"ERROR"`, …). `sound = true` marks that state as one that may ring; it only
actually rings when `notify_sound = true` (the master switch), and it works
whether the plugin paints the message itself or a notification UI (nvim-notify,
noice, snacks) owns it. Notifications triggered by your own actions (renaming an
agent, pinning a target, cancelling a run, command errors) never ring.

Two details decide whether you actually *perceive* a notification, and both
default to the least intrusive setting:

- **Sound.** The plugin writes its own bell, so Neovim's default `belloff=all`
  does not silence it (`notify_belloff = true` restores the old behaviour). Most
  terminals are silent for a bell anyway, so `notify_sound_cmd` plays a real
  sound instead — on macOS `afplay /System/Library/Sounds/Glass.aiff` is one
  line of config. `notify_sound = true` allows agent state notifications to
  sound; each state's `sound = true` picks which ones. `opts.sound` on a single
  `notify.notify()` call overrides the default for direct callers. With several
  nvims open, the same agent still rings only once: the first instance to see
  the change claims the sound in the cache dir, and a restarted/remaining nvim
  takes the claim over (`notify_dedupe = false` rings per instance).
- **Visibility.** Without a notification plugin, a message is one line on the
  cmdline, which the next keystroke redraws away. `notify_popup = true` draws a
  card in the top-right corner that stays for `notify_popup_ms` — the same
  message, still recorded in `:messages`. Choose a recent notification from
  `:AskAgentNotify [query]` to read its full, untruncated text in a float
  (`y` copies it); history keeps the newest 200 notifications in memory.

Note that a turn you type straight into the agent's own terminal is not
announced: the plugin can only tell that a turn ended for the messages it
dispatched itself (or when the source reports `done` on its own, as rex does).

Throttling keeps bursts quiet: `done`, `error` and `gone` fire at most once per
`notify_gap` ms per agent, while a transition into `blocked` always fires. A
finished turn is not announced at all while its own terminal is the window you
are looking at.

## Dashboard

`:AskAgentDashboard` opens a sidebar on the right (40 columns; `:lua
require("ask_agent").dashboard({ pos = "left", width = 30 })` moves/resizes it).
It is a table, not a log: a rail down the left edge, a section per mood, and
columns that line up, so the answer to "does anything need me?" is one glance at
the top-left corner.

```
NEEDS YOU  1
▌ ▾ ⚠ reviewer (1)             perm                         2m
▌ │ └─ ⠹ run the test suite    sent      tests/a.lua:12     41s

WORKING  1
▌ ▾ ⠹ worker-2 (2)             busy                        12s
▌ │ ├─ ◐ add the retry path    queued    src/retry.lua:88
▌ │ └─ ⠹ port the parser       sent      parser/a.lua:41    12s

IDLE & DONE  2
▌ · ✓ worker-1                 done                         1m
▌ ▾ ● explorer                 idle                         3h
▌ │ └─ ✓ update the docs       done                        38s
```

Reading a row, left to right: the **rail** is the state colour of the agent it
belongs to (and the group above tells you why it is there), the **glyph** is the
state, the **name** is the agent (or the question it was asked), the **state
column** is the same thing in a word (`perm`, `ask`, `busy`, `sent`, `queued`,
`done`), and the right edge is the place the row is about (a task row) plus age —
or, for a finished task, how long the turn took. A finished agent's rows are drawn
dim: they are history, not a call to action.

Sections (`groups`) run most urgent first — "needs you", "working", "idle & done" —
each with a count, so a full sidebar scans top-down. `f` still narrows everything
to the first section. Below 40 columns the headings go away; below 56 the rail and
the anchor column go too, leaving name / state / age, which is what fits.

The cursor selects logical rows, not physical lines: `j`/`k` and the arrow keys
skip the metadata rows, blank lines and group headings, the cursor always snaps
to the agent's first row, and all rows of an agent share one block highlight. Redraws
restore the cursor by node identity instead of line number. The terminal cursor
itself is hidden while the sidebar is focused and your `guicursor` comes back as
soon as another window takes focus.

Every agent occupies three rows (the root row is omitted when the target has no
`cwd`): the first carries fold/state/name/age, the muted second row shows the
agent's root directory (`target.cwd`, `~` folded, prefixed by the
`icons.ui.folder` glyph), and the muted third row carries
`backend · model · tokens↑ tokens↓ · cost · live changes` from the backend's
`probe().meta` (pi writes model + session usage into its registry; deck
accumulates usage from its SSE `done` events), each part prefixed by its
`icons.ui.meta` glyph (backend, model, tokens, cost, changes), each field with
its own highlight group (`AskAgentMetaBackend`, `AskAgentMetaModel`,
`AskAgentMetaTokens`, `AskAgentMetaCost`, `AskAgentMetaChanges`; all
overridable). Metadata fields
that do not fit are dropped in order (changes, then tokens, then the backend
name while keeping its icon); fields a backend does not provide fall back to
`backend` (and a blocked message), and every row keeps mapping to the same
agent for jumps and folds.

Tasks hang off their agent with `│ ├ └` connectors (`tree_lines`) and the rail
`▌` keeps the agent → tasks block continuous. The path from an agent down to the
task it is running right now is green and animated as a marching dashed line: one
bright cell every three, shifted down one step per spinner frame (`running_line =
"dash"`). `"pulse"` sends a single bright cell with a trailing mid shade instead,
`"static"` keeps a dim→bright gradient, and `"off"` draws plain tree lines.
Sidebars narrower than 20 columns drop the connectors and keep plain indentation.

The winbar counts what wants you (`⚠2 ✓1 ◐3`) and the sidebar grows once on open
(up to 48 columns) when a row would be truncated; narrow sidebars drop the anchor
column, then the backend column, before they cut the message. The sort order is
blocked/error, done, working, idle (also in the `?` help). Colours come from the
diagnostic palette (`hl`); the glyph of every state is the same one the statusline
uses, so the sidebar and the statusline speak the same language.

A long task list shows the newest `task_limit` (5) rows and collapses the rest into
`… N older tasks  ⏎ show` (`<CR>` on that row expands it; folding the agent with
`<Tab>` resets the slice). Finished tasks older than `task_ttl` (24h) leave the
journal on the next save, and loading a journal drops them too — the newest task
per agent is always kept. A turn that another tool dispatched
([todo2](https://github.com/huayue5201/todo2), a plugin)
carries its key on the row, dim in brackets: `[t42]`, so several sources can share
one agent and still be told apart; `:AskAgentHistory` shows the same as `todo2 t42`
in the record line.

Agent glyphs: `●` idle, spinner working, `⚠` blocked, `✓` done, `✗` error, `◌`
unknown. Tasks: spinner running, `◐` queued, `✓` done, `✗` failed. An agent that
exits does not linger: the panel drops it as soon as two consecutive polls agree
it is gone (one missed probe is not an exit), and the `WARN` already said why.
`<CR>` probes once more before opening, so a dead agent answers `… has exited`
instead of flashing a float that closes itself again.

| Key | On an agent | On a task |
| --- | --- | --- |
| `<CR>` | show it in a viewer float (a blocked agent opens its confirmation mirror, which closes when unblocked) | jump to the anchor of a task another tool dispatched; open the agent for a turn of your own |
| `J` | jump out to the agent's own window (rex/tmux) | jump out to its agent's window |
| `s` / `S` | send / flush every queued question routed to it | |
| `a` / `d` | acknowledge / dismiss the agent | delete the queued task |
| `C` | cancel its running turn (backends that can, e.g. `deck`) | |
| `R` | rename (empty restores the directory name) | |
| `v` | review the whole worktree vs HEAD | review the turn behind that task |
| `o` | show the newest task's question + answer | show the question and what the agent said back (`results = true`) |
| `y` | copy the name | copy the task text |
| `f` | only agents that need you (blocked / error / unread done) — toggle | |
| `<Tab>` / `za` | fold the agent's tasks | |
| `?` | key help (a float; `q` closes it) | |
| `r` / `q` | poll now / close | |

Every one of them is renameable, and `false` takes it off the buffer entirely:

```lua
require("ask_agent").setup({
	keys = {
		rename = "R", -- names: open, jump, send, send_queue, ack, dismiss,
		answer = false, -- rename, diff, answer, copy, filter, fold, refresh,
		fold = { "<Tab>", "za" }, -- close, help
	},
})
```

The defaults follow vim conventions on purpose: `n`/`N` stay free (next match),
`r` refreshes, `y` yanks, `d` deletes a queued task / dismisses an agent, `v` views a diff, `R` renames,
`J` jumps out to the agent's window.

Row layout: fold marker, state glyph, name (padded to the longest name) with the task
count, then the message; a task that has a code anchor shows it as `file.lua:42`
flushed right (that is exactly what `<CR>` jumps to), then the age, and the
backend appears on the
right too when more than one backend is running. A jump into another project — a
file outside this tab's working directory and outside its repository — opens in a
tab of its own, that tab taking the anchor's working directory, so it never
replaces what you were looking at.

An anchor taken inside a diff is not an anchor to a project file, and is treated as
such. A viewer's own buffer (`codediff://…`, `fugitive://…`, this plugin's
`ask-agent-diff://…`) has no path at all — it travels as a name, so the agent is
never handed a path that only looks real, and jumping to it answers "this anchor
lives in a codediff:// buffer, which has no file to open". A file inside a tree
extracted for `v` *is* readable, but it is a copy of the project at that revision: the
anchor keeps the copy as its path (that is the text the question is about) and the
message tells the agent to read it and not edit it; jumping resolves the recorded
relative path back to the project's own file, and says so when the project no longer
has one. Tree connectors are colored by
`AskAgentTree` (links to `Comment`); the running path uses the `AskAgentRun*`
groups so both can be restyled from a colorscheme. Rows are truncated to the window
width, narrow windows included, and re-flow when the sidebar is resized. The buffer
updates itself from state and queue events (no polling of its own; the spinner is the
only timer, and it only runs while a turn is actually in progress) and keeps your
cursor where it was.

### Viewing an agent

`<CR>` on an agent in the sidebar opens a float showing that agent — the same
session, the same process, not a copy. The float is a terminal attached to the
host's own second-display command, so the agent keeps running where it was and
closing the float only detaches.

Which terminal or multiplexer shows an agent is user-specific, so the sidebar knows
a provider contract — rex, tmux and herdr ship built in:

```lua
require("ask_agent").register_view({
	id = "herdr",
	priority = 10, -- higher wins when several providers match
	can = function(target)
		return target.herdr ~= nil
	end,
	cmd = function(target, opts)
		return { cmd = { "herdr", "agent", "attach", target.herdr.id } }
	end,
})
```

`cmd` returns `{ cmd, env, width, height, note }` (everything but `cmd` optional;
`env` removes inherited variables, `note` is a one-line hint shown on the float).
A target matches the first provider (by `priority`) whose `can(target)` returns
true: `target.rex = { session, block }`, `target.pane`, and `target.herdr = { agent }` (a pane id works too)
are what the built-ins look for.

The float opens in terminal mode, exactly like `:terminal`: open it and type.
The float only adds these keys, and its footer always shows them:

| key | mode | what it does |
| --- | --- | --- |
| `<C-q>` | normal + terminal | close the float (the agent keeps running) |
| `q` | normal | same as `<C-q>` |
| `i` | normal | start typing into the agent (writable viewers only) |

`<Esc>` is deliberately not mapped: it belongs to the agent, where it means
"interrupt". Use `<C-q>` to leave (or `<C-\><C-n>` then `q` to copy text
first). The title shows `agent · provider · state` and drops the less important
parts when the float is narrow; the footer shows the keys plus `read only`,
the provider's `note`, and `clipped WxH→WxH` when the agent's grid does not fit
the screen.

Set `view.readonly = true` when you only want to watch: tmux gets `-r`, the rex
mirror ignores stdin, and herdr keeps only its non-takeover display.

One agent has one float: opening the same agent again focuses the open float
instead of stacking another. The float is also tied to the agent: when the
state layer reports it gone, or the host client exits (the rex block closed, the
program in it exited, tmux/herdr detached), the float closes itself — a viewer
never stays behind as a picture of a dead process. For the rex mirror, a block
whose shell outlives the agent (`Ctrl-C` in the float) counts as gone too.

The float is clipped, never wrapped, when the agent's terminal is larger than
the screen: the top of a taller grid is cropped and long lines are cut at the
right, so no agent line can reflow inside the float. The footer reports the
crop. The rex mirror mostly avoids it: it reads the grid and its owner from
`com.superlogical.terminal.size`, and while no client owns the block it resizes
the block to the float instead of cropping (`g:ask_agent_rex_fit = false` leaves
the grid alone). An owned block keeps the owner's size — that is the Rex window
somebody is looking at — and the mirror crops.

`rex` is invoked through a resolved path, not the bare name: its CLI ships inside
the app bundle and is on `$PATH` only in a shell Rex itself started, so a Neovim
launched elsewhere (herdr, tmux, an IDE terminal) would otherwise claim "rex is
not installed" while the app runs fine. Resolution order is `vim.g.ask_agent_rex`,
`$ASK_AGENT_REX`, `$PATH`, then the newest bundle under `~/Library/Application
Support/com.superlogical.rex/RexServer/Versions/*/Rex Server.app/Contents/MacOS/
rex`; `:checkhealth ask_agent` prints the path in use. A viewer provider that cannot run
is skipped rather than fatal, so an agent visible through two hosts (started in a
rex block, now running under herdr) keeps a working float.

tmux is attached with `-f ignore-size` and the float is sized to the session's
own grid (window rows plus the status line), so viewing an agent never reflows
the panes somebody else is looking at. Limits worth knowing: this is a second
client, not a mirror, so a full-screen TUI may still repaint when the float is
clamped to a smaller screen than the session; a multiplexer can be configured
(`destroy-unattached`) to end a session when its last client leaves.

Rex has no attach at all, so that viewer is a mirror: `bin/rex-view.py` asks rex
for the block's screen (the visible rows only, not scrollback) as VT text,
repaints whole frames, and forwards what you type with
`com.superlogical.terminal.write`. Frames rather than a spliced byte stream, so
the picture stays right even if the float and the block disagree about size. The
grid comes from `com.superlogical.terminal.size` and the program from `.process`,
both methods on the block and both asked for over the same control connection as
the frames — the helper spawns no `rex` process of its own.
Repaints are driven by the block's data connection (`rex.data.terminal.v1`): new
output paints immediately (at most every 20 ms), an idle block costs nothing, and
a keypress echoes in ~25 ms instead of waiting for a poll tick. The helper still
repaints once a second as a safety net, and polls the block's process to exit
(closing the float) when the block closes, when its program exits, or when the
agent exited but the block's shell survived.

**Scrollback is the terminal's job.** The float is a preview of the agent, not a
reimplementation of its pane: whatever the terminal layer already gives is used
as-is, and whatever it does not give is absent rather than faked. In tmux that
means `attach-session` is a real client, so scrollback, search and copy are
tmux's own (`prefix + [`), unchanged. Under herdr, `herdr agent attach` is
rendered by herdr, so history is herdr's (`herdr pane read --source
recent|recent-unwrapped`) and the float adds nothing on top. Rex has neither, so
its mirror shows the one screen it is handed. Deliberately not done: scrollback
emulation inside the float, forwarding scroll keys to the agent, scraping history
into a scratch buffer — a mirror that pretends to have history is worse than one
that admits it does not, because the picture silently stops at the top. One limit
no viewer escapes: while a full-screen TUI owns the alternate screen the terminal
records no scrollback, so pi or claude in full-screen mode show one screen in
every case, tmux included; asking the agent to scroll its own transcript is the
only way back, and that is the agent's input, not this float.

### Jumping out to the agent

A float is a second display; sometimes you want the original window. `J` in the
sidebar brings the terminal app or multiplexer that owns the agent to the front,
through a jump adapter — the same contract idea one level down:

```lua
require("ask_agent").register_jump({
	id = "kitty",
	priority = 10, -- higher wins when several adapters match
	can = function(target)
		return target.kitty ~= nil
	end,
	focus = function(target)
		vim.system({ "kitty", "@", "focus-window", "--match", target.kitty })
	end,
})
```

rex (`target.rex`), herdr (`target.herdr`, via `herdr agent focus`) and tmux
(`target.pane`) ship built in. The first matching
adapter (highest `priority`) handles the jump. The rex adapter runs three steps,
because a Rex app shows one session and one window (tab) at a time: `rex block
inspect` finds the block's `window_id`, `rex window focus <window> -s <session>`
switches tabs, `rex block focus <block> -s <session>` puts the cursor in the
pane, and finally `rex do session.select session_id=...` (the app-side action;
`REX_CLIENT` picks the app when set, otherwise the connected Rex app is used)
makes the session visible. Failures become warnings.

`ask.jump(target)` does the same from Lua, and `ask.jumps()` lists the adapters.

## Batch questions

When a question comes up while browsing, `:AskAgentBatch` (called from visual
mode it includes the selection) queues it instead of sending: the text goes
nowhere yet, and the source line gets a `»` sign plus the question as end-of-line
virtual text (`[n]` = queue position). Move on, queue more. `:AskAgentBatchSend`
sends every entry as its own message — each keeps the anchor captured when it was
queued — and `:AskAgentBatchSend 3,5-7` sends only those entries.

Entries can be routed to different agents: choose `route to an agent` in
`:AskAgentBatchList` (or call `ask.batch_route("3")` / `ask.batch_route(nil, { clear = true })`).
A target of any backend can be picked and the marker is tagged `[3→claude]` in
that instance's color. A batch send then groups by route — routed entries go to
their own agent, the unrouted rest shares one picker — so one queue can be split
across several running agents. Entries follow buffer edits through their
extmarks, and `:AskAgentBatchList` sends/routes/jumps/edits/deletes them.
Deletes and clears are undoable with `ask.batch_undo()` (in-memory, last 20
operations).

## Change review

`:AskAgentDiff` answers "what did the agent change?" with evidence instead of a
heuristic. At a turn boundary the plugin writes the worktree as a git tree — a temp
copy of `.git/index`, `git add -A`, `git write-tree`, so your real index and refs are
never touched, and nothing is staged or committed. When the turn ends it captures the
second tree. The review is then literally `git diff <start> <finish>`: an immutable
interval anyone can re-run, no transcript parsing, no agent cooperation.

What the plugin can honestly bracket:

| What | When | Limits |
| --- | --- | --- |
| Whole worktree vs `HEAD` | `:AskAgentDiff head`, no turn needed | uncommitted changes from before are included |
| One sent question | tree before the send, tree when the turn ends | your own edits inside the window are indistinguishable |
| Any turn, typed straight into the agent | state layer's `working → done` (`trigger_state`) | needs an agent whose state the backend can see |
| One tool call | — | needs the agent to report it; out of scope |

`blocked` does not close a turn (the agent is waiting, not finished), and a second
question sent to the same agent while a turn is open widens the same window instead of
starting a new one.

**Viewers** are adapters; the plugin never implements a diff engine:

| Backend | Used when | Notes |
| --- | --- | --- |
| [`diffbandit`](https://github.com/CoreyKaylor/diffbandit.nvim) | installed | folder diff with its full rendering; unsaved buffers included |
| [`nvim.difftool`](https://neovim.io/doc/user/difftool.html) | Neovim 0.12+ | zero install (`:packadd nvim.difftool`), rename detection |
| [`codediff`](https://github.com/esmuellert/codediff.nvim) | installed | trees are wrapped in ref-less commits, since it expects revisions |
| `builtin` | always | one `filetype=diff` buffer + quickfix of changed files; no dependencies |

Set `review.backend` to pin one, or pass `{ backend = ... }` per call. With
`include_unsaved = true` (default) modified buffers are written into a throwaway copy of
the end tree, so a review shows what is actually in the editor — never what was last
saved. The builtin backend renders committed-to-disk bytes only, since it diffs trees.

Snapshots live in `stdpath("cache")/ask-agent/snapshots.json` (newest 50, 7 days by
default). `ask.snapshot()` brackets an interval by hand (start, then
`ask.snapshot("last")` to close) for work that never passed through the plugin;
`:AskAgentDiff <id>` reviews any stored turn, and `:AskAgentDiff` with no argument
reviews the newest one. `ask.turns()` lists what is available.

### While it is still working

The review above is retrospective. The same two trees answer the other question — "what
is it doing right now" — while the turn is open: `changes.lua` re-snapshots the
worktree every few seconds, diffs it against the turn's start tree, and puts the answer
where you already look.

- the agent's dashboard row carries `3f +124 −31` (files, lines added, lines removed);
- open buffers get one sign per hunk, placed from `git diff -U0` — a 400-line rewrite is
  four marks, not 400;
- `require("ask_agent.changes").statusline()` is a plain string for your statusline.

Sweeps run on the libuv loop, one at a time, never with `:wait()`; a sweep that finishes
after a newer one started is dropped, so the view can never go backwards. A buffer with
unsaved changes gets **no** signs at all — its line numbers no longer match the
worktree, and a wrong mark is worse than a missing one (the numbers on the row stay
correct). Signs come back on `:write`, and on opening a file the next sweep has not
reached yet.

```lua
require("ask_agent").setup({
  changes = { interval = 3000, signs = true, sign_limit = 300 }, -- or changes = false
})
```

`:AskAgentChanges [on|off|refresh]` toggles the signs or sweeps immediately. Nothing is
written, staged, or committed; the baseline is the turn boundary `:AskAgentDiff` will
show afterwards, so the row and the review can never disagree.


## Question history and prompts

Both features share one rule: the question the agent sees is `text + anchor`, so both
work by assembling that payload before the send — never by reading the agent back.

**History** (`:AskAgentHistory [query]`) is written on the send path, after the backend
accepted the text, so it never claims a delivery that failed. Each record keeps the
text, the anchor (`path:line`, selection, cwd), the backend and the instance label.
Actions on a record: re-ask (prefills the ask window with the same text and takes a
fresh anchor), copy, jump to the code, delete. Records survive restarts; `jump` falls
back to opening the file by path when the original buffer is gone.

```lua
ask.history({ query = "rename", limit = 10 }) -- newest first, filter by cwd/backend too
ask.answer(task_id) -- the agent's final answer to that task, or nil
ask.show_answer(task) -- question + answer in a float (the dashboard's `o`)
```

**Answers** are opt-in (`results = true`, off by default) because they change the
promise: the ledger starts keeping what the agent said. The answer is never
parsed out of a transcript — the agent itself hands it back, keyed by the task id
it was sent with (`{"text": ..., "task_id": ...}` on the socket):

- **pi**, immediately: the nvim-context extension quotes the id back over the nvim
  bridge (`action=result`) when a run ends, and the last assistant text of that run
  becomes the answer. Works for messages sent while pi was busy too: each queued
  message gets its own run, and a run only claims tasks sent before it started, so
  an answer is never attached to the wrong question.
- **hooks / scripts**, by mail: write `{"task_id": "...", "text": "..."}` (or,
  without an id, `{"cwd": "/repo", "question": "...", "text": "..."}`) into
  `stdpath("cache")/ask-agent/results/`; the older
  `$XDG_CACHE_HOME/ask-agent/results/` is still read, so a hook installed before
  this existed keeps working. Files are imported when the dashboard opens, on
  `o`, and when an agent reports done; a file that cannot be delivered is left in
  place rather than deleted (a week later it is dropped, so a Stop hook cannot
  fill the directory forever).
  Without a task id the answer goes to the task whose question text appears in
  `question` (the last user message the hook saw), falling back to the newest
  task of the agent in that `cwd` — that is what keeps two agents in one
  directory from stealing each other's answers.
  `extensions/claude-ask-agent-state.sh done` does this from a Claude Code Stop
  hook (it prefers the hook's `last_assistant_message`, falls back to the last
  assistant entry in `transcript_path`, and quotes the transcript's last user
  message as `question` for attribution).

The answer is capped like the question (`history.max_text`), lives on the same
record, and is dropped with it when history is pruned. With `results` off, `o`
says there is no answer and nothing is stored — `.json` mail in the results
directory just sits there.

**Prompts** are JSON files with `{ version = 1, prompts = [{ name, text, desc }] }`:

- global: `stdpath("cache")/ask-agent/prompts.json`
- project: `<root>/.ask-agent/prompts.json` — a project prompt overrides a global one
  with the same name, and `:AskAgentPromptSave!` writes there so it can be committed.

Placeholders are replaced against the anchor captured for that ask (unknown ones are
left verbatim so typos show up):

| Placeholder | Value |
| --- | --- |
| `{{file}}` | anchor path (`src/a.lua`) |
| `{{line}}`, `{{col}}` | anchor position |
| `{{filetype}}` | buffer filetype |
| `{{cwd}}` | anchor cwd |
| `{{selection}}` | visual lines, joined with newlines (empty without a selection) |
| `{{diagnostics}}` | diagnostics attached to the anchor buffer |
| `{{modified}}` | `unsaved` when the buffer had unsaved changes |

`:AskAgentPromptSave <name>` opens an input prefilled with the selection (or the
current line); `:AskAgentPrompt <name>` renders it immediately, and with no name opens
a picker offering use / copy / edit / delete. In Lua: `ask.prompt(name)`,
`ask.prompt_save(name, text, { project = true })`, `ask.prompt_remove(name)`.

## Health

`:AskAgentHealth` retries missing companion installs and opens `:checkhealth ask_agent`,
which reports the active backends and their instances, companion status (pi extension /
Claude hook: `ok`, `installed`, `conflict`, `missing`, `not_detected`), pi extension
protocol compatibility, usable layout adapters, the detected `vim.ui.select`
implementation, and where aliases and the bridge registry live.

## Companion deployment

- **pi extension**: symlinked to `~/.pi/agent/extensions/nvim-context.ts` when that
  directory exists. The registry entry carries `protocol = 1`; older extensions without
  the field stay compatible, newer protocol versions trigger a health warning.
- **Claude Code hook**: symlinked to `~/.claude/ask-agent-state.sh` and its four hooks
  merged into `~/.claude/settings.json` when `~/.claude` exists (backup:
  `settings.json.ask-agent.bak`, existing hooks preserved, invalid JSON untouched).
- **No agent dir, no writes**: machines without pi/Claude are left alone.
- **Opt out**: `setup({ integrations = false })`, or per component
  `integrations = { pi = false, claude = false }`; `auto_install = false` reports
  missing files without creating them.

## Development

```sh
sh tests/run.sh  # every headless test, one PASS/FAIL line each
stylua --check . # formatting
```

`tests/run.sh` is what CI runs (`.github/workflows/ci.yml`): each test is a
standalone Lua file executed with `nvim --headless --clean -l`, so a failure names
the file and the assertion. Tests never touch your cache or home: `XDG_CACHE_HOME`,
`HOME` and `TMUX_TMPDIR` point at throwaway temp dirs (and `TMUX` is unset), so setup's
companion deployment and tmux discovery cannot see the developer's real environment.
(It did not always: a send in `tests/pick.lua` wrote the real
`<cache>/ask-agent/history.json`.)

## Contributing

Issues and PRs are welcome. Before sending a patch:

```sh
sh tests/run.sh  # must stay green
stylua --check . # the repo's style (stylua.toml)
```

Two rules reviewers will ask about: nothing in the plugin touches a mapping by
default (commands only), and anything that shortens user-visible text goes
through `lua/ask_agent/text.lua`, which counts display cells so a cut never
lands inside a CJK character or a wide glyph.

## License

MIT — see [LICENSE](LICENSE).
