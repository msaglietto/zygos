# Third-party notices

Zygos uses karlseguin/websocket.zig, pinned to commit
`7afc284bd81a637d240f1cefba05677057f4d052` by URL and content hash in
`build.zig.zon`. Upstream: https://github.com/karlseguin/websocket.zig.
License source (verified 2026-10-01):
https://github.com/karlseguin/websocket.zig/blob/7afc284bd81a637d240f1cefba05677057f4d052/LICENSE.
The fetched Zig package omits the license file, so its upstream MIT notice is
reproduced below. Include this notice alongside Zygos's LICENSE when
redistributing binaries that incorporate the dependency.

```text
Copyright (c) 2024 Karl Seguin.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

## rtk (long-tail output filters)

`src/worker/filter/longtail_table.zig` is generated from the built-in TOML
filters of rtk (https://github.com/rtk-ai/rtk), commit
`1c6fe07c82acff1ef703fc9b750a91776583c5e3`, `src/filters/*.toml`, and
`src/worker/filter/longtail.zig` ports the pipeline of rtk's
`src/core/toml_filter.rs` and `text/src/lib.rs`. These parts of rtk are
licensed under the Apache License, Version 2.0, Copyright 2026 RTK AI Labs
(license text: https://www.apache.org/licenses/LICENSE-2.0 and the `LICENSE`
file of that commit). Zygos made changes: the filters are compiled into a Zig
table, matched by a small std-only regex engine, and guarded as described in
`docs/specs/filter.md` S8.7. Nothing from rtk's `engine/` or `proxy/`
directories (BUSL-1.1) was read or used.

## rtk (gh, docker, kubectl filters and the log summary)

`src/worker/filter/gh.zig`, `src/worker/filter/container.zig` and
`src/worker/filter/logs.zig` port ideas and code from rtk
(https://github.com/rtk-ai/rtk), commit
`1c6fe07c82acff1ef703fc9b750a91776583c5e3`: `format_pr_checks`,
`format_run_view` and `filter_markdown_body` from `src/cmds/git/gh_cmd.rs`, the
container, compose and kubectl formatters from `src/cmds/cloud/container.rs`,
and the log normalisation and severity buckets of `src/cmds/system/log_cmd.rs`.
These parts of rtk are licensed under the Apache License, Version 2.0,
Copyright 2026 RTK AI Labs (license text:
https://www.apache.org/licenses/LICENSE-2.0 and the `LICENSE` file of that
commit). Zygos made changes: the filters parse the default non-TTY output of
the commands instead of the JSON rtk requests, are matched against column
offsets taken from the header row, and are guarded as described in
`docs/specs/filter.md` S8.8. Nothing from rtk's `engine/` or `proxy/`
directories (BUSL-1.1) was read or used.
