// search.zig — inline TUI widget, no alternate screen
// Raw terminal mode for interactive key handling (POSIX: linux + macos).
//
// The widget ALWAYS occupies exactly WIDGET_LINES physical rows, and WIDGET_LINES
// is capped at one row less than the terminal height. Every line it draws is
// truncated to fit WIDGET_WIDTH columns so nothing ever wraps to a second row —
// a wrapped line would break cursorUp(WIDGET_LINES), and each re-render would
// drift the cursor further down, piling up garbage. The spare bottom row exists
// for the same reason: every line ends with a newline, and writing that newline
// on the terminal's last row scrolls the screen, which would pull the frame's
// top row out from under the redraw. All the text is clamped here, never
// downstream.
//
// The wheel is captured with mouse reporting (see rawterm.mouseEnable) so it
// scrolls the result list instead of the terminal viewport; the same goes for
// Page Up/Page Down, which jump a page of results.
//
// Both dimensions are read from the terminal at startup (TIOCGWINSZ) so the
// widget fills the screen: more result rows on a tall terminal, wider columns
// on a wide one. Falls back to sensible defaults when the size can't be read.
const std = @import("std");
const types = @import("types.zig");
const output = @import("output.zig");
const api = @import("api.zig");
const rawterm = @import("rawterm.zig");

const DEFAULT_LINES: usize = 18;
const DEFAULT_WIDTH: usize = 80;
const MIN_LINES: usize = 10;
const MIN_WIDTH: usize = 40;
const STDIN_FD = rawterm.STDIN_FD;

// Widget layout budget, in rows, excluding the result list and detail pane:
// header(1) + blank(1) + rule(1) + blank(1) + controls(1). Everything else is
// split between the result rows and the detail pane so the widget always sums
// to exactly WIDGET_LINES.
const FIXED_LINES: usize = 5;
const MIN_RESULT_ROWS: usize = 3;
const MIN_DETAIL_LINES: usize = 4;

// The 3-space gutter in front of every list, detail, and hint row.
const GUTTER = "   ";

// Set from the terminal size at startup (see detectSize). Mutable globals so
// the render loop and cursor arithmetic all agree on one value.
var WIDGET_LINES: usize = DEFAULT_LINES;
var WIDGET_WIDTH: usize = DEFAULT_WIDTH;
var RESULT_ROWS: usize = 5;
var DETAIL_LINES: usize = MIN_DETAIL_LINES;

// Read the terminal's row/column count via TIOCGWINSZ. On any failure (not a
// tty, ioctl error, absurdly small window) fall back to the defaults.
fn detectSize(io: std.Io) void {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const result = io.operate(.{ .device_io_control = .{
        .file = std.Io.File.stdout(),
        .code = std.posix.T.IOCGWINSZ,
        .arg = &ws,
    } }) catch return;
    if (result.device_io_control < 0) return;
    // One row is held back: every line ends with a newline, and writing that
    // newline on the terminal's last row scrolls the screen — which would move
    // the frame's top row out from under cursorUp(WIDGET_LINES) and drift.
    if (ws.row > 0) WIDGET_LINES = @max(MIN_LINES, ws.row -| 1);
    if (ws.col > 0 and ws.col >= MIN_WIDTH) WIDGET_WIDTH = ws.col;
    // The result list occupies 3/4 of the widget height; the detail pane gets
    // the remaining rows. RESULT_ROWS is capped so the detail pane keeps at
    // least MIN_DETAIL_LINES (room for the wrapped description + attr row) when
    // the terminal is tall enough to fit it, and floored at MIN_RESULT_ROWS on
    // very short terminals. On a terminal too short to hold both minimums the
    // pane simply shrinks below its minimum — nothing underflows because
    // WIDGET_LINES is always >= MIN_LINES.
    const desired: usize = (WIDGET_LINES * 3) / 4;
    const max_for_detail: usize = WIDGET_LINES -| (FIXED_LINES + MIN_DETAIL_LINES);
    RESULT_ROWS = @max(MIN_RESULT_ROWS, @min(desired, max_for_detail));
    DETAIL_LINES = WIDGET_LINES - (FIXED_LINES + RESULT_ROWS);
}

// Truncate `s` to fit `width` columns (best-effort UTF-8-safe cut at a safe
// boundary — nix metadata is ASCII in practice, so a byte cut is fine).
fn clamp(s: []const u8, width: usize) []const u8 {
    if (s.len <= width) return s;
    if (width == 0) return "";
    return s[0..width];
}

// Wrap `s` to `width` columns on word boundaries, writing each line through
// `output.p`. A word wider than `width` is hard-broken so the row still fits and
// never spills onto a second physical row. `indent` is a literal prefix printed
// before every line (the 3-space list/detail gutter). At most `max_lines` lines
// are emitted — extra content is dropped and the caller pads with blanks — and
// the number of lines actually emitted is returned.
//
// Each row is cleared to end-of-line before its text. The widget redraws over
// the previous frame in place: without the clear, a selection whose description
// is shorter than the last one leaves the old line's tail visible to the right
// of the new text, so stale descriptions appear to survive navigation.
fn printWrappedLine(indent: []const u8, text: []const u8, width: usize) void {
    // Assumes the cursor is at column 0, which every caller guarantees by
    // ending the preceding row with '\n'.
    output.raw(output.C_CLEAR_EOL);
    output.p("{s}{s}{s}\n", .{ indent, clamp(text, width), output.C_RESET });
}

fn printWrapped(indent: []const u8, s: []const u8, width: usize, max_lines: usize) usize {
    var line_start: usize = 0; // byte index of the current line's first char
    var last_space: ?usize = null; // index of the most recent wrap-capable space
    var col: usize = 0; // columns consumed on the current line
    var lines_out: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\n') {
            lines_out += 1;
            if (lines_out >= max_lines) return lines_out;
            printWrappedLine(indent, s[line_start..i], width);
            i += 1;
            line_start = i;
            last_space = null;
            col = 0;
            continue;
        }
        if (c == ' ') last_space = i;
        col += 1;
        if (col > width) {
            const wrap_at = if (last_space) |ls| (if (ls < i) ls else null) else null;
            const end = wrap_at orelse line_start + width;
            lines_out += 1;
            if (lines_out >= max_lines) return lines_out;
            printWrappedLine(indent, s[line_start..end], width);
            line_start = if (wrap_at) |ls| ls + 1 else end;
            last_space = null;
            col = i + 1 - line_start;
        }
    }
    // Trailing partial line (no newline at the end).
    if (line_start < s.len) {
        lines_out += 1;
        if (lines_out > max_lines) return max_lines;
        printWrappedLine(indent, s[line_start..s.len], width);
    }
    return lines_out;
}

// Emit `n` blank, cleared rows. Used to pad the widget to exactly WIDGET_LINES
// so the cursor-up count in the key loop always lines up with what was drawn.
fn emitBlanks(n: usize) void {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        output.raw(output.C_CLEAR_EOL ++ "\n");
    }
}

// File-scope so the writer that output.init leaves installed stays valid for
// the remainder of the test binary.
var wrap_test_buf: [1024]u8 = undefined;
var wrap_test_env: std.process.Environ.Map = .init(std.testing.allocator);

test "wrapped rows clear to end of line so shorter text replaces longer" {
    var w = std.Io.Writer.fixed(&wrap_test_buf);
    output.init(&w, std.testing.io, &wrap_test_env, false);

    const lines = printWrapped("   ", "one two three four five six seven eight", 12, 8);
    const written = w.buffered();

    // One clear per emitted row, at the start of each row. Without it a shorter
    // description leaves the previous frame's tail visible to its right.
    try std.testing.expect(lines > 0);
    try std.testing.expectEqual(lines, std.mem.count(u8, written, output.C_CLEAR_EOL));
    try std.testing.expect(std.mem.startsWith(u8, written, output.C_CLEAR_EOL));
    try std.testing.expectEqual(lines, std.mem.count(u8, written, "\n"));
}

// Claim WIDGET_LINES rows at the bottom of the terminal: print that many
// newlines (scrolling only as far as needed to make room), then step back to
// the top of the region. From there the widget has exactly WIDGET_LINES rows
// below it and the bottom row free, so drawing the last line's newline can
// never scroll the screen — the frame stays where cursorUp(WIDGET_LINES)
// expects it, however many times it is redrawn.
fn reserveWidgetRows() void {
    var i: usize = 0;
    while (i < WIDGET_LINES) : (i += 1) output.raw("\n");
    output.cursorUp(WIDGET_LINES);
}

// Give the rows back: erase the widget and leave the cursor on the top row of
// the (now blank) region, where the shell prompt continues.
fn releaseWidgetRows() void {
    output.cursorUp(WIDGET_LINES);
    emitBlanks(WIDGET_LINES);
    output.cursorUp(WIDGET_LINES);
    output.flush();
}

// Debounce window: a keystroke defers the nix search until typing pauses this
// long. nix search is synchronous and blocks the widget for ~1s, so the window
// must be long enough that a normal between-keystroke pause doesn't trigger it —
// it should only fire once you've actually stopped typing.
const DEBOUNCE_MS: i64 = 500;

// Rows moved per wheel notch. Terminals report one event per notch, not one
// per row, so this is what makes the wheel feel like scrolling rather than
// nudging.
const WHEEL_ROWS: usize = 3;

// How long a lone ESC waits for the rest of a sequence before it counts as the
// Esc key. Terminals write a sequence in one go, so this only expires for a
// real Esc press — a fragment that never completes is dropped rather than
// typed into the query.
const ESC_GRACE_MS: i32 = 30;

// Milliseconds elapsed since `since` on the monotonic (awake) clock. std has no
// milliTimestamp in 0.16; this mirrors the Io.Clock pattern used in apply().
fn elapsedMs(io: std.Io, since: std.Io.Timestamp) i64 {
    const ns = @max(0, since.untilNow(io, .awake).toNanoseconds());
    return @intCast(@divFloor(ns, 1_000_000));
}

// What the detail pane shows for the selected package. Tab toggles between the
// collapsed (description) view and the expanded meta view; the latter is fetched
// on demand, so it passes through loading and (on eval failure) unavailable.
const Detail = union(enum) {
    collapsed,
    loading,
    unavailable,
    meta: api.PkgMeta,
};

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    initial_query: []const u8,
    mode: Mode,
    environ: *const std.process.Environ.Map,
) !?types.NixPackage {
    // Non-interactive fallback: when stdin isn't a terminal (piped, scripted,
    // CI), print plain results and return instead of the raw-mode widget, which
    // needs a real tty and would block waiting for keys.
    if (!stdinIsTty(io)) return runPlain(gpa, io, initial_query, mode, environ);

    var saved: std.posix.termios = undefined;
    try rawterm.rawModeEnable(STDIN_FD, &saved);
    defer rawterm.rawModeDisable(STDIN_FD, saved);

    // Size the widget to the terminal before the first render.
    detectSize(io);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var query_buf: [256]u8 = undefined;
    var query_len: usize = @min(initial_query.len, query_buf.len - 1);
    @memcpy(query_buf[0..query_len], initial_query[0..query_len]);

    var packages: []types.NixPackage = &.{};
    var opts: []api.NixOption = &.{};
    var selection: usize = 0;

    // Expanded detail (Tab): the selected package's meta, fetched on demand into
    // its own arena and cached by attr so re-visiting is instant. Kept separate
    // from the search arena, which is reset on every new search.
    var expanded = false;
    var meta_arena = std.heap.ArenaAllocator.init(gpa);
    defer meta_arena.deinit();
    var meta: ?api.PkgMeta = null;
    var meta_attr: []const u8 = "";

    // Wheel events must reach the widget instead of scrolling the terminal's
    // viewport out from under it.
    output.flush();
    rawterm.mouseEnable();
    defer rawterm.mouseDisable();

    // Initial search
    _ = arena.reset(.free_all);
    packages = doSearch(arena.allocator(), io, query_buf[0..query_len], mode, &opts, environ);

    // Claim the widget's rows at the bottom of the terminal before drawing, so
    // the frame starts at a row with exactly WIDGET_LINES rows beneath it.
    reserveWidgetRows();

    // Initial render (prints WIDGET_LINES lines)
    renderWidget(query_buf[0..query_len], packages, opts, selection, mode, false, .collapsed);
    output.flush();

    // Key loop with debounced search. A keystroke marks the query dirty and
    // stamps the time; the nix search fires only once typing pauses for
    // DEBOUNCE_MS. Stale results stay on screen until the new search returns, so
    // there is no blank flash mid-typing.
    var chosen: ?types.NixPackage = null;
    var query_dirty = false;
    var query_changed_at = std.Io.Clock.awake.now(io);
    var input = Input{};
    loop: while (true) {
        var count = resultCount(packages, opts, mode);
        var handled = false;
        var searched = false;

        // Drain everything already decoded before waiting again: a burst (fast
        // typing, a wheel spin) then costs one redraw, not one poll per key.
        while (input.next()) |key| {
            handled = true;
            switch (key) {
                .escape => break :loop, // cancel (chosen stays null)
                .enter => {
                    if (mode == .packages and packages.len > selection) chosen = packages[selection];
                    break :loop;
                },
                .tab => expanded = !expanded,
                .text => |ch| {
                    if (query_len < query_buf.len - 1) {
                        query_buf[query_len] = ch;
                        query_len += 1;
                        query_dirty = true;
                        query_changed_at = std.Io.Clock.awake.now(io);
                        selection = 0;
                    }
                },
                .backspace => if (query_len > 0) {
                    query_len -= 1;
                    query_dirty = true;
                    query_changed_at = std.Io.Clock.awake.now(io);
                    selection = 0;
                },
                .up => selection = move(selection, count, 1, false),
                .down => selection = move(selection, count, 1, true),
                .page_up => selection = move(selection, count, RESULT_ROWS, false),
                .page_down => selection = move(selection, count, RESULT_ROWS, true),
                .wheel_up => selection = move(selection, count, WHEEL_ROWS, false),
                .wheel_down => selection = move(selection, count, WHEEL_ROWS, true),
            }
        }

        if (!handled) {
            // Block until input arrives, a debounce expires, or a held-back Esc
            // gives up waiting for the rest of its sequence.
            var timeout_ms: i32 = -1;
            const escaping = !input.isEmpty();
            if (escaping) {
                timeout_ms = ESC_GRACE_MS;
            } else if (query_dirty) {
                const remaining = DEBOUNCE_MS - elapsedMs(io, query_changed_at);
                timeout_ms = if (remaining <= 0) 0 else @intCast(remaining);
            }

            var pfd = [_]std.posix.pollfd{.{ .fd = STDIN_FD, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfd, timeout_ms) catch 0;

            if (ready == 0) {
                if (escaping) {
                    // Nothing followed the ESC within the grace period: it was
                    // the Esc key. forceEscape drops the fragment so it can
                    // never reach the query.
                    _ = input.forceEscape();
                    break :loop;
                }
                // Poll timed out. If no search is pending, nothing changed.
                if (!(query_dirty and elapsedMs(io, query_changed_at) >= DEBOUNCE_MS)) continue;
                searched = true;
            } else {
                const n = input.readInto() catch break;
                if (n == 0) break;
                continue;
            }
        }

        if (searched) {
            query_dirty = false;
            // Paint "searching..." over the stale results before the blocking nix
            // search, so the ~1s pause reads as progress, not a freeze.
            output.cursorUp(WIDGET_LINES);
            renderWidget(query_buf[0..query_len], packages, opts, selection, mode, true, .collapsed);
            output.flush();

            _ = arena.reset(.free_all);
            packages = doSearch(arena.allocator(), io, query_buf[0..query_len], mode, &opts, environ);
            // New result set: reset to the top and drop cached meta (it belonged to
            // the previous results). Navigating during the window could otherwise
            // leave selection past the new end and renderWidget would index OOB.
            selection = 0;
            meta = null;
            count = resultCount(packages, opts, mode);
        }

        // Common render after a search or a key. When expanded, resolve the detail
        // pane by fetching the selected package's meta on demand (blocking eval),
        // painting a "loading" frame first and caching by attr so re-visiting is
        // instant.
        const sel = if (count == 0) 0 else @min(selection, count - 1);
        var detail: Detail = .collapsed;
        if (expanded and mode == .packages and count > 0) {
            const cur = packages[sel].attr;
            if (meta == null or !std.mem.eql(u8, meta_attr, cur)) {
                output.cursorUp(WIDGET_LINES);
                renderWidget(query_buf[0..query_len], packages, opts, selection, mode, false, .loading);
                output.flush();
                _ = meta_arena.reset(.free_all);
                meta_attr = meta_arena.allocator().dupe(u8, cur) catch "";
                meta = api.packageMeta(meta_arena.allocator(), io, cur);
            }
            detail = if (meta) |mm| Detail{ .meta = mm } else Detail.unavailable;
        }
        output.cursorUp(WIDGET_LINES);
        renderWidget(query_buf[0..query_len], packages, opts, selection, mode, false, detail);
        output.flush();
    }

    releaseWidgetRows();

    // The chosen package's strings live in the search arena, which deinits as this
    // function returns — dupe into the caller's allocator so it survives.
    if (chosen) |pkg| return dupePackage(gpa, pkg);
    return null;
}

fn dupePackage(gpa: std.mem.Allocator, pkg: types.NixPackage) types.NixPackage {
    return .{
        .attr = gpa.dupe(u8, pkg.attr) catch "",
        .pname = gpa.dupe(u8, pkg.pname) catch "",
        .version = gpa.dupe(u8, pkg.version) catch "",
        .description = gpa.dupe(u8, pkg.description) catch "",
    };
}

pub const Mode = enum { packages, options };

fn doSearch(arena: std.mem.Allocator, io: std.Io, query: []const u8, mode: Mode, opts: *[]api.NixOption, environ: *const std.process.Environ.Map) []types.NixPackage {
    // An empty query matches the entire catalog (100k+ rows) — a multi-second
    // fetch that would freeze the widget. Show nothing until there's a query.
    if (std.mem.trim(u8, query, " \t").len == 0) {
        opts.* = &.{};
        return &.{};
    }
    switch (mode) {
        .packages => {
            const packages: []types.NixPackage = api.searchPackages(arena, io, environ, query) catch &.{};
            sanitizeDescriptions(arena, packages);
            return packages;
        },
        .options => {
            const options: []api.NixOption = api.searchOptions(arena, io, query) catch &.{};
            sanitizeOptionDescriptions(arena, options);
            opts.* = options;
            return &.{};
        },
    }
}

// nix search's JSON descriptions come from nixpkgs/NixOS module metadata, which
// upstream authors control — a malicious description could otherwise smuggle
// escape sequences into both the TUI widget and the plain (piped) renderer,
// since both read straight from this shared result set (NINA-016). pname/attr
// are Nix identifiers and version strings are not free text, so only the
// free-form description needs sanitizing.
fn sanitizeDescriptions(arena: std.mem.Allocator, packages: []types.NixPackage) void {
    for (packages) |*pkg| {
        pkg.description = output.sanitize(arena, pkg.description) catch pkg.description;
    }
}

fn sanitizeOptionDescriptions(arena: std.mem.Allocator, options: []api.NixOption) void {
    for (options) |*opt| {
        opt.description = output.sanitize(arena, opt.description) catch opt.description;
    }
}

fn resultCount(packages: []types.NixPackage, opts: []api.NixOption, mode: Mode) usize {
    return switch (mode) {
        .packages => packages.len,
        .options => opts.len,
    };
}

// Every key the widget acts on. Anything else — function keys, modified
// arrows, mouse clicks, focus reports — is consumed and dropped, so a raw
// escape sequence can never leak into the query as text.
const Key = union(enum) {
    text: u8, // printable ASCII, typed into the query
    backspace,
    enter,
    tab,
    escape,
    up,
    down,
    page_up,
    page_down,
    wheel_up,
    wheel_down,
};

// Bytes waiting to be decoded. A terminal writes an escape sequence in one
// go, but read(2) can hand it over in pieces, so a sequence that is incomplete
// at the end of a read stays buffered until the rest arrives — the previous
// 4-byte buffer split long sequences (a wheel report is up to ten bytes) and
// the leftover bytes were typed into the query.
const Input = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn isEmpty(self: *const Input) bool {
        return self.len == 0;
    }

    // Read whatever the terminal has into the free part of the buffer.
    fn readInto(self: *Input) !usize {
        if (self.len == self.buf.len) self.len = 0; // nothing decodable was in it
        const n = try std.posix.read(STDIN_FD, self.buf[self.len..]);
        self.len += n;
        return n;
    }

    fn consume(self: *Input, n: usize) void {
        std.mem.copyForwards(u8, self.buf[0 .. self.len - n], self.buf[n..self.len]);
        self.len -= n;
    }

    // Decode the next event, skipping sequences the widget has no use for.
    // Returns null when the buffer is empty or holds an incomplete sequence.
    fn next(self: *Input) ?Key {
        while (self.len > 0) {
            const first = self.buf[0];
            if (first != 0x1b) {
                self.consume(1);
                if (first >= 32 and first < 127) return .{ .text = first };
                switch (first) {
                    '\r', '\n' => return .enter,
                    '\t' => return .tab,
                    127, 8 => return .backspace,
                    else => continue, // other control bytes
                }
            }

            // Escape: a sequence, or a bare Esc held back for the grace period.
            if (self.len == 1) return null;
            if (self.buf[1] == '[') {
                // CSI: parameters, then a final byte in 0x40..=0x7e.
                var i: usize = 2;
                while (i < self.len and (self.buf[i] < 0x40 or self.buf[i] > 0x7e)) : (i += 1) {}
                if (i == self.len) return null; // incomplete
                const final = self.buf[i];
                const params = self.buf[2..i];

                // X10 mouse: "ESC [ M" then three raw bytes (button, x, y).
                if (final == 'M' and params.len == 0) {
                    if (self.len < i + 4) return null;
                    const button = self.buf[i + 1] -% 32;
                    self.consume(i + 4);
                    switch (button) {
                        64 => return .wheel_up,
                        65 => return .wheel_down,
                        else => continue,
                    }
                }

                // Decode before consuming: `params` points into buf, and
                // consume() shifts the buffer down, so reading it afterwards
                // would decode the next sequence's parameters instead of this
                // one's (page-up arriving as page-down, wheel-up as wheel-down).
                const key = csiKey(params, final);
                self.consume(i + 1);
                if (key) |k| return k;
                continue;
            }
            if (self.buf[1] == 'O') {
                // SS3: application-mode cursor keys.
                if (self.len < 3) return null;
                const c = self.buf[2];
                self.consume(3);
                switch (c) {
                    'A' => return .up,
                    'B' => return .down,
                    else => continue,
                }
            }

            // ESC followed by something that is not a sequence: the Esc key.
            self.consume(1);
            return .escape;
        }
        return null;
    }

    // The grace period expired with bytes still pending: whatever was there
    // never became a sequence, so it was a bare Esc. Drop the fragment instead
    // of letting it reach the query.
    fn forceEscape(self: *Input) Key {
        self.len = 0;
        return .escape;
    }
};

// Map a complete CSI sequence to a key. `params` is everything between "ESC ["
// and the final byte: "A" keys have none, "~" keys carry a number, mouse
// reports carry a button and coordinates.
fn csiKey(params: []const u8, final: u8) ?Key {
    switch (final) {
        'A' => return .up,
        'B' => return .down,
        // SGR mouse: "ESC [ < button ; x ; y M|m". The urxvt encoding drops
        // the '<'. Only the wheel matters; clicks and releases are dropped.
        'M', 'm' => {
            var rest = params;
            if (rest.len > 0 and rest[0] == '<') rest = rest[1..];
            const button = firstNumber(rest) orelse return null;
            return switch (button) {
                64 => .wheel_up,
                65 => .wheel_down,
                else => null,
            };
        },
        '~' => {
            const n = firstNumber(params) orelse return null;
            return switch (n) {
                5 => .page_up,
                6 => .page_down,
                else => null,
            };
        },
        else => return null,
    }
}

// Leading decimal number of a CSI parameter list ("5" in "5;2"), or null when
// the list does not start with a digit.
fn firstNumber(s: []const u8) ?u32 {
    var i: usize = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
    if (i == 0) return null;
    return std.fmt.parseInt(u32, s[0..i], 10) catch null;
}

// Move the selection `rows` towards the start (`down == false`) or the end,
// clamped into the result set. Pure, so the wheel, the page keys, and the
// arrows all share one set of clamping rules.
fn move(selection: usize, count: usize, rows: usize, down: bool) usize {
    if (count == 0) return 0;
    return if (down) @min(selection + rows, count - 1) else selection -| rows;
}

test "move: arrows step by one, wheel by WHEEL_ROWS, page by RESULT_ROWS" {
    const count: usize = 100;
    try std.testing.expectEqual(@as(usize, 4), move(5, count, 1, false));
    try std.testing.expectEqual(@as(usize, 6), move(5, count, 1, true));
    try std.testing.expectEqual(@as(usize, 2), move(5, count, WHEEL_ROWS, false));
    try std.testing.expectEqual(@as(usize, 8), move(5, count, WHEEL_ROWS, true));
    try std.testing.expectEqual(@as(usize, 15), move(5, count, 10, true));
    try std.testing.expectEqual(@as(usize, 0), move(5, count, 10, false));
}

test "move: clamps at both ends and on an empty result set" {
    const count: usize = 10;
    try std.testing.expectEqual(@as(usize, 0), move(1, count, 5, false));
    try std.testing.expectEqual(@as(usize, 9), move(8, count, 5, true));
    try std.testing.expectEqual(@as(usize, 9), move(9, count, 1, true)); // down at the last row stays
    try std.testing.expectEqual(@as(usize, 8), move(9, count, 1, false)); // up by one
    try std.testing.expectEqual(@as(usize, 0), move(0, 0, 5, true));
    try std.testing.expectEqual(@as(usize, 0), move(0, 0, 5, false));
}

test "Input decodes text, control keys, and arrows" {
    var input = Input{};
    const bytes = "ab\t\r\x7f\x1b[A\x1b[B\x1bOA\x1bOB";
    @memcpy(input.buf[0..bytes.len], bytes);
    input.len = bytes.len;

    try std.testing.expectEqual(Key{ .text = 'a' }, input.next().?);
    try std.testing.expectEqual(Key{ .text = 'b' }, input.next().?);
    try std.testing.expectEqual(Key.tab, input.next().?);
    try std.testing.expectEqual(Key.enter, input.next().?);
    try std.testing.expectEqual(Key.backspace, input.next().?);
    try std.testing.expectEqual(Key.up, input.next().?);
    try std.testing.expectEqual(Key.down, input.next().?);
    try std.testing.expectEqual(Key.up, input.next().?);
    try std.testing.expectEqual(Key.down, input.next().?);
    try std.testing.expectEqual(@as(?Key, null), input.next());
    try std.testing.expect(input.isEmpty());
}

test "Input decodes page keys and the wheel in both mouse encodings" {
    var input = Input{};
    const bytes = "\x1b[5~\x1b[6~\x1b[<64;20;10M\x1b[<65;20;10M\x1b[M`!!\x1b[Ma!!";
    @memcpy(input.buf[0..bytes.len], bytes);
    input.len = bytes.len;

    try std.testing.expectEqual(Key.page_up, input.next().?);
    try std.testing.expectEqual(Key.page_down, input.next().?);
    // SGR: "ESC [ < 64 ; x ; y M" and "ESC [ < 65 ; x ; y M".
    try std.testing.expectEqual(Key.wheel_up, input.next().?);
    try std.testing.expectEqual(Key.wheel_down, input.next().?);
    // X10: "ESC [ M" plus (button + 32, x + 32, y + 32).
    try std.testing.expectEqual(Key.wheel_up, input.next().?);
    try std.testing.expectEqual(Key.wheel_down, input.next().?);
    try std.testing.expectEqual(@as(?Key, null), input.next());
}

test "Input keeps a sequence split across reads buffered until it completes" {
    var input = Input{};
    @memcpy(input.buf[0..2], "\x1b[");
    input.len = 2;
    try std.testing.expectEqual(@as(?Key, null), input.next()); // incomplete

    @memcpy(input.buf[2..4], "5~");
    input.len = 4;
    try std.testing.expectEqual(Key.page_up, input.next().?);

    // A wheel report split mid-parameter must not leak digits as text.
    @memcpy(input.buf[0..5], "\x1b[<65");
    input.len = 5;
    try std.testing.expectEqual(@as(?Key, null), input.next());
    @memcpy(input.buf[5..12], ";20;10M");
    input.len = 12;
    try std.testing.expectEqual(Key.wheel_down, input.next().?);
    try std.testing.expect(input.isEmpty());
}

test "Input drops clicks, function keys, and releases instead of typing them" {
    var input = Input{};
    const bytes = "\x1b[<0;5;5M\x1b[<0;5;5m\x1b[15~\x1b[1;5A\x1b[I";
    @memcpy(input.buf[0..bytes.len], bytes);
    input.len = bytes.len;

    // Ctrl-Up is still "up"; everything else yields nothing at all.
    try std.testing.expectEqual(Key.up, input.next().?);
    try std.testing.expectEqual(@as(?Key, null), input.next());
    try std.testing.expect(input.isEmpty());
}

test "Input holds a lone Esc until the caller's grace period expires" {
    var input = Input{};
    input.buf[0] = 0x1b;
    input.len = 1;
    try std.testing.expectEqual(@as(?Key, null), input.next()); // waits
    try std.testing.expect(!input.isEmpty());
    try std.testing.expectEqual(Key.escape, input.forceEscape()); // then cancels
    try std.testing.expect(input.isEmpty());
}

fn stdinIsTty(io: std.Io) bool {
    return std.Io.File.stdin().isTty(io) catch false;
}

// Plain, non-interactive rendering for non-tty stdin. Same pink :: header and
// result count the widget shows, then one line per result; no cursor control.
fn runPlain(gpa: std.mem.Allocator, io: std.Io, query: []const u8, mode: Mode, environ: *const std.process.Environ.Map) !?types.NixPackage {
    // An empty query matches the entire catalog (100k+ rows); refuse it cleanly.
    if (std.mem.trim(u8, query, " \t").len == 0) {
        output.searchEmptyQuery();
        output.flush();
        return null;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var opts: []api.NixOption = &.{};
    const packages = doSearch(arena.allocator(), io, query, mode, &opts, environ);
    const count = resultCount(packages, opts, mode);
    const mode_str = if (mode == .packages) "nixpkgs" else "options";
    output.searchPlainHeader(mode_str, query, count);
    if (count == 0) {
        output.searchPlainNoResults();
        output.flush();
        return null;
    }
    switch (mode) {
        // unfree=false: per-result meta.unfree would need an eval per package (too
        // slow for the list); the TUI detail pane is the place to surface it.
        // The full attr is printed rather than the bare pname: piped output is
        // what gets pasted into a config or a `nixpkgs#...` installable.
        .packages => for (packages) |pkg| output.searchPlainPackage(pkg.attr, pkg.version, pkg.description, false),
        .options => for (opts) |opt| output.searchPlainOption(opt.name, opt.type_str),
    }
    // NUR packages live in a separate flake and never appear in nixpkgs results —
    // point scripted users at the NUR one-liner instead of leaving them to wonder.
    if (mode == .packages) output.searchNurNote(query);
    output.flush();
    return null;
}

// One footer hint: the bracketed key and what it does. `pink` keeps the styling
// the footer had before — action keys in pink, navigation hints dim.
const Hint = struct { label: []const u8, action: []const u8, pink: bool = false };

fn hint(label: []const u8, action: []const u8, pink: bool) void {
    const DIM = output.C_DIM;
    const RST = output.C_RESET;
    if (pink) {
        output.p("{s}[{s}{s}{s}{s}]{s}{s} {s}", .{ DIM, RST, output.C_PINK, label, RST, DIM, RST, action });
    } else {
        output.p("{s}[{s}]{s} {s}", .{ DIM, label, RST, action });
    }
}

// The footer hints, dropping whole hints from the end when the terminal is too
// narrow to hold them. A hint must never be cut in half — a clipped ANSI
// fragment prints garbage, and a row that wraps adds a physical line the layout
// budget did not account for. A widget one row too tall scrolls the screen on
// every redraw, which is exactly the drift this row has to avoid.
fn renderHints(mode: Mode) void {
    const package_hints = [_]Hint{
        .{ .label = "enter", .action = "install", .pink = true },
        .{ .label = "tab", .action = "info", .pink = true },
        .{ .label = "up/down", .action = "nav" },
        .{ .label = "wheel/pg", .action = "scroll" },
        .{ .label = "esc", .action = "cancel", .pink = true },
    };
    const option_hints = [_]Hint{
        .{ .label = "up/down", .action = "nav" },
        .{ .label = "wheel/pg", .action = "scroll" },
        .{ .label = "esc", .action = "cancel", .pink = true },
    };
    const hints: []const Hint = if (mode == .packages) &package_hints else &option_hints;

    output.p("{s}", .{GUTTER});
    var used: usize = GUTTER.len;
    for (hints, 0..) |h, i| {
        // "[label] action" plus the two-space separator before the next hint.
        const sep: usize = if (i > 0) 2 else 0;
        const width = sep + h.label.len + 2 + 1 + h.action.len;
        if (i > 0 and used + width > WIDGET_WIDTH) break;
        if (i > 0) output.p("  ", .{});
        hint(h.label, h.action, h.pink);
        used += width;
    }
    output.p("\n", .{});
}

fn renderWidget(query: []const u8, packages: []types.NixPackage, opts: []api.NixOption, selection: usize, mode: Mode, searching: bool, detail: Detail) void {
    const count = resultCount(packages, opts, mode);
    const CLR = output.C_CLEAR_EOL;
    const RST = output.C_RESET;
    const PKN = output.C_PINK;
    const BLD = output.C_BOLD;
    const DIM = output.C_DIM;
    const CYN = output.C_CYAN;

    // Clamp to the current result count: a caller could hand us a selection from a
    // larger, now-replaced result set. Never index past the end.
    const sel = if (count == 0) 0 else @min(selection, count - 1);

    // Line 1: header. While the (blocking) search runs, show "searching..." so the
    // pause reads as work-in-progress, not a frozen widget.
    output.raw(CLR);
    const mode_str = if (mode == .packages) "nixpkgs" else "options";
    if (searching) {
        output.p("{s}:: {s}search {s} {s}  {s}searching...{s}\n", .{
            PKN, RST, mode_str, clamp(query, WIDGET_WIDTH -| 24), DIM, RST,
        });
    } else {
        output.p("{s}:: {s}search {s} {s}  {s}{d} results{s}\n", .{
            PKN, RST, mode_str, clamp(query, WIDGET_WIDTH -| 24), DIM, count, RST,
        });
    }

    // Line 2: blank
    output.raw(CLR ++ "\n");

    // Lines 3-7: results (up to RESULT_ROWS), scrolled so selection stays visible
    const scroll: usize = if (sel >= RESULT_ROWS) sel - RESULT_ROWS + 1 else 0;
    var i: usize = 0;
    while (i < RESULT_ROWS) : (i += 1) {
        const idx = scroll + i;
        output.raw(CLR);
        if (idx < count) {
            const selected = (idx == sel);
            switch (mode) {
                .packages => {
                    const pkg = packages[idx];
                    const marker = if (selected) PKN ++ "> " ++ RST else "  ";
                    const name_pre = if (selected) PKN ++ BLD else "";
                    const name_suf = if (selected) RST else "";
                    // The leaf of the attr, not pname: pname for a python package
                    // is "python3.13-requests", but the identifier is "requests".
                    const name = clamp(types.attrLeaf(pkg.attr), 24);
                    // The attribute set (haskellPackages, python313Packages, ...)
                    // is part of the package's identity — without it the name in
                    // this list is not something you can put in a config. Shown
                    // dim and right after the name, where it fits.
                    const set = types.attrSet(pkg.attr);
                    const set_disp = clamp(set, 18);
                    const set_cols: usize = if (set.len > 0) set_disp.len + 3 else 0;
                    const ver = clamp(pkg.version, 12);
                    // Name and set are as wide as their content, so the
                    // description keeps the leftover columns instead of the fixed
                    // name field swallowing them. The version column stays a
                    // constant width so versions line up down the list.
                    const VER_COLS: usize = 10;
                    const used: usize = 3 + 2 + name.len + set_cols + 3 + VER_COLS + 3;
                    const desc = clamp(pkg.description, WIDGET_WIDTH -| used);
                    output.p("   {s}{s}{s}{s}", .{ marker, name_pre, name, name_suf });
                    if (set.len > 0) output.p(" {s}({s}){s}", .{ DIM, set_disp, RST });
                    output.p("   {s}{s:<10}{s}   {s}\n", .{ CYN, ver, RST, desc });
                },

                .options => {
                    const opt = opts[idx];
                    const marker = if (selected) PKN ++ "> " ++ RST else "  ";
                    const name = clamp(opt.name, WIDGET_WIDTH -| 20);
                    const typ = clamp(opt.type_str, 24);
                    output.p("   {s}{s}   {s}{s}{s}\n", .{ marker, name, DIM, typ, RST });
                },
            }
        } else {
            output.raw("\n");
        }
    }

    // Line 8: horizontal rule separating the result list from the detail pane.
    output.raw(CLR);
    var rule_buf: [256]u8 = undefined;
    const rule_len = @min(WIDGET_WIDTH -| 4, rule_buf.len);
    // "─" is U+2500, encoded as the 3-byte UTF-8 sequence E2 94 80.
    var ri: usize = 0;
    while (ri + 3 <= rule_len) : (ri += 3) {
        rule_buf[ri] = 0xE2;
        rule_buf[ri + 1] = 0x94;
        rule_buf[ri + 2] = 0x80;
    }
    output.p("   {s}{s}{s}\n", .{ DIM, rule_buf[0..ri], RST });

    // Detail pane: selected package/option. Every arm emits exactly
    // DETAIL_LINES rows (wrapped content + blanks) so the widget stays
    // WIDGET_LINES tall and the cursor-up count in the key loop stays correct.
    if (count > 0 and mode == .packages) {
        const pkg = packages[sel];
        // Row 0: leaf name + version (the set name is the last row's attr).
        output.raw(CLR);
        output.p("{s}{s}{s}{s}{s}  {s}{s}{s}\n", .{ GUTTER, PKN, BLD, clamp(types.attrLeaf(pkg.attr), 22), RST, CYN, clamp(pkg.version, 12), RST });
        var used: usize = 1;
        switch (detail) {
            .collapsed => {
                // Rows 1..n-1: description wrapped on word boundaries across the
                // remaining detail rows (leaving one for the attr line).
                const desc = printWrapped(GUTTER, pkg.description, WIDGET_WIDTH -| GUTTER.len, DETAIL_LINES - 2);
                used += desc;
            },
            .loading => {
                output.raw(CLR);
                output.p("{s}{s}loading details...{s}\n", .{ GUTTER, DIM, RST });
                used += 1;
            },
            .unavailable => {
                output.raw(CLR);
                output.p("{s}{s}details unavailable{s}\n", .{ GUTTER, DIM, RST });
                used += 1;
            },
            .meta => |m| {
                const home = clamp(if (m.homepage.len > 0) m.homepage else "—", WIDGET_WIDTH -| 16);
                const lic = clamp(if (m.license.len > 0) m.license else "—", WIDGET_WIDTH -| 16);
                output.raw(CLR);
                output.p("{s}{s}{s:<8}{s}{s}{s}{s}\n", .{ GUTTER, DIM, "home", RST, CYN, home, RST });
                output.raw(CLR);
                output.p("{s}{s}{s:<8}{s}{s}\n", .{ GUTTER, DIM, "license", RST, lic });
                used += 2;
            },
        }
        // Last row: attr (kept to one line so it never scrolls away).
        if (used < DETAIL_LINES) {
            output.raw(CLR);
            output.p("{s}{s}attr{s}  {s}{s}{s}\n", .{ GUTTER, DIM, RST, CYN, clamp(pkg.attr, WIDGET_WIDTH -| 12), RST });
            used += 1;
        }
        // Pad any remaining detail rows so the pane is exactly DETAIL_LINES tall.
        emitBlanks(DETAIL_LINES - used);
    } else if (count > 0 and mode == .options) {
        const opt = opts[sel];
        output.raw(CLR);
        output.p("{s}{s}  {s}{s}{s}\n", .{ GUTTER, clamp(opt.name, WIDGET_WIDTH -| 6), DIM, clamp(opt.type_str, 24), RST });
        var used: usize = 1;
        used += printWrapped(GUTTER, opt.description, WIDGET_WIDTH -| GUTTER.len, DETAIL_LINES - 1);
        emitBlanks(DETAIL_LINES - used);
    } else {
        emitBlanks(DETAIL_LINES);
    }

    // Blank row separating the detail pane from the controls.
    output.raw(CLR ++ "\n");

    // Controls + padding to reach WIDGET_LINES.
    output.raw(CLR);
    renderHints(mode);
    // Padding to reach WIDGET_LINES. Layout budget so far: header(1) + blank(1)
    // + RESULT_ROWS + rule(1) + DETAIL_LINES + blank(1) + controls(1) =
    // FIXED_LINES + RESULT_ROWS + DETAIL_LINES = WIDGET_LINES, so this loop only
    // pads for the default-size fallback when detectSize never ran.
    const drawn = FIXED_LINES + RESULT_ROWS + DETAIL_LINES;
    if (drawn < WIDGET_LINES) emitBlanks(WIDGET_LINES - drawn);
}

// Raw mode enable/disable, including signal-safe restoration on
// SIGINT/SIGTERM/SIGHUP, now lives in rawterm.zig — shared with man.zig
// (NINA-014).
