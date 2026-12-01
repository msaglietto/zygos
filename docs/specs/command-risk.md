# Spec: `src/worker/command_risk.zig` — is this bash command destructive?

> **Status: pending GOAL.md ratification (draft 2026-11-30).** Step 10 of
> the Build Plan, in two commits. 10a: the classifier and the `.policy`
> `risk` key. 10b: the built-in seed asks on a destructive bash command
> (see "Built-in default"). Taking 10a without 10b leaves every bash call
> allowed unless a `.policy` says otherwise.

A `.policy` rule sees the tool name. It can allow or deny all of `bash`, but
it cannot tell `ls` from `git reset --hard`. `command_risk.classify` reads
the command line and answers `safe` or `destructive`; a rule with
`.risk = .destructive` matches only the second.

```zig
pub const Risk = enum { safe, destructive };
pub fn classify(arena: std.mem.Allocator, command: []const u8) Risk;
```

Pure and std-only: no filesystem, no environment, no clock. `arena` holds
scratch only. It is a heuristic for an approval prompt, not a sandbox
(`documentation/permissions.md`: the shell is not jailed).

## Fail closed

An allocation failure, an unbalanced quote and any construct the parser does
not read all give `destructive`. There is no error path that gives `safe`.

## Parsing

The command is split into pieces at an unquoted `;`, `&&`, `||`, `|`, `&`
and newline. Single quotes, double quotes and backslash escapes are
respected: `echo "rm -rf /"` is one `echo` with one argument. Quotes are
removed from words before they are judged.

Unreadable, so destructive wherever they appear (outside single quotes for
the first two): `$(`, a backtick, an unquoted `(` or `)` (subshells,
`<(...)`), `$'...'` (ANSI-C quoting hides a `\'` from the scan), an
unbalanced quote, a NUL byte, a command word that contains `$`, a `function`
definition, and the commands `eval`, `source` and `.`.

Control-flow words (`do`, `then`, `else`, `if`, `while`, `{`, `!`), leading
`VAR=value` assignments and the wrappers `env`, `command`, `nohup`, `exec`,
`builtin`, `nice`, `timeout`, `stdbuf`, `time` and `ionice` are skipped to
find the command that runs. A wrapper's options are skipped with their
arguments (`timeout -s KILL 5`, `env -u X`, `nice -n 10`, `time -f %e`,
`stdbuf -o L`, `ionice -c 3`, `exec -a name`); `env -S` and `env -C` hide
the command or change the directory, so they are unreadable.

## Paths are lexical

The policy worker does not know the workspace root, and the classifier never
touches the filesystem (same stance as `Workspace.resolve`). A path is
**outside** when it is absolute, starts with `~`, contains `$`, or climbs
above its starting directory with `..`. Absolute paths count as outside even
when they point into the workspace: an ask for them is a false positive, not
a hole. `cd` is tracked: `cd sub` moves the depth down, `cd ..` past the
root, `cd /abs`, `cd` with no argument, `cd -` and `popd` make every later
relative path outside. After a `cd` that sits next to a `||` (it may or may
not have happened) any `..` is outside. A path with a `.git` component, in
any letter case, or a dot-led or brace-led glob that could expand to it
(`.g*`, `.gi?`, `.[g]it`, `{.git,x}`), is treated like an outside path for
writes and deletes.

## Destructive

A piece is destructive when any of these holds.

- **Redirect.** `>`, `>>`, `>|`, `&>`, `N>` to an outside or `.git` path.
  `/dev/null`, `/dev/stdout`, `/dev/stderr` and fd duplication (`2>&1`) are
  fine. Input redirects are ignored.
- **Writers.** `rm`, `mv`, `chmod`, `chown`, `chgrp`, `tee`, `touch`,
  `mkdir`, `rmdir`, `truncate`, `unlink`: any operand outside or in `.git`.
  `cp`, `install`, `ln`, `rsync`: the destination (`-t DIR`, else the last
  operand) outside or in `.git`; reading from outside is fine.
- **`rm` aimed at the workspace.** The workspace root itself (`.`, `./`,
  `sub/..`), a bare glob in it (`*`, `./*`, `.*`), and anything under `.git`.
  `rm -rf build/` and `rm build/*` are not.
- **The irreversible list.** `dd`, `shred`, `mkfs*`, `sudo`, `doas`, `su`,
  `wipefs`, `fdisk`, `parted`, `pkexec`, `sudoedit`, `diskutil`, `mke2fs`,
  `mkswap`, `newfs*`.
- **Git.** `push` with `--force*`, `-f` or `-d` (also in a cluster such as
  `-fu`), `--delete`, `--mirror`, a `+ref` or `:ref` refspec; `reset --hard`;
  `clean` unless `-n`/`--dry-run`; `checkout`/`restore` with a whole-tree
  pathspec (`.`, `./`, `*`, `./*`, `:/`) or `checkout -f`; `switch -f` and
  `--discard-changes`; any `-C`, `--git-dir` or `--work-tree` that points
  outside; `-c` with a value that holds `!` (an alias that runs a shell
  command). Global options that take an argument (`-c`, `-C`, `--namespace`,
  `--super-prefix`, `--config-env`, `--attr-source`, `--git-dir`,
  `--work-tree`) are skipped to find the subcommand. `git restore --staged .` is safe.
  `git push origin main`, `git checkout main` and `git checkout -- file` are
  safe.
- **Shells.** `sh`, `bash`, `zsh`, `dash`, `ksh`, `fish` with `-c` (or a
  cluster such as `-lc`), `-s`, a lone `-`, or no script argument (they read
  stdin, so `cat x | sh` and `curl x | bash -` are destructive). `bash script.sh` is the one shell form left
  alone: the script is a file the operator can read, and refusing it would
  ask on every test run.
- **`xargs` and `find`.** `xargs CMD` unless CMD is a reader (`grep`, `cat`,
  `wc`, `ls`, `head`, `tail`, `echo`, `sort`, `diff` and a few more).
  `find` with `-delete`, `-fprint*`, or `-exec`/`-execdir`/`-ok`/`-okdir`
  running a non-reader.

## Known limits

A command line is a program. The classifier does not run interpreters
(`python -c`, `node -e`, `perl -e`), does not read scripts, does not follow
shell variables or aliases, and does not see `sed -i`, `curl -o` or `git
branch -D`. Quoted text that a later `eval` or `sh` would execute is caught
only at the `eval`/`sh`. Treat a `safe` verdict as "nothing in the text looks
destructive", not as a guarantee.

It also fails closed on size: the operands of one command are scanned in a
4 KiB scratch buffer, so a command with a very long argument list (a few
hundred files) classifies destructive and asks. That false positive is left
alone. A `cd` that fails under `;` (not `||`) is not modelled: `cd missing;
rm -rf ../x` is judged as if the `cd` had worked.

## Built-in default (10b)

With no `.policy`, the mission CLI's seed (`policy_config.seed`) starts with

```zig
.{ .tool = "bash", .risk = .destructive, .verdict = .ask }
```

and then allows the base tools and every MCP tool as before. A destructive
bash command therefore goes down the approval path: the console or TUI
prompts `approve bash [step executor] {"command":"git reset --hard"} (policy
ask: rule: bash (destructive))? [y/N]`, and no answer within
`ZYGOS_APPROVAL_TIMEOUT_MS` (default 300 s) is a denial. An unattended run
(cron, a pipe with no console, a campaign: the Harbor adapter sets 1 s) gets
the denial, after the wait, for each destructive command, and the model sees
`approval_denied`. A run like that should ship a `.policy`. The allow-all
equivalent of the old default is

```zig
.policy = .{ .{ .tool = "*", .verdict = .allow } },
```

`zygos task run` keeps its fixed `benchRules()` allowlist and is not
affected: the bench policy is unchanged on purpose.

## `.policy` use

```zig
.policy = .{
    .{ .tool = "bash", .risk = .destructive, .verdict = .ask },
    .{ .tool = "*", .verdict = .allow },
},
```

See `docs/specs/policy.md` (matching) and `docs/specs/policy-config.md`
(the key and its refusals).

## Test contract (RED first)

1. `table: a command line classifies as expected`: about 110 commands in
   `command_risk.zig`, among them `echo "rm -rf /"` safe, `ls; rm -rf /`
   destructive, `git push origin main` safe, `git push -f` destructive,
   `cat x | sh` destructive, `rm -rf build/` safe, `rm -rf .git` destructive,
   `> /etc/hosts` destructive, `$(curl x)` destructive.
2. The policy worker, the config parser and a fake-provider mission cover the
   rule side (`policy.md`, `policy-config.md`).
