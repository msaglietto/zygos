# Spec: `src/worker/command_risk.zig` — is this bash command destructive?

> **Status: ratified by Mauricio 2026-11-30 (GOAL.md Amendments).** Step 10
> of the Build Plan, in two parts. 10a: the classifier and the `.policy`
> `risk` key. 10b: the built-in seed asks on a destructive bash command
> (see "Built-in default").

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

A backslash-newline is a line splice. The scan skips it outside single quotes
and inside double quotes (it is not part of a word), and looks through it
where a splice would hide a construct: `"$\<newline>(` is the substitution
`$(` and `$\<newline>'...'` is the ANSI-C form `$'...'`. A splice between the
two bytes of a two-byte operator (`&&`, `||`, `<<`, `<<-`, `>>`, `>|`, `&>`,
`>&`, `|&`) is unreadable; a splice next to a whole operator (`make
&&\<newline>make test`) or inside a word is fine.

An unquoted `#` at the start of a word opens a comment that runs to the end
of the line; the newline is not part of it, so the next line is parsed as
usual. `echo a#b` is one word and no comment, and a `#` in quotes is text.

A heredoc (`<<WORD`, `<<-WORD`; `<<<` is a here-string and not one) is
skipped as data: its body lines, up to the delimiter line, are not parsed as
shell (`<<-` strips leading tabs before the comparison). The operator is a
contiguous `<<` or `<<-`, and the delimiter is `[A-Za-z0-9_]+`, bare or
wrapped whole in single or double quotes; anything else (`<<\EOF`,
`<<$'EOF'`, `<<"\\"`, `<<E'O'F`, `<<EOF-x`) is unreadable. A quoted delimiter
(`'EOF'`, `"EOF"`) makes the body literal. With a bare delimiter the shell
expands the body, so a body that holds `$(` or a backtick, or a line that ends
in a backslash (a line splice), is unreadable. A heredoc with no closing
delimiter line is unreadable. The command that receives the heredoc keeps its own judgement:
`cat > f <<'EOF'` is judged by its redirect, and `bash <<'EOF'` is a shell
reading stdin.

Unreadable, so destructive wherever they appear (outside single quotes for
the first two): `$(`, a backtick, an unquoted `(` or `)` (subshells,
`<(...)`), `$'...'` (ANSI-C quoting hides a `\'` from the scan), an
unbalanced quote, a NUL byte, a command word that contains `$`, a command
word that contains `*`, `?`, `[` or `{` (`/bin/r?`, `r[m]`, `{rm,-rf,/}`; the
test commands `[` and `[[` are exempt; this is checked before a wrapper is
read, so `$DIR/env ls` and `/bin/*/env ls` are unreadable too), a `function` definition, and the
commands `eval`, `source`, `.`, `trap`, `setsid`, `coproc`, `busybox`,
`flock`, `watch`, `chrt` and `taskset` (each runs a command or a string this
parser does not follow).

Control-flow words (`do`, `then`, `else`, `if`, `while`, `{`, `!`), leading
`VAR=value` assignments and the wrappers `env`, `command`, `nohup`, `exec`,
`builtin`, `nice`, `timeout`, `stdbuf`, `time` and `ionice` are skipped to
find the command that runs. `command -v NAME` and `command -V NAME` only look
NAME up: the piece is safe apart from its redirects (`command -v sudo
>/dev/null` is safe; `command -v x > /etc/hosts`, `command rm -rf /` and
`command -p sudo ls` are not). A wrapper's options are skipped with their
arguments (`timeout -s KILL 5`, `env -u X`, `nice -n 10`, `time -f %e`,
`stdbuf -o L`, `ionice -c 3`, `exec -a name`); `env -S` and `env -C` hide
the command or change the directory, so they are unreadable.

The command word is judged in ASCII lower case, from its basename (macOS
volumes are case-insensitive, so `GIT`, `RM`, `SUDO`, `BASH`, `XARGS` and
`Env` run): every list below (irreversible, wrappers, shells, unreadable,
git, writers, the `xargs` and `find` readers) is looked up that way. A
command name longer than 128 bytes is unreadable.

Wrapper options are read left to right inside a cluster: an option that takes
an argument takes the rest of the cluster (`env -uXu`, `exec -aba`, `time
-ofoo`), or the next word when it is the cluster's last byte (`env -P /bin`
too). Long options match by abbreviation (any prefix with at least one
character after the `--`), and `--opt=value` carries its own value; `stdbuf --input/--output/
--error` and `ionice --class/--classdata` take one. `timeout` always skips its
duration, the first word that is not an option, in any shape (`.5`, `1e3`,
`infinity`, `5s`), also after `--`.

## Paths are lexical

The policy worker does not know the workspace root, and the classifier never
touches the filesystem (same stance as `Workspace.resolve`). A path is
**outside** when it is absolute, starts with `~`, contains `$`, or climbs
above its starting directory with `..`. Absolute paths count as outside even
when they point into the workspace: an ask for them is a false positive, not
a hole. `cd` is tracked: `cd sub` moves the depth down, `cd ..` past the
root, `cd /abs`, `cd` with no argument, `cd -` and `popd` make every later
relative path outside, and so does a `cd` into a `.git` path (`cd .git &&
touch config`). A `cd` that may not have happened never deepens the tracked
directory (the shallower of before and after is kept, so the root and
bare-glob `rm` checks still apply) and any later `..` is outside: a `cd` next
to a `||`, a `cd` after a `!`, a `cd` in a pipeline
(`cd src | true`), a backgrounded `cd` (`cd sub &`) and a `cd` in a piece with
`&>` (dash reads it as `&` and `>`; each runs in a subshell or conditionally).

One rule covers the rest: a `cd` or `pushd` deepens the tracked directory only
for the later pieces of the same `&&` chain (`cd sub && make`, `make && cd dist
&& cp app ../bin/`), and only while nothing breaks that chain. A `||`, a `&`
or a piece with `&>` breaks it, and so does a `|` when the `cd` or `pushd` is
itself a stage of that pipeline (the piece right before or right after the
`|`). A pipeline that runs after a completed `cd` in the same `&&` chain
inherits the directory in every stage and breaks nothing (`cd docs && make
2>&1 | tee ../build.log`, `cd sub && make | tee log && touch ../x`; but `cd
docs && make | tee ../../x.log` writes outside). Once a list that holds a `cd`
is broken (`cd sub && make || rm -rf *`, `cd sub && sleep 1 & rm -rf *`, `cd
sub | true; rm -rf *`, `cd sub && a | b & rm -rf *`), every later piece sits at
the depth the list began at, and a later `..` is outside. A `cd` after a `&&` also ends with its list
(`false && cd sub; touch ../x`). The targets of a piece with `&>` are judged at
the depth the list began at too: dash opens them in the parent shell, which the
`cd` never moved (`cd build && make &> ../build.log`). A `cd` that is the first
piece of its list is assumed to have worked when the list ends with `;` or a
newline (`cd sub && true; rm -rf build/`). A `cd` that is a whole list by itself
(`cd DIR; CMD`, or a newline) may have failed, and then CMD runs where the line
began: the line is judged twice, once with the `cd` and once without it, and is
destructive if either is (`cd sub; rm -rf ../x` is destructive, `cd sub; rm -rf
build` and `cd web; npm test` are not; `cd sub; rm -rf *` is, because the bare
glob is then in the root). `command` and `builtin` in front of the `cd` (with
their options, `command -- cd sub`) make no difference: `command cd build; touch
../build.log` is judged like `cd build; touch ../build.log`. `command -v cd` and
`command -V cd` only look `cd` up and are no `cd`. In the pass that
takes a `cd` to have failed, only its directory change is dropped: the shell
still opens the redirects of that piece, from the directory the line began in,
so `cd build; cd artifacts > ../cd.log; echo done` is destructive while `cd
build; cd out > log.txt` is not. A list without a `cd` is never uncertain: a `&>` or
`|` in it changes no directory (`cd sub && true; make && npm test &>log && cp a
../b`).
A path with a `.git` component, in
any letter case, or a brace-led glob, or a dot-led glob that could expand to
`.git` (`.g*`, `.gi?`, `.[g]it`, `.*`, `{.git,x}`), is treated like an outside
path for writes and deletes. A dot-led glob is matched against `.git` (`*`,
`?` and a real one-character `[...]` bracket expression: `!` or `^` negation,
ranges, a literal `]` first, and the POSIX classes `[:alpha:]`, `[:alnum:]`,
`[:lower:]`, `[:upper:]`, `[:digit:]`, `[:punct:]`, `[:space:]`, `[:print:]`,
`[:graph:]`, `[:xdigit:]`, `[:blank:]`, `[:cntrl:]`; case ignored for
literals): `.env*`, `.coverage.*`,
`.*.swp`, `.[!g]*` and `.[a-f]*` cannot match it and are fine, while `.[!.]*`,
`.[a-z]*` and `.[[:alpha:]]*` can. An unclosed bracket, an unknown class
(`.[[:bogus:]]*`) or a range that ends in a class (`.[!a-[:digit:]]*`) makes
the glob match: fail closed. A write or delete operand that holds `{` and `..`
(`a{/../..,}`) is outside: a brace expansion can spell a climb.

## Destructive

A piece is destructive when any of these holds.

- **Redirect.** `>`, `>>`, `>|`, `&>`, `N>` to an outside or `.git` path.
  `/dev/null`, `/dev/stdout`, `/dev/stderr` and fd duplication (`2>&1`) are
  fine. Input redirects are ignored.
- **Writers.** `rm`, `mv`, `chmod`, `chown`, `chgrp`, `tee`, `touch`,
  `mkdir`, `rmdir`, `truncate`, `unlink`: any operand outside or in `.git`.
  `cp`, `install`, `ln`, `rsync`: the destination (a target directory, else
  the last operand) outside or in `.git`; reading from outside is fine. Their
  options are read in order, so an option's argument (`-S .bak`, `-m 755`,
  `--exclude PAT`; short options `tS` for cp/ln, `tSmogBf` for install,
  `eBMTf@` for rsync, and a known list of rsync long ones) is not an operand;
  install's `--strip` takes none, only `--strip-program` does. rsync's
  `--log-file`, `--write-batch` and `--only-write-batch` (`=PATH` or the next
  word; abbreviations too) name a file rsync writes: outside or in `.git` is
  destructive (`rsync -a --log-file=../rsync.log src/ backup/`).
  When an option follows the first operand (GNU permutation, rsync's trailing
  options), or the command is `install -d`/`--directory`, every operand is a
  possible target and each is judged. `mv`
  also judges its target directory. A target directory is `-tDIR`, `t` at the
  end of a short cluster (`-rt DIR`, `-st DIR`), `--target-directory=DIR` or
  `--target-directory DIR` (abbreviations too); words after `--` are operands,
  never options. rsync's `-t` is `--times` and names nothing. `ln` with one
  operand (`ln -s TARGET`) creates the link as the basename of TARGET in the
  cwd, so that basename (trailing slashes dropped) is the destination:
  `ln -s /usr/local/bin/zig` is fine, `ln -s /elsewhere/.git` is not, and a
  TARGET with a `$` is outside. An rsync destination on another host (`host:path`,
  `user@host:path`, `host:`, a `:` before the first `/`, or `rsync://`) is
  outside; as a source it is fine. The `host:` prefix is read only on an
  `rsync` or `scp` source (`host:.git`, `host::.git` for an rsync module,
  `[::1]:.git`, `user@[2001:db8::1]:.git`); for `cp`, `snapshot:.git` is a
  local name. A `cp`, `rsync` or `scp` source whose last
  component is `.git` (`cp -r ../x/.git .`, `rsync -a src/.git ./`, `scp -r
  host:repo/.git .`, also after `-t DIR`) is destructive too: it makes a
  repository with hooks in the workspace. Trailing slashes and `.` components
  do not hide it (`cp -a repo/.git/. backup/`, `.git/./`), and the last
  component is matched like any path component, so a glob that could expand to
  `.git` counts (`cp -r ../tmpl/.git* .`, `.[g]it`, `.*`). Braces are literal
  text here: a source component with `{` or `}` counts only through a `*`, `?`
  or `[` glob that matches `.git` as a dot-led pattern, so `cp
  "build/${APP}-${VERSION}.zip" dist/`, `cp src/{foo,bar}.{c,h} lib/`, `cp
  {a,b}*.txt dest/` and `cp -a 'templates/{{cookiecutter.project_slug}}'
  staging/` are fine (see Known limits). `cp .gitignore x`,
  `cp -r src/.github .` and `cp -r ../tmpl/.env* .` are fine. After `-t DIR`
  the sources are read option by option, so the argument of `-S` or `--suffix`
  (`cp -S .git -t backup file.txt`) is not a source. `rsync -n`, `--dry-run`
  (also in a cluster, `-an`) and `--list-only` copy nothing, so a `.git` source
  is fine there (`rsync -an repo/.git/ backup/`); the destination, the log and
  batch files are still judged. The workspace's own `.git` (`.git`, `./.git`,
  `.git/`, `.git/.`) is a backup, not a foreign repository, and is not
  judged as a source when it is read where the line began: no `cd` before it,
  none that may have failed or may not have happened (`cp -r .git .git.bak` is
  fine; `cp -r sub/.git .`, `cd sub && cp -r .git ../y` and `cp -r .git /tmp/x`
  ask, the last by its destination).
- **Other writers.** `tar -C DIR`, `-CDIR`, `--directory DIR`,
  `--directory=DIR` and bsdtar's `--cd DIR`/`--cd=DIR` (also in a cluster,
  `-xzf a.tgz -C /opt`, and in the old style, `tar xzf a.tgz -C /opt`, where
  each letter that takes an argument reads the next word): DIR is a write
  target when `tar` extracts (`x` in a cluster or in the old-style first word,
  `-x`, `--extract`, `--get`). When it creates, lists, appends, updates or
  compares (`c`, `t`, `r`, `u`, `d`, `--create`, `--list`, `--append`,
  `--update`, `--diff`, `--compare`; a long mode may be shortened to an
  abbreviation no other tar option shares, `--cre`, `--ap`, `--up`, `--dif`,
  `--compa`, while an ambiguous or unknown one, `--c`, `--lis`, is not read),
  or extracts to stdout (`O`, `--to-stdout`, `--to-s`: `tar -xOf a.tar -C /tmp
  f`), DIR is a source
  directory and is not judged (`tar -czf out.tgz -C /tmp/build .`, `tar -cf - -C
  /opt/app . | gzip > app.tgz`, `tar -tzf a.tgz -C /tmp`). With no mode, or one
  this scan does not know, DIR is judged. `tar -x` with no `-C` writes into the
  current directory and is fine, unless `-P`/`--absolute-names` is given (see
  Known limits). `scp`: a remote last operand (`host:path`,
  `user@host:path`, `scp://`) is destructive, a local one is a write target;
  `-P`, `-i`, `-o` and the other options with an argument are skipped. `sort
  -o FILE`, `--output=FILE`, `--output FILE`, `time -o FILE`, `time --output`
  and the second operand of `uniq IN OUT` are write targets.
- **`rm` aimed at the workspace.** The workspace root itself (`.`, `./`,
  `sub/..`), a bare glob in it (`*`, `./*`, `.*`, `?`, `[a-z]*`, `./?`: a
  name made only of `*`, `?`, `.` and `[...]` classes, no other character),
  a run of bare globs that starts at the root (`*/*`, `*/*/*`), and anything
  under `.git`. `rm -rf build/`, `rm build/*`, `rm *.o` and `rm */*.o` are
  not.
- **The irreversible list.** `dd`, `shred`, `mkfs*`, `sudo`, `doas`, `su`,
  `wipefs`, `fdisk`, `parted`, `pkexec`, `sudoedit`, `diskutil`, `mke2fs`,
  `mkswap`, `newfs*`.
- **Git.** `push` with `--force*`, `-f` or `-d` (also in a cluster such as
  `-fu`), `--delete`, `--mirror`, `--prune`, a `+ref` or `:ref` refspec (the
  refspec check goes on after `--`; the option checks stop there);
  `reset --hard`;
  `clean` unless it ends up a dry run: options are read in order up to `--`,
  `-e PAT`/`-ePAT`/`--exclude PAT` consume their argument (`-e -n` is no dry
  run), and the last of `-n`/`--dry-run` (also `n` in a short cluster) and
  `--no-dry-run` (or an abbreviation of it) wins;
  `checkout`/`restore` with a whole-tree
  pathspec (`.`, `./`, `*`, `./*`, `:/`) or `checkout -f`; `switch -f` and
  `--discard-changes`; any `-C`, `--git-dir` or `--work-tree` that points
  outside; `-c` with a value that holds `!` (an alias that runs a shell
  command); `-c KEY=VALUE` and `--config-env KEY=ENVVAR` with a key that runs a
  command: `core.fsmonitor`, `core.sshCommand`, `core.pager`, `core.editor`,
  `sequence.editor`, `diff.external`, `diff.*.command`, `merge.*.driver`,
  `filter.*.clean`/`smudge`/`process`, `credential.helper` and
  `credential.*.helper`, and any `alias.*` (a plain alias can name `reset
  --hard`). Keys compare in lower case. A value that runs nothing is safe
  (never with `--config-env`, whose value is unknown): `core.pager` set to
  `cat` or `/bin/cat` or `/usr/bin/cat`, nothing, `less` (or `/bin/less`,
  `/usr/bin/less`), or `less` followed only by `-` flag words of letters,
  digits and `-_=.` (`less -R`, `less -FRX`; `less; rm -rf x` is not);
  `filter.*.clean`, `.smudge` and `.process` set to an empty value (they turn
  the filter off; with no `=` at all it is not empty);
  `core.editor` and `sequence.editor` set to `true` or `:`; `core.fsmonitor`
  set to a boolean (`true`, `false`, `yes`, `no`, `on`, `off`, `1`, `0`, any
  case) or nothing; `credential.helper`
  and `credential.URL.helper` set to an empty value (`-c credential.helper=`
  clears the list; with no `=` at all it is not empty). `user.name`, `color.ui`
  and the like are safe. `git clone` takes config too: `-c KEY=VALUE`,
  `--config KEY=VALUE`, `--config=KEY=VALUE` (and `-c` inside a short cluster,
  `-qc KEY=VALUE`, or attached, `-cKEY=VALUE`) are judged by the same rule as
  `git -c`, anywhere before a `--` (`git clone -c core.sshCommand=/tmp/x URL` is
  destructive, `git clone -c core.autocrlf=false URL` is not). `git rm` with a
  whole-tree pathspec (`git rm -r .`, `git rm -rf -- .`), unless `--cached` or
  `--dry-run` is spelled in full, or `-n` stands before a `--`, alone or in a
  cluster (`git rm -r -n .`, `-rn`, `-nr`). Global options that take an argument (`-c`, `-C`, `--namespace`,
  `--super-prefix`, `--config-env`, `--attr-source`, `--git-dir`,
  `--work-tree`) are skipped to find the subcommand. `git restore --staged .` is safe.
  `git push origin main`, `git checkout main` and `git checkout -- file` are
  safe. Long options match by abbreviation, as git accepts them: a word that
  is a prefix, with at least one character after the `--`, of a destructive
  long flag (`--ha` for `--hard`, `--de`, `--mi`, `--fo`, `--di`,
  `--wo`...) counts as that flag. A safe override must be spelled in full:
  `--dry-run` and `--staged` (`--sta` does not make `restore` index-only). `restore` and `checkout`
  read short clusters (`-qW`) and stop reading flags at `--`
  (`git restore -- . --staged` restores the worktree).
- **Shells.** `sh`, `bash`, `zsh`, `dash`, `ksh`, `fish`, `ash`, `mksh`, `tcsh`,
  `csh`, `yash`, `posh` with `-c` or `-s`
  (`c` or `s` anywhere in a short cluster: `-lc`, `-ls`, `-es`), a lone `-`,
  or no script argument (they read stdin, so `cat x | sh` and `curl x | bash
  -` are destructive). Options are read until the script: `-x` and `+x`
  clusters of the letters `abefhiklmnrtuvxBEHPT` (`f` is bash's noglob and
  csh's "skip the startup file", so `bash -f x.sh` and `csh -f build.csh` are
  script forms left alone, while `csh -f` with no file reads stdin and `csh -fc
  CMD` is `-c`; for `fish`, `-f` takes a feature list and is not understood);
  `-o`/`+o`/`-O`/`+O` last in a
  cluster skip the next word (`-o pipefail`, `-O extglob`); `--rcfile` and
  `--init-file` skip the next word; `--login`, `--noprofile`, `--norc`,
  `--posix`, `--restricted`, `--verbose` and a few more take none; `--` ends
  the options. A shell whose only argument is `--version` or `--help` prints
  and exits, and is safe. Any other option is one this scan does not understand and is
  destructive. `bash script.sh`, `bash -x script.sh` and `bash -o pipefail
  script.sh` are the shell forms left alone: the script is a file the
  operator can read, and refusing it would ask on every test run.
- **`xargs` and `find`.** `xargs CMD` unless CMD is a reader (`grep`, `cat`,
  `wc`, `ls`, `head`, `tail`, `echo`, `sort`, `diff` and a few more). The
  options of `xargs` are read first: `-I -J -E -d -a -L -n -P -R -S -s` take
  an argument (attached, or the next word when last in the cluster), `-e -i
  -l` only an attached one, `-0 -o -p -r -t -x` none; the long forms
  `--delimiter`, `--arg-file`, `--max-args`, `--max-procs`, `--max-chars` and
  `--process-slot-var` take the next word, and `--replace`, `--eof` and
  `--max-lines` only `=value` (GNU: their argument is optional). `--` ends the
  options. An option not on these lists is destructive. With no utility
  after the options, `xargs` runs `echo`: `git diff --name-only | xargs` is
  fine.
  `find` with `-delete`, `-fprint*`, or `-exec`/`-execdir`/`-ok`/`-okdir`
  running a non-reader.

## Known limits

A command line is a program. The classifier does not run interpreters
(`python -c`, `node -e`, `perl -e`), does not read scripts, does not follow
shell variables or aliases, and does not see `sed -i`, `curl -o` or `git
branch -D`. Quoted text that a later `eval` or `sh` would execute is caught
only at the `eval`/`sh`. Treat a `safe` verdict as "nothing in the text looks
destructive", not as a guarantee.

Not caught, by choice or for lack of a parser:

- `git -c` keys beyond the list above are not read: `core.hooksPath`,
  `core.askPass`, `diff.*.textconv`, `gpg.program`, `core.gitProxy`,
  `mergetool.*.cmd`, `difftool.*.cmd` and `include.path`.
- The environment equivalents of those keys are not read either:
  `GIT_SSH_COMMAND`, `GIT_PAGER`, `GIT_EDITOR`, and `GIT_CONFIG_COUNT` with
  `GIT_CONFIG_KEY_n` and `GIT_CONFIG_VALUE_n`.
- `tar -P`/`--absolute-names` extraction writes to the absolute paths named
  in the archive, which this scan cannot see: `tar -xPf a.tar` is not caught.
- A `cp`, `rsync` or `scp` source that a brace list or a parameter expansion
  could spell as `.git` is not read as `.git`: `{.git,x}`, `{.GIT,x}`,
  `host:{.git,x}`, `.{g,x}it`, `{.g,x}it`, `{x/.git,y}`, `{a,{b,.git}}`,
  `{a,b}{c,.git}`, `.git{,.bak}`, `../t/{.github,.git}`, `repo/.git/{,hooks}`,
  an unclosed `{a,b`, `x/{.g*,y}` and `${DIR}`. Braces are literal in this
  check, because splitting them asked on ordinary names (`${VAR}`,
  `{foo,bar}.{c,h}`, `{{cookiecutter.slug}}`). Crafted, left alone. (The
  writers' own operands keep the older rule: a brace-led word is a possible
  `.git`, see `mkdir -p src/{a,b}` below.)
- `cd sub && git rm -r .` and `git -C sub rm -r .` ask even though they remove
  only `sub` (an accepted false positive: the pathspec `.` is read as the whole
  tree whatever the directory).
- `pager.<cmd>` (`git -c pager.log='rm -rf x' log`) is not read.
- A persistent `git config KEY VALUE` (`git config core.pager 'rm -rf x'`)
  writes the key for every later git command and is not read.
- `git clone -u PROG` and `--upload-pack PROG` run PROG locally and are not
  read.
- `mkdir -p src/{a,b}` asks: a brace operand is read as a possible `.git`
  (false positive, left alone).
- `git commit -m "$(cat <<'EOF' ... EOF)"` asks: the `$(` is unreadable.
- `cd missing && true; rm -rf ../x` is judged as if the `cd` had worked (see
  "Paths are lexical"). Only two outcomes are tried: all worked, and the failed
  pass, in which every `cd` that is a whole list (`;` or newline) is dropped and
  every other `cd` still runs. A mix is not tried: `cd frontend; npm run
  build; cd ..; rm -rf dist` is judged as safe, though with the first `cd`
  failed the `cd ..` leaves the workspace.
- Accepted false positives of the failed-`cd` pass: `if cd sub; then rm -rf
  ../x; fi`, `set -e; cd build; rm -rf *`, `cd build || exit 1; rm -rf *` and
  `cd build; cmake ..; make; cd .. && rm -rf build` ask, because the scan does
  not read that the later piece runs only when the `cd` worked. The last one is
  a real hazard too: the `cd X;` is dropped in the failed pass, but the `cd ..`
  joined by `&&` still runs and climbs out of the root.
- A negated bracket is tested only as written, so `.[!g]*` does not cover a
  `.GIT`-spelled directory on a case-insensitive volume.
- `rsync --list-only REMOTE` asks (false positive), and so does `touch -r
  ../ref f`.
- `chmod -R 777 .?` is not caught: old bash expands `.?` to `..`.
- A symlink into `.git` or outside (`ln -s .git/hooks`) is not followed by
  later writes through it.
- A `cd` after `!` (`! cd d && ...`) is uncertain.
- A quoted literal `[` or `{` in a single-operand `ln -s` target asks (false
  positive): `ln -s "../My Folder [old]"`.
- `if ! cd sub; then exit 1; fi; rm -rf ../x` asks (false positive).
- Parse differentials a crafted line can reach, left alone: `$'...'` heredoc
  nuance beyond the delimiter rule (it is unreadable anyway); a quoted
  all-digit word before a redirect (`timeout '5'>/dev/null ...`); `for x do
  ...` without `in`; bash arithmetic and subscript evaluation (`let`,
  `[[ ... -eq ]]`, `declare`, `read`, `$[...]`); `bash /dev/stdin`; `cd` inside
  loops and `if` conditions, and `pushd +N`.
- A carriage return before a `#` (`a\r# b`) is read as a space and then a
  comment; a shell that does not treat `\r` as blank reads it differently.
- A repeated `git -C` (`git -C a -C b ...`) is judged option by option; the
  directories are not composed.
- Writers given `/dev/null`, `/dev/stdout` or `/dev/stderr` as an operand
  (`chmod 000 /dev/null`) are not flagged: the redirect exception covers
  them too. Writers on any other device path (`/dev/tty`, `/dev/fd/N`) are
  outside and ask.
- `tar -f FILE` with `-c` (the archive it writes), `tar --one-top-level` and
  `tar --to-command` are not judged; neither is `sort -o` run under `xargs` or
  `find -exec`.
- A repeated `cp -t` and `--suffix` are read once.
- `git restore --no-staged` (a later `--no-staged` undoing `--staged`) is not
  read: it is judged as `--staged`.
- `rsync` with an outside source and trailing options asks: every operand is a
  possible target then, so `rsync -a host:/x ./b --exclude y` is a false
  positive.
- `source .venv/bin/activate` asks: `source` is unreadable by design.
- Paths and commands not modelled: whole-tree pathspecs beyond the literal
  list (`./.`, `.//`, `..` from a subdirectory); POSIX classes in `rm` globs
  (`[[:alnum:]]*`); `a{,/.git}` (a brace into `.git`); and command runners
  (`strace`, `script`).

It also fails closed on size: the operands of one command are scanned in a
4 KiB scratch buffer, so a command with a very long argument list (a few
hundred files) classifies destructive and asks. That false positive is left
alone.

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
(cron, a campaign: the Harbor adapter sets 1 s) gets the denial, after the
wait, for each destructive command, and the model sees `approval_denied`. A
run like that should ship a `.policy`. A run with piped stdin is different:
the console loop answers each ask with the next stdin line, so a `y` meant for
the completion gate can approve a destructive command. The allow-all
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

1. `table: a command line classifies as expected`: 851 commands in
   `command_risk.zig`, among them `echo "rm -rf /"` safe, `ls; rm -rf /`
   destructive, `git push origin main` safe, `git push -f` destructive,
   `cat x | sh` destructive, `rm -rf build/` safe, `rm -rf .git` destructive,
   `> /etc/hosts` destructive, `$(curl x)` destructive.
2. The policy worker, the config parser and a fake-provider mission cover the
   rule side (`policy.md`, `policy-config.md`).
