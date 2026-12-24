#!/bin/sh
# Every claim in the ledger is in the brief.
bad=0
for id in $(sed 's/.*"id":"\([^"]*\)".*/\1/' memory/claims.jsonl | sort -u); do
  grep -qw "$id" out/brief.md || { echo "$id is not in the brief"; bad=1; }
done
exit $bad
