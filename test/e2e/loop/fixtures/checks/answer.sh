#!/bin/sh
# Task gate: the note of the current task names a source.
[ "$ZYGOS_LOOP_ID" = answer ] || { echo "wrong loop: $ZYGOS_LOOP_ID"; exit 9; }
grep -q '^source:' "notes/q$ZYGOS_TASK_INDEX.md" || { echo "no source line in q$ZYGOS_TASK_INDEX"; exit 3; }
