#!/usr/bin/env bash
# Usage: zig-path.sh
# Prints the path of a Zig 0.16.x binary: ZYGOS_ZIG if set, else `zig` on PATH if it is 0.16,
# else ~/.local/zig/zig-*-0.16.0/zig. Exit 1 (message on stderr) if none is 0.16.
set -u
for c in "${ZYGOS_ZIG:-}" "$(command -v zig 2>/dev/null || true)" "$HOME"/.local/zig/zig-*-0.16.0/zig; do
  [ -n "$c" ] && [ -x "$c" ] || continue
  case "$("$c" version 2>/dev/null)" in
    0.16.*) echo "$c"; exit 0 ;;
  esac
done
echo "no Zig 0.16.x found (checked ZYGOS_ZIG, zig on PATH, ~/.local/zig/zig-*-0.16.0/zig); see verify-zygos SKILL.md Start" >&2
exit 1
