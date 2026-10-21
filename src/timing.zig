// timing.zig — per-phase stopwatch for long-running commands (apply, check,
// update). nixos-rebuild is a black box: from om's side it's one synchronous
// call that can take minutes. Without phase-level timing there's no way to
// tell eval time from fetch time from activation time — which is exactly the
// data needed to notice when om's own orchestration (extra nix calls, polling,
// panel redraws) is adding overhead on top of nix itself.
//
// Usage:
//   var t = PhaseTimer.start(io);
//   ... eval ...
//   t.mark(.build);
//   ... build/fetch ...
//   t.mark(.activate);
//   ... activate ...
//   t.finish();
//   t.summary(&buf);   // per-phase breakdown
//
// The timer is pure (no I/O of its own) so it's unit-testable; callers pass a
// clock and render the summary through output.zig.
const std = @import("std");

pub const Phase = enum(u8) {
    eval,
    build,
    activate,
    total,

    pub fn label(self: Phase) []const u8 {
        return switch (self) {
            .eval => "eval",
            .build => "build",
            .activate => "activate",
            .total => "total",
        };
    }
};

pub const PHASE_COUNT = @intFromEnum(Phase.total) + 1;

// A monotonic timestamp in nanoseconds (from std.Io.Clock.awake). Stored as
// raw nanoseconds so the timer never deals with clock types directly — tests
// inject a fake clock by advancing a counter.
pub const PhaseTimer = struct {
    // Timestamp at which each phase began. Index 0 is the overall start.
    marks: [PHASE_COUNT + 1]i128 = [_]i128{0} ** (PHASE_COUNT + 1),
    // Number of marks taken (== number of phases entered).
    n_marks: usize = 0,
    // Wall-clock start of the whole operation (ns since an arbitrary epoch).
    start_ns: i128 = 0,

    /// Begin timing. The implicit first phase is `.eval`; call mark() to move
    /// to the next phase.
    pub fn start(io: std.Io) PhaseTimer {
        const now = std.Io.Clock.awake.now(io).toNanoseconds();
        var t: PhaseTimer = .{};
        t.start_ns = now;
        t.marks[0] = now;
        t.n_marks = 1;
        return t;
    }

    /// Record the boundary into `phase`. The previous phase's duration is the
    /// delta between this mark and the previous one.
    pub fn mark(self: *PhaseTimer, io: std.Io) void {
        if (self.n_marks > PHASE_COUNT) return; // already finished
        self.marks[self.n_marks] = std.Io.Clock.awake.now(io).toNanoseconds();
        self.n_marks += 1;
    }

    /// Close out the timer. The final mark is the end of the last phase.
    pub fn finish(self: *PhaseTimer, io: std.Io) void {
        self.mark(io);
    }

    /// Nanoseconds spent in `phase`. If the phase was never marked (a short
    /// run that jumped straight from eval to finish), returns 0.
    pub fn phaseNs(self: *const PhaseTimer, phase: Phase) i128 {
        const i = @intFromEnum(phase);
        if (i + 1 >= self.n_marks) return 0;
        return self.marks[i + 1] - self.marks[i];
    }

    /// Total elapsed nanoseconds across all phases.
    pub fn totalNs(self: *const PhaseTimer) i128 {
        if (self.n_marks < 2) return 0;
        return self.marks[self.n_marks - 1] - self.start_ns;
    }

    /// Render a compact one-line summary like
    ///   eval 1.2s · build 34.1s · activate 2.0s
    /// into `buf`, returning the slice. Phases with zero duration are omitted
    /// so a fast no-op rebuild shows only the phases that actually ran.
    pub fn summary(self: *const PhaseTimer, buf: []u8) []const u8 {
        var fbs = std.Io.Writer.fixed(buf);
        const w = &fbs;
        var first = true;
        inline for ([_]Phase{ .eval, .build, .activate }) |ph| {
            const ns = self.phaseNs(ph);
            if (ns > 0) {
                if (!first) w.writeAll(" · ") catch return buf[0..fbs.buffered().len];
                first = false;
                const secs = @as(f64, @floatFromInt(ns)) / 1e9;
                w.print("{s} {d:.1}s", .{ ph.label(), secs }) catch return buf[0..fbs.buffered().len];
            }
        }
        if (first) w.writeAll("(no phases)") catch {};
        return buf[0..fbs.buffered().len];
    }
};

// --- tests ---

// A fake clock: each call to now() advances by a fixed step so phase durations
// are deterministic. PhaseTimer reads the real clock internally, so these tests
// exercise mark()/phaseNs()/summary() arithmetic via a real timer whose marks
// we set directly — the clock-reading itself is one line and covered by build.
fn fakeTimer(marks_ns: []const i128) PhaseTimer {
    var t: PhaseTimer = .{};
    t.start_ns = marks_ns[0];
    t.n_marks = marks_ns.len;
    for (marks_ns, 0..) |m, i| t.marks[i] = m;
    return t;
}

test "phaseNs computes per-phase deltas" {
    // eval: 0->1s, build: 1s->35s, activate: 35s->37s
    const t = fakeTimer(&.{ 0, 1_000_000_000, 35_000_000_000, 37_000_000_000 });
    try std.testing.expectEqual(@as(i128, 1_000_000_000), t.phaseNs(.eval));
    try std.testing.expectEqual(@as(i128, 34_000_000_000), t.phaseNs(.build));
    try std.testing.expectEqual(@as(i128, 2_000_000_000), t.phaseNs(.activate));
    try std.testing.expectEqual(@as(i128, 37_000_000_000), t.totalNs());
}

test "phaseNs returns 0 for a phase that was never marked" {
    // Only eval ran, then finish.
    const t = fakeTimer(&.{ 0, 500_000_000 });
    try std.testing.expectEqual(@as(i128, 500_000_000), t.phaseNs(.eval));
    try std.testing.expectEqual(@as(i128, 0), t.phaseNs(.build));
    try std.testing.expectEqual(@as(i128, 0), t.phaseNs(.activate));
}

test "summary renders only non-zero phases" {
    var buf: [128]u8 = undefined;
    // eval: 0->2s (2.0s), build: 2s->35.5s (33.5s), activate: 35.5s->37.5s (2.0s)
    const t = fakeTimer(&.{ 0, 2_000_000_000, 35_500_000_000, 37_500_000_000 });
    const s = t.summary(&buf);
    try std.testing.expect(std.mem.indexOf(u8, s, "eval 2.0s") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "build 33.5s") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "activate 2.0s") != null);
}

test "summary omits zero-duration phases" {
    var buf: [128]u8 = undefined;
    // build phase had zero duration (marks identical).
    const t = fakeTimer(&.{ 0, 2_000_000_000, 2_000_000_000, 5_000_000_000 });
    const s = t.summary(&buf);
    try std.testing.expect(std.mem.indexOf(u8, s, "eval") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "build") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "activate") != null);
}

test "start/mark/finish against the real clock produce monotonic phases" {
    const io = std.testing.io;
    var t = PhaseTimer.start(io);
    t.mark(io);
    t.mark(io);
    t.finish(io);
    try std.testing.expect(t.totalNs() >= 0);
    // Each phase duration is non-negative (monotonic clock).
    try std.testing.expect(t.phaseNs(.eval) >= 0);
    try std.testing.expect(t.phaseNs(.build) >= 0);
}
