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

    std.debug.print("{s:-<60}\n", .{""});
    std.debug.print("done. Compare across commits; a 2x jump is a regression.\n", .{});
}
