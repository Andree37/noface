//! Running mode over an open book, for reading on a treadmill: what running does. A
//! bouncing head loses its line on a page, so the book is shown a phrase at a time
//! (model/phrases.zig) at one fixed spot, each changing at the reader's running pace
//! (model/running.zig). How it looks is run_view.zig's.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.run);
const line_of = @import("../../text/line.zig").of;
const style = @import("../../ui/style.zig");
const running_model = @import("../../model/running.zig");
const phrases = @import("../../model/phrases.zig");
const book_model = @import("../../model/book.zig");
const card = @import("../../ui/card.zig");
const app = @import("../../app.zig");
const display = @import("../../display.zig");
const sess = @import("session.zig");
const view = @import("run_view.zig");
const run_icons = @import("../../ui/run_icons.zig");
const platform = @import("../../platform.zig");
const card_screen = @import("../card.zig");
const screen = @import("../screen.zig");
const input_action = @import("../../input/action.zig");

/// A touch while running: when the panel says it came down, and how long it stayed, null
/// for a hold or a swipe.
pub const Touch = input_action.Touch;

/// Earlier phrases kept, for going back to.
const history_max = 32;
/// How often the reader ticks while running, for each phrase to change on time.
pub const tick_us = 100 * std.time.us_per_ms;
/// The band at the top of the screen whose taps pause: bigger than the toolbar's, as a hand
/// mid-stride lands less precisely.
pub const pause_band_px = 3 * style.fingertip;

comptime {
    assert(tick_us < phrases.phrase_us_min);
    assert(pause_band_px < view.phrase_middle_y);
}

/// Running, over the open book.
pub const Run = struct {
    /// When running began.
    started_us: u64,
    /// The last touch that acted (`takes_touch`).
    last_touch_us: u64 = 0,
    /// The phrase on screen; null at the book's end.
    phrase: ?phrases.Phrase = null,
    /// When the phrase came up with its timer going; null while something covered the
    /// screen, until the next tick shows it whole again.
    shown_us: ?u64 = null,
    /// How long the phrase on screen stays up.
    phrase_us: u64 = 0,
    /// How far in its timer stopped, paused or at the book's end; null while the phrases go
    /// on.
    stopped_at: ?u64 = null,
    /// Where earlier phrases started, the latest last, for going back.
    history: [history_max]book_model.Pos = undefined,
    history_len: u32 = 0,
    /// The dial's centre, which follows the minutes left beside it.
    dial_x: i32 = 0,
    /// How far the dial has swept over the phrase's time.
    dial_step: u32 = 0,
    /// Which way the reader's tap just moved the pace: shown in the dial while the phrase
    /// that tap brought up is on screen.
    pace_moved: ?Pace = null,
    /// Where what's on screen is in the book, which the reader's place follows: the
    /// phrase's start, or the last one's at the book's end.
    place: ?book_model.Pos = null,
    /// The device held awake, as running last asked (platform.power.hold_awake).
    awake: bool = false,

    /// The pace just moved, shown as the dial's arrow.
    pub const Pace = run_icons.Arrow;

    /// What a tap asks of the reader: nothing, the pause card, or for its place to follow
    /// the phrase brought up, before that's shown (`show_moved`).
    pub const Tapped = union(enum) { nothing, card, moved: book_model.Pos };

    /// The place of what a move brought up, to follow and then show (`show_moved`), or null
    /// when nothing moved.
    pub const Moved = ?book_model.Pos;

    /// Running on, from `now`, at the running pace, the first time one from the reader's
    /// speed. Turning pages teaches no speed meanwhile.
    pub fn begin(a: *app.App, s: *sess.Session, now: u64) Run {
        assert(s.pace.learns_speed);
        const user = &a.user;
        if (user.running_pace == null) user.running_pace = running_model.first_pace(user.speed);
        s.pace.learns_speed = false;
        s.not_fresh();
        log.info("running: on, {d:.0} words a minute", .{user.running_pace.?});
        assert(user.running_pace != null);
        return .{ .started_us = now };
    }

    /// Running off: the device free to sleep, the session learning the reader's speed
    /// again, and the pace saved.
    pub fn end(run: *Run, a: *app.App, s: *sess.Session) void {
        assert(!s.pace.learns_speed);
        run.release_awake();
        s.pace.learns_speed = true;
        log.info("running: off", .{});
        a.user.save_speed();
        assert(!run.awake);
    }

    /// The whole screen, with a flash: the phrase at `from`, or the first after it, the clock
    /// above and the footer below. Where the reader jumped, no phrase is kept to go back to.
    pub fn show_all(
        run: *Run,
        a: *app.App,
        s: *sess.Session,
        from: book_model.Pos,
        now: u64,
    ) !void {
        assert(from.para < s.paragraphs.len);
        if (run.place) |place| {
            const jumped = !std.meta.eql(place, from);
            if (jumped) {
                run.history_len = 0;
                run.place = null;
            }
        }
        try run.set_phrase(a, s, from);
        run.dial_x = try view.show_whole(run, a, s);
        run.start_timer(a, now);
        assert(run.shown_us == now);
        assert(run.place != null);
        log.info("running: phrases from {d}:{d}", .{ from.para, from.byte });
    }

    /// Starts the timer of the phrase on screen, or stops it at the book's end.
    fn start_timer(run: *Run, a: *const app.App, now: u64) void {
        assert(a.user.running_pace != null);
        run.shown_us = now;
        const p = run.phrase orelse {
            run.stopped_at = 0;
            return;
        };
        run.phrase_us = phrases.phrase_us(a.user.running_pace.?, p);
        assert(run.phrase_us >= phrases.phrase_us_min);
    }

    /// The timer gone on: the next phrase when this one's time is up.
    pub fn tick(run: *Run, a: *app.App, s: *sess.Session, now: u64) !Moved {
        const shown = run.shown_us orelse {
            try run.show_all(a, s, s.anchor, now);
            return null;
        };
        if (run.stopped_at != null) return null;
        assert(run.phrase != null);
        assert(run.phrase_us >= phrases.phrase_us_min);
        const elapsed = now -| shown;
        if (elapsed >= run.phrase_us) {
            run.pace_moved = null;
            return try run.forward(a, s, now);
        }
        const step: u32 = @intCast(elapsed * view.dial_steps / run.phrase_us);
        assert(step < view.dial_steps);
        if (step != run.dial_step) {
            run.dial_step = step;
            try view.show_dial(a, run.dial_x, step, run.pace_moved);
        }
        return null;
    }

    /// The next phrase now, the one on screen kept for going back to.
    pub fn forward(run: *Run, a: *app.App, s: *sess.Session, now: u64) !Moved {
        const p = run.phrase orelse return null;
        run.remember(.{ .para = p.para, .byte = p.start });
        run.stopped_at = null;
        return try run.go_to(a, s, p.after(), now);
    }

    /// Whether going on would move: not past the book's end.
    pub fn can_go_on(run: *const Run) bool {
        return run.phrase != null;
    }

    /// Whether going back would move: not before the first phrase since running began.
    pub fn can_go_back(run: *const Run) bool {
        return run.history_len > 0;
    }

    /// The phrase before, again, its timer going.
    pub fn back(run: *Run, a: *app.App, s: *sess.Session, now: u64) !Moved {
        if (!run.can_go_back()) return null;
        run.history_len -= 1;
        const before = run.history[run.history_len];
        run.stopped_at = null;
        return try run.go_to(a, s, before, now);
    }

    /// Keeps `at` to go back to, the oldest let go of when there are `history_max`.
    fn remember(run: *Run, at: book_model.Pos) void {
        assert(run.history_len <= history_max);
        if (run.history_len == history_max) {
            const kept = run.history[1..];
            std.mem.copyForwards(book_model.Pos, run.history[0 .. history_max - 1], kept);
            run.history_len -= 1;
        }
        run.history[run.history_len] = at;
        run.history_len += 1;
        assert(run.history_len <= history_max);
    }

    /// The phrase at `at`, or the first after it, in place of the one on screen, its timer
    /// started: shown by `show_moved`, once the reader's place has followed it.
    fn go_to(run: *Run, a: *app.App, s: *sess.Session, at: book_model.Pos, now: u64) !Moved {
        assert(at.para <= s.paragraphs.len);
        try run.set_phrase(a, s, at);
        run.start_timer(a, now);
        assert(run.shown_us == now);
        run.dial_step = 0;
        return run.place.?;
    }

    /// Sets the phrase at `at`, or the first after it, and its place. At the book's end,
    /// with none, the place stays the last phrase's, on the book's words, or is `at`.
    fn set_phrase(run: *Run, a: *app.App, s: *sess.Session, at: book_model.Pos) !void {
        run.phrase = try view.phrase_at(a, s, at);
        if (run.phrase) |p| {
            run.place = .{ .para = p.para, .byte = p.start };
        } else if (run.place == null) {
            run.place = at;
        }
        assert(run.place != null);
        assert(run.place.?.para < s.paragraphs.len);
    }

    /// What a move put on screen, in one clean refresh (run_view.zig).
    pub fn show_moved(run: *Run, a: *app.App, s: *sess.Session) !void {
        assert(run.place != null);
        run.dial_x = try view.show_moved(run, a, s);
    }

    /// Stops the phrase where its timer is, the button showing it'll carry on; or carries
    /// on from there, where there's a phrase to.
    pub fn pause_or_resume(run: *Run, a: *app.App, s: *sess.Session, now: u64) !void {
        assert(a.user.running_pace != null);
        const shown = run.shown_us.?;
        if (run.stopped_at) |elapsed| {
            if (run.phrase == null) return;
            run.shown_us = now -| elapsed;
            run.stopped_at = null;
        } else {
            run.stopped_at = @min(now -| shown, run.phrase_us);
        }
        run.dial_x = try view.show_footer(run, a, s);
        if (run.stopped_at) |elapsed| assert(elapsed <= run.phrase_us);
    }

    pub fn stopped(run: *const Run) bool {
        return run.stopped_at != null;
    }

    /// Whether a finger's touch acts now: a drop of sweat or a brush is too short for one,
    /// and never holds off the next, and a bump comes right after a touch that acted.
    fn takes_touch(run: *Run, touch: Touch) bool {
        if (touch.held_us) |held| if (held < running_model.contact_us_min) {
            log.info("running: too short a touch, {d} ms", .{held / std.time.us_per_ms});
            return false;
        };
        if (touch.touched_us -| run.last_touch_us < running_model.touch_gap_us) return false;
        run.last_touch_us = touch.touched_us;
        return true;
    }

    /// Keeps the device awake while the phrases go on by themselves, and lets it sleep once
    /// they stop. Asked only when that changes, as each ask starts a program.
    pub fn sync_awake(run: *Run) void {
        const wanted = !run.stopped();
        if (wanted == run.awake) return;
        platform.power.hold_awake(wanted);
        run.awake = wanted;
        assert(run.awake == !run.stopped());
    }

    /// Let go of: the device free to sleep again.
    pub fn release_awake(run: *Run) void {
        if (run.awake) platform.power.hold_awake(false);
        run.awake = false;
        assert(!run.awake);
    }

    /// A tap while running, by where it lands: the card, the phrase before, stopping or
    /// carrying on, or the next phrase. Going on early quickens the pace, going back slows it.
    pub fn tap(
        run: *Run,
        a: *app.App,
        s: *sess.Session,
        x: i32,
        y: i32,
        touch: Touch,
        now: u64,
    ) !Tapped {
        assert(a.user.running_pace != null);
        const nothing_shown_yet = run.shown_us == null;
        if (nothing_shown_yet or !run.takes_touch(touch)) return .nothing;
        const zone: running_model.Zone = if (view.on_pause_button(a, x, y))
            .toggle
        else
            running_model.zone(x, y, a.display.screen.width, pause_band_px);
        log.info("running: tap {s}", .{@tagName(zone)});
        const was_stopped = run.stopped();
        run.pace_moved = null;
        const moved = switch (zone) {
            .card => return .card,
            .toggle => {
                try run.pause_or_resume(a, s, now);
                log.info("running: {s}", .{if (run.stopped()) "paused" else "resumed"});
                return .nothing;
            },
            .next => moved: {
                const going_on_early = !was_stopped and run.can_go_on();
                if (going_on_early) {
                    a.user.running_pace = running_model.faster(a.user.running_pace.?);
                    run.pace_moved = .up;
                }
                break :moved try run.forward(a, s, now);
            },
            .back => moved: {
                if (!was_stopped and run.can_go_back()) {
                    a.user.running_pace = running_model.slower(a.user.running_pace.?);
                    run.pace_moved = .down;
                }
                break :moved try run.back(a, s, now);
            },
        };
        const at = moved orelse return .nothing;
        return .{ .moved = at };
    }

    /// Whole minutes run so far.
    pub fn minutes(run: *const Run, now: u64) u64 {
        return (now -| run.started_us) / std.time.us_per_min;
    }
};

/// Running's card, opened by a tap in the pause band: carry on, change the text, or stop.
pub const pause_rows = [_]card.Row{
    .{ .label = "Resume" },
    .{ .label = "Text settings" },
    .{ .label = "Stop running" },
};
pub const Paused = enum { resume_running, text_settings, stop };

/// The pause card's own: its line saying how long the run has been, and the phrase screen
/// kept under it, in the book's memory from the first time the card opens.
pub const Pause = struct {
    note: [48]u8 = undefined,
    under: []u8 = &.{},

    /// The card over the phrase screen as it is, kept here to put back after; the run
    /// `minutes_run` long so far.
    pub fn open(
        p: *Pause,
        a: *app.App,
        alloc: std.mem.Allocator,
        minutes_run: u64,
    ) !card_screen.Card {
        const pixels = a.display.screen.pixels.len;
        if (p.under.len == 0) p.under = try alloc.alloc(u8, pixels);
        assert(p.under.len == pixels);
        @memcpy(p.under, a.display.screen.pixels);
        const note = line_of(&p.note, "Running for {d} min", .{minutes_run});
        return card_screen.over(a, .{ .pixels = p.under }, "Paused", note, &pause_rows, .{});
    }

    /// The card closed, and what was chosen: to carry on, when closed with no choice, or null
    /// when the lock took over, running left paused.
    pub fn closed(p: *Pause, a: *app.App, ending: screen.Ending(u32)) !?Paused {
        assert(p.under.len > 0);
        assert(p.under.len == a.display.screen.pixels.len);
        const choice: ?Paused = switch (ending) {
            .done => |row| @fromBackingInt(@intCast(row)),
            .closed => .resume_running,
            .interrupted => null,
        };
        const under: display.Backdrop = .{ .pixels = p.under };
        if (choice) |c| log.info("running: {s}", .{@tagName(c)});
        const next_drawn_whole = choice == .text_settings or choice == .stop;
        if (next_drawn_whole) {
            card_screen.closed_quietly(a, under);
        } else {
            try card_screen.closed(a, under);
        }
        return choice;
    }
};

comptime {
    assert(pause_rows.len == std.enums.values(Paused).len);
}

test "going back returns the phrases gone past, the latest first, as far as kept" {
    var run: Run = .{ .started_us = 0 };
    for (0..history_max + 5) |i| run.remember(.{ .para = @intCast(i), .byte = 0 });
    try std.testing.expectEqual(@as(u32, history_max), run.history_len);
    const latest = run.history[run.history_len - 1].para;
    try std.testing.expectEqual(@as(u32, history_max + 4), latest);
    const oldest_kept = run.history[0].para;
    try std.testing.expectEqual(@as(u32, 5), oldest_kept);
}

test "a touch too short for a finger never acts, nor holds off the tap that follows" {
    const now = 10 * running_model.touch_gap_us;
    var run: Run = .{ .started_us = 0 };
    const sweat: Touch = .{ .touched_us = now, .held_us = running_model.contact_us_min - 1 };
    try std.testing.expect(!run.takes_touch(sweat));
    const finger: Touch = .{ .touched_us = now + 1, .held_us = running_model.contact_us_min };
    try std.testing.expect(run.takes_touch(finger));
}

test "a bump right after a touch that acted doesn't act, a touch later does" {
    const now = 10 * running_model.touch_gap_us;
    var run: Run = .{ .started_us = 0 };
    const gap = running_model.touch_gap_us;
    try std.testing.expect(run.takes_touch(.{ .touched_us = now }));
    try std.testing.expect(!run.takes_touch(.{ .touched_us = now + gap - 1 }));
    try std.testing.expect(run.takes_touch(.{ .touched_us = now + gap }));
}
