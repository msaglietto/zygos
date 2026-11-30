#!/usr/bin/env python3
"""Generate src/worker/filter/longtail_table.zig from rtk's TOML filters.

Usage: scripts/gen_longtail_table.py RTK_CHECKOUT [OUT.zig]

Reads RTK_CHECKOUT/src/filters/*.toml (Apache-2.0, rtk-ai/rtk) and writes the
compiled-in table the long-tail filter engine runs (docs/specs/filter.md S8.7).
Needs Python 3.11+ (tomllib). Not part of the build: the generated file is
committed; rerun this only to move to a newer rtk commit.
"""
import glob
import re
import os
import subprocess
import sys
import tomllib

KNOWN_FIELDS = {
    "description", "match_command", "strip_ansi", "strip_lines_matching",
    "keep_lines_matching", "truncate_lines_at", "head_lines", "tail_lines",
    "max_lines", "on_empty", "match_output", "filter_stderr",
}


def zstr(s: str) -> str:
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\t":
            out.append("\\t")
        elif ch == "\r":
            out.append("\\r")
        elif o < 0x20 or o == 0x7F:
            out.append("\\x%02x" % o)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


# First words a filter's match_command can start with, when the leading
# literal run of the pattern is not enough (a group before the tool word).
TOOL_OVERRIDES = {
    "gcc": ["gcc", "g++"],
    "nx": ["nx", "pnpm"],
    "spring-boot": ["mvn", "java", "gradle"],
}


def tools_of(name, pattern):
    if name in TOOL_OVERRIDES:
        return TOOL_OVERRIDES[name]
    m = re.match(r"\^([A-Za-z0-9_+-]+)", pattern)
    assert m, (name, pattern)
    return [m.group(1)]


def zopt_int(v):
    return "null" if v is None else str(v)


def zopt_str(v):
    return "null" if v is None else zstr(v)


def zlist(items):
    if not items:
        return "&.{}"
    return "&.{ " + ", ".join(zstr(i) for i in items) + " }"


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    root = sys.argv[1]
    out_path = sys.argv[2] if len(sys.argv) > 2 else "src/worker/filter/longtail_table.zig"
    commit = subprocess.run(
        ["git", "-C", root, "rev-parse", "HEAD"], capture_output=True, text=True, check=True
    ).stdout.strip()

    filters, tests = {}, {}
    for path in sorted(glob.glob(os.path.join(root, "src/filters/*.toml"))):
        with open(path, "rb") as f:
            doc = tomllib.load(f)
        for name, fd in doc.get("filters", {}).items():
            extra = set(fd) - KNOWN_FIELDS
            assert not extra, (name, extra)
            assert "replace" not in fd, name  # the engine implements no `replace`
            assert not (fd.get("strip_lines_matching") and fd.get("keep_lines_matching")), name
            assert name not in filters, name
            filters[name] = fd
        for name, cases in doc.get("tests", {}).items():
            tests.setdefault(name, []).extend(cases)
    for name in tests:
        assert name in filters, "tests for unknown filter " + name

    o = []
    o.append("//! Generated from rtk %s src/filters/*.toml (Apache-2.0). Do not edit by hand." % commit)
    o.append("//! Source: https://github.com/rtk-ai/rtk. Regenerate with scripts/gen_longtail_table.py.")
    o.append("//! Copyright rtk-ai and contributors; licensed under the Apache License 2.0.")
    o.append("//! Each entry is one rtk filter plus its inline test cases (docs/specs/filter.md S8.7).")
    o.append("")
    o.append("pub const commit = %s;" % zstr(commit))
    o.append("")
    o.append("pub const Case = struct { name: []const u8, input: []const u8, expected: []const u8 };")
    o.append("")
    o.append("/// `unless`: skip this rule when it also matches (rtk keeps errors out of a short-circuit).")
    o.append("pub const MatchRule = struct { pattern: []const u8, message: []const u8, unless: ?[]const u8 = null };")
    o.append("")
    o.append("pub const Entry = struct {")
    o.append("    name: []const u8,")
    o.append("    match_command: []const u8,")
    o.append("    /// Exact words argv[0] may be (basename). Keeps `make.sh` and `jq-wrapper` out.")
    o.append("    tools: []const []const u8,")
    o.append("    strip_ansi: bool,")
    o.append("    match_output: []const MatchRule,")
    o.append("    strip_lines_matching: []const []const u8,")
    o.append("    keep_lines_matching: []const []const u8,")
    o.append("    truncate_lines_at: ?usize,")
    o.append("    head_lines: ?usize,")
    o.append("    tail_lines: ?usize,")
    o.append("    max_lines: ?usize,")
    o.append("    on_empty: ?[]const u8,")
    o.append("    /// rtk merges stderr into stdout for this filter; Zygos's bash already does.")
    o.append("    filter_stderr: bool,")
    o.append("    tests: []const Case,")
    o.append("};")
    o.append("")
    o.append("pub const entries = [_]Entry{")
    ncases = 0
    for name in sorted(filters):
        fd = filters[name]
        o.append("    .{")
        o.append("        .name = %s," % zstr(name))
        o.append("        .match_command = %s," % zstr(fd["match_command"]))
        o.append("        .tools = %s," % zlist(tools_of(name, fd["match_command"])))
        o.append("        .strip_ansi = %s," % ("true" if fd.get("strip_ansi") else "false"))
        rules = []
        for r in fd.get("match_output", []):
            assert set(r) <= {"pattern", "message", "unless"}, (name, r)
            rules.append(".{ .pattern = %s, .message = %s, .unless = %s }" % (
                zstr(r["pattern"]), zstr(r["message"]), zopt_str(r.get("unless"))))
        o.append("        .match_output = %s," % ("&.{ " + ", ".join(rules) + " }" if rules else "&.{}"))
        o.append("        .strip_lines_matching = %s," % zlist(fd.get("strip_lines_matching", [])))
        o.append("        .keep_lines_matching = %s," % zlist(fd.get("keep_lines_matching", [])))
        o.append("        .truncate_lines_at = %s," % zopt_int(fd.get("truncate_lines_at")))
        o.append("        .head_lines = %s," % zopt_int(fd.get("head_lines")))
        o.append("        .tail_lines = %s," % zopt_int(fd.get("tail_lines")))
        o.append("        .max_lines = %s," % zopt_int(fd.get("max_lines")))
        o.append("        .on_empty = %s," % zopt_str(fd.get("on_empty")))
        o.append("        .filter_stderr = %s," % ("true" if fd.get("filter_stderr") else "false"))
        cases = tests.get(name, [])
        ncases += len(cases)
        if cases:
            o.append("        .tests = &.{")
            for c in cases:
                o.append("            .{ .name = %s, .input = %s, .expected = %s }," % (
                    zstr(c["name"]), zstr(c["input"]), zstr(c["expected"])))
            o.append("        },")
        else:
            o.append("        .tests = &.{},")
        o.append("    },")
    o.append("};")
    o.append("")
    o.append("pub const case_count = %d;" % ncases)
    o.append("")
    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(o))
    print("wrote %s: %d filters, %d cases" % (out_path, len(filters), ncases))


if __name__ == "__main__":
    main()
