// api.zig — nix data access: search, eval, options
// No HTTP. No curl. nix is on PATH by definition on NixOS.
const std = @import("std");
const types = @import("types.zig");
const errors = @import("errors.zig");
const output = @import("output.zig");

// ─── Persistent package index ──────────────────────────────────────────────
//
// `nix search nixpkgs <query>` re-evaluates the entire nixpkgs attrset on every
// invocation — several seconds of work per keystroke. To make search feel
// instant, we build the FULL package index once (`nix search nixpkgs --json`
// with no query), cache it to disk keyed by the nixpkgs revision, and serve all
// searches by substring-matching against the in-memory index. Subsequent runs
// load the cached index from disk instead of re-evaluating nixpkgs.
//
// Cache layout: ~/.cache/om/packages-<rev>.{json,-v2.bin}
// The <rev> is the nixpkgs flake revision and the marker (~/.cache/om/rev) that
// records it expires after INDEX_TTL_SECONDS, so the cache re-keys itself when
// nixpkgs moves instead of pinning an old catalogue forever. See nixpkgsRev.

// The in-memory index, once loaded. The index and ALL its strings are allocated
// with std.heap.page_allocator and owned for the process lifetime (a one-shot CLI,
// so never freed). This is essential: the caller's arena resets on every keystroke,
// so the strings must NOT borrow from it.
var index_cache: ?[]types.NixPackage = null;
const index_alloc = std.heap.page_allocator;

// How long a recorded nixpkgs revision is trusted before it is re-checked.
// Re-checking is one `nix flake metadata` call (~2s) and only rebuilds the index
// when the registry's nixpkgs actually moved — but without it a `nix flake
// update` or a registry bump leaves om serving a stale catalogue forever: new
// package sets (python313Packages -> python314Packages) missing, removed ones
// still listed, and every attr from them uninstallable.
const INDEX_TTL_SECONDS: i64 = 24 * 60 * 60;

// Seconds since the marker file was last written, or null when it is absent.
fn markerAgeSeconds(io: std.Io, path: []const u8) ?i64 {
    const stat = std.Io.Dir.statFile(.cwd(), io, path, .{}) catch return null;
    const now = std.Io.Timestamp.now(io, .real);
    const age_ns = now.nanoseconds - stat.mtime.nanoseconds;
    if (age_ns <= 0) return 0; // clock skew — treat as just written
    return @intCast(@divFloor(age_ns, std.time.ns_per_s));
}

fn writeRevMarker(io: std.Io, path: []const u8, rev: []const u8) void {
    const file = std.Io.Dir.createFile(.cwd(), io, path, .{}) catch return;
    defer file.close(io);
    file.writePositionalAll(io, rev, 0) catch {};
}

// Ask nix which nixpkgs the registry resolves to right now. Allocates with
// `gpa`; the caller frees. null on any failure (offline, nix missing, bad JSON).
fn resolveNixpkgsRev(gpa: std.mem.Allocator, io: std.Io) ?[]const u8 {
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "nix", "flake", "metadata", "nixpkgs", "--json" },
    }) catch return null;
    defer gpa.free(result.stderr);
    defer gpa.free(result.stdout);
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    // "locked": { "rev":"...", ... } — nix emits no space after the colon.
    const needle = "\"rev\":\"";
    const start = (std.mem.indexOf(u8, result.stdout, needle) orelse return null) + needle.len;
    const end = std.mem.indexOfScalarPos(u8, result.stdout, start, '"') orelse return null;
    const rev = result.stdout[start..end];
    if (rev.len == 0) return null;
    return gpa.dupe(u8, rev) catch null;
}

// The nixpkgs revision used to key the cache. The marker file (~/.cache/om/rev)
// holds the revision; its mtime is the expiry clock. While it is younger than
// INDEX_TTL_SECONDS the load path never invokes nix. Once it has expired we
// resolve the registry's current rev and, only when it differs, hand back the new
// rev so the cache misses and the index is rebuilt. When nix can't be reached we
// keep serving the cached rev rather than failing the search.
fn nixpkgsRev(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) []const u8 {
    const home = environ.get("HOME") orelse return gpa.dupe(u8, "unknown") catch "unknown";
    const dir = std.fmt.allocPrint(gpa, "{s}/.cache/om", .{home}) catch return gpa.dupe(u8, "unknown") catch "unknown";
    _ = std.process.run(gpa, io, .{ .argv = &.{ "mkdir", "-p", dir } }) catch {};
    defer gpa.free(dir);
    const rev_path = std.fmt.allocPrint(gpa, "{s}/rev", .{dir}) catch return gpa.dupe(u8, "unknown") catch "unknown";
    defer gpa.free(rev_path);

    // Recorded rev, if any. Ownership passes to the caller on the paths that
    // return it; only the "nixpkgs moved" path frees it.
    var recorded: ?[]const u8 = null;
    if (std.Io.Dir.readFileAlloc(.cwd(), io, rev_path, gpa, .unlimited) catch null) |content| {
        defer gpa.free(content);
        const rev = std.mem.trim(u8, content, " \t\r\n");
        if (rev.len > 0) recorded = gpa.dupe(u8, rev) catch null;
    }

    if (recorded) |rev| {
        if (markerAgeSeconds(io, rev_path)) |age| {
            if (age < INDEX_TTL_SECONDS) return rev;
        }
    }

    // Expired (or no marker): confirm the registry's current rev. Ownership of
    // `recorded` passes to the caller on every path that returns it.
    const current = resolveNixpkgsRev(gpa, io) orelse
        return recorded orelse (gpa.dupe(u8, "unknown") catch "unknown");
    defer gpa.free(current);

    if (recorded) |rev| {
        if (std.mem.eql(u8, rev, current)) {
            // Same nixpkgs — restart the TTL without rebuilding anything.
            writeRevMarker(io, rev_path, rev);
            return rev;
        }
        gpa.free(rev); // nixpkgs moved: drop the stale rev, its cache is obsolete
    }
    writeRevMarker(io, rev_path, current);
    return gpa.dupe(u8, current) catch gpa.dupe(u8, "unknown") catch "unknown";
}

// Cache file paths for the given revision (caller frees).
fn jsonCachePath(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, rev: []const u8) []const u8 {
    const home = environ.get("HOME") orelse return gpa.dupe(u8, "") catch "";
    const dir = std.fmt.allocPrint(gpa, "{s}/.cache/om", .{home}) catch return gpa.dupe(u8, "") catch "";
    _ = std.process.run(gpa, io, .{ .argv = &.{ "mkdir", "-p", dir } }) catch {};
    defer gpa.free(dir);
    return std.fmt.allocPrint(gpa, "{s}/packages-{s}.json", .{ dir, rev }) catch gpa.dupe(u8, "") catch "";
}

fn binCachePath(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, rev: []const u8) []const u8 {
    // v2: attr holds the full attribute path (haskellPackages.aeson), not just
    // the leaf. A v1 file would hand back unusable attrs, so the version lives
    // in the filename and old caches are simply ignored.
    const home = environ.get("HOME") orelse return gpa.dupe(u8, "") catch "";
    const dir = std.fmt.allocPrint(gpa, "{s}/.cache/om", .{home}) catch return gpa.dupe(u8, "") catch "";
    _ = std.process.run(gpa, io, .{ .argv = &.{ "mkdir", "-p", dir } }) catch {};
    defer gpa.free(dir);
    return std.fmt.allocPrint(gpa, "{s}/packages-{s}-v2.bin", .{ dir, rev }) catch gpa.dupe(u8, "") catch "";
}

// Load the full package index from cache, or build it fresh if the cache is
// missing/stale. The returned slice (and its strings) are owned for the process
// lifetime (page allocator); callers must not free them.
fn loadOrBuildIndex(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) ![]types.NixPackage {
    if (index_cache) |c| return c;

    const rev = nixpkgsRev(gpa, io, environ);
    defer gpa.free(rev);
    const bpath = binCachePath(gpa, io, environ, rev);
    defer if (bpath.len > 0) gpa.free(bpath);

    // Fast path: load the compact binary cache (milliseconds).
    if (bpath.len > 0) {
        if (loadBinIndex(io, bpath) catch null) |pkgs| {
            if (pkgs.len > 0) {
                index_cache = pkgs;
                return pkgs;
            }
        }
    }

    // Fall back to the raw JSON cache (slower to parse, ~seconds).
    const jpath = jsonCachePath(gpa, io, environ, rev);
    defer if (jpath.len > 0) gpa.free(jpath);
    if (jpath.len > 0) {
        if (std.Io.Dir.readFileAlloc(.cwd(), io, jpath, gpa, .unlimited) catch null) |content| {
            defer gpa.free(content);
            if (parseSearchJson(index_alloc, content, false) catch null) |pkgs| {
                index_cache = pkgs;
                // Rebuild the bin cache while we're here: a pre-v2 bin file (or a
                // missing one) otherwise makes every run pay this JSON parse.
                if (bpath.len > 0) saveBinIndex(io, bpath, pkgs);
                return pkgs;
            }
        }
    }

    // Cache miss: build the full index. ".*" matches the whole catalog.
    output.searchIndexBuilding();
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "nix", "search", "nixpkgs", ".*", "--json", "--no-update-lock-file" },
    }) catch {
        errors.error_info.setSuggestion("run nix-channel --update and try again", .{});
        return error.SearchFailed;
    };
    defer gpa.free(result.stderr);
    defer gpa.free(result.stdout);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            if (isSearchUnfreeError(result.stderr)) {
                var env = try environ.clone(gpa);
                defer env.deinit();
                try env.put("NIXPKGS_ALLOW_UNFREE", "1");
                const r2 = std.process.run(gpa, io, .{
                    .argv = &.{ "nix", "search", "nixpkgs", ".*", "--json", "--no-update-lock-file", "--impure" },
                    .environ_map = &env,
                }) catch return error.SearchFailed;
                defer gpa.free(r2.stderr);
                defer gpa.free(r2.stdout);
                switch (r2.term) {
                    .exited => |c| if (c != 0) return error.SearchFailed,
                    else => return error.SearchFailed,
                }
                const pkgs = try parseSearchJson(index_alloc, r2.stdout, true);
                index_cache = pkgs;
                persistIndex(io, jpath, r2.stdout);
                saveBinIndex(io, bpath, pkgs);
                return pkgs;
            }
            return error.SearchFailed;
        },
        else => return error.SearchFailed,
    }
    const pkgs = try parseSearchJson(index_alloc, result.stdout, false);
    index_cache = pkgs;

    persistIndex(io, jpath, result.stdout);
    saveBinIndex(io, bpath, pkgs);
    return pkgs;
}

// Write the raw nix search JSON to the cache file (best-effort).
fn persistIndex(io: std.Io, path: []const u8, raw: []const u8) void {
    if (path.len == 0) return;
    const file = std.Io.Dir.createFile(.cwd(), io, path, .{}) catch return;
    defer file.close(io);
    file.writePositionalAll(io, raw, 0) catch {};
}

// ─── Compact text index format ─────────────────────────────────────────────
// One package per line, fields separated by the unit separator byte (0x1f),
// which cannot appear in nix attribute names, versions, or descriptions:
//
//   <attr>\x1f<pname>\x1f<version>\x1f<description>\x1f<unfree:0|1>\n
//
// This loads in microseconds vs re-parsing the 18MB JSON, and uses only plain
// byte I/O (no uncertain int-serialization APIs).

fn saveBinIndex(io: std.Io, path: []const u8, pkgs: []const types.NixPackage) void {
    if (path.len == 0) return;
    const file = std.Io.Dir.createFile(.cwd(), io, path, .{}) catch return;
    defer file.close(io);
    var off: u64 = 0;
    for (pkgs) |p| {
        var buf: [4096]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s}\x1f{s}\x1f{s}\x1f{s}\x1f{d}\n", .{
            p.attr, p.pname, p.version, p.description, @intFromBool(p.unfree),
        }) catch continue;
        file.writePositionalAll(io, line, off) catch return;
        off += line.len;
    }
}

fn loadBinIndex(io: std.Io, path: []const u8) ![]types.NixPackage {
    const content = try std.Io.Dir.readFileAlloc(.cwd(), io, path, index_alloc, .unlimited);
    if (content.len == 0) return error.InvalidFormat;
    var pkgs: std.ArrayList(types.NixPackage) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, 0x1f);
        const attr = fields.next() orelse continue;
        const pname = fields.next() orelse continue;
        const version = fields.next() orelse continue;
        const description = fields.next() orelse continue;
        const unfree_str = fields.next() orelse "0";
        const unfree = std.mem.eql(u8, unfree_str, "1");
        try pkgs.append(index_alloc, .{
            .attr = attr,
            .pname = pname,
            .version = version,
            .description = description,
            .unfree = unfree,
        });
    }
    return pkgs.toOwnedSlice(index_alloc);
}

// Substring-filter the in-memory index for a query. Matches attr, pname, and
// description. Case-insensitive. The returned slice is allocated with `allocator`
// (strings are borrowed from the long-lived index, so only the slice is freed).
// Results are then ordered by relevance: an exact attr or pname beats a set
// member, and a set member beats a description-only hit — otherwise searching
// "requests" would bury the package under 40 python3xxPackages look-alikes.
fn filterIndex(allocator: std.mem.Allocator, index: []types.NixPackage, query: []const u8) ![]types.NixPackage {
    var out: std.ArrayList(types.NixPackage) = .empty;
    for (index) |pkg| {
        if (matchesQuery(pkg, query)) {
            try out.append(allocator, pkg);
        }
    }
    std.sort.block(types.NixPackage, out.items, query, rankLessThan);
    return out.toOwnedSlice(allocator);
}

// 0: attr is exactly the query      (`om install python313Packages.requests`)
// 1: a top-level leaf is exactly it (`om install ripgrep`)
// 2: a set member's leaf is exactly it
// 3: any other top-level hit
// 4: any other set-member hit
// The leaf is used rather than pname: python packages report pname
// "python3.13-requests", which never equals the query a user types.
fn matchRank(pkg: types.NixPackage, query: []const u8) u8 {
    if (std.ascii.eqlIgnoreCase(pkg.attr, query)) return 0;
    const top_level = types.attrSet(pkg.attr).len == 0;
    if (std.ascii.eqlIgnoreCase(types.attrLeaf(pkg.attr), query)) return if (top_level) 1 else 2;
    return if (top_level) 3 else 4;
}

fn rankLessThan(query: []const u8, a: types.NixPackage, b: types.NixPackage) bool {
    const ra = matchRank(a, query);
    const rb = matchRank(b, query);
    if (ra != rb) return ra < rb;
    // Within a rank, the shorter attr is the closer match: for "requests",
    // python313Packages.requests should lead its rank, not a tests.* fixture
    // that happens to share the pname.
    if (a.attr.len != b.attr.len) return a.attr.len < b.attr.len;
    return std.mem.lessThan(u8, a.attr, b.attr);
}

fn matchesQuery(pkg: types.NixPackage, query: []const u8) bool {
    return containsInsensitive(pkg.attr, query) or
        containsInsensitive(pkg.pname, query) or
        containsInsensitive(pkg.description, query);
}

// Exported for the benchmark harness — the case-insensitive substring match is
// the per-keystroke hot path (3 calls × 110k packages per keystroke).
pub const searchTesting = struct {
    pub const matches = matchesQuery;
    pub const contains = containsInsensitive;
    pub const filter = filterIndex;
    pub const loadBin = loadBinIndex;
};

// Case-insensitive substring match. This is the per-keystroke hot path: the
// search widget calls it 3× (attr, pname, description) for each of 110k+
// packages on every keystroke. The naive byte-at-a-time scan is O(n·m) with a
// toLower per byte-pair; this version lowers the needle once into a stack
// buffer, then uses indexOfAny to jump directly to candidate first-bytes
// (either case) instead of testing every position. The win is algorithmic —
// fewer inner-compare entries — not SIMD: indexOfAny is a scalar double loop.
fn containsInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;

    // Lowercase the needle once. The buffer is stack-fixed; needles longer than
    // this fall back to the scan path (a query that long is not a real query).
    var nbuf: [256]u8 = undefined;
    if (needle.len > nbuf.len) return containsInsensitiveScan(haystack, needle);
    const n = needle.len;
    std.debug.assert(n > 0); // guaranteed by the early return above
    for (needle, 0..) |ch, j| nbuf[j] = std.ascii.toLower(ch);
    const lower_needle = nbuf[0..n];

    // Jump to the next position whose first byte matches the needle's first
    // byte (either case), so we only run the inner compare at real candidates
    // instead of every offset.
    const lo = lower_needle[0];
    const hi = if (lo >= 'a' and lo <= 'z') lo - 32 else lo;
    const last_start = haystack.len - n; // n <= haystack.len, so no underflow
    var pos: usize = 0;
    while (pos <= last_start) {
        // Find next candidate first-byte (either case) within [pos, last_start].
        const window = haystack[pos .. last_start + 1];
        const rel = std.mem.indexOfAny(u8, window, &[_]u8{ lo, hi }) orelse return false;
        pos += rel;
        if (pos > last_start) return false;
        // Compare the rest case-insensitively.
        var matched = true;
        for (lower_needle[1..], 1..) |ch, j| {
            if (std.ascii.toLower(haystack[pos + j]) != ch) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
        pos += 1;
    }
    return false;
}

// The original O(n·m) scan, kept for needles too long to lowercase on the stack
// (a pathological query, not a real one). Behavior-identical to the fast path.
fn containsInsensitiveScan(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(ch)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

// Pin the nixpkgs registry once so `nix search nixpkgs` resolves locally instead
// of refetching github on every query. Gated by a ~/.om-registry-pinned flag:
// absent -> pin + announce + create the flag; present -> no-op, silent. Failure
// to pin is non-fatal — search still runs (just slower), and the flag is left
// absent so a later run retries.
pub fn ensureRegistryPinned(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) void {
    const home = environ.get("HOME") orelse return;
    const flag_path = std.fmt.allocPrint(gpa, "{s}/.om-registry-pinned", .{home}) catch return;
    defer gpa.free(flag_path);

    if (std.Io.Dir.openFile(.cwd(), io, flag_path, .{})) |f| {
        f.close(io);
        return; // already pinned
    } else |_| {}

    output.pinningRegistry();

    const r = std.process.run(gpa, io, .{
        .argv = &.{ "nix", "registry", "pin", "nixpkgs" },
    }) catch return;
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    switch (r.term) {
        .exited => |code| if (code != 0) return,
        else => return,
    }

    const file = std.Io.Dir.createFile(.cwd(), io, flag_path, .{}) catch return;
    file.close(io);
}

pub fn searchPackages(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, query: []const u8) ![]types.NixPackage {
    // Serve from the persistent in-memory/on-disk index — instant per-keystroke,
    // no re-evaluation of nixpkgs. The index is keyed by nixpkgs revision.
    const index = loadOrBuildIndex(gpa, io, environ) catch return error.SearchFailed;
    return filterIndex(gpa, index, query);
}

fn isSearchUnfreeError(stderr: []const u8) bool {
    return std.mem.indexOf(u8, stderr, "requires unfree license") != null or
        std.mem.indexOf(u8, stderr, "has an unfree license") != null;
}

fn searchPackagesUnfree(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, query: []const u8) ![]types.NixPackage {
    var env = try environ.clone(gpa);
    defer env.deinit();
    try env.put("NIXPKGS_ALLOW_UNFREE", "1");

    const result = std.process.run(gpa, io, .{
        // --impure allows builtins.getEnv in nixpkgs's unfree check to read
        // NIXPKGS_ALLOW_UNFREE from the environment; pure flake eval ignores it.
        .argv = &.{ "nix", "search", "nixpkgs", query, "--json", "--no-update-lock-file", "--impure" },
        .environ_map = &env,
    }) catch {
        errors.error_info.setSuggestion("run nix-channel --update and try again", .{});
        return error.SearchFailed;
    };
    defer gpa.free(result.stderr);
    defer gpa.free(result.stdout);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            errors.error_info.setSuggestion("run nix-channel --update and try again", .{});
            return error.SearchFailed;
        },
        else => return error.SearchFailed,
    }

    return parseSearchJson(gpa, result.stdout, true);
}

// nix search keys are "legacyPackages.<system>.<attrpath>" (or
// "packages.<system>.<attrpath>" for a plain flake). Return the attrpath, which
// is the identifier nix itself accepts after `nixpkgs#` and the one a config
// writes as `pkgs.<attrpath>`. A key without a recognised prefix is returned
// unchanged.
fn attrFromSearchKey(key: []const u8) []const u8 {
    const prefixes = [_][]const u8{ "legacyPackages.", "packages." };
    for (prefixes) |pre| {
        if (!std.mem.startsWith(u8, key, pre)) continue;
        const rest = key[pre.len..];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return key;
        return rest[dot + 1 ..];
    }
    return key;
}

test "attrFromSearchKey drops the flake and system prefix only" {
    try std.testing.expectEqualStrings("firefox", attrFromSearchKey("legacyPackages.x86_64-linux.firefox"));
    try std.testing.expectEqualStrings("haskellPackages.aeson", attrFromSearchKey("legacyPackages.x86_64-linux.haskellPackages.aeson"));
    try std.testing.expectEqualStrings("python312Packages.requests", attrFromSearchKey("legacyPackages.aarch64-darwin.python312Packages.requests"));
    try std.testing.expectEqualStrings("pkgs.foo", attrFromSearchKey("packages.x86_64-linux.pkgs.foo"));
    try std.testing.expectEqualStrings("weird", attrFromSearchKey("weird"));
}

fn parseSearchJson(gpa: std.mem.Allocator, json_str: []const u8, unfree: bool) ![]types.NixPackage {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json_str, .{}) catch return error.SearchFailed;

    defer parsed.deinit();

    if (parsed.value != .object) return error.SearchFailed;

    var packages: std.ArrayList(types.NixPackage) = .empty;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (val != .object) continue;

        // Key format: "legacyPackages.x86_64-linux.haskellPackages.aeson".
        // Drop only the flake prefix and the system segment: the rest of the
        // attribute path IS the package's identity. Collapsing it to the last
        // segment turns haskellPackages.aeson into "aeson" and
        // python312Packages.requests into "requests" — names that neither install
        // (`nixpkgs#requests` does not exist) nor belong in a config
        // (`pkgs.requests`), and that collide across sets.
        const attr = attrFromSearchKey(key);

        const pname = if (val.object.get("pname")) |v|
            if (v == .string) v.string else attr
        else
            attr;

        const version = if (val.object.get("version")) |v|
            if (v == .string) v.string else ""
        else
            "";

        const description = if (val.object.get("description")) |v|
            if (v == .string) v.string else ""
        else
            "";

        try packages.append(gpa, .{
            .attr = try gpa.dupe(u8, attr),
            .pname = try gpa.dupe(u8, pname),
            .version = try gpa.dupe(u8, version),
            .description = try gpa.dupe(u8, description),
            .unfree = unfree,
        });
    }

    return packages.toOwnedSlice(gpa);
}

pub const PkgMeta = struct {
    homepage: []const u8 = "",
    license: []const u8 = "",
};

// Evaluate a package's meta for the expanded search detail pane. One
// `nix eval --json .meta` call; returns null if the package can't be evaluated
// (broken, renamed, etc.). Returned strings are duped into `arena`.
pub fn packageMeta(arena: std.mem.Allocator, io: std.Io, attr: []const u8) ?PkgMeta {
    const ref = std.fmt.allocPrint(arena, "nixpkgs#{s}.meta", .{attr}) catch return null;
    const result = std.process.run(arena, io, .{
        .argv = &.{ "nix", "eval", "--json", ref },
    }) catch return null;
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    const parsed = std.json.parseFromSlice(std.json.Value, arena, result.stdout, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const o = parsed.value.object;
    return .{
        .homepage = jsonFirstString(arena, o.get("homepage")),
        .license = licenseStr(arena, o.get("license")),
    };
}

// homepage is usually a string but occasionally a list — take the first string.
fn jsonFirstString(arena: std.mem.Allocator, v: ?std.json.Value) []const u8 {
    const val = v orelse return "";
    switch (val) {
        .string => |s| return arena.dupe(u8, s) catch "",
        .array => |arr| {
            if (arr.items.len > 0 and arr.items[0] == .string) return arena.dupe(u8, arr.items[0].string) catch "";
            return "";
        },
        else => return "",
    }
}

// license may be a single attrset, a list of attrsets, or a bare string. Join the
// fullName (or shortName) fields into one readable line. Result is duped into arena.
fn licenseStr(arena: std.mem.Allocator, v: ?std.json.Value) []const u8 {
    const val = v orelse return "";
    switch (val) {
        .string => |s| return arena.dupe(u8, s) catch "",
        .object => |obj| return arena.dupe(u8, licenseName(obj)) catch "",
        .array => |arr| {
            var buf: std.ArrayList(u8) = .empty;
            for (arr.items) |item| {
                if (item != .object) continue;
                const name = licenseName(item.object);
                if (name.len == 0) continue;
                if (buf.items.len > 0) buf.appendSlice(arena, ", ") catch {};
                buf.appendSlice(arena, name) catch {};
            }
            return buf.toOwnedSlice(arena) catch "";
        },
        else => return "",
    }
}

// Returns a slice into the parsed JSON arena (caller dupes before that frees).
fn licenseName(obj: std.json.ObjectMap) []const u8 {
    if (obj.get("fullName")) |n| {
        if (n == .string) return n.string;
    }
    if (obj.get("shortName")) |n| {
        if (n == .string) return n.string;
    }
    return "";
}

// nix eval takes exactly one installable/expression and its result must be
// JSON-serializable, so (unlike searchPackages) this can't point straight at a
// flake attribute: lib.optionAttrSetToDocList is a function, not a value, and
// nixpkgs#nixosModules isn't an output path nix eval can resolve at all. This
// builds a minimal NixOS system from an empty module list and feeds its
// accumulated options tree to optionAttrSetToDocList ourselves — the same
// technique nixos-option and the NixOS manual generator use. --impure is
// required for builtins.getFlake on the bare registry name and for
// builtins.currentSystem.
fn nixStringLiteral(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '"');
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '"' => try out.appendSlice(gpa, "\\\""),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            '$' => if (i + 1 < s.len and s[i + 1] == '{') {
                try out.appendSlice(gpa, "\\${");
                i += 1;
            } else {
                try out.append(gpa, s[i]);
            },
            else => |ch| try out.append(gpa, ch),
        }
    }
    try out.append(gpa, '"');
    return out.toOwnedSlice(gpa);
}

fn optionsDocListExpr(gpa: std.mem.Allocator, query: []const u8) ![]u8 {
    const q = try nixStringLiteral(gpa, query);
    defer gpa.free(q);
    return std.fmt.allocPrint(gpa,
        \\let
        \\  flake = builtins.getFlake "nixpkgs";
        \\  query = {s};
        \\  queryRegex = ".*" + flake.lib.escapeRegex query + ".*";
        \\  eval = flake.lib.nixosSystem {{
        \\    system = builtins.currentSystem;
        \\    modules = [ {{ }} ];
        \\  }};
        \\  docs = flake.lib.optionAttrSetToDocList eval.options;
        \\in
        \\  builtins.filter (opt: builtins.match queryRegex opt.name != null) docs
    , .{q});
}

pub fn searchOptions(gpa: std.mem.Allocator, io: std.Io, query: []const u8) ![]NixOption {
    const expr = try optionsDocListExpr(gpa, query);
    defer gpa.free(expr);
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "nix", "eval", "--json", "--impure", "--expr", expr },
    }) catch return error.SearchFailed;
    defer gpa.free(result.stderr);
    defer gpa.free(result.stdout);

    switch (result.term) {
        .exited => |code| if (code != 0) return error.SearchFailed,
        else => return error.SearchFailed,
    }

    return filterOptions(gpa, result.stdout, query);
}

pub const NixOption = struct {
    name: []const u8,
    type_str: []const u8,
    default: ?[]const u8,
    description: []const u8,
};

// optionAttrSetToDocList's "default" field is a plain string on older
// nixpkgs, or a { _type = "literalExpression"; text = "..."; } wrapper on
// nixos-render-docs era nixpkgs. Handle both; anything else (e.g. a
// submodule's structured default) renders as "no default" rather than
// guessing at a representation.
fn optionDefaultText(v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        .object => |obj| if (obj.get("text")) |t| (if (t == .string) t.string else null) else null,
        else => null,
    };
}

fn filterOptions(gpa: std.mem.Allocator, json_str: []const u8, query: []const u8) ![]NixOption {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json_str, .{}) catch return error.SearchFailed;
    defer parsed.deinit();

    if (parsed.value != .array) return error.SearchFailed;

    var opts: std.ArrayList(NixOption) = .empty;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const name = if (item.object.get("name")) |v| if (v == .string) v.string else continue else continue;
        if (query.len > 0 and std.mem.indexOf(u8, name, query) == null) continue;

        const type_str = if (item.object.get("type")) |v| if (v == .string) v.string else "any" else "any";
        const description = if (item.object.get("description")) |v| if (v == .string) v.string else "" else "";
        const default_val: ?[]const u8 = if (item.object.get("default")) |v| optionDefaultText(v) else null;

        try opts.append(gpa, .{
            .name = try gpa.dupe(u8, name),
            .type_str = try gpa.dupe(u8, type_str),
            .default = if (default_val) |d| try gpa.dupe(u8, d) else null,
            .description = try gpa.dupe(u8, description),
        });
    }

    return opts.toOwnedSlice(gpa);
}

pub fn findSystemPackagesLine(io: std.Io, config_path: []const u8) ?u32 {
    var buf: [65536]u8 = undefined;
    const content = std.Io.Dir.readFile(.cwd(), io, config_path, &buf) catch return null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_num: u32 = 1;
    while (lines.next()) |line| : (line_num += 1) {
        if (std.mem.indexOf(u8, line, "systemPackages") != null) return line_num;
    }
    return null;
}

// ─── Tests ───────────────────────────────────────────────────────────────────
//
// searchOptions itself is not exercised here (no nix on this host); these
// pin filterOptions's parsing against JSON shaped like optionAttrSetToDocList's
// real output (NINA-009), covering both the modern literalExpression-wrapped
// default and the older plain-string default.

test "filterOptions extracts a known option from realistic doc-list JSON (NINA-009)" {
    const fixture =
        \\[
        \\  {
        \\    "name": "services.openssh.enable",
        \\    "type": "boolean",
        \\    "default": { "_type": "literalExpression", "text": "false" },
        \\    "description": "Whether to enable the OpenSSH secure shell daemon."
        \\  },
        \\  {
        \\    "name": "services.nginx.enable",
        \\    "type": "boolean",
        \\    "default": { "_type": "literalExpression", "text": "false" },
        \\    "description": "Whether to enable nginx."
        \\  }
        \\]
    ;

    const opts = try filterOptions(std.testing.allocator, fixture, "openssh");
    defer {
        for (opts) |o| {
            std.testing.allocator.free(o.name);
            std.testing.allocator.free(o.type_str);
            std.testing.allocator.free(o.description);
            if (o.default) |d| std.testing.allocator.free(d);
        }
        std.testing.allocator.free(opts);
    }

    try std.testing.expectEqual(@as(usize, 1), opts.len);
    try std.testing.expectEqualStrings("services.openssh.enable", opts[0].name);
    try std.testing.expectEqualStrings("boolean", opts[0].type_str);
    try std.testing.expect(opts[0].default != null);
    try std.testing.expectEqualStrings("false", opts[0].default.?);
    try std.testing.expect(std.mem.indexOf(u8, opts[0].description, "OpenSSH") != null);
}

test "optionsDocListExpr escapes query text inside Nix string literal" {
    const expr = try optionsDocListExpr(std.testing.allocator, "foo\"${bar}\\baz");
    defer std.testing.allocator.free(expr);

    try std.testing.expect(std.mem.indexOf(u8, expr, "query = \"foo\\\"\\${bar}\\\\baz\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, expr, "builtins.filter") != null);
    try std.testing.expect(std.mem.indexOf(u8, expr, "escapeRegex") != null);
}

test "filterOptions still reads a plain-string default (pre-literalExpression nixpkgs)" {
    const fixture =
        \\[
        \\  {
        \\    "name": "services.openssh.ports",
        \\    "type": "list of signed integer",
        \\    "default": "[ 22 ]",
        \\    "description": "Ports on which to listen."
        \\  }
        \\]
    ;

    const opts = try filterOptions(std.testing.allocator, fixture, "");
    defer {
        for (opts) |o| {
            std.testing.allocator.free(o.name);
            std.testing.allocator.free(o.type_str);
            std.testing.allocator.free(o.description);
            if (o.default) |d| std.testing.allocator.free(d);
        }
        std.testing.allocator.free(opts);
    }

    try std.testing.expectEqual(@as(usize, 1), opts.len);
    try std.testing.expectEqualStrings("[ 22 ]", opts[0].default.?);
}

test "filterOptions returns no match for a query that isn't a substring of any option name" {
    const fixture =
        \\[
        \\  { "name": "services.openssh.enable", "type": "boolean", "default": null, "description": "" }
        \\]
    ;

    const opts = try filterOptions(std.testing.allocator, fixture, "postgres");
    defer std.testing.allocator.free(opts);
    try std.testing.expectEqual(@as(usize, 0), opts.len);
}

test "containsInsensitive matches the original scan on every edge case" {
    const cases = [_][2][]const u8{
        .{ "hello world", "WORLD" }, // pure case difference
        .{ "hello world", "hello" }, // prefix
        .{ "hello world", "world" }, // suffix
        .{ "hello world", "lo wo" }, // middle
        .{ "aaaa", "aa" }, // overlapping candidates (must find at 0, 1, or 2)
        .{ "aaaa", "aaa" }, // overlapping, longer needle
        .{ "abcabcabc", "abc" }, // repeated candidates
        .{ "ABC", "abc" }, // all-caps haystack
        .{ "abc", "ABC" }, // all-caps needle
        .{ "abc", "abc" }, // exact
        .{ "abc", "abcd" }, // needle longer than haystack
        .{ "abc", "" }, // empty needle matches
        .{ "", "" }, // both empty
        .{ "a", "a" }, // single char
        .{ "a", "b" }, // single char no match
        .{ "MixedCaseString", "mixedcase" }, // mixed
        .{ "no-match-here", "xyz" }, // absent
        .{ "trailing", "ing" }, // ends exactly at boundary
        .{ "ripgrep-all 0.10.0", "0.10" }, // digits + dots
        .{ "-leading-dash", "-lead" }, // leading dash
    };
    for (cases) |c| {
        const fast = containsInsensitive(c[0], c[1]);
        const slow = containsInsensitiveScan(c[0], c[1]);
        try std.testing.expectEqual(slow, fast);
    }
}

test "containsInsensitive: long needle falls back to the scan path without crashing" {
    // A needle over the 256-byte stack buffer must still match correctly.
    var big: [300]u8 = undefined;
    @memset(&big, 'x');
    big[299] = 'y';
    const hay = "prefix " ++ ("x" ** 299 ++ "y") ++ " suffix";
    try std.testing.expect(containsInsensitive(hay, &big));
    try std.testing.expectEqual(containsInsensitiveScan(hay, &big), containsInsensitive(hay, &big));
}

test "containsInsensitive: stack-buffer boundary needles 255/256/257 bytes" {
    // Pin the exact nbuf boundary so a refactor of the buffer size can't
    // silently regress it: 255 and 256 must use the fast path, 257 must fall
    // back, and all three must agree with the scan.
    inline for (.{ 255, 256, 257 }) |n| {
        var needle: [n]u8 = undefined;
        @memset(&needle, 'q');
        needle[n - 1] = 'Z'; // uppercase tail to exercise case folding at the end
        const hay = "start " ++ ("q" ** (n - 1) ++ "z") ++ " end";
        try std.testing.expectEqual(containsInsensitiveScan(hay, &needle), containsInsensitive(hay, &needle));
        try std.testing.expect(containsInsensitive(hay, &needle));
        // And the absent case.
        try std.testing.expectEqual(containsInsensitiveScan("no q's here", &needle), containsInsensitive("no q's here", &needle));
    }
}

test "containsInsensitive: non-ASCII bytes are case-fold identical to the scan" {
    // std.ascii.toLower is identity outside [A-Z], so the pre-lowered fast path
    // and the per-byte scan must agree on non-ASCII / UTF-8 input. Pin that
    // contract against a future move to full Unicode folding.
    const cases = [_][2][]const u8{
        .{ "café au lait", "CAFÉ" }, // accented, uppercase needle
        .{ "café", "café" }, // exact non-ASCII
        .{ "München", "mÜnch" }, // mixed case, umlaut
        .{ "price is €50", "€5" }, // multi-byte currency
        .{ "\xff\xfe binary \xff\xfe", "\xFF\xFE" }, // high bytes, either case of nothing
        .{ "naïve", "naïve" }, // diaeresis
    };
    for (cases) |c| {
        try std.testing.expectEqual(containsInsensitiveScan(c[0], c[1]), containsInsensitive(c[0], c[1]));
    }
    // A needle whose first byte is non-ASCII must still drive the skip.
    try std.testing.expect(containsInsensitive("xx€yy", "€Y"));
    try std.testing.expectEqual(containsInsensitiveScan("xx€yy", "€Y"), containsInsensitive("xx€yy", "€Y"));
}
