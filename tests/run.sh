#!/bin/sh
# Run every headless test. CI and humans use the same entry point:
#   sh tests/run.sh
set -u
cd "$(dirname "$0")/.." || exit 1

# Tests must never touch the real cache. Several of them call ask.setup() and send a
# question, and a send writes the question ledger: the suite used to overwrite
# ~/.cache/nvim/ask-agent/history.json (the user's actual history) with fixtures.
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
XDG_CACHE_HOME="$cache"
export XDG_CACHE_HOME
# setup() auto-deploys companion files into existing agent dirs and probes tmux:
# isolate HOME (no ~/.pi or ~/.claude) and the tmux socket dir so tests never touch
# the developer's real environment or pick up their live panes.
mkdir -p "$cache/home" "$cache/tmux"
HOME="$cache/home"
export HOME
TMUX_TMPDIR="$cache/tmux"
export TMUX_TMPDIR
unset TMUX

fail=0
for test in tests/*.lua; do
	name=$(basename "$test" .lua)
	out=$(nvim --headless --clean -l "$test" 2>&1)
	if printf '%s\n' "$out" | grep -q "OK$"; then
		echo "PASS $name"
	else
		echo "FAIL $name"
		printf '%s\n' "$out" | tail -20
		fail=1
	fi
done

# The pi extension is TypeScript: bundle it (esbuild from the local cache, no network) and
# run it against a stub pi host. A handler that throws takes the user's whole pi process
# down, and neither tsc nor esbuild can see an undefined identifier, so we actually run it.
if command -v node >/dev/null 2>&1 && npx --no-install esbuild --version >/dev/null 2>&1; then
	if npx --no-install esbuild extensions/nvim-context.ts --bundle --format=esm --platform=node \
		--alias:typebox=./tests/stub-typebox.ts --outfile="$cache/nvim-context.mjs" \
		--log-level=warning >/dev/null 2>&1; then
		out=$(EXT_BUNDLE="$cache/nvim-context.mjs" node tests/extension.mjs 2>&1)
		code=$?
		if [ "$code" -eq 0 ] && printf '%s\n' "$out" | grep -q "EXTENSION OK"; then
			echo "PASS extension"
		else
			echo "FAIL extension"
			printf '%s\n' "$out" | tail -20
			fail=1
		fi
	else
		echo "SKIP extension (bundle failed)"
	fi
else
	echo "SKIP extension (no node/npx esbuild)"
fi

# The MCP server is python3; skip it when python3 is not installed
if command -v python3 >/dev/null 2>&1; then
	out=$(python3 tests/mcp.py 2>&1)
	if printf '%s\n' "$out" | grep -q "OK$"; then
		echo "PASS mcp"
	else
		echo "FAIL mcp"
		printf '%s\n' "$out" | tail -20
		fail=1
	fi
fi
exit $fail
