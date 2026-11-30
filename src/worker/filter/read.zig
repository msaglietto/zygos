//! Read filter: lockfile collapse (S8.3 / S8.6, docs/specs/filter.md).
//!
//! When an agent reads a lockfile, the useful content is the package set;
//! checksums, sources and dependency edges are bulk. `collapse` returns a
//! sorted, de-duplicated `name@version` list plus an honest marker saying what
//! was dropped. Pure: no I/O, allocates only from the caller's arena.
//!
//! Parsers are written from the file formats themselves. The JSON lockfiles
//! (package-lock.json, composer.lock) and bun.lock are the named,
//! operator-approved exception to "structured formats are sacred" (S8.3).

const std = @import("std");

pub const Kind = enum { cargo, poetry, uv, yarn_v1, pnpm, go_sum, npm, bun, composer };

/// Exact basename match only; `notCargo.lock` is not a Cargo.lock.
pub fn lockfileFor(basename: []const u8) ?Kind {
    const table = [_]struct { []const u8, Kind }{
        .{ "Cargo.lock", .cargo },
        .{ "poetry.lock", .poetry },
        .{ "uv.lock", .uv },
        .{ "yarn.lock", .yarn_v1 },
        .{ "pnpm-lock.yaml", .pnpm },
        .{ "go.sum", .go_sum },
        .{ "package-lock.json", .npm },
        .{ "bun.lock", .bun },
        .{ "composer.lock", .composer },
    };
    for (table) |e| if (std.mem.eql(u8, basename, e[0])) return e[1];
    return null;
}

fn fileName(kind: Kind) []const u8 {
    return switch (kind) {
        .cargo => "Cargo.lock",
        .poetry => "poetry.lock",
        .uv => "uv.lock",
        .yarn_v1 => "yarn.lock",
        .pnpm => "pnpm-lock.yaml",
        .go_sum => "go.sum",
        .npm => "package-lock.json",
        .bun => "bun.lock",
        .composer => "composer.lock",
    };
}

/// Small outputs pass through (S8.3).
const min_bytes = 80;

const Pkgs = std.ArrayList([]const u8);

/// Null when the text is under 80 bytes, yields zero packages, or the
/// collapsed form would not be shorter than the input.
pub fn collapse(arena: std.mem.Allocator, kind: Kind, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (text.len < min_bytes) return null;
    var pkgs: Pkgs = .empty;
    // False when a record was started but never completed (a truncated file):
    // the count in the marker would look authoritative and be wrong.
    const complete = switch (kind) {
        .cargo, .poetry, .uv => try parseToml(arena, text, &pkgs),
        .yarn_v1 => try parseYarn(arena, text, &pkgs),
        .npm => try parseNpm(arena, text, &pkgs),
        .composer => try parseComposer(arena, text, &pkgs),
        .pnpm => try parsePnpm(arena, text, &pkgs),
        .go_sum => try parseGoSum(arena, text, &pkgs),
        .bun => try parseBun(arena, text, &pkgs),
    };
    if (!complete or pkgs.items.len == 0) return null;

    std.mem.sort([]const u8, pkgs.items, {}, lessThan);
    var n: usize = 0;
    for (pkgs.items) |p| {
        if (n > 0 and std.mem.eql(u8, pkgs.items[n - 1], p)) continue;
        pkgs.items[n] = p;
        n += 1;
    }

    var out: std.ArrayList(u8) = .empty;
    for (pkgs.items[0..n]) |p| {
        try out.appendSlice(arena, p);
        try out.append(arena, '\n');
    }
    const marker = try std.fmt.allocPrint(
        arena,
        "[... zygos read: {s}, {d} package{s}; checksums/sources/deps dropped; this is not the file: re-read with \"raw\":true before write_file ...]",
        .{ fileName(kind), n, if (n == 1) "" else "s" },
    );
    try out.appendSlice(arena, marker);
    if (out.items.len >= text.len) return null;
    return out.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// False (nothing added) when the name or version is empty: the record was
/// started but is not a package, so the caller must treat the file as incomplete.
fn add(arena: std.mem.Allocator, pkgs: *Pkgs, name: []const u8, version: []const u8) error{OutOfMemory}!bool {
    if (name.len == 0 or version.len == 0) return false;
    try pkgs.append(arena, try std.fmt.allocPrint(arena, "{s}@{s}", .{ name, version }));
    return true;
}

fn lineIter(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, text, '\n');
}

// ---- TOML: Cargo.lock, poetry.lock, uv.lock -------------------------------

/// `key = "value"` at column 0; returns value, or null if the line is not that key.
fn tomlString(line: []const u8, key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, key)) return null;
    var rest = std.mem.trimStart(u8, line[key.len..], " \t");
    if (rest.len == 0 or rest[0] != '=') return null;
    rest = std.mem.trimStart(u8, rest[1..], " \t");
    if (rest.len == 0 or rest[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
    return rest[1..end];
}

/// `[[package]]`, optionally followed by blanks and a `#` comment.
fn isPackageHeader(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "[[package]]")) return false;
    const rest = std.mem.trim(u8, line["[[package]]".len..], " \t");
    return rest.len == 0 or rest[0] == '#';
}

/// False when a `[[package]]` block ended without both a name and a version.
fn parseToml(arena: std.mem.Allocator, text: []const u8, pkgs: *Pkgs) error{OutOfMemory}!bool {
    var complete = true;
    var in_pkg = false;
    var name: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var lines = lineIter(text);
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (name != null and version != null) {
                if (!try add(arena, pkgs, name.?, version.?)) complete = false;
            } else if (in_pkg) complete = false;
            name = null;
            version = null;
            in_pkg = isPackageHeader(line);
            // `[[package]x`, `[[package.dependencies]]`: a package-like header
            // that is not the exact one is a shape this parser does not know.
            if (!in_pkg and std.mem.startsWith(u8, line, "[[package")) complete = false;
            continue;
        }
        if (!in_pkg) continue;
        if (tomlString(line, "name")) |v| {
            name = v;
        } else if (tomlString(line, "version")) |v| {
            version = v;
        }
    }
    if (name != null and version != null) {
        if (!try add(arena, pkgs, name.?, version.?)) complete = false;
    } else if (in_pkg) complete = false;
    return complete;
}

// ---- yarn.lock (v1; berry's `version: x` form also reads) -------------------

fn yarnName(header: []const u8) ?[]const u8 {
    const comma = std.mem.indexOfScalar(u8, header, ',') orelse header.len;
    const first = std.mem.trim(u8, header[0..comma], " \t\"");
    const at = std.mem.indexOfScalarPos(u8, first, 1, '@') orelse return null;
    return first[0..at];
}

/// False when an entry header never reached its `version` line.
fn parseYarn(arena: std.mem.Allocator, text: []const u8, pkgs: *Pkgs) error{OutOfMemory}!bool {
    var complete = true;
    var cur: ?[]const u8 = null;
    var lines = lineIter(text);
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] != ' ' and line[0] != '\t') {
            if (cur != null) complete = false;
            // A top-level line that is not `header:` is a truncated one.
            if (line[line.len - 1] != ':') complete = false;
            cur = if (line[line.len - 1] == ':') yarnName(line[0 .. line.len - 1]) else null;
            continue;
        }
        const name = cur orelse continue;
        if (line.len < 3 or !std.mem.startsWith(u8, line, "  ") or line[2] == ' ') continue;
        const body = line[2..];
        if (!std.mem.startsWith(u8, body, "version")) continue;
        var rest = body["version".len..];
        if (rest.len == 0 or (rest[0] != ' ' and rest[0] != ':')) continue;
        if (rest[0] == ':') rest = rest[1..];
        const v = std.mem.trim(u8, rest, " \t\"");
        // `version "1.0` lost its closing quote: the value is cut short.
        const open_quote = std.mem.trim(u8, rest, " \t");
        if (open_quote.len > 0 and open_quote[0] == '"' and (open_quote.len < 2 or open_quote[open_quote.len - 1] != '"')) complete = false;
        if (!try add(arena, pkgs, name, v)) complete = false;
        cur = null;
    }
    return complete and cur == null;
}

// ---- pnpm-lock.yaml (v6-v9 key forms) -----------------------------------------

/// False when a package key line has no parseable `name@version`.
fn parsePnpm(arena: std.mem.Allocator, text: []const u8, pkgs: *Pkgs) error{OutOfMemory}!bool {
    var complete = true;
    var in_packages = false;
    var lines = lineIter(text);
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] != ' ') {
            in_packages = std.mem.eql(u8, line, "packages:");
            continue;
        }
        if (!in_packages) continue;
        if (!std.mem.startsWith(u8, line, "  ") or line[2] == ' ') continue;
        const body = line[2..];
        var key: []const u8 = undefined;
        if (body[0] == '\'' or body[0] == '"') {
            const close = std.mem.indexOfScalarPos(u8, body, 1, body[0]) orelse {
                complete = false;
                continue;
            };
            key = body[1..close];
        } else {
            const colon = std.mem.indexOfScalar(u8, body, ':') orelse {
                complete = false;
                continue;
            };
            key = body[0..colon];
        }
        if (key.len > 0 and key[0] == '/') key = key[1..];
        if (std.mem.indexOfScalar(u8, key, '(')) |p| key = key[0..p];
        const at = std.mem.indexOfScalarPos(u8, key, 1, '@') orelse {
            complete = false;
            continue;
        };
        const version = key[at + 1 ..];
        if (version.len == 0 or !std.ascii.isDigit(version[0])) {
            complete = false;
            continue;
        }
        if (!try add(arena, pkgs, key[0..at], version)) complete = false;
    }
    return complete;
}

// ---- go.sum ---------------------------------------------------------------------

/// False when a non-blank line is not `module version h1:hash`.
fn parseGoSum(arena: std.mem.Allocator, text: []const u8, pkgs: *Pkgs) error{OutOfMemory}!bool {
    var complete = true;
    var lines = lineIter(text);
    while (lines.next()) |raw| {
        var it = std.mem.tokenizeAny(u8, raw, " \t\r");
        const module = it.next() orelse continue;
        var version = it.next() orelse {
            complete = false;
            continue;
        };
        const hash = it.next() orelse {
            complete = false;
            continue;
        };
        if (!std.mem.startsWith(u8, hash, "h1:") or hash.len == "h1:".len) {
            complete = false;
            continue;
        }
        if (std.mem.endsWith(u8, version, "/go.mod")) version = version[0 .. version.len - "/go.mod".len];
        if (version.len < 2 or version[0] != 'v') {
            complete = false;
            continue;
        }
        if (!try add(arena, pkgs, module, version)) complete = false;
    }
    return complete;
}

// ---- package-lock.json (v2/v3 `packages`, v1 `dependencies`) ---------------------

fn parseJson(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?std.json.Value {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (v != .object) return null;
    return v;
}

fn objString(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return if (f == .string) f.string else null;
}

/// False when a package entry carries no version (workspace links excepted).
fn parseNpm(arena: std.mem.Allocator, text: []const u8, pkgs: *Pkgs) error{OutOfMemory}!bool {
    var complete = true;
    const root = (try parseJson(arena, text)) orelse return true;
    if (root.object.get("packages")) |p| {
        if (p == .object) {
            const marker = "node_modules/";
            var it = p.object.iterator();
            while (it.next()) |e| {
                const key = e.key_ptr.*;
                if (key.len == 0) continue; // the root project
                const i = std.mem.lastIndexOf(u8, key, marker) orelse continue;
                const version = objString(e.value_ptr.*, "version") orelse {
                    if (!isLink(e.value_ptr.*)) complete = false;
                    continue;
                };
                if (!try add(arena, pkgs, key[i + marker.len ..], version)) complete = false;
            }
        }
    }
    if (pkgs.items.len == 0) {
        if (root.object.get("dependencies")) |d| {
            if (!try walkNpmV1(arena, d, pkgs)) complete = false;
        }
    }
    return complete;
}

fn isLink(v: std.json.Value) bool {
    if (v != .object) return false;
    const l = v.object.get("link") orelse return false;
    return l == .bool and l.bool;
}

fn walkNpmV1(arena: std.mem.Allocator, deps: std.json.Value, pkgs: *Pkgs) error{OutOfMemory}!bool {
    if (deps != .object) return true;
    var complete = true;
    var it = deps.object.iterator();
    while (it.next()) |e| {
        const v = e.value_ptr.*;
        if (objString(v, "version")) |ver| {
            if (!try add(arena, pkgs, e.key_ptr.*, ver)) complete = false;
        } else if (v == .object) complete = false;
        if (v == .object) {
            if (v.object.get("dependencies")) |sub| {
                if (!try walkNpmV1(arena, sub, pkgs)) complete = false;
            }
        }
    }
    return complete;
}

// ---- bun.lock (JSONC: trailing commas, so a tolerant line scan) -------------------

/// False when a package entry was started (`"name": [`) but its
/// `"name@version"` string never closed or has no version.
fn parseBun(arena: std.mem.Allocator, text: []const u8, pkgs: *Pkgs) error{OutOfMemory}!bool {
    var complete = true;
    var in_packages = false;
    var lines = lineIter(text);
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "\"packages\":")) in_packages = true;
        if (line.len == 0 or line[0] != '"') continue;
        const sep = std.mem.indexOf(u8, line, "\": [") orelse continue;
        if (!in_packages) continue;
        const start = sep + 5;
        if (start >= line.len or line[sep + 4] != '"') {
            complete = false;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse {
            complete = false;
            continue;
        };
        const spec = line[start..end];
        const at = std.mem.indexOfScalarPos(u8, spec, 1, '@') orelse {
            complete = false;
            continue;
        };
        const version = spec[at + 1 ..];
        if (std.mem.startsWith(u8, version, "workspace:")) continue;
        if (!try add(arena, pkgs, spec[0..at], version)) complete = false;
    }
    return complete;
}

// ---- composer.lock ------------------------------------------------------------------

/// False when a package entry lacks a name or a version.
fn parseComposer(arena: std.mem.Allocator, text: []const u8, pkgs: *Pkgs) error{OutOfMemory}!bool {
    var complete = true;
    const root = (try parseJson(arena, text)) orelse return true;
    for ([_][]const u8{ "packages", "packages-dev" }) |section| {
        const arr = root.object.get(section) orelse continue;
        if (arr != .array) continue;
        for (arr.array.items) |item| {
            const name = objString(item, "name");
            const version = objString(item, "version");
            if (name == null or version == null) {
                complete = false;
                continue;
            }
            if (!try add(arena, pkgs, name.?, version.?)) complete = false;
        }
    }
    return complete;
}

const h64 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const sri = "sha512-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==";

const cargo_fixture =
    \\# This file is automatically @generated by Cargo.
    \\# It is not intended for manual editing.
    \\version = 3
    \\
    \\[[package]]
    \\name = "serde_derive"
    \\version = "1.0.200"
    \\source = "registry+https://github.com/rust-lang/crates.io-index"
    \\checksum = "
++ h64 ++
    \\"
    \\dependencies = [
    \\ "proc-macro2",
    \\ "quote",
    \\]
    \\
    \\[[package]]
    \\name = "serde"
    \\version = "1.0.200"
    \\source = "registry+https://github.com/rust-lang/crates.io-index"
    \\checksum = "
++ h64 ++
    \\"
    \\dependencies = [
    \\ "serde_derive",
    \\]
    \\
    \\[[package]]
    \\name = "zygos"
    \\version = "0.1.0"
    \\dependencies = [
    \\ "serde",
    \\]
    \\
;

const poetry_fixture =
    \\# This file is automatically @generated by Poetry 1.8.2 and should not be changed by hand.
    \\
    \\[[package]]
    \\name = "requests"
    \\version = "2.31.0"
    \\description = "Python HTTP for Humans."
    \\optional = false
    \\python-versions = ">=3.7"
    \\files = [
    \\    {file = "requests-2.31.0-py3-none-any.whl", hash = "sha256:
++ h64 ++
    \\"},
    \\]
    \\
    \\[package.dependencies]
    \\certifi = ">=2017.4.17"
    \\urllib3 = ">=1.21.1,<3"
    \\
    \\[[package]]
    \\name = "certifi"
    \\version = "2024.2.2"
    \\description = "Python package for providing Mozilla's CA Bundle."
    \\optional = false
    \\python-versions = ">=3.6"
    \\files = [
    \\    {file = "certifi-2024.2.2-py3-none-any.whl", hash = "sha256:
++ h64 ++
    \\"},
    \\]
    \\
    \\[metadata]
    \\lock-version = "2.0"
    \\python-versions = "^3.12"
    \\content-hash = "
++ h64 ++
    \\"
    \\
;

const uv_fixture =
    \\version = 1
    \\requires-python = ">=3.12"
    \\
    \\[[package]]
    \\name = "httpx"
    \\version = "0.27.0"
    \\source = { registry = "https://pypi.org/simple" }
    \\dependencies = [
    \\    { name = "anyio" },
    \\    { name = "certifi" },
    \\]
    \\sdist = { url = "https://files.pythonhosted.org/packages/httpx-0.27.0.tar.gz", hash = "sha256:
++ h64 ++
    \\" }
    \\
    \\[[package]]
    \\name = "anyio"
    \\version = "4.3.0"
    \\source = { registry = "https://pypi.org/simple" }
    \\sdist = { url = "https://files.pythonhosted.org/packages/anyio-4.3.0.tar.gz", hash = "sha256:
++ h64 ++
    \\" }
    \\
    \\[package.metadata]
    \\requires-dist = [{ name = "idna", specifier = ">=2.8" }]
    \\
;

const yarn_fixture =
    \\# THIS IS AN AUTOGENERATED FILE. DO NOT EDIT THIS FILE DIRECTLY.
    \\# yarn lockfile v1
    \\
    \\
    \\"@babel/code-frame@^7.0.0", "@babel/code-frame@^7.10.4":
    \\  version "7.12.13"
    \\  resolved "https://registry.yarnpkg.com/@babel/code-frame/-/code-frame-7.12.13.tgz#dcfc826beef65e75c50e21d3837d7d95798dd658"
    \\  integrity
++ " " ++ sri ++
    \\
    \\  dependencies:
    \\    "@babel/highlight" "^7.12.13"
    \\
    \\lodash@^4.17.15, lodash@^4.17.21:
    \\  version "4.17.21"
    \\  resolved "https://registry.yarnpkg.com/lodash/-/lodash-4.17.21.tgz#679591c564c3bffaae8454cf0b3df370c3d6911c"
    \\  integrity
++ " " ++ sri ++
    \\
    \\
;

const pnpm_fixture =
    \\lockfileVersion: '9.0'
    \\
    \\importers:
    \\  .:
    \\    dependencies:
    \\      lodash:
    \\        specifier: ^4.17.21
    \\        version: 4.17.21
    \\
    \\packages:
    \\
    \\  '@babel/code-frame@7.12.13':
    \\    resolution: {integrity:
++ " " ++ sri ++
    \\}
    \\
    \\  lodash@4.17.21:
    \\    resolution: {integrity:
++ " " ++ sri ++
    \\}
    \\
    \\  /react-dom@18.2.0(react@18.2.0):
    \\    resolution: {integrity:
++ " " ++ sri ++
    \\}
    \\    peerDependencies:
    \\      react: ^18.2.0
    \\
    \\snapshots:
    \\
    \\  lodash@4.17.21: {}
    \\
;

const go_fixture =
    \\github.com/pkg/errors v0.9.1 h1:FEBLx1zS214owpjy7qsBeixbURkuhQAwrK5UwLGTwt4=
    \\github.com/pkg/errors v0.9.1/go.mod h1:bwawxfHBFNV+L2hUp1rHADufV3IMtnDRdf1r5NINEl0=
    \\golang.org/x/sys v0.15.0 h1:h48lPFYpsTvQJZF4EKyI4aLHaev3CxivZmv7yZig9pc=
    \\golang.org/x/sys v0.15.0/go.mod h1:/VUhepiaJMQUp4+oa/7Zr1D23ma6VTLIYjOOTFZPUcA=
    \\
;

const npm_fixture =
    \\{
    \\  "name": "demo",
    \\  "version": "1.0.0",
    \\  "lockfileVersion": 3,
    \\  "requires": true,
    \\  "packages": {
    \\    "": { "name": "demo", "version": "1.0.0", "dependencies": { "lodash": "^4.17.21" } },
    \\    "node_modules/lodash": {
    \\      "version": "4.17.21",
    \\      "resolved": "https://registry.npmjs.org/lodash/-/lodash-4.17.21.tgz",
    \\      "integrity": "
++ sri ++
    \\"
    \\    },
    \\    "node_modules/@babel/code-frame": {
    \\      "version": "7.12.13",
    \\      "resolved": "https://registry.npmjs.org/@babel/code-frame/-/code-frame-7.12.13.tgz",
    \\      "integrity": "
++ sri ++
    \\"
    \\    },
    \\    "node_modules/a/node_modules/lodash": {
    \\      "version": "3.10.1",
    \\      "resolved": "https://registry.npmjs.org/lodash/-/lodash-3.10.1.tgz",
    \\      "integrity": "
++ sri ++
    \\"
    \\    }
    \\  }
    \\}
    \\
;

const npm_v1_fixture =
    \\{
    \\  "name": "demo",
    \\  "lockfileVersion": 1,
    \\  "dependencies": {
    \\    "lodash": {
    \\      "version": "4.17.21",
    \\      "resolved": "https://registry.npmjs.org/lodash/-/lodash-4.17.21.tgz",
    \\      "integrity": "
++ sri ++
    \\",
    \\      "dependencies": {
    \\        "tiny": { "version": "0.0.1", "resolved": "https://registry.npmjs.org/tiny/-/tiny-0.0.1.tgz", "integrity": "
++ sri ++
    \\" }
    \\      }
    \\    }
    \\  }
    \\}
    \\
;

const bun_fixture =
    \\{
    \\  "lockfileVersion": 1,
    \\  "workspaces": {
    \\    "": {
    \\      "name": "demo",
    \\      "dependencies": {
    \\        "lodash": "^4.17.21",
    \\      },
    \\    },
    \\  },
    \\  "packages": {
    \\    "lodash": ["lodash@4.17.21", "", {},
++ " \"" ++ sri ++
    \\"],
    \\
    \\    "@babel/code-frame": ["@babel/code-frame@7.12.13", "", { "dependencies": { "@babel/highlight": "^7.12.13" } },
++ " \"" ++ sri ++
    \\"],
    \\  }
    \\}
    \\
;

const composer_fixture =
    \\{
    \\    "_readme": ["This file locks the dependencies of your project to a known state"],
    \\    "content-hash": "
++ h64 ++
    \\",
    \\    "packages": [
    \\        {
    \\            "name": "monolog/monolog",
    \\            "version": "3.5.0",
    \\            "source": { "type": "git", "url": "https://github.com/Seldaek/monolog.git", "reference": "
++ h64 ++
    \\" },
    \\            "require": { "php": ">=8.1" }
    \\        }
    \\    ],
    \\    "packages-dev": [
    \\        {
    \\            "name": "phpunit/phpunit",
    \\            "version": "10.5.3",
    \\            "source": { "type": "git", "url": "https://github.com/sebastianbergmann/phpunit.git", "reference": "
++ h64 ++
    \\" }
    \\        }
    \\    ]
    \\}
    \\
;

fn expectCollapse(kind: Kind, fixture: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = (try collapse(arena.allocator(), kind, fixture)) orelse return error.TestUnexpectedNull;
    try std.testing.expectEqualStrings(expected, out);
}

test "cargo lockfile collapses" {
    try expectCollapse(.cargo, cargo_fixture,
        \\serde@1.0.200
        \\serde_derive@1.0.200
        \\zygos@0.1.0
        \\[... zygos read: Cargo.lock, 3 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "poetry lockfile collapses" {
    try expectCollapse(.poetry, poetry_fixture,
        \\certifi@2024.2.2
        \\requests@2.31.0
        \\[... zygos read: poetry.lock, 2 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "uv lockfile collapses" {
    try expectCollapse(.uv, uv_fixture,
        \\anyio@4.3.0
        \\httpx@0.27.0
        \\[... zygos read: uv.lock, 2 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "yarn lockfile collapses" {
    try expectCollapse(.yarn_v1, yarn_fixture,
        \\@babel/code-frame@7.12.13
        \\lodash@4.17.21
        \\[... zygos read: yarn.lock, 2 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "pnpm lockfile collapses" {
    try expectCollapse(.pnpm, pnpm_fixture,
        \\@babel/code-frame@7.12.13
        \\lodash@4.17.21
        \\react-dom@18.2.0
        \\[... zygos read: pnpm-lock.yaml, 3 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "go.sum lockfile collapses" {
    try expectCollapse(.go_sum, go_fixture,
        \\github.com/pkg/errors@v0.9.1
        \\golang.org/x/sys@v0.15.0
        \\[... zygos read: go.sum, 2 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "npm lockfile collapses" {
    try expectCollapse(.npm, npm_fixture,
        \\@babel/code-frame@7.12.13
        \\lodash@3.10.1
        \\lodash@4.17.21
        \\[... zygos read: package-lock.json, 3 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
    try expectCollapse(.npm, npm_v1_fixture,
        \\lodash@4.17.21
        \\tiny@0.0.1
        \\[... zygos read: package-lock.json, 2 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "bun lockfile collapses" {
    try expectCollapse(.bun, bun_fixture,
        \\@babel/code-frame@7.12.13
        \\lodash@4.17.21
        \\[... zygos read: bun.lock, 2 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "composer lockfile collapses" {
    try expectCollapse(.composer, composer_fixture,
        \\monolog/monolog@3.5.0
        \\phpunit/phpunit@10.5.3
        \\[... zygos read: composer.lock, 2 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "lockfileFor matches exact basenames only" {
    try std.testing.expectEqual(Kind.cargo, lockfileFor("Cargo.lock").?);
    try std.testing.expectEqual(Kind.poetry, lockfileFor("poetry.lock").?);
    try std.testing.expectEqual(Kind.uv, lockfileFor("uv.lock").?);
    try std.testing.expectEqual(Kind.yarn_v1, lockfileFor("yarn.lock").?);
    try std.testing.expectEqual(Kind.pnpm, lockfileFor("pnpm-lock.yaml").?);
    try std.testing.expectEqual(Kind.go_sum, lockfileFor("go.sum").?);
    try std.testing.expectEqual(Kind.npm, lockfileFor("package-lock.json").?);
    try std.testing.expectEqual(Kind.bun, lockfileFor("bun.lock").?);
    try std.testing.expectEqual(Kind.composer, lockfileFor("composer.lock").?);
    try std.testing.expect(lockfileFor("notCargo.lock") == null);
    try std.testing.expect(lockfileFor("sub/Cargo.lock") == null);
    try std.testing.expect(lockfileFor("cargo.lock") == null);
    try std.testing.expect(lockfileFor("Cargo.lock.bak") == null);
    try std.testing.expect(lockfileFor("") == null);
}

test "unparseable lockfile => null" {
    const junk = "this is not a lockfile at all, just prose that is long enough to clear the eighty byte floor.\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (comptime std.enums.values(Kind)) |k| {
        try std.testing.expect((try collapse(arena.allocator(), k, junk)) == null);
    }
    // Truncated JSON and a JSON array (wrong shape).
    try std.testing.expect((try collapse(arena.allocator(), .npm, "{\"packages\": {\"node_modules/a\": {\"version\": \"1.0.0\"" ++ " " ** 60)) == null);
    try std.testing.expect((try collapse(arena.allocator(), .composer, "[1, 2, 3]" ++ " " ** 80)) == null);
}

test "multibyte package name survives" {
    const fixture =
        \\example.com/日本語 v1.0.0 h1:FEBLx1zS214owpjy7qsBeixbURkuhQAwrK5UwLGTwt4=
        \\example.com/日本語 v1.0.0/go.mod h1:bwawxfHBFNV+L2hUp1rHADufV3IMtnDRdf1r5NINEl0=
        \\example.com/café v2.1.0 h1:h48lPFYpsTvQJZF4EKyI4aLHaev3CxivZmv7yZig9pc=
        \\
    ;
    try expectCollapse(.go_sum, fixture,
        \\example.com/café@v2.1.0
        \\example.com/日本語@v1.0.0
        \\[... zygos read: go.sum, 2 packages; checksums/sources/deps dropped; this is not the file: re-read with "raw":true before write_file ...]
    );
}

test "under 80 bytes => null" {
    const tiny = "[[package]]\nname = \"a\"\nversion = \"1.0.0\"\n";
    try std.testing.expect(tiny.len < 80);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try collapse(arena.allocator(), .cargo, tiny)) == null);
}

test "package count in marker is accurate" {
    // Same name@version listed three times plus one distinct: 2 unique.
    const block = "[[package]]\nname = \"dup\"\nversion = \"1.0.0\"\nchecksum = \"" ++ h64 ++ "\"\n\n";
    const fixture = block ++ block ++ block ++ "[[package]]\nname = \"other\"\nversion = \"2.0.0\"\nchecksum = \"" ++ h64 ++ "\"\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = (try collapse(arena.allocator(), .cargo, fixture)).?;
    try std.testing.expect(std.mem.indexOf(u8, out, "Cargo.lock, 2 packages;") != null);
    try std.testing.expect(std.mem.count(u8, out, "dup@1.0.0") == 1);
}

test "output not shorter than input => null" {
    // Many tiny packages, no bulk: the list plus marker is not shorter.
    const fixture = "[[package]]\nname = \"a\"\nversion = \"1\"\n[[package]]\nname = \"b\"\nversion = \"1\"\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try collapse(arena.allocator(), .cargo, fixture)) == null);
}

test "incomplete lockfile record => null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Truncated: the last [[package]] has a name but never reaches its version.
    try std.testing.expect((try collapse(a, .cargo, cargo_fixture ++ "[[package]]\nname = \"broken\"\n")) == null);
    try std.testing.expect((try collapse(a, .uv, uv_fixture ++ "[[package]]\nname = \"broken\"\n")) == null);
    // A yarn header whose entry has no version line.
    try std.testing.expect((try collapse(a, .yarn_v1, yarn_fixture ++ "broken@^1.0.0:\n  resolved \"https://example.com/broken.tgz\"\n")) == null);
    const pad = " " ** 80;
    // composer / npm entries without a version.
    try std.testing.expect((try collapse(a, .composer, "{\"packages\":[{\"name\":\"a/b\",\"version\":\"1.0.0\"},{\"name\":\"c/d\"}]," ++ pad ++ "\"x\":1}")) == null);
    try std.testing.expect((try collapse(a, .npm, "{\"packages\":{\"node_modules/a\":{\"version\":\"1.0.0\"},\"node_modules/b\":{\"resolved\":\"x\"}}," ++ pad ++ "\"x\":1}")) == null);
    // A workspace link has no version and is not a broken record.
    try std.testing.expect((try collapse(a, .npm, "{\"packages\":{\"node_modules/a\":{\"version\":\"1.0.0\",\"resolved\":\"" ++ "x" ** 80 ++ "\"},\"node_modules/w\":{\"resolved\":\"pkgs/w\",\"link\":true}}}")) != null);
}

test "go.sum with an empty checksum or non-v version ⇒ null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try collapse(a, .go_sum, go_fixture ++ "golang.org/x/text v0.14.0 h1:\n")) == null);
    try std.testing.expect((try collapse(a, .go_sum, go_fixture ++ "golang.org/x/text 0.14.0 h1:abc=\n")) == null);
    try std.testing.expect((try collapse(a, .go_sum, go_fixture ++ "golang.org/x/text x h1:abc=\n")) == null);
}

test "go.sum with a truncated last line => null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try collapse(a, .go_sum, go_fixture ++ "golang.org/x/text v0.14.0")) == null);
    try std.testing.expect((try collapse(a, .go_sum, go_fixture ++ "golang.org/x/text v0.14.0 sha256:abc\n")) == null);
    try std.testing.expect((try collapse(a, .go_sum, go_fixture ++ "golang.org/x/text\n")) == null);
}

test "bun.lock truncated mid-entry => null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try collapse(a, .bun, bun_fixture ++ "    \"broken\": [\"broken@1.0.")) == null);
    try std.testing.expect((try collapse(a, .bun, bun_fixture ++ "    \"broken\": [\"broken\", \"\"],\n")) == null);
    try std.testing.expect((try collapse(a, .bun, bun_fixture ++ "    \"broken\": [\n")) == null);
}

test "pnpm key without a version => null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "packages:\n\n  lodash@4.17.21:\n    resolution: {integrity: " ++ sri ++ "}\n\n";
    try std.testing.expect((try collapse(a, .pnpm, head)) != null);
    try std.testing.expect((try collapse(a, .pnpm, head ++ "  broken:\n    resolution: {integrity: " ++ sri ++ "}\n")) == null);
    try std.testing.expect((try collapse(a, .pnpm, head ++ "  broken@:\n    resolution: {}\n")) == null);
    try std.testing.expect((try collapse(a, .pnpm, head ++ "  '@scope/broken")) == null);
}

test "empty version field => null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try collapse(a, .yarn_v1, yarn_fixture ++ "empty@^1.0.0:\n  version \"\"\n  resolved \"https://example.com/e.tgz\"\n")) == null);
    try std.testing.expect((try collapse(a, .cargo, cargo_fixture ++ "[[package]]\nname = \"empty\"\nversion = \"\"\n")) == null);
    const pad = " " ** 80;
    try std.testing.expect((try collapse(a, .npm, "{\"packages\":{\"node_modules/a\":{\"version\":\"1.0.0\"},\"node_modules/b\":{\"version\":\"\"}}," ++ pad ++ "\"x\":1}")) == null);
    try std.testing.expect((try collapse(a, .composer, "{\"packages\":[{\"name\":\"a/b\",\"version\":\"1.0.0\"},{\"name\":\"c/d\",\"version\":\"\"}]," ++ pad ++ "\"x\":1}")) == null);
}

test "no leaks (testing.allocator)" {
    // Everything allocates from the caller's arena; the arena's backing is
    // testing.allocator, which fails the test if anything escapes.
    const cases = [_]struct { Kind, []const u8 }{
        .{ .cargo, cargo_fixture },       .{ .poetry, poetry_fixture },
        .{ .uv, uv_fixture },             .{ .yarn_v1, yarn_fixture },
        .{ .pnpm, pnpm_fixture },         .{ .go_sum, go_fixture },
        .{ .npm, npm_fixture },           .{ .bun, bun_fixture },
        .{ .composer, composer_fixture },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expect((try collapse(arena.allocator(), c[0], c[1])) != null);
    }
}

test "commented package header still counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fx = cargo_fixture ++ "[[package]] # note\nname = \"extra\"\nversion = \"0.2.0\"\n";
    const out = (try collapse(a, .cargo, fx)).?;
    try std.testing.expect(std.mem.indexOf(u8, out, "extra@0.2.0\n") != null);
    // Any other `[[package...` line that is not an exact header is incomplete.
    try std.testing.expect((try collapse(a, .cargo, cargo_fixture ++ "[[package]]x\nname = \"extra\"\nversion = \"0.2.0\"\n")) == null);
    try std.testing.expect((try collapse(a, .cargo, cargo_fixture ++ "[[package.dependencies]]\nname = \"extra\"\nversion = \"0.2.0\"\n")) == null);
    try std.testing.expect((try collapse(a, .cargo, cargo_fixture ++ "[[package]\nname = \"extra\"\nversion = \"0.2.0\"\n")) == null);
}

test "yarn truncated header or unclosed version ⇒ null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try collapse(a, .yarn_v1, yarn_fixture ++ "\ntruncated@^1.0.0\n")) == null);
    try std.testing.expect((try collapse(a, .yarn_v1, yarn_fixture ++ "\nbroken@^1.0.0:\n  version \"1.0\n  resolved \"https://example.com/b.tgz\"\n")) == null);
}
