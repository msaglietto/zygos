#!/usr/bin/env bash
# Usage: ws-git.sh <name>
# Makes <run>/scratch/ws-<name> a scratch git repo (one empty commit, six untracked files with long names), so
# `git status` inside it prints well over 80 bytes (the dedup floor). Run it before mission.sh <name> ...
# Prints the byte count of `git status`. Exit 1 if the workspace already exists or the output is too short.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NAME="${1:?usage: ws-git.sh <name>}"
T=$("$HERE/run-dir.sh")
WS="$T/scratch/ws-$NAME"
[ ! -e "$WS" ] || { echo "FAIL $WS already exists" >&2; exit 1; }
mkdir -p "$WS"
cd "$WS"
git init -q
git -c user.name=verify -c user.email=verify@example.invalid commit -q --allow-empty -m init
for i in 1 2 3 4 5 6; do : > "untracked-file-with-a-rather-long-name-number-$i.txt"; done
n=$(git status | wc -c | tr -d ' ')
[ "$n" -gt 80 ] || { echo "FAIL git status is only $n bytes" >&2; exit 1; }
echo "OK $WS git status=$n bytes"
