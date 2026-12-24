---
mission: loop-e2e
budget:
  max_tokens: 100000
gates:
  external_actions: human
---

# Mission: loop e2e

## Objective

Research the topic until nothing new turns up, then write the brief.

## Success criteria

| # | Criterion | Verified by |
|---|-----------|-------------|
| C1 | out/brief.md names every claim | `./checks/brief.sh` |

## Non-goals

- Anything the questions do not ask.
