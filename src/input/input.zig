//! Touch input, on any device: raw panel events in, taps, holds, drags and strokes out,
//! with the ticks a screen asks for. `Touch` keeps the panel's state and how screens
//! take touches; `Input(E)` puts it together with the device's own event sources (`E`,
//! a family's module conforming to platform/contracts.zig `Events`: its lock and wake,
//! a charger, a computer), and is one turn of the event loop's wait. How touches become
//! actions is in gestures.zig, and the kernel's event format in sys/evdev.zig.
const std = @import("std");
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.input);
const assert = std.debug.assert;
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const touch_zones = @import("touch.zig");
const actions = @import("action.zig");
const geometry = @import("../base/geometry.zig");
const input_modes = @import("modes.zig");
pub const Tap = actions.Tap;
pub const Swipe = actions.Swipe;
pub const Action = actions.Action;
pub const Step = actions.Step;
pub const Finger = actions.Finger;
pub const Press = actions.Press;
pub const Point = actions.Point;

pub const Turns = actions.Turns;
pub const PageTurn = actions.PageTurn;

const failed = os.failed;
const now_us = os.now_us;

const evdev = @import("../sys/evdev.zig");
const gestures = @import("gestures.zig");
const idle = @import("idle.zig");
const inputs = @import("../sys/inputs.zig");
const heartbeat = @import("../sys/heartbeat.zig");
const eviocgrab = evdev.eviocgrab;
pub const turn_direction = touch_zones.turn_direction;
const InputEvent = evdev.InputEvent;

/// The longest a wait for input lasts before looking again, so ticks and a stop
/// request are seen within a second.
const wait_ms_max = 1000;
/// How often a press is looked at while it may yet become a hold.
const hold_poll_ms = 30;

/// Set by a signal; the loop reads it, as nothing is done inside a signal handler.
var stop_requested = std.atomic.Value(bool).init(false);

fn on_signal(signal: linux.SIG) callconv(.c) void {
    assert(signal == .TERM or signal == .INT or signal == .HUP);
    stop_requested.store(true, .release);
}

pub fn install_signals() void {
    var action = std.mem.zeroes(linux.Sigaction);
    action.handler = .{ .handler = on_signal };
    for ([_]linux.SIG{ .TERM, .INT, .HUP }) |signal| {
        const rc = linux.sigaction(signal, &action, null);
        // Only KILL and STOP can't be caught, and a handler of ours is a valid address
        assert(!failed(rc));
    }
}

comptime {
    assert(wait_ms_max >= 1);
    // A hold is noticed within a small part of the time it takes
    assert(hold_poll_ms * 10 <= touch_zones.hold_ms);
    assert(hold_poll_ms < wait_ms_max);
}

/// A scenario being played back. Waits deliver the ticks the app asked for, at the
/// times they'd come; once the steps run out the app is told to stop.
pub const Script = struct {
    steps: []const Step,
    at: u32 = 0,
    waiting_us: u64 = 0, // What's left of the current wait
    /// Called once, when the steps run out and before noface is told to stop: the
    /// screen as the script left it, for a test to keep.
    at_end: ?struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque) void } = null,
    stops_given: u32 = 0, // Since the steps ran out
    touched_us: u64 = 0, // When the finger touched for the last action played

    /// How many times noface is told to stop before the script gives up on it. One stop
    /// ends every screen; a screen that took it and stayed would turn the event loop
    /// (`// Unbounded:`) forever on the test clock, with no FAIL line and no way back
    /// for the harness: a panic, which says why, is that line.
    const stops_given_max = 8;

    /// The next action, or null in a wait of the script's (`wait_on`).
    fn next(script: *Script, in: *Touch) ?Action {
        assert(script.at <= script.steps.len);
        // Each pass that doesn't return takes a step, and one with none left returns
        const passes_max = script.steps.len - script.at + 1;
        for (0..passes_max) |_| {
            if (script.waiting_us > 0) return in.held_long_enough();
            if (script.at >= script.steps.len) {
                if (script.stops_given == 0) {
                    if (script.at_end) |at_end| at_end.call(at_end.ctx);
                }
                if (script.stops_given == stops_given_max) {
                    @panic("noface didn't stop when told: a screen took .stop and stayed");
                }
                script.stops_given += 1;
                return .stop;
            }
            const step = script.steps[script.at];
            script.at += 1;
            switch (step) {
                .act => |action| {
                    if (script.touch(in, action, now_us())) |touched| return touched;
                },
                .act_queued => |action| {
                    if (script.touch(in, action, script.touched_us)) |touched| return touched;
                },
                .wait_ms => |ms| script.waiting_us = ms * 1000,
                .finger => |f| {
                    script.touched_us = now_us();
                    os.fake_us = now_us() + 1000; // A touch takes a moment
                    in.last_input = now_us();
                    if (gestures.finger(in, f, script.touched_us)) |action| return action;
                },
            }
        }
        unreachable; // See `passes_max`: the last pass always returns
    }

    /// Whether the next step is a wake made at the same moment as the one played
    /// (`act_queued`), not yet played.
    fn wake_queued(script: *const Script) bool {
        assert(script.at <= script.steps.len);
        if (script.waiting_us > 0 or script.at == script.steps.len) return false;
        const step = script.steps[script.at];
        return step == .act_queued and step.act_queued == .unlock;
    }

    /// The action of the next step when it was made at the same moment as the one
    /// played (`act_queued`): already waiting, as touches read but not yet handled are
    /// on the panel. Null once the next step comes later, or there's none.
    fn queued(script: *Script, in: *Touch) ?Action {
        assert(script.at <= script.steps.len);
        if (script.waiting_us > 0) return null; // Steps after a wait come after it
        // Each pass takes a step or returns
        for (script.at..script.steps.len) |_| {
            const step = script.steps[script.at];
            if (step != .act_queued) return null;
            script.at += 1;
            if (script.touch(in, step.act_queued, script.touched_us)) |touched| return touched;
        }
        assert(script.at == script.steps.len);
        return null;
    }

    /// `action` as the panel gives it, a tap stamped with when the finger touched
    /// (`touched_us`); null when the grip zones ignore it, as they would a finger.
    fn touch(script: *Script, in: *Touch, action: Action, touched_us: u64) ?Action {
        assert(touched_us <= now_us());
        script.touched_us = touched_us;
        os.fake_us = now_us() + 1000; // A touch takes a moment
        var touched = action;
        switch (touched) {
            .tap => |*tap| {
                if (in.ignores(tap.x, tap.y)) return null;
                tap.us = touched_us;
            },
            .hold => |*hold| {
                if (in.ignores(hold.x, hold.y)) return null;
                hold.us = touched_us;
            },
            .pull, .drag, .swipe, .drag_end, .tick, .charger => {},
            .page_key, .lock, .unlock, .computer, .stop => {},
        }
        in.last_input = now_us();
        assert(in.last_input > touched_us);
        return touched;
    }

    /// The wait for input, as the device's: the virtual clock moved on through the
    /// script's own wait to what's next due (`Touch.due_at`), the longest a wait lasts
    /// (`wait_ms_max`), or its end. The tick due then, or null for the event loop to go
    /// round again.
    fn wait_on(script: *Script, in: *Touch, loop_at_us: ?u64) ?Action {
        assert(script.waiting_us > 0);
        const now = now_us();
        const turn_ms: u64 = if (in.top != null) hold_poll_ms else wait_ms_max; // `wait_ms`'s
        const turn_us = @min(script.waiting_us, turn_ms * std.time.us_per_ms);
        const due_us = if (in.due_at(loop_at_us)) |at| at -| now else turn_us;
        const step = @min(turn_us, due_us);
        os.fake_us = now + step;
        script.waiting_us -= step;
        assert(now_us() >= now);
        return in.take_due(loop_at_us);
    }
};

/// Turns raw touch events into taps.
/// The panel reports two slots. Every new finger counts, so a resting thumb
/// can't block taps from another finger.
pub const Touch = struct {
    touch: i32,
    width: i32,
    height: i32,
    x_max: i32,
    y_max: i32,
    events: [64]InputEvent = undefined,
    event_count: u32 = 0,
    event_next: u32 = 0,
    slot: u32 = 0,
    xs: [slots_count]i32 = .{ 0, 0 },
    ys: [slots_count]i32 = .{ 0, 0 },
    pending: ?u32 = null,
    down_us: u64 = 0,
    /// A finger down that may yet become a tap, a hold, a swipe or a pull, watched
    /// until it lifts, moves or is held.
    top: ?Press = null,
    deferred: bool = false, // On book pages: taps wait for lift, so a press can become a hold
    last_touched: u32 = 0,
    grips: bool = true, // Off while controls sit where a thumb usually rests
    edge_zones: bool = true, // Off while handles can sit at the screen edges
    rolls_over: bool = false, // Typing: each finger's press is a key (`Modes.rolls_over`)
    /// How often `poll` returns .tick, or null for never: the screen in front's own, as
    /// it asked (`Scope.tick_us`). What the event loop does by itself never comes as one
    /// (`Wakes.loop_at_us`).
    tick_us: ?u64 = null,
    last_tick: u64 = 0, // When it last did, or when its ticks began to count
    drag_slot: ?u32 = null,
    last_input: u64 = 0,
    stashed: ?Action = null,
    /// What the device's sources said after the last wait: the rest handed out before
    /// the next (`Input.poll`).
    told: Told = .none,
    locked: bool = false, // Nothing to check on a timer, so sleep until an event
    script: ?*Script = null, // Set in scenario tests: actions to play instead of the panel
    /// Set in a test run on the device: noface says in its log each time it goes back
    /// to waiting with all it read handled (input/idle.zig), for the device tests.
    says_idle: bool = false,
    /// An action was handed out, a finger lifted, or a tick drew, since noface last said
    /// it was idle: at first, the screen noface starts on, drawn before the first wait.
    busy: bool = true,
    /// When the last finger read lifted, by the panel's clock: 0 before any has.
    lifted_us: u64 = 0,
    /// A control inside the grip zones (the reader's Back button): touches there count.
    grip_exempt: ?geometry.Rect = null,
    /// A control held as well as tapped, where the rest of the screen's aren't
    /// (`Scope.held_zone`).
    held_zone: ?geometry.Rect = null,

    /// The touch slots the panel reports, one per finger.
    pub const slots_count = 2;

    /// How touches are taken: whether a resting thumb along the edges is ignored
    /// (`grips`), whether taps wait for the finger to lift so a press can become a hold
    /// (`deferred`), and whether the top edge is held back for the toolbar (`edge_zones`).
    pub const Modes = input_modes.Modes;
    pub const Scope = input_modes.Scope;

    /// Takes input as the screen in front says, from now on. Its ticks count from when
    /// it began to ask for them: now, when it has just come to the front (`opened`), or
    /// when none were asked for till now.
    pub fn apply(in: *Touch, scope: Scope, opened: bool) void {
        in.take(scope.modes);
        in.grip_exempt = scope.grip_exempt;
        in.held_zone = scope.held_zone;
        in.locked = scope.locked;
        if (opened or in.tick_us == null) in.last_tick = now_us();
        in.tick_us = scope.tick_us;
        assert(in.locked == scope.locked);
        if (in.tick_us) |every| assert(every > 0); // A tick, when there is one, takes time
    }

    /// What holds of the input's state between any two calls: the events read are
    /// within the buffer, every finger is one of the panel's slots, and the panel's
    /// range is never empty (it's divided by).
    pub fn invariants(in: *const Touch) void {
        assert(in.event_count <= in.events.len);
        assert(in.event_next <= in.event_count);
        assert(in.slot < slots_count);
        assert(in.last_touched < slots_count);
        if (in.pending) |slot| assert(slot < slots_count);
        if (in.top) |press| assert(press.slot < slots_count);
        if (in.drag_slot) |slot| assert(slot < slots_count);
        assert(in.x_max >= 1);
        assert(in.y_max >= 1);
    }

    pub fn modes(in: *const Touch) Modes {
        const m: Modes = .{
            .grips = in.grips,
            .deferred = in.deferred,
            .edge_zones = in.edge_zones,
            .rolls_over = in.rolls_over,
        };
        // Typing rolls over only while a key waits for its lift to know a hold
        if (m.rolls_over) assert(m.deferred);
        assert(m.deferred == in.deferred);
        return m;
    }

    /// Takes touches as `m` says, from now on.
    pub fn take(in: *Touch, m: Modes) void {
        in.grips = m.grips;
        in.deferred = m.deferred;
        in.edge_zones = m.edge_zones;
        in.rolls_over = m.rolls_over;
        assert(std.meta.eql(in.modes(), m));
    }

    /// Whether the next action is a wake read already, not yet handed out: the
    /// device's news (`told`), or a scenario's step made at the same moment.
    pub fn wake_queued(in: *const Touch) bool {
        if (in.told.peek()) |next| return next == .unlock;
        const script = in.script orelse return false;
        return script.wake_queued();
    }

    /// Whether a finger is on the glass, as far as it's watched: one that may yet become a
    /// tap or a hold, or is followed. One whose tap was taken as it landed isn't.
    pub fn finger_down(in: *const Touch) bool {
        in.invariants();
        return in.top != null or in.drag_slot != null;
    }

    /// Keeps `action` back, for the next call to `poll`: a lock noface starts under,
    /// say.
    pub fn hold_back(in: *Touch, action: Action) void {
        in.stashed = action;
    }

    pub const ignores = gestures.ignores;

    /// When a wait is next to end by itself: the front's next tick, or the event loop's
    /// own next work (`Wakes.loop_at_us`), the sooner; null with neither.
    fn due_at(in: *const Touch, loop_at_us: ?u64) ?u64 {
        const every = in.tick_us orelse return loop_at_us;
        assert(every > 0); // `apply` takes none that's no time at all
        const tick_at = in.last_tick + every;
        const result = @min(tick_at, loop_at_us orelse tick_at);
        assert(result <= tick_at);
        return result;
    }

    /// The front's tick, if it's due; null when it isn't, or when the event loop's own
    /// work is: that first, and the tick, due still, the next time. So a front whose
    /// ticks are always due never holds off work due at a set time (the look at Wi-Fi).
    /// It would hold off work timed anew from each turn (the strip's step), which comes
    /// due only in a wait: no screen that leaves the strip showing ticks.
    fn take_due(in: *Touch, loop_at_us: ?u64) ?Action {
        if (loop_at_us) |at| {
            if (now_us() >= at) return null;
        }
        if (!in.tick_due()) return null;
        return in.take_tick();
    }

    /// The most reads of the panel one call takes in: each holds up to 64 events, so
    /// this is minutes of a finger moving without a pause.
    const panel_reads_max = 4096;

    /// The next action from touch events already waiting, reading more only when the
    /// panel has them ready. Null once nothing more is waiting.
    fn waiting(in: *Touch) ?Action {
        in.invariants();
        for (0..panel_reads_max) |_| {
            while (in.event_next < in.event_count) {
                const event = in.events[in.event_next];
                in.event_next += 1;
                if (in.handle(event)) |action| return action;
            }
            assert(in.event_next == in.event_count);
            const buffer_size = @sizeOf(@TypeOf(in.events));
            const n = linux.read(in.touch, @ptrCast(&in.events), buffer_size);
            if (failed(n) or n < @sizeOf(InputEvent)) return null;
            assert(n <= buffer_size);
            in.event_count = @intCast(n / @sizeOf(InputEvent));
            in.event_next = 0;
            in.last_input = now_us();
        }
        // Still more: what's read so far is handled, and the caller's poll finds the
        // rest waiting and comes straight back
        return null;
    }

    /// The next action already waiting behind the one being handled: touches the panel
    /// has ready, or in a scenario the steps made at the same moment (`act_queued`).
    fn queued(in: *Touch) ?Action {
        if (in.script) |script| return script.queued(in);
        // A panel the scenario plays has no device to read
        assert(in.touch >= 0);
        return in.waiting();
    }

    /// Follows the finger of the last tap until it lifts.
    pub fn begin_drag(in: *Touch) void {
        assert(in.last_touched < slots_count);
        in.drag_slot = in.last_touched;
    }

    /// Skips to the newest finger position already waiting, if any.
    /// Anything else that turns up is kept for the next call to `poll`.
    pub fn latest_drag(in: *Touch) ?Point {
        assert(in.stashed == null); // `poll` took what was kept before asking
        var latest: ?Point = null;
        // As many as the panel holds at once: each turn takes one, or stops
        for (0..panel_reads_max) |_| {
            if (in.stashed != null) break;
            const action = in.queued() orelse return latest;
            switch (action) {
                .drag => |point| latest = point,
                .tap, .hold, .pull, .swipe, .drag_end, .tick, .charger => in.stashed = action,
                .page_key, .lock, .unlock, .computer, .stop => in.stashed = action,
            }
        }
        // Stopped by something other than a drag, kept for the next call to `poll`, or
        // after as many as the panel holds: the rest wait for the next look
        return latest;
    }

    /// The page a turn leads to from page `current`: the turn being handled (`first`,
    /// 1 on or -1 back) and the turns already waiting behind it, so turning faster than
    /// the panel refreshes jumps once to where the finger was going instead of drawing
    /// every page on the way, each a refresh behind. They stop at the first page and at
    /// the last (`turns.last_page`): `to` is null when they lead nowhere new, at either
    /// end, and `past_last` says when their sum ran on past the last page.
    ///
    /// Which actions turn, and which way, is the screen's (`turns.turn_of`). Each is
    /// judged against the screen as it is, which is what the finger saw: nothing is
    /// drawn until the sum is taken. The first that isn't a turn ends the sum, and is
    /// kept for the next `poll`; if a finger made it (a tap on Back, a highlight, a
    /// cover), it was aimed at the page on screen as it was touched, so once the page
    /// moves it's dropped, played nowhere.
    ///
    /// Only the screen in front turns, and a turn never changes which screen that is:
    /// every tap taken here was touched after the action that asked, so after that
    /// screen was shown, and the rule that drops taps meant for a screen before it
    /// (screens/screen.zig `mark_shown`) has none of them to drop.
    pub fn take_turn(
        in: *Touch,
        comptime Error: type,
        turns: actions.Turns(Error),
        first: i32,
        current: u32,
    ) Error!PageTurn {
        assert(first == 1 or first == -1);
        const wanted: i64 = @as(i64, current) + first + in.take_turns(Error, turns);
        // Turned back past the first page, it's the first; on past the last, the last
        var past_last = false;
        const target: u32 = if (wanted <= 0) 0 else blk: {
            const page: u32 = @intCast(@min(wanted, std.math.maxInt(u32)));
            const last = try turns.last_page(turns.context, page);
            past_last = wanted > last;
            break :blk @min(page, last);
        };
        if (target == current) return .{ .to = null, .past_last = past_last };
        in.drop_stashed_touch();
        assert(target != current);
        assert(!past_last or target > current); // Only on can run past the last
        return .{ .to = target, .past_last = past_last };
    }

    /// Sums the page turns already waiting behind the one being handled, up to the
    /// first that isn't one, kept for the next `poll` (`take_turn`).
    fn take_turns(in: *Touch, comptime Error: type, turns: actions.Turns(Error)) i32 {
        assert(in.stashed == null); // `poll` took what was kept before asking
        var delta: i32 = 0;
        // As many as the panel holds at once: each pass takes one, or stops
        for (0..panel_reads_max) |_| {
            const action = in.queued() orelse return delta;
            const direction = turns.turn_of(turns.context, action) orelse {
                in.stashed = action;
                return delta;
            };
            assert(direction == 1 or direction == -1);
            delta += direction;
        }
        // As many as the panel holds: the rest wait for the next look
        assert(in.stashed == null);
        return delta;
    }

    /// The page changed under a touch `take_turns` kept: played now, it would land on
    /// whatever the new page shows where the finger was, so it's dropped. Anything kept
    /// that no finger made (a lock, a tick) is of no page, and stays for the next `poll`.
    fn drop_stashed_touch(in: *Touch) void {
        const action = in.stashed orelse return;
        if (!action.by_finger()) return;
        log.info("input: {s} touched on the page turned from, dropped", .{@tagName(action)});
        in.stashed = null;
        in.invariants();
    }

    /// What a turn of the wait hands out: an action, the busy mark a test run's idle line
    /// waits on (a tick or the charger's bolt is noface's own, not what a test waits on).
    pub fn handed(in: *Touch, action: Action) void {
        switch (action) {
            .tick, .charger => {},
            .tap, .hold, .pull, .drag, .swipe, .drag_end => in.busy = true,
            .page_key, .lock, .unlock, .computer, .stop => in.busy = true,
        }
        if (action != .tick and action != .charger) assert(in.busy);
        in.invariants();
    }

    /// A tick drew on its own, no touch asking (a fetch's card showing what it found): a
    /// test waits for that refresh as for a touch's, so idle is said again after it.
    pub fn tick_drew(in: *Touch) void {
        in.busy = true;
        in.invariants();
    }

    /// In a test run, says once noface is waiting with everything it read handled.
    pub fn say_idle(in: *Touch) void {
        if (!in.says_idle) return;
        if (!in.busy) return; // Said already, and nothing read or handed out since
        in.busy = false;
        idle.say(in.lifted_us);
    }

    /// An action already known, without waiting: a request to stop, one kept back for
    /// the next call, the tests' script, touches already read, or a press held long
    /// enough to be a hold. A tick due is `tick_due`'s.
    pub fn ready(in: *Touch) ?Action {
        if (stop_requested.load(.acquire)) return .stop;
        if (in.stashed) |action| {
            in.stashed = null;
            return action;
        }
        if (in.script) |script| return script.next(in);
        if (in.waiting()) |action| return action;
        return in.held_long_enough();
    }

    const held_long_enough = gestures.held_long_enough;

    /// Whether a tick is due now.
    pub fn tick_due(in: *const Touch) bool {
        const every = in.tick_us orelse return false;
        assert(every > 0); // `apply` takes none that's no time at all
        const now = now_us();
        assert(in.last_tick <= now);
        return now - in.last_tick >= every;
    }

    /// A hold taken for something else (a picture shown, a highlight selected): no
    /// drag follows it.
    pub fn end_drag(in: *Touch) void {
        in.drag_slot = null;
        in.invariants();
    }

    /// Counts now as the reader's doing, as a touch would (a wake from the power key),
    /// so what waits on idleness waits from now.
    pub fn touched_now(in: *Touch) void {
        in.last_input = now_us();
        assert(in.last_input > 0);
    }

    /// Whether noface says in its log each time it goes back to waiting (`says_idle`).
    pub fn says_idle_in_log(in: *Touch, on: bool) void {
        in.says_idle = on;
    }

    /// The tick that's due, taken: the next counts from now.
    pub fn take_tick(in: *Touch) Action {
        assert(in.tick_due());
        in.last_tick = now_us();
        return .tick;
    }

    /// What the device's own sources are told of the input, each turn.
    pub fn moment(in: *const Touch) Moment {
        const now = now_us();
        assert(in.last_input <= now);
        return .{ .now_us = now, .locked = in.locked, .last_input_us = in.last_input };
    }

    /// How long a wait may last: short while a press may become a hold, `locked_ms`
    /// (the device's own, -1 for until something comes) while locked with nothing due,
    /// and otherwise no longer than until what's next due (`due_at`), so a short tick (a
    /// double tap's window) isn't stretched, nor than a second.
    pub fn wait_ms(in: *const Touch, locked_ms: i32, loop_at_us: ?u64) i32 {
        if (in.top != null) return hold_poll_ms; // A press that may become a hold
        const at = in.due_at(loop_at_us) orelse return if (in.locked) locked_ms else wait_ms_max;
        const until_ms = (at -| now_us()) / std.time.us_per_ms;
        const wait: i32 = @intCast(@max(1, @min(wait_ms_max, until_ms)));
        assert(wait >= 1);
        assert(wait <= wait_ms_max);
        return wait;
    }

    pub const handle = gestures.handle;

    const screen_point = gestures.screen_point;

    const on_axis = gestures.on_axis;

    const finger_up = gestures.finger_up;

    const lifted = gestures.lifted;

    const on_packet_end = gestures.on_packet_end;

    const touched_down = gestures.touched_down;
};

/// What a device's event sources are told each turn: the time, whether the device is
/// locked (`Touch` alone keeps that), and when the last touch was read.
pub const Moment = struct { now_us: u64, locked: bool, last_input_us: u64 };

/// How the lock screen is drawn again after the device's own software drew over it:
/// how many times, this far apart. None on a device whose software leaves it alone.
pub const LockRepaints = struct { count: u32, gap_us: u64 };

/// What the device's own sources said after one wait (a family's `after_wait`), in
/// the order it's to be acted on: one read of the device's news can bring a lock, a
/// wake and a charger at once, and each is handed out in turn, none dropped.
pub const Told = struct {
    actions: [told_max]Action = undefined,
    count: u32 = 0,
    next: u32 = 0, // How many have been handed out (`take`)

    /// The most one read says: a charger, and a lock and a wake in either order.
    pub const told_max = 3;
    pub const none: Told = .{};

    pub fn one(action: Action) Told {
        var result: Told = .none;
        result.add(action);
        return result;
    }

    pub fn add(t: *Told, action: Action) void {
        assert(t.count < told_max);
        t.actions[t.count] = action;
        t.count += 1;
    }

    pub fn said(t: *const Told) []const Action {
        assert(t.count <= told_max);
        return t.actions[0..t.count];
    }

    /// The next not handed out yet, left where it is, if one is left.
    pub fn peek(t: *const Told) ?Action {
        assert(t.next <= t.count);
        if (t.next == t.count) return null;
        return t.actions[t.next];
    }

    /// The next not handed out yet, if one is left.
    pub fn take(t: *Told) ?Action {
        assert(t.next <= t.count);
        if (t.next == t.count) return null;
        t.next += 1;
        return t.actions[t.next - 1];
    }
};

/// Touch input with the device's own event sources, `E`: one turn of the event loop's
/// wait. The panel's state is `panel`'s; the sources are `E`'s, used only through it.
/// Each turn beats the launcher's watchdog's heartbeat (sys/heartbeat.zig), on any
/// device.
pub fn Input(comptime E: type) type {
    return struct {
        const I = @This();

        panel: Touch,
        sources: E.Sources,
        heartbeat_us: u64 = 0, // When the watchdog last heard noface is alive, monotonic

        pub const lock_repaints: LockRepaints = E.lock_repaints; // The lock screen's, here

        /// The next action, if one comes: a touch, the device locking or waking, a
        /// computer, a tick, or a stop. Waits once, till something happens, the next
        /// tick is due or one of `wakes` ends it, and returns null for nothing to act on:
        /// one turn of noface's event loop (screens/screen.zig).
        pub fn poll(in: *I, wakes: Wakes) ?Action {
            const action = next_action(E, I, in, wakes) orelse return null;
            in.panel.handed(action);
            return action;
        }

        pub fn apply(in: *I, scope: Touch.Scope, opened: bool) void {
            in.panel.apply(scope, opened);
        }

        pub fn modes(in: *const I) Touch.Modes {
            return in.panel.modes();
        }

        pub fn tick_drew(in: *I) void {
            in.panel.tick_drew();
        }

        pub fn hold_back(in: *I, action: Action) void {
            in.panel.hold_back(action);
        }

        pub fn begin_drag(in: *I) void {
            in.panel.begin_drag();
        }

        pub fn latest_drag(in: *I) ?Point {
            return in.panel.latest_drag();
        }

        pub fn take_turn(in: *I, comptime T: type, turns: Turns(T), by: i32, at: u32) T!PageTurn {
            return in.panel.take_turn(T, turns, by, at);
        }

        /// Opens the touch panel and the device's own sources, and takes the panel from
        /// the device's own software.
        pub fn open(width: u32, height: u32) !I {
            return open_input(E, I, width, height);
        }

        /// Gives the panel back, and ends the device's own sources.
        pub fn release(in: *I) void {
            release_touch(&in.panel);
            E.release(&in.sources);
        }

        /// A panel with no device behind it, played by `panel`'s script, and the
        /// device's sources with nothing to hear.
        pub fn scripted(panel: Touch) I {
            assert(panel.touch < 0);
            return .{ .panel = panel, .sources = E.scripted() };
        }
    };
}

/// What ends a wait besides a touch and the device's own news, each null while it has
/// nothing coming: the screen's, its refresh in flight finished with another kept to
/// send (epd/screen.zig `wake_fd`); the worker's, a job done beside the event loop
/// (sys/worker.zig `wake_fd`); and when the event loop next has something of its own to
/// do, on the monotonic clock (screens/screen.zig `Stack.look`), which is no tick: the
/// front's ticks are those it asked for, and no others.
pub const Wakes = struct {
    screen: ?i32,
    work: ?i32,
    loop_at_us: ?u64,

    pub const none: Wakes = .{ .screen = null, .work = null, .loop_at_us = null };
};

/// The next action, as `Input.poll` says. Before it waits, every action handed out
/// before has been handled: the event loop asks for the next only then. A tick due, or
/// the loop's own work, waits for the device's news already in: with short ticks (a book
/// laid out in idle moments) it would otherwise go unread for seconds.
fn next_action(comptime E: type, comptime I: type, in: *I, wakes: Wakes) ?Action {
    in.panel.invariants();
    if (in.panel.ready()) |action| return action;
    if (in.panel.script) |script| return script.wait_on(&in.panel, wakes.loop_at_us);
    if (take_told(I, in)) |action| return action;
    if (in.panel.due_at(wakes.loop_at_us)) |at| {
        if (now_us() >= at and !E.news_waiting(&in.sources)) {
            return in.panel.take_due(wakes.loop_at_us);
        }
    }
    // Idle only once the panel's refresh and the work beside are done too: while
    // either runs, its wake ends the wait as it finishes, and the next turn says it
    if (wakes.screen == null and wakes.work == null) in.panel.say_idle();
    // The launcher's watchdog hears noface is alive before the wait, however long
    heartbeat.beat_when_due(heartbeat.path, &in.heartbeat_us);
    E.before_wait(&in.sources, in.panel.moment());
    wait_for_events(E, I, in, wakes);
    in.panel.told = E.after_wait(&in.sources, in.panel.moment());
    assert(in.panel.told.next == 0);
    return take_told(I, in);
}

/// The next of what the device's sources said after the last wait, if any is left.
fn take_told(comptime I: type, in: *I) ?Action {
    const action = in.panel.told.take() orelse return null;
    assert(in.panel.told.next <= in.panel.told.count);
    if (action == .unlock) beat_awake(I, in);
    return action;
}

/// Waking up: the monotonic clock stood still while the device slept, so the last beat
/// may be hours old by the boot clock the watchdog uses. Beat before it looks.
fn beat_awake(comptime I: type, in: *I) void {
    const now = now_us();
    assert(now >= in.heartbeat_us); // The monotonic clock never goes back
    in.heartbeat_us = now;
    heartbeat.beat_to(heartbeat.path);
}

/// Sleeps until a touch, one of `wakes` or one of the device's sources has something, or
/// something is next due (`Touch.due_at`). Locked, with nothing due, it sleeps as
/// long as the device says.
fn wait_for_events(comptime E: type, comptime I: type, in: *I, wakes: Wakes) void {
    if (wakes.screen) |fd| assert(fd >= 0);
    if (wakes.work) |fd| assert(fd >= 0);
    var fds: [3 + E.slots]linux.pollfd = undefined;
    fds[0] = .{ .fd = in.panel.touch, .events = linux.POLL.IN, .revents = 0 };
    // Without one, a slot poll passes over, as it does any negative descriptor
    fds[1] = .{ .fd = wakes.screen orelse -1, .events = linux.POLL.IN, .revents = 0 };
    fds[2] = .{ .fd = wakes.work orelse -1, .events = linux.POLL.IN, .revents = 0 };
    E.poll_fds(&in.sources, in.panel.moment(), fds[3..]);
    const timeout = in.panel.wait_ms(E.locked_wait_ms(&in.sources), wakes.loop_at_us);
    assert(timeout == -1 or timeout >= 1);
    // Ignored: woken, timed out or interrupted, the loop looks at every source alike
    _ = linux.poll(&fds, fds.len, timeout);
}

/// The panel found by what the device reports, opened and taken, and the device's own
/// sources: each let go of again on the way out of a failed open.
fn open_input(comptime E: type, comptime I: type, width: u32, height: u32) !I {
    const found = E.find_inputs();
    var touch_buffer: inputs.InputPath = undefined;
    const touch_path = E.touch_path(&touch_buffer, found);
    log.info("input: touch {s}", .{touch_path});
    // Let go of on the way out of a failed open: closing ends a grab too
    const touch = try evdev.open_input(touch_path);
    errdefer _ = linux.close(touch); // Ignored: only read, never written: nothing is lost
    // Taken first: a panel another holds opens none of the device's own sources
    if (failed(linux.ioctl(touch, eviocgrab, 1))) return error.GrabFailed;
    var sources = try E.open(found);
    errdefer E.release(&sources);
    // The kernel only reports coordinates that change, so start from the current ones.
    const panel: Touch = .{
        .touch = touch,
        .width = @intCast(width),
        .height = @intCast(height),
        .x_max = evdev.axis_max(touch, evdev.eviocgabs_x),
        .y_max = evdev.axis_max(touch, evdev.eviocgabs_y),
        .xs = evdev.slot_values(touch, evdev.abs_mt_x),
        .ys = evdev.slot_values(touch, evdev.abs_mt_y),
        .last_input = now_us(),
    };
    panel.invariants();
    assert(panel.touch >= 0);
    return .{ .panel = panel, .sources = sources };
}

/// Gives the touchscreen back to the device's own software.
fn release_touch(in: *const Touch) void {
    // Only a panel from `open` has a device to give back: not a test's
    assert(in.touch >= 0);
    assert(in.script == null);
    // Ignored: on the way out: if the grab won't let go, closing the device does it anyway
    _ = linux.ioctl(in.touch, eviocgrab, 0);
}

/// A pretend family's event sources, to test the loop's turn on any computer: its one
/// source is a pipe a test writes the device's news into, and each of its points in the
/// turn is noted, in order, in `told`.
const TestEvents = struct {
    pub const slots: u32 = 1;
    pub const lock_repaints: LockRepaints = .{ .count = 0, .gap_us = 0 };

    const Turn = enum { news_waiting, before_wait, poll_fds, locked_wait_ms, after_wait };
    const Heard = struct { points: [8]Turn = undefined, count: u32 = 0 };

    pub const Sources = struct { news: i32, told: *Heard };

    fn tell(s: *const Sources, point: Turn) void {
        assert(s.told.count < s.told.points.len);
        s.told.points[s.told.count] = point;
        s.told.count += 1;
    }

    fn has_news(s: *const Sources) bool {
        var fds = [_]linux.pollfd{.{ .fd = s.news, .events = linux.POLL.IN, .revents = 0 }};
        return linux.poll(&fds, 1, 0) == 1;
    }

    pub fn news_waiting(s: *const Sources) bool {
        tell(s, .news_waiting);
        return has_news(s);
    }

    pub fn before_wait(s: *Sources, _: Moment) void {
        tell(s, .before_wait);
    }

    pub fn poll_fds(s: *const Sources, _: Moment, fds: []linux.pollfd) void {
        assert(fds.len == slots);
        tell(s, .poll_fds);
        fds[0] = .{ .fd = s.news, .events = linux.POLL.IN, .revents = 0 };
    }

    pub fn locked_wait_ms(s: *const Sources) i32 {
        tell(s, .locked_wait_ms);
        return -1;
    }

    /// The device's news, read: the device locking, or locking and waking in one read.
    pub fn after_wait(s: *Sources, _: Moment) Told {
        tell(s, .after_wait);
        if (!has_news(s)) return .none;
        var byte: [1]u8 = undefined;
        assert(linux.read(s.news, &byte, 1) == 1);
        if (byte[0] != 'w') return .one(.lock);
        var both: Told = .one(.lock);
        both.add(.unlock);
        return both;
    }
};

const TestInput = Input(TestEvents);

/// A panel on a pipe nothing is written into, and the pretend sources on another, its
/// write end in `news_write`. `pipes` holds all four, for the test to close.
fn test_input(told: *TestEvents.Heard, pipes: *[2][2]i32) !TestInput {
    for (pipes) |*pipe| {
        if (failed(linux.pipe2(pipe, .{ .CLOEXEC = true }))) return error.NoPipe;
        // As a device's input is opened: a read with nothing there returns at once
        if (!linux.set_nonblocking(pipe[0])) return error.NoPipe;
    }
    const panel: Touch = .{
        .touch = pipes[0][0],
        .width = 100,
        .height = 100,
        .x_max = 1,
        .y_max = 1,
    };
    panel.invariants();
    return .{ .panel = panel, .sources = .{ .news = pipes[1][0], .told = told } };
}

fn test_close(pipes: *const [2][2]i32) void {
    for (pipes) |pipe| {
        for (pipe) |fd| _ = linux.close(fd); // Ignored: a test's pipes, gone with it
    }
}

test "the device's news ends the wait, its sources told before it and after" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    try std.testing.expectEqual(@as(usize, 1), linux.write(pipes[1][1], "!", 1));
    const action = next_action(TestEvents, TestInput, &in, .none);
    try std.testing.expectEqual(Action.lock, action.?);
    const want = [_]TestEvents.Turn{ .before_wait, .poll_fds, .locked_wait_ms, .after_wait };
    try std.testing.expectEqualSlices(TestEvents.Turn, &want, told.points[0..told.count]);
}

test "every action of one read is handed out, the rest before the next wait" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    try std.testing.expectEqual(@as(usize, 1), linux.write(pipes[1][1], "w", 1));
    try std.testing.expectEqual(Action.lock, next_action(TestEvents, TestInput, &in, .none).?);
    const waited = told.count;
    // The wake read with the lock comes next, with no wait for news
    try std.testing.expectEqual(Action.unlock, next_action(TestEvents, TestInput, &in, .none).?);
    try std.testing.expectEqual(waited, told.count);
}

test "a tick due is taken at once with no news in, and waits for news already in" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    in.panel.tick_us = 1; // Due already: its last was long ago
    const ticked = next_action(TestEvents, TestInput, &in, .none);
    try std.testing.expectEqual(Action.tick, ticked.?);
    const asked = told.points[0..told.count];
    try std.testing.expectEqualSlices(TestEvents.Turn, &.{.news_waiting}, asked);
    told.count = 0;
    in.panel.last_tick = 0; // Due again, however little time the first took
    try std.testing.expectEqual(@as(usize, 1), linux.write(pipes[1][1], "!", 1));
    const news = next_action(TestEvents, TestInput, &in, .none);
    try std.testing.expectEqual(Action.lock, news.?); // The news first, the tick after
    try std.testing.expectEqual(TestEvents.Turn.news_waiting, told.points[0]);
    try std.testing.expectEqual(TestEvents.Turn.after_wait, told.points[told.count - 1]);
}

test "the event loop's own work due ends the wait, never as a tick, which keeps its own time" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    var wakes: Wakes = .none;
    // Due now, and no tick for a long while yet: nothing to act on, and the tick's own
    // time is as it was
    in.panel.tick_us = std.time.us_per_hour;
    in.panel.last_tick = now_us();
    const counted_from = in.panel.last_tick;
    wakes.loop_at_us = now_us();
    try std.testing.expectEqual(null, next_action(TestEvents, TestInput, &in, wakes));
    try std.testing.expectEqual(counted_from, in.panel.last_tick);
    // Both due: the loop's own first, then the tick, due still
    in.panel.last_tick = 0;
    in.panel.tick_us = 1;
    try std.testing.expectEqual(null, next_action(TestEvents, TestInput, &in, wakes));
    wakes.loop_at_us = null; // Done
    const ticked = next_action(TestEvents, TestInput, &in, wakes);
    try std.testing.expectEqual(Action.tick, ticked.?);
    // Not due yet, a wait lasts no longer than until it is
    in.panel.tick_us = null;
    try std.testing.expect(in.panel.wait_ms(-1, now_us()) < wait_ms_max);
    try std.testing.expectEqual(wait_ms_max, in.panel.wait_ms(-1, null));
}

test "the screen's wake ends the wait at once, with nothing to act on" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    var wake: [2]i32 = undefined;
    try std.testing.expect(!failed(linux.pipe2(&wake, .{ .CLOEXEC = true })));
    defer for (wake) |fd| {
        _ = linux.close(fd); // Ignored: a test's pipe, gone with it
    };
    try std.testing.expectEqual(@as(usize, 1), linux.write(wake[1], "!", 1));
    // Nothing to tick: without the wake, the wait would last its longest
    const before = now_us();
    const wakes: Wakes = .{ .screen = wake[0], .work = null, .loop_at_us = null };
    const action = next_action(TestEvents, TestInput, &in, wakes);
    try std.testing.expectEqual(@as(?Action, null), action);
    const waited_ms = (now_us() - before) / std.time.us_per_ms;
    try std.testing.expect(waited_ms < wait_ms_max);
    try std.testing.expectEqual(TestEvents.Turn.after_wait, told.points[told.count - 1]);
}

/// A screen of `last` + 1 pages whose taps turn by the half they land in, below the top
/// edge, and whose swipes turn as they go: the reader's way, for the test below.
const TestPages = struct {
    width: i32,
    last: u32,

    fn turns(p: *TestPages) actions.Turns(error{}) {
        assert(p.width > 0);
        assert(p.last > 0); // Pages to turn between
        return .{ .context = p, .turn_of = turn_of, .last_page = last_page };
    }

    fn turn_of(context: *anyopaque, action: Action) ?i32 {
        const p: *TestPages = @ptrCast(@alignCast(context));
        assert(p.width > 0);
        return switch (action) {
            .tap => |t| if (t.y < touch_zones.top_zone) null else turn_direction(t.x, p.width),
            .swipe => |s| s.direction,
            .page_key => |k| k.direction,
            .hold, .pull, .drag, .drag_end, .tick, .charger => null,
            .lock, .unlock, .computer, .stop => null,
        };
    }

    fn last_page(context: *anyopaque, page: u32) error{}!u32 {
        const p: *TestPages = @ptrCast(@alignCast(context));
        assert(page > 0); // Asked only for a page past the first
        return p.last;
    }
};

test "turns waiting are summed up to the first that isn't one, kept for the caller" {
    const width = 600;
    const y = touch_zones.top_zone * 2; // Below the top edge
    const on: Action = .{ .tap = .{ .x = width - 1, .y = y, .us = 0 } };
    const back: Action = .{ .swipe = .{ .direction = -1, .us = 0, .held_us = 0 } };
    const swiped_on: Action = .{ .swipe = .{ .direction = 1, .us = 0, .held_us = 0 } };
    const toolbar: Action = .{ .tap = .{ .x = width - 1, .y = 0, .us = 0 } };
    const steps = [_]Step{
        .{ .act = on }, // The turn being handled, played by `poll`
        .{ .act_queued = on },
        .{ .act_queued = swiped_on },
        .{ .act_queued = back },
        .{ .act_queued = on },
        .{ .act_queued = toolbar }, // Not a turn: ends the sum, kept; the page moved: dropped
        .{ .act_queued = on }, // Behind it: for the turn it may lead to
        .{ .act_queued = .lock }, // Not a turn, nor touched: kept for `poll` all the same
        .{ .act_queued = toolbar }, // Behind it, as it's handled: a page's own
    };
    var script: Script = .{ .steps = &steps };
    var panel: Touch = .{ .touch = -1, .width = width, .height = width, .x_max = 1, .y_max = 1 };
    panel.script = &script;
    panel.take(.{ .grips = false, .deferred = false, .edge_zones = true });
    const saved_us = os.fake_us;
    defer os.fake_us = saved_us;
    os.fake_us = 1;
    var pages: TestPages = .{ .width = width, .last = 9 };
    const turns = pages.turns();
    // Taps come stamped with when they touched: told apart here by where they landed
    try std.testing.expectEqual(on.tap.y, panel.ready().?.tap.y);
    // From page 4, the turn and the 2 waiting fold into one, to 7; the page moved, so
    // the tap kept behind them, aimed at page 4, is dropped, never played
    const turned_1_4 = try panel.take_turn(error{}, turns, 1, 4);
    try std.testing.expectEqual(PageTurn{ .to = 7, .past_last = false }, turned_1_4);
    try std.testing.expect(panel.stashed == null);
    // The next turn, 1 on, ended by the lock, which no finger made: kept all the same
    try std.testing.expectEqual(on.tap.y, panel.ready().?.tap.y);
    const turned_1_7 = try panel.take_turn(error{}, turns, 1, 7);
    try std.testing.expectEqual(PageTurn{ .to = 8, .past_last = false }, turned_1_7);
    try std.testing.expectEqual(Action.lock, panel.ready().?);
    try std.testing.expectEqual(toolbar.tap.y, panel.ready().?.tap.y);
    // The turn moved nothing (at the last page): the page touched is still the one shown,
    // so the touch is kept and played
    const stuck = [_]Step{ .{ .act = on }, .{ .act_queued = on }, .{ .act_queued = toolbar } };
    script = .{ .steps = &stuck };
    try std.testing.expectEqual(on.tap.y, panel.ready().?.tap.y);
    const stuck_turn = try panel.take_turn(error{}, turns, 1, 9);
    try std.testing.expectEqual(PageTurn{ .to = null, .past_last = true }, stuck_turn);
    try std.testing.expectEqual(toolbar.tap.y, panel.ready().?.tap.y);
    // Summed, not by the first: two on from the page before the last run past it; on
    // then back at the last doesn't; back then two on does
    const two_on = [_]Step{ .{ .act = on }, .{ .act_queued = on } };
    script = .{ .steps = &two_on };
    _ = panel.ready().?;
    const ran_past = try panel.take_turn(error{}, turns, 1, 8);
    try std.testing.expectEqual(PageTurn{ .to = 9, .past_last = true }, ran_past);
    const on_back = [_]Step{ .{ .act = on }, .{ .act_queued = back } };
    script = .{ .steps = &on_back };
    _ = panel.ready().?;
    const stayed = try panel.take_turn(error{}, turns, 1, 9);
    try std.testing.expectEqual(PageTurn{ .to = null, .past_last = false }, stayed);
    const back_on = [_]Step{ .{ .act = back }, .{ .act_queued = on }, .{ .act_queued = on } };
    script = .{ .steps = &back_on };
    _ = panel.ready().?;
    const back_then_on = try panel.take_turn(error{}, turns, -1, 9);
    try std.testing.expectEqual(PageTurn{ .to = null, .past_last = true }, back_then_on);
    // Back past the first page: the first, which moved from page 1
    const back_steps = [_]Step{ .{ .act = on }, .{ .act_queued = back }, .{ .act_queued = back } };
    script = .{ .steps = &back_steps };
    _ = panel.ready().?;
    const turned_1_1 = try panel.take_turn(error{}, turns, -1, 1);
    try std.testing.expectEqual(PageTurn{ .to = 0, .past_last = false }, turned_1_1);
    // A step after a wait came later: nothing was waiting for it
    const later = [_]Step{ .{ .act = on }, .{ .wait_ms = 1 }, .{ .act_queued = on } };
    script = .{ .steps = &later };
    try std.testing.expectEqual(on.tap.y, panel.ready().?.tap.y);
    const turned_1_3 = try panel.take_turn(error{}, turns, 1, 3);
    try std.testing.expectEqual(PageTurn{ .to = 4, .past_last = false }, turned_1_3);
}
