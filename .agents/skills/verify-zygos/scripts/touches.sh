#!/usr/bin/env bash
# Usage: touches.sh [path...]     (no paths: reads changed paths from `git diff --name-only HEAD` plus untracked files)
# Prints, for each changed path, the feature ids in features/index.md whose Touches cover it: an exact file entry, or a
# folder entry (ending in /) that is a prefix of the path. A path no feature covers prints "<path>: none" (outside this
# app, or a gap in the index). Exit 0 always.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
INDEX="$HERE/../features/index.md"
cd "$(git rev-parse --show-toplevel)"
if [ $# -gt 0 ]; then paths=("$@")
else
  paths=()
  while IFS= read -r p; do [ -n "$p" ] && paths+=("$p"); done < <( { git diff --name-only HEAD; git ls-files --others --exclude-standard; } | sort -u)
fi
[ ${#paths[@]} -gt 0 ] || { echo "no changed paths"; exit 0; }
for p in "${paths[@]}"; do
  hits=$(awk -v p="$p" '
    /^- [a-z0-9-]+: / {
      id=$2; sub(/:$/, "", id)
      t=$0; sub(/.*Touches: /, "", t); sub(/\. Status: .*/, "", t)
      n=split(t, a, ", ")
      for (i=1; i<=n; i++) {
        e=a[i]
        if (e == p || (substr(e, length(e)) == "/" && index(p, e) == 1)) { printf "%s ", id; break }
      }
    }' "$INDEX")
  echo "$p: ${hits:-none}"
done
exit 0
