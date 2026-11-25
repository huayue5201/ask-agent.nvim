#!/usr/bin/env python3
"""Mirror a Rex terminal block inside a plain terminal (and type into it).

Rex has no attach command, so this is a mirror rather than a second client: it
reads the block's screen as VT text and repaints it, and it forwards whatever you
type with `com.superlogical.terminal.write`.

Splicing the live byte stream straight into the terminal would be one emulation
instead of two, but the stream is addressed to the block's own grid, and rex only
lets the block's *owner* (the native window) pick that size: `terminal.resize`
"applies at once if the caller owns the block or no client does, and otherwise
when the caller becomes the owner", and the data connection's first frame is a
binary Ghostty snapshot rather than something a plain terminal can be fed. So the
stream drives the repaint (it is a dirty flag), the screen comes from
`terminal.format`, and only the lines that actually changed are rewritten — a
full clear/redraw every 20ms flashed and cost the whole screen per frame.

`terminal.size` reports that grid together with the client whose size it follows,
which is what lets the mirror take the viewer's size instead of cropping: with no
owner, `terminal.resize` applies immediately, so the mirror can fit; with an owner
(the native window, mid-drag) it leaves the grid alone and crops.

Frames are driven by the block's data connection (`rex.data.terminal.v1`), not by
a timer: when output arrives the mirror repaints right away (at most once every
MIN_FRAME_GAP), and an idle block costs nothing. A slow heartbeat still repaints
a couple of times a second, in case an event was missed.

The mirror also watches the block: when the block disappears, or the program
that owned it exits (the block will close), the helper exits, which closes the
viewer float instead of leaving a frozen picture behind.

Only Python's standard library is used.
"""

import argparse
import base64
import hashlib
import json
import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import termios
import time
import tty
import unicodedata
import urllib.parse

# The rex CLI: REX_BIN wins (the plugin resolves it — the app bundle's CLI is not
# on $PATH for a Neovim started outside Rex), then whatever $PATH offers.
REX = os.environ.get("REX_BIN") or "rex"

# A grid smaller than this is not worth resizing the block to.
MIN_GRID = (10, 3)

# Frames are painted at most this often, and at least this often when idle.
MIN_FRAME_GAP = 0.02
IDLE_REPAINT = 1.0
ALIVE_EVERY = 1.0

# A block's foreground turning into one of these means the agent is gone but the
# block's shell is still around (the block only closes when the shell exits).
SHELLS = {
    "sh",
    "bash",
    "zsh",
    "fish",
    "dash",
    "ksh",
    "mksh",
    "tcsh",
    "csh",
    "nu",
    "elvish",
    "pwsh",
    "login",
}


def rex_server():
    """unix socket path from REX_SERVER, else `rex server status --json`."""
    env = os.environ.get("REX_SERVER", "")
    if env.startswith("unix://"):
        return urllib.parse.unquote(env[len("unix://") :])
    out = subprocess.run(
        [REX, "server", "status", "--json"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        timeout=5,
    )
    data = json.loads(out.stdout or b"{}")
    endpoint = data.get("endpoint", "")
    if endpoint.startswith("unix://"):
        return urllib.parse.unquote(endpoint[len("unix://") :])
    raise SystemExit("cannot find the Rex server socket")


class WS:
    """Minimal RFC 6455 client over a stream socket (no extensions)."""

    def __init__(self, path, subprotocol):
        self.buf = b""
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(rex_server())
        self.sock.settimeout(None)
        key = base64.b64encode(os.urandom(16)).decode()
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: localhost\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n"
            f"Sec-WebSocket-Protocol: {subprotocol}\r\n\r\n"
        )
        self.sock.sendall(req.encode())
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise SystemExit("websocket handshake closed")
            buf += chunk
        head, self.buf = buf.split(b"\r\n\r\n", 1)
        lines = head.decode(errors="replace").split("\r\n")
        if " 101 " not in lines[0] + " ":
            raise SystemExit("websocket handshake failed: " + lines[0])
        headers = {}
        for line in lines[1:]:
            name, _, value = line.partition(":")
            headers[name.strip().lower()] = value.strip()
        expected = base64.b64encode(
            hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        ).decode()
        if headers.get("sec-websocket-accept") != expected:
            raise SystemExit("websocket handshake: bad accept key")

    def _recv(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(max(4096, n - len(self.buf)))
            if not chunk:
                raise EOFError
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def send(self, opcode, payload):
        header = bytes([0x80 | opcode])
        n = len(payload)
        if n < 126:
            header += bytes([0x80 | n])
        elif n < 65536:
            header += bytes([0x80 | 126]) + struct.pack(">H", n)
        else:
            header += bytes([0x80 | 127]) + struct.pack(">Q", n)
        mask = os.urandom(4)
        self.sock.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def recv(self):
        """-> (opcode, payload); answers pings itself."""
        while True:
            b1, b2 = self._recv(2)
            opcode = b1 & 0x0F
            masked = b2 & 0x80
            n = b2 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._recv(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._recv(8))[0]
            mask = self._recv(4) if masked else None
            payload = self._recv(n) if n else b""
            if mask:
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
            if opcode == 0x9:  # ping
                self.send(0xA, payload)
                continue
            if opcode == 0xA:  # pong
                continue
            return opcode, payload


def cell_width(ch):
    if unicodedata.combining(ch):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


def crop_line(line, cols):
    """Cut a VT line at `cols` printable cells, keeping escape sequences intact.

    Without this, a block wider than the float wraps inside the terminal and
    every TUI line turns into two broken ones.
    """
    out = []
    width = 0
    i = 0
    n = len(line)
    cut = False
    while i < n:
        ch = line[i]
        if ch == "\x1b":
            j = i + 1
            if j < n and line[j] == "[":
                # CSI: parameters, then a final byte in @..~
                j += 1
                while j < n and not ("@" <= line[j] <= "~"):
                    j += 1
                j += 1
            elif j < n and line[j] in "]P_^":
                # OSC/DCS/APC/PM: ends with BEL or ST
                j += 1
                while j < n:
                    if line[j] == "\x07":
                        j += 1
                        break
                    if line[j] == "\x1b" and j + 1 < n and line[j + 1] == "\\":
                        j += 2
                        break
                    j += 1
            else:
                j += 1
            out.append(line[i:j])
            i = j
            continue
        w = cell_width(ch)
        if width + w > cols:
            cut = True
            break
        out.append(ch)
        width += w
        i += 1
    text = "".join(out)
    if cut:
        text += "\x1b[0m"
    return text


def screen(lines, rows, cols):
    """The visible screen: the last `rows` lines, each cropped to `cols` cells.

    `format` returns the screen plus scrollback; a mirror must show the screen
    only, or the top of the frame scrolls away every repaint.
    """
    body = [ln for ln in lines.split("\r\n")]
    while body and body[-1] == "":
        body.pop()
    if rows and len(body) > rows:
        body = body[-rows:]
    return [crop_line(ln, cols) for ln in body]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--session", required=True)
    ap.add_argument("--block", required=True)
    ap.add_argument("--readonly", action="store_true")
    ap.add_argument("--no-fit", action="store_true", help="never resize the block to the viewer's grid")
    ap.add_argument("--interval", type=float, default=0.08)
    args = ap.parse_args()

    ctl = WS("/api/control", "rex.control.v1")
    ctl.send(
        1,
        json.dumps(
            {
                "type": "hello",
                "api_revision": 10,
                "client": {"kind": "cli", "name": "ask-agent.nvim", "version": "view"},
            }
        ).encode(),
    )
    while True:
        op, payload = ctl.recv()
        if op not in (1, 0):
            continue
        msg = json.loads(payload)
        if msg.get("type") == "welcome":
            break

    seq = 0

    def call(method, body):
        nonlocal seq
        seq += 1
        req_id = str(seq)
        ctl.send(1, json.dumps({"type": "request", "id": req_id, "method": method, "payload": body}).encode())
        while True:
            op, payload = ctl.recv()
            if op not in (1, 0):
                continue
            msg = json.loads(payload)
            if msg.get("type") != "response" or msg.get("id") != req_id:
                continue
            if "error" in msg:
                err = msg["error"]
                return None, f"{err.get('code', 'error')}: {err.get('message', '')}"
            return msg.get("payload"), None

    _, err = call("session.attach", {"session_id": args.session})
    if err:
        raise SystemExit("session.attach: " + err)

    block_args = {"session_id": args.session, "block_id": args.block}

    def block_call(method, extra=None):
        """A `com.superlogical.terminal.*` method, over the control connection."""
        return call(method, dict(block_args, args=extra or {}))

    def block_size():
        """The block's grid, and the client whose size the grid follows.

        `terminal.size` is a method on the block itself, so this needs no
        subprocess. The owner is what decides whether the mirror may pick the
        size: see fit_grid().
        """
        payload, berr = block_call("com.superlogical.terminal.size")
        if berr or not payload:
            return None, berr or "no answer"
        cols = payload.get("columns")
        rows = payload.get("rows")
        if not isinstance(cols, int) or not isinstance(rows, int):
            return None, "bad size"
        return (cols, rows), (payload.get("owner") or None)

    size, _owner = block_size()
    if size:
        block_cols, block_rows = size
    else:
        # the viewer still works with a guessed grid; cropping just cannot help
        block_cols, block_rows = shutil.get_terminal_size((80, 24))

    def tty_size():
        try:
            ts = shutil.get_terminal_size((block_cols, block_rows))
            return ts.columns, ts.lines
        except OSError:
            return block_cols, block_rows

    def fit_grid():
        """Give the block the viewer's grid, when nobody else relies on it.

        `terminal.resize` applies at once when the caller owns the block or no
        client does; otherwise it is only remembered until the caller becomes the
        owner. With no owner there is no native window depending on the current
        grid, so the mirror can match the float and stop cropping. An owned block
        keeps its owner's size and the mirror crops instead — resizing then would
        fight the window the user is looking at.
        """
        nonlocal block_cols, block_rows
        cols, rows = tty_size()
        if (cols, rows) == (block_cols, block_rows):
            return
        if block_cols <= cols and block_rows <= rows:
            return  # the whole grid already fits: no reason to change it
        if cols < MIN_GRID[0] or rows < MIN_GRID[1]:
            return
        size_now, owner = block_size()
        if owner or not size_now:
            return
        _, ferr = block_call("com.superlogical.terminal.resize", {"columns": cols, "rows": rows})
        if ferr:
            return
        block_cols, block_rows = cols, rows

    def write(data):
        if not data:
            return
        text = data.decode("utf-8", "replace")
        _, werr = call(
            "com.superlogical.terminal.write",
            {"session_id": args.session, "block_id": args.block, "args": {"data": text}},
        )
        if werr:
            print("[ask-agent rex view] write: " + werr, file=sys.stderr, flush=True)

    # The data connection only says "there is new output": what gets painted is
    # still a whole frame, so the picture survives the float and the block
    # disagreeing about size. Without it (older server, unknown protocol) the
    # mirror falls back to polling every --interval seconds.
    live = None
    ticket, terr = call(
        "data.connect",
        {
            "session_id": args.session,
            "block_id": args.block,
            "data_ref_id": "terminal",
            "subprotocol": "rex.data.terminal.v1",
        },
    )
    if terr or not ticket:
        log("live updates off (%s); polling every %.2fs" % (terr or "no ticket", args.interval))
    else:
        try:
            live = WS("/api/data", "rex.data.terminal.v1")
            live.sock.settimeout(5)
            raw = ticket["ticket"]
            live.send(2, b"\x01" + base64.urlsafe_b64decode(raw + "=" * (-len(raw) % 4)))
            op, hello = live.recv()  # the snapshot follows as binary frames
            live.sock.settimeout(None)
            live.buf = b""
            if not hello:
                log("live updates: empty hello")
        except (EOFError, OSError, KeyError, ValueError) as exc:
            log("live updates off (%s); polling every %.2fs" % (exc or "rejected", args.interval))
            live = None

    out = sys.stdout.buffer
    painted = None
    shown = []  # what the terminal currently holds, line by line

    def draw(body):
        """Repaint only the lines that changed.

        A full clear + redraw of every line every 20ms flashes on fast output and
        costs the whole screen per frame; the picture is the same either way, so
        diff against what is already on screen and move the cursor per line.
        """
        nonlocal shown
        frame = []
        if not shown:
            frame.append(b"\x1b[H\x1b[J")
        for i, line in enumerate(body):
            if i < len(shown) and shown[i] == line:
                continue
            frame.append(b"\x1b[%d;1H" % (i + 1))
            frame.append(line.encode("utf-8", "replace"))
            frame.append(b"\x1b[K")
        if len(shown) > len(body):
            frame.append(b"\x1b[%d;1H\x1b[J" % (len(body) + 1))
        shown = body
        if not frame:
            return  # nothing moved: leave the screen and the cursor alone
        # leave the cursor on the last line, where a terminal would show it
        frame.append(b"\x1b[%d;1H\x1b[?25h" % max(1, len(body)))
        out.write(b"".join(frame))
        out.flush()

    def paint():
        nonlocal painted, block_cols, block_rows
        payload, perr = call(
            "com.superlogical.terminal.format",
            {"session_id": args.session, "block_id": args.block, "args": {"format": "vt"}},
        )
        if perr:
            return perr
        if not payload:
            return None
        content = payload.get("content") or ""
        if content == painted:
            return None
        painted = content
        # never paint a line wider/taller than the pty: the terminal would wrap it
        cols, rows = tty_size()
        cols = min(cols, block_cols)
        rows = min(rows, block_rows)
        draw(screen(content, rows, cols))
        return None

    def gone():
        """Why the viewer should close, or None. Keeps a dead block from hanging."""
        nonlocal initial_fg
        payload, perr = block_call("com.superlogical.terminal.process")
        if perr:
            return "the block is gone"
        payload = payload or {}
        last_exit = payload.get("last_exit")
        if last_exit:
            code = last_exit.get("exit_code")
            return "the program in the block exited (exit %s)" % code
        fg = payload.get("foreground") or {}
        name = (fg.get("name") or "").lstrip("-")
        if initial_fg is None:
            initial_fg = name
        elif initial_fg not in SHELLS and name in SHELLS:
            # The agent exited but the block's shell survived: the mirror would
            # sit there showing a prompt nobody asked for. This is exactly what
            # `Ctrl-C` in the viewer does, so close the viewer with it.
            return "the agent exited — the block is back to a shell"
        if block_size()[0] is None:
            return "the block is gone"
        return None

    if not args.no_fit:
        fit_grid()
    paint()

    initial_fg = None  # foreground command when the viewer opened

    stdin = sys.stdin.fileno()
    interactive = not args.readonly and os.isatty(stdin)
    if interactive:
        saved = termios.tcgetattr(stdin)
        tty.setraw(stdin)

    def farewell(reason):
        out.write(("\r\n\x1b[0m[ask-agent] %s — closing the viewer\r\n" % reason).encode())
        out.flush()

    dirty = True  # the first frame
    painted_at = 0.0
    next_alive = time.monotonic() + ALIVE_EVERY
    try:
        while True:
            now = time.monotonic()
            # Wake up for whichever comes first: a due paint, the health check,
            # or the fallback poll.
            wake = min(
                next_alive,
                painted_at + (args.interval if live is None else IDLE_REPAINT),
            )
            if dirty:
                wake = min(wake, painted_at + MIN_FRAME_GAP)
            fds = [stdin] + ([live.sock] if live else [])
            if live and len(live.buf) >= 2:
                wake = now  # a frame is already buffered
            timeout = max(0.0, wake - now)
            ready, _, _ = select.select(fds, [], [], timeout)
            if stdin in ready:
                chunk = os.read(stdin, 4096)
                if not chunk:
                    break
                if interactive:
                    write(chunk)
                    dirty = True  # show the echo without waiting for rex to answer
            if live and live.sock in ready:
                try:
                    op, _payload = live.recv()
                except (EOFError, OSError) as exc:
                    log("live updates lost (%s); polling every %.2fs" % (exc or "closed", args.interval))
                    live = None
                else:
                    if op == 0x8:  # close
                        live = None
                    elif op in (0x0, 0x1, 0x2):
                        dirty = True
            now = time.monotonic()
            if not dirty and now >= painted_at + (args.interval if live is None else IDLE_REPAINT):
                dirty = True
            if dirty and now - painted_at >= MIN_FRAME_GAP:
                err = paint()
                painted_at = time.monotonic()
                dirty = False
                if err:
                    farewell("the block is gone")
                    break
            if time.monotonic() >= next_alive:
                reason = gone()
                if reason:
                    farewell(reason)
                    break
                fresh, _owner = block_size()
                if fresh:
                    block_cols, block_rows = fresh
                if not args.no_fit:
                    fit_grid()
                next_alive = time.monotonic() + ALIVE_EVERY
    finally:
        if interactive:
            termios.tcsetattr(stdin, termios.TCSADRAIN, saved)


if __name__ == "__main__":
    try:
        main()
    except (BrokenPipeError, KeyboardInterrupt, EOFError):
        pass
    except SystemExit as e:
        if e.code not in (0, None):
            print("[ask-agent rex view] " + str(e), file=sys.stderr, flush=True)
            sys.exit(1)
