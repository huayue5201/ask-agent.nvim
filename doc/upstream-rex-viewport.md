# Upstream: multi-client viewing gaps in Rex

Draft of a report for the Rex authors (no `rex feedback` command exists). Versions at
the time of writing: `rex 0.0.1793645657-gd018d2`, `api revision 10`. Re-checked
against `rex 0.1.0-preview.23` (commit `c67cc2d`, 2026-11-23): see the status section
at the end, which is what is left to report.

**Title:** Multi-client viewing: no viewport, no writable stream, no input arbitration

Hi — I maintain a Neovim plugin (`ask-agent.nvim`) that shows an agent running in a Rex
block inside a Neovim floating window. Because Rex has no attach, that window is a text
mirror: it calls `com.superlogical.terminal.format` and forwards keys with
`com.superlogical.terminal.write`. It works, but three things are missing at the server
level and can't be fixed correctly on the client. Filing them together because they
share a cause.

First, to be clear about what I'm *not* asking for: I don't think clients should decide
grid size. `terminal.resize` being a request is right. The gaps are observability and
the shape of the stream.

## 1. A non-owner client can't declare a size, or learn that it is clipped

`terminal.resize` "applies at once if the caller owns the block or no client does, and
otherwise when the caller becomes the owner". So taking a size means taking ownership
away from the client the user is actually looking at.

What the API does give now is `com.superlogical.terminal.size`: the live grid, the
client that owns it, and `desired` — "the last size each client requested, the owner's
included, newest first". That is enough for a second viewer to announce itself and to
work out that it is showing a crop, so the original ask (a `viewport` method that never
changes ownership, plus a `clipped` verdict) is down to one flag: a viewer still has to
find its own `client_id` in `desired` and compare it with `columns`/`rows` by hand.

Suggested: add `clipped: bool` to `size`, computed server-side from the caller's own
`desired` row, or the `viewport` / `grid` pair as originally described. The server has
all the facts — attached clients, owners, viewports — and is the only party that can
arbitrate without thrash (two clients resizing each other is a repaint loop).

## 2. The data stream can't be consumed by a third-party terminal

`data.connect` with `rex.data.terminal.v1` opens with a binary Ghostty snapshot, so
nothing but a Ghostty-based renderer can read it. Combined with the addressed-grid issue
above, that forces every external frontend into screen-scraping: pull a full-screen
serialization of the visible grid, diff it locally, repaint. At ≤20 ms per frame on a
200x60 grid that's ~12k cells of VT text per frame, plus two emulations of the same
output.

Either of these would fix it:

- a documented plain-text subprotocol (e.g. `rex.data.terminal.vt.v1`) carrying the same
  VT text `format` produces, so a stream is at least consumable; or
- incrementality in `format` itself: `terminal.format {since: <seq>}` returning only
  changed rows/cells plus the new seq. That alone would cut the cost by an order of
  magnitude for sparse output and would make a mirror a reasonable citizen.

## 3. Writes have no owner, so two interactive viewers interleave

`terminal.write` / `block.event` accept input from any client, with no notion of "who is
typing". With one viewer that's fine. With two — say the Rex pane and my float, or two
floats — keystrokes interleave and cursor state is shared, which is not something a
client can arbitrate (I can only enforce "one of my own windows is writable", which
doesn't cover input from the Rex app).

Options, in increasing scope: report other clients' writes as an event so a viewer can
render them as "remote typing"; a write lease (`terminal.input_lease {take|release}`)
checked on write; or keep writes owner-only and give non-owners an explicit opt-in path.

## 4. Minor: scrollback isn't addressable

`format` returns screen plus scrollback in one shot, with no offset/limit, so a viewer
that wants to page history must re-fetch everything (or `blob_read` the whole thing).
Ranges (`first_line`/`limit`) or a scrollback seq would make this usable.

---

Happy to test any of these against the plugin — it's a real second consumer, which is
probably useful for you.

## Status after checking 0.1.0-preview.23

Checked 2026-11-26 against `rex 0.1.0-preview.23`, commit `c67cc2d`, api revision 10.
Methods and events read with `rex api list` / `rex api describe` and exercised against a
throwaway session.

1. **Partly fixed.** `size` now returns `{columns, rows, cell_width_px,
   cell_height_px, owner, desired[]}`; ownership is explicit (`session.own_block` /
   `session.disown_block`, `client.list`, `client.inspect`) and `size_changed` reports
   changes. `resize` still has the old contract, so nothing here changes ownership for
   you. Still open: no `clipped` flag and no `viewport` method — a viewer correlates its
   own `desired` entry with the live grid itself. Measured: with `owner: null`, a
   `resize` from another client applies at once and is recorded in `desired`; with an
   owner attached, the grid stayed at the owner's size while a 60x20 viewer ran.
2. **Not fixed.** The only subprotocols are `rex.data.terminal.v1` (binary Ghostty
   snapshot) and `rex.data.bytes.v1`, which belongs to `upload_begin` / `download_begin`
   file transfer, not terminal output. `format` has no `since`; `max_bytes` and
   `blob_read(offset, max_bytes)` still chunk by bytes. So a third-party frontend still
   cannot consume the stream.
3. **Not fixed.** `write` is unchanged and still has no lease, no owner gate and no
   event for input from another client.
4. **Not fixed.** `format` has no `first_line` / `limit`; `blob_read` addresses bytes
   only.

What the plugin does with what exists: the mirror reads `size`, and while `owner` is
null it resizes the block to the float instead of cropping (nothing else is relying on
that grid); an owned block keeps its owner's size and the mirror crops. `size` and
`process` are called as methods on the same control connection — no `rex` subprocess.
