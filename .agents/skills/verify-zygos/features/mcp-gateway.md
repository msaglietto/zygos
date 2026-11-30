# mcp-gateway

## What it is

`zygos mcp-gateway` is an MCP server over stdio (newline-delimited JSON-RPC 2.0) that exposes the tessera vault tools to an MCP client. It needs `ZYGOS_VAULT_ROOT` and exits on stdin EOF.

## Entry points

- An MCP client spawns `zygos mcp-gateway` with `ZYGOS_VAULT_ROOT` in its env and talks JSON-RPC on stdin and stdout.
- Methods: `initialize`, `tools/list`, `tools/call` (9 `tessera_*` tools); notifications get no reply.
- Started without `ZYGOS_VAULT_ROOT`: refusal.

## Steps

### Stdio session against a scratch vault

1. `V=.agents/skills/verify-zygos/scripts; $V/run-dir.sh || $V/run-init.sh` → the open run, or a new one.
2. Write the request file:
   ```bash
   V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); mkdir -p "$T/scratch/vault"; printf '%s\n' \
     '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}' \
     '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
     '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
     '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"tessera_project_status","arguments":{}}}' \
     '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"no_such_tool"}}' \
     '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"tessera_capture","arguments":{}}}' \
     '{nope' \
     '{"jsonrpc":"2.0","id":6,"method":"resources/list"}' \
     '{"jsonrpc":"2.0","method":"no/such/method"}' > "$T/scratch/mcp-in.jsonl"
   ```
   → no output.
3. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); $V/ev.sh mcp env ZYGOS_VAULT_ROOT="$T/scratch/vault" ./zig-out/bin/zygos mcp-gateway < "$T/scratch/mcp-in.jsonl"` → `exit=0` (stdin EOF ends it).
4. `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); cut -c1-160 "$E/mcp.out"` → exactly 7 lines, in order:
   - `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"zygos-mcp-gateway","version":"0.1.0"}}}`
   - `{"jsonrpc":"2.0","id":2,"result":{"tools":[...` (9 tools)
   - `{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"{\"projects\":[]}"}],"isError":false}}`
   - `{"jsonrpc":"2.0","id":4,"error":{"code":-32602,"message":"unknown tool"}}`
   - `{"jsonrpc":"2.0","id":5,"error":{"code":-32000,"message":"function_not_found"}}` (`tessera_capture` is listed but not backed in the gateway)
   - `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}`
   - `{"jsonrpc":"2.0","id":6,"error":{"code":-32601,"message":"method not found"}}`

   The notification and the id-less unknown method get no line.

### No vault

1. `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); $V/ev.sh mcp-novault env -u ZYGOS_VAULT_ROOT ./zig-out/bin/zygos mcp-gateway < /dev/null; cat "$E/mcp-novault.err"` → `exit=2`, `mcp-gateway: ZYGOS_VAULT_ROOT is required`.

## Proof

- `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); cat "$E/mcp.exit"; wc -l < "$E/mcp.out"; grep -o '"name":"tessera_[a-z_]*"' "$E/mcp.out" | sort -u | wc -l; grep -c '"text":"{\\"projects\\":\[\]}"' "$E/mcp.out"` → `0`, `7`, `9`, `1`.
- Second view of the data: `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); ls -A "$T/scratch/vault"` → empty: the read-only tools wrote nothing to the vault.
- Can fail (a record of the failing-case check, not a step to run): the no-vault run gives exit `2` and an empty `mcp-novault.out`, so the `7` and `9` checks fail on it (checked 2026-11-27).

## Watch out

- Every request line needs a trailing `\n`; a last line without one is never read.
- Stdout carries only JSON-RPC; logs and the refusal go to stderr.
- Never point `ZYGOS_VAULT_ROOT` at a real vault. `tessera_session_close` and `tessera_checkpoint` write to it; stay on read-only tools unless the vault is scratch.
- The full read-back (a mission's auto-logged `SESSIONS.md` entry through `tessera_project_status`) is `./test/e2e/m4/run.sh`, which builds with Zig 0.16.
