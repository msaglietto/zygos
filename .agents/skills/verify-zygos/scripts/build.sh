#!/usr/bin/env bash
# Usage: build.sh
# Builds zig-out/bin/zygos with Zig 0.16.x (found by zig-path.sh). `zig build --fetch` needs the
# network once per machine (websocket.zig, pinned in build.zig.zon); later runs use the cache.
# Exit 0 on success, 1 if no Zig 0.16 or the build fails.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"
Z=$("$HERE/zig-path.sh")
"$Z" build --fetch
"$Z" build
echo "OK built $ROOT/zig-out/bin/zygos with zig $("$Z" version)"
