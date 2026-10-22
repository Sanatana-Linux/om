// bench.zig — orchestration-overhead benchmark harness.
//
// om wraps nixos-rebuild. Anything om does per stderr line (panel.update,
// panel.render, the poll loop) is overhead nix itself doesn't have. If that
// per-line cost is non-trivial, a chatty build (tens of thousands of nix log
// lines) makes om measurably slower than running nixos-rebuild directly. This
// harness puts a number on that overhead so a regression shows up here before
// a user feels it.
//
// Run with: zig build bench
//
// Each benchmark reports wall-clock time and a derived per-operation cost.
// These are not pass/fail — they exist to be compared across commits. A
// benchmark that suddenly takes 2× longer is the inefficiency surfacing.
const std = @import("std");
const output = @import("output.zig");
const timing = @import("timing.zig");
const api = @import("api.zig");
const types = @import("types.zig");

fn nowNs(io: std.Io) i128 {
    return std.Io.Clock.awake.now(io).toNanoseconds();
}

fn ms(ns: i128) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

pub fn main(startup: std.process.Init) !void {
    const gpa = startup.gpa;
    const io = startup.io;

    // Route output to a discard sink: we're measuring om's processing, not the
    // terminal's ability to consume bytes. The panel still runs its full render
    // code path (string formatting, bar math) — it just writes to nowhere.
    var discard_buf: [4096]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    // color forced on so render() doesn't early-return; the whole point is to
    // measure the render work.
    output.init(&discarding.writer, io, &env, true);

    std.debug.print("om orchestration benchmarks\n", .{});
    std.debug.print("{s:-<60}\n", .{""});

    // --- Bench 1: BuildPanel.update — per-line parse cost ---------------------
    // A realistic nix build emits a mix of fetch, build, and misc lines. Feed a
    // representative corpus and measure the per-line parse cost.
    {
        const N = 100_000;
        var panel: output.BuildPanel = .{};
        const lines = [_][]const u8{
            "these 3 paths will be fetched (12.3 MiB download, 45.6 MiB unpacked)",
            "copying path '/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo-1.0' from 'cache.nixos.org'",
            "building '/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-bar.drv'...",
            "activating the configuration...",
            "some unrelated nix log line that matches nothing",
        };
        const start = nowNs(io);
        var i: usize = 0;
        while (i < N) : (i += 1) {
            panel.update(lines[i % lines.len]);
        }
        const elapsed = nowNs(io) - start;
        std.debug.print("panel.update        {d:>8} lines  {d:>8.2} ms  {d:>6.1} ns/line\n", .{ N, ms(elapsed), @as(f64, @floatFromInt(elapsed)) / N });
    }

    // --- Bench 2: BuildPanel.render — per-frame draw cost ---------------------
    // The panel redraws on every poll tick (100 ms) and every stderr line. On a
    // quiet build that's ~10 frames/sec; on a chatty one it's per-line.
    {
        const N = 50_000;
        var panel: output.BuildPanel = .{};
        panel.total = 100;
        panel.completed = 42;
        panel.total_mb = 512.0;
        const start = nowNs(io);
        var i: usize = 0;
        while (i < N) : (i += 1) {
            panel.render();
        }
        const elapsed = nowNs(io) - start;
        std.debug.print("panel.render        {d:>8} frames {d:>8.2} ms  {d:>6.1} ns/frame\n", .{ N, ms(elapsed), @as(f64, @floatFromInt(elapsed)) / N });
    }

    // --- Bench 3: PhaseTimer mark/summary — instrumentation overhead ----------
    // The timer must be cheap enough that adding it to a hot path is free.
    {
        const N = 1_000_000;
        var t = timing.PhaseTimer.start(io);
        const start = nowNs(io);
        var i: usize = 0;
        while (i < N) : (i += 1) {
            // mark() caps at PHASE_COUNT+1 so this is safe in a loop.
            t.mark(io);
        }
        const elapsed = nowNs(io) - start;
        std.debug.print("timer.mark          {d:>8} marks  {d:>8.2} ms  {d:>6.1} ns/mark\n", .{ N, ms(elapsed), @as(f64, @floatFromInt(elapsed)) / N });

        var sbuf: [96]u8 = undefined;
        const sstart = nowNs(io);
        i = 0;
        while (i < N) : (i += 1) {
            _ = t.summary(&sbuf);
        }
        const selapsed = nowNs(io) - sstart;
        std.debug.print("timer.summary       {d:>8} calls  {d:>8.2} ms  {d:>6.1} ns/call\n", .{ N, ms(selapsed), @as(f64, @floatFromInt(selapsed)) / N });
    }

    // --- Bench 4: search filter — the per-keystroke hot path ------------------
    // 110k+ packages, filtered on every keystroke via matchesQuery →
    // containsInsensitive (3 calls per package: attr, pname, description). This
    // is the latency the user feels between keypress and results. Load the REAL
    // binary index when present (its description/attr byte distribution is what
    // actually exercises the matcher); fall back to a synthetic corpus so the
    // bench still runs on a machine without a built index.
    {
        var pkgs: []types.NixPackage = &.{};
        var used_real = false;
        // Real index lives at ~/.cache/om/packages-<rev>.bin. Glob for it.
        if (startup.environ_map.get("HOME")) |home| {
            const dir_path = try std.fmt.allocPrint(gpa, "{s}/.cache/om", .{home});
            defer gpa.free(dir_path);
            var dir = std.Io.Dir.openDir(.cwd(), io, dir_path, .{ .iterate = true }) catch null;
            if (dir) |*d| {
                defer d.close(io);
                var it = d.iterate();
                // Prefer the index matching the current rev marker; fall back to
                // the lexicographically greatest name (which sorts with the rev).
                var best: ?[]u8 = null;
                const rev: ?[]const u8 = blk: {
                    const rp = try std.fmt.allocPrint(gpa, "{s}/rev", .{dir_path});
                    defer gpa.free(rp);
                    const raw = std.Io.Dir.readFileAlloc(.cwd(), io, rp, gpa, .unlimited) catch break :blk null;
                    const trimmed = std.mem.trim(u8, raw, " \r\n\t");
                    if (trimmed.len == 0) break :blk null;
                    break :blk trimmed;
                };
                while (it.next(io) catch null) |ent| {
                    if (ent.kind == .file and std.mem.startsWith(u8, ent.name, "packages-") and std.mem.endsWith(u8, ent.name, ".bin")) {
                        // If we know the rev, only accept the exact match.
                        if (rev) |r| {
                            const want = try std.fmt.allocPrint(gpa, "packages-{s}.bin", .{r});
                            defer gpa.free(want);
                            if (!std.mem.eql(u8, ent.name, want)) continue;
                        }
                        if (best) |b| {
                            // Keep the lexicographically greatest (no-rev case).
                            if (rev == null and std.mem.lessThan(u8, std.fs.path.basename(b), ent.name)) {
                                const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_path, ent.name });
                                gpa.free(b);
                                best = full;
                            }
                        } else {
                            best = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_path, ent.name });
                        }
                    }
                }
                if (best) |bpath| {
                    defer gpa.free(bpath);
                    if (api.searchTesting.loadBin(io, bpath) catch null) |real| {
                        if (real.len > 0) {
                            pkgs = real;
                            used_real = true;
                            std.debug.print("  (loaded index: {s})\n", .{std.fs.path.basename(bpath)});
                        }
                    }
                }
            }
        }
        if (!used_real) {
            // Synthetic fallback matching the real index's shape.
            const NPKGS = 110_496;
            const synth = try gpa.alloc(types.NixPackage, NPKGS);
            for (synth, 0..) |*p, i| {
                p.* = .{
                    .attr = try std.fmt.allocPrint(gpa, "pkg-{d}", .{i}),
                    .pname = try std.fmt.allocPrint(gpa, "pkgname-{d}", .{i}),
                    .version = "1.0",
                    .description = try std.fmt.allocPrint(gpa, "A package for data processing number {d} with more description words here", .{i}),
                };
            }
            pkgs = synth;
        }
        std.debug.print("  (search corpus: {s}, {d} packages)\n", .{ if (used_real) "real index" else "synthetic", pkgs.len });

        // Two queries: one common (matches many — worst case for the first-byte
        // skip) and one rare (matches few — the realistic search case). Report
        // the MINIMUM over N passes: scheduler/page-fault noise is strictly
        // additive, so the min is the stable estimator of the true cost.
        const PASSES = 20;
        for ([_][]const u8{ "the", "zzqwxv-nomatch" }) |q| {
            var matched: usize = 0;
            var best_ns: i128 = std.math.maxInt(i128);
            var pass: usize = 0;
            while (pass < PASSES) : (pass += 1) {
                const start = nowNs(io);
                const results = try api.searchTesting.filter(gpa, pkgs, q);
                const elapsed = nowNs(io) - start;
                if (elapsed < best_ns) best_ns = elapsed;
                matched = results.len;
                gpa.free(results);
            }
            std.debug.print("search.filter[{s}] {d:>8} pkgs  {d:>7.2} ms/pass (min of {d})  ({d} matched)\n", .{ q, pkgs.len, ms(best_ns), PASSES, matched });
        }
    }

    std.debug.print("{s:-<60}\n", .{""});
    std.debug.print("done. Compare across commits; a 2x jump is a regression.\n", .{});
}
