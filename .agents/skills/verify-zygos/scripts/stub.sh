#!/usr/bin/env bash
# Usage: stub.sh [default|dedup|raw]
# Starts a FRESH localhost SSE provider stub for one mission (the stub answers in script order, so a second mission
# on the same stub fails). Stops the stub this run started before, if any. Variants of test/e2e/m45/stub.js:
#   default  the shipped script: executor runs `echo hello > greeting.txt`, then `ls -la /usr/bin`
#   dedup    both executor commands become `git status`
#   raw      both become `git status`; the second carries "raw":true
# Writes the run's fixtures into <run>/scratch: providers.toml (two openai_compatible entries pointing at the stub),
# zygos.zon (all four roles routed to the stub), brief.md. Records <run>/scratch/stub.pid and stub.port.
# Prints "STUB port=<p> pid=<n> variant=<v>". Exit 1 if no run is open, a patch did not apply, or the stub did not start.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"
T=$("$HERE/run-dir.sh")
S="$T/scratch"
V="${1:-default}"
command -v node >/dev/null || { echo "FAIL node is not on PATH (the stub is a node script)" >&2; exit 1; }

if [ -s "$S/stub.pid" ]; then
  pid=$(cat "$S/stub.pid")
  if ps -p "$pid" -o comm= 2>/dev/null | grep -q node; then kill "$pid" 2>/dev/null || true; fi
fi
rm -f "$S/stub.pid" "$S/stub.port"

SRC=test/e2e/m45/stub.js
case "$V" in
  default) cp "$SRC" "$S/stub.js" ;;
  dedup) sed -e 's|echo hello > greeting.txt|git status|' -e 's|ls -la /usr/bin"}|git status"}|' "$SRC" > "$S/stub.js" ;;
  raw) sed -e 's|echo hello > greeting.txt|git status|' -e 's|ls -la /usr/bin"}|git status","raw":true}|' "$SRC" > "$S/stub.js" ;;
  *) echo "unknown variant '$V' (default|dedup|raw)" >&2; exit 1 ;;
esac
# The first mission uses the first 7 scripted responses. Check the patch landed there.
first=$(sed -n "/tool('t-greet'/p;/tool('t-count'/p" "$S/stub.js")
case "$V" in
  default) want_a='echo hello > greeting.txt'; want_b='ls -la /usr/bin"}' ;;
  dedup) want_a="'{\"command\":\"git status\"}'"; want_b="t-count', 'bash', '{\"command\":\"git status\"}'" ;;
  raw) want_a="'{\"command\":\"git status\"}'"; want_b='"git status","raw":true}' ;;
esac
printf '%s' "$first" | grep -qF -- "$want_a" && printf '%s' "$first" | grep -qF -- "$want_b" \
  || { echo "FAIL stub variant '$V' did not apply to the first mission's tool calls; test/e2e/m45/stub.js changed:" >&2; echo "$first" >&2; exit 1; }

node "$S/stub.js" > "$S/stub.port" 2> "$S/stub.err" &
echo $! > "$S/stub.pid"
for _ in $(seq 1 50); do [ -s "$S/stub.port" ] && break; sleep 0.1; done
PORT=$(cat "$S/stub.port")
[ -n "$PORT" ] || { echo "FAIL stub did not print a port; see $S/stub.err" >&2; exit 1; }

cat > "$S/providers.toml" <<EOF
[[providers]]
name     = "Stub One"
type     = "openai_compatible"
key      = "stub-key"
endpoint = "http://127.0.0.1:$PORT/v1"
model    = "stub-model-a"
max_tokens = 1024

[[providers]]
name     = "Stub Two"
type     = "openai_compatible"
key      = "stub-key"
endpoint = "http://127.0.0.1:$PORT/v1"
model    = "stub-model-b"
max_tokens = 1024
EOF

cat > "$S/zygos.zon" <<'EOF'
.{
    .default = .{
        .{ .provider_function = "zygos::providers::stub-one", .model = "stub-model-a" },
    },
    .routes = .{
        .{ .step_id = "product-owner", .attempts = .{
            .{ .provider_function = "zygos::providers::stub-one", .model = "stub-model-a" },
        } },
        .{ .step_id = "planner", .attempts = .{
            .{ .provider_function = "zygos::providers::stub-two", .model = "stub-model-b" },
        } },
        .{ .step_id = "executor", .attempts = .{
            .{ .provider_function = "zygos::providers::stub-two", .model = "stub-model-b" },
        } },
        .{ .step_id = "verifier", .attempts = .{
            .{ .provider_function = "zygos::providers::stub-one", .model = "stub-model-a" },
        } },
    },
}
EOF

cat > "$S/brief.md" <<'EOF'
---
mission: verify-zygos
budget:
  max_tokens: 100000
gates:
  external_actions: human
---

# Mission: verify zygos

## Objective

Ship the gizmo: write a greeting file and count to 500 in the workspace.

## Success criteria

| # | Criterion | Verified by |
|---|-----------|-------------|
| C1 | greeting.txt exists with "hello" | `cat greeting.txt` |

## Non-goals

- Anything beyond the two scripted tasks.
EOF

echo "STUB port=$PORT pid=$(cat "$S/stub.pid") variant=$V"
