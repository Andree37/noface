//! Touch input, on any device: raw panel events in, taps, holds, drags and strokes out, with
//! the ticks a screen asks for. `Touch` keeps the panel's state (its gestures in
//! gestures.zig), and `Input(E)` joins it to the device's own event sources, a family's
//! module `E` (platform/contracts.zig `Events`), for one turn of the event loop's wait.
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
const heartbeat = @import("../sys/heartbeat.zig");
const eviocgrab = evdev.eviocgrab;
pub const turn_direction = touch_zones.turn_direction;
const InputEvent = evdev.InputEvent;

/// The longest a wait for input lasts, so a stop request is seen within it.
const wait_ms_max = 1000;
/// How often a press is looked at while it may yet become a hold, and how many times at
/// least before it is one.
const hold_poll_ms = 30;
const hold_looks_min = 10;

/// Set by a signal's handler, for the loop to read.
var stop_requested = std.atomic.Value(bool).init(false);

fn on_signal(signal: linux.SIG) callconv(.c) void {
    assert(signal == .TERM or signal == .INT or signal == .HUP);
    stop_requested.store(true, .release);
}

pub fn install_signals() void {
    var action = std.mem.zeroes(linux.Sigaction);
    action.handler = .{ .handler = on_signal };
    const caught = [_]linux.SIG{ .TERM, .INT, .HUP };
    comptime assert(std.mem.indexOfScalar(linux.SIG, &caught, .KILL) == null);
    comptime assert(std.mem.indexOfScalar(linux.SIG, &caught, .STOP) == null);
    for (caught) |signal| assert(!failed(linux.sigaction(signal, &action, null)));
}

comptime {
    assert(wait_ms_max >= 1);
    assert(hold_poll_ms * hold_looks_min <= touch_zones.hold_ms);
    assert(hold_poll_ms < wait_ms_max);
}

/// A scenario being played back: its waits deliver the ticks the app asked for, at the
/// times they'd come, and once its steps run out the app is told to stop.
pub const Script = struct {
    steps: []const Step,
    at: u32 = 0,
    /// What's left of the current wait.
    waiting_us: u64 = 0,
    /// Called once, when the steps run out and before noface is told to stop, for a test to
    /// keep the screen as the script left it.
    at_end: ?struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque) void } = null,
    /// How many times noface was told to stop since the steps ran out.
    stops_given: u32 = 0,
    /// When the finger touched for the last action played.
    touched_us: u64 = 0,

    /// How many times noface is told to stop before the script fails it: one ends every
    /// screen that takes it.
    const stops_given_max = 8;
    /// How long a touch takes on the test clock.
    const touch_takes_us = 1000;

    /// The next action, or null in a wait of the script's (`wait_on`).
    fn next(script: *Script, in: *Touch) ?Action {
        assert(script.at <= script.steps.len);
        for (script.at..script.steps.len) |_| {
            if (script.waiting_us > 0) break;
            const step = script.steps[script.at];
            script.at += 1;
            switch (step) {
                .act => |action| {
                    if (script.touch(in, action, now_us())) |touched| return touched;
                },
                .act_queued => |action| {
                    if (script.touch(in, action, script.touched_us)) |touched| return touched;
                },
                .wait_ms => |ms| script.waiting_us = ms * std.time.us_per_ms,
                .finger => |f| {
                    script.touched_us = now_us();
                    os.fake_us = now_us() + touch_takes_us;
                    in.last_input = now_us();
                    if (gestures.finger(in, f, script.touched_us)) |action| return action;
                },
            }
        }
        if (script.waiting_us > 0) return in.held_long_enough();
        return script.tell_stop();
    }

    /// The stop noface is told once the steps have run out: a screen that takes it and stays
    /// would turn the event loop forever on the test clock.
    fn tell_stop(script: *Script) Action {
        assert(script.at == script.steps.len);
        assert(script.stops_given <= stops_given_max);
        if (script.stops_given == 0) {
            if (script.at_end) |at_end| at_end.call(at_end.ctx);
        }
        if (script.stops_given == stops_given_max) {
            @panic("noface didn't stop when told: a screen took .stop and stayed");
        }
        script.stops_given += 1;
        return .stop;
    }

    /// Whether the next step is a wake made at the same moment as the one played
    /// (`act_queued`), not yet played.
    fn wake_queued(script: *const Script) bool {
        assert(script.at <= script.steps.len);
        if (script.waiting_us > 0 or script.at == script.steps.len) return false;
        const step = script.steps[script.at];
        return step == .act_queued and step.act_queued == .unlock;
    }

    /// The action of the next step when it was made at the same moment as the one played
    /// (`act_queued`), as a touch read but not yet handled is.
    fn queued(script: *Script, in: *Touch) ?Action {
        assert(script.at <= script.steps.len);
        if (script.waiting_us > 0) return null;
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
    /// (`touched_us`); null when the grip zones ignore it.
    fn touch(script: *Script, in: *Touch, action: Action, touched_us: u64) ?Action {
        assert(touched_us <= now_us());
        script.touched_us = touched_us;
        os.fake_us = now_us() + touch_takes_us;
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

    /// The wait for input, as the device's: the virtual clock moved on to what's next due, as
    /// far as the script's own wait lasts. The tick due then, or null.
    fn wait_on(script: *Script, in: *Touch, loop_at_us: ?u64) ?Action {
        assert(script.waiting_us > 0);
        const now = now_us();
        const turn_ms: u64 = if (in.top != null) hold_poll_ms else wait_ms_max;
        const turn_us = @min(script.waiting_us, turn_ms * std.time.us_per_ms);
        const due_us = if (in.due_at(loop_at_us)) |at| at -| now else turn_us;
        const step = @min(turn_us, due_us);
        os.fake_us = now + step;
        script.waiting_us -= step;
        assert(now_us() >= now);
        return in.take_due(loop_at_us);
    }
};

/// Turns raw touch events into gestures, each finger's told apart, so one that rests doesn't
/// block another's taps.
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
    /// Where each slot's finger is, or last was: the kernel tells only a coordinate that
    /// changes, so both are asked for as the panel is opened.
    xs: [slots_count]i32 = .{ 0, 0 },
    ys: [slots_count]i32 = .{ 0, 0 },
    pending: ?u32 = null,
    down_us: u64 = 0,
    /// A finger down that may yet become a tap, a hold, a swipe or a pull, watched
    /// until it lifts, moves or is held.
    top: ?Press = null,
    last_touched: u32 = 0,
    /// How the screen in front takes touches (`Modes`).
    grips: bool = true,
    deferred: bool = false,
    edge_zones: bool = true,
    rolls_over: bool = false,
    /// How often `poll` returns .tick, as the screen in front asked, null for never.
    tick_us: ?u64 = null,
    /// When it last did, or when its ticks began to count.
    last_tick: u64 = 0,
    drag_slot: ?u32 = null,
    last_input: u64 = 0,
    stashed: ?Action = null,
    /// What the device's sources said after the last wait, handed out before the next.
    told: Told = .none,
    /// Whether the lock screen is in front (`Scope.locked`).
    locked: bool = false,
    /// A scenario's actions, played as the panel's.
    script: ?*Script = null,
    /// Whether noface says in its log each time it goes back to waiting with all it read
    /// handled (input/idle.zig), as in a test run on the device.
    says_idle: bool = false,
    /// Whether an action was handed out, a finger lifted, or a tick drew, since noface last
    /// said it was idle: true at first, for the screen noface starts on.
    busy: bool = true,
    /// When the last finger read lifted, by the panel's clock: 0 before any has.
    lifted_us: u64 = 0,
    /// The controls `Scope` names.
    grip_exempt: ?geometry.Rect = null,
    held_zone: ?geometry.Rect = null,

    /// The touch slots the panel reports, one per finger.
    pub const slots_count = 2;

    pub const Modes = input_modes.Modes;
    pub const Scope = input_modes.Scope;

    /// Takes input as the screen in front says, from now on. Its ticks count from when it
    /// came to the front (`opened`) or began to ask for them.
    pub fn apply(in: *Touch, scope: Scope, opened: bool) void {
        in.take(scope.modes);
        in.grip_exempt = scope.grip_exempt;
        in.held_zone = scope.held_zone;
        in.locked = scope.locked;
        if (opened or in.tick_us == null) in.last_tick = now_us();
        in.tick_us = scope.tick_us;
        assert(in.locked == scope.locked);
        if (in.tick_us) |every| assert(every > 0);
    }

    /// What holds of the input's state between any two calls.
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

    /// Whether the next action is a wake read already, not yet handed out.
    pub fn wake_queued(in: *const Touch) bool {
        if (in.told.peek()) |next| return next == .unlock;
        const script = in.script orelse return false;
        return script.wake_queued();
    }

    /// Whether a finger is watched on the glass: one that may yet become a tap or a hold, or
    /// is followed.
    pub fn finger_down(in: *const Touch) bool {
        in.invariants();
        return in.top != null or in.drag_slot != null;
    }

    /// Keeps `action` back, for the next call to `poll`.
    pub fn hold_back(in: *Touch, action: Action) void {
        in.stashed = action;
    }

    pub const ignores = gestures.ignores;

    /// When a wait is next to end by itself: the front's next tick, or the event loop's
    /// own next work (`Wakes.loop_at_us`), the sooner; null with neither.
    fn due_at(in: *const Touch, loop_at_us: ?u64) ?u64 {
        const every = in.tick_us orelse return loop_at_us;
        assert(every > 0);
        const tick_at = in.last_tick + every;
        const result = @min(tick_at, loop_at_us orelse tick_at);
        assert(result <= tick_at);
        return result;
    }

    /// The front's tick, if it's due and was due before the event loop's own work: whichever
    /// was due first goes first, so neither holds off the other.
    fn take_due(in: *Touch, loop_at_us: ?u64) ?Action {
        if (!in.tick_due()) return null;
        const tick_at = in.last_tick + in.tick_us.?;
        assert(tick_at <= now_us());
        if (loop_at_us) |loop_at| if (loop_at <= tick_at) return null;
        return in.take_tick();
    }

    /// The most reads of the panel, each up to `events` long, that one call takes in: minutes
    /// of a finger moving without a pause.
    const panel_reads_max = 4096;

    /// The next action from touch events already waiting, or null once they're all read, or
    /// `panel_reads_max` of them, the rest left for the next wait to find.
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
        return null;
    }

    /// The next action already waiting behind the one being handled: touches the panel
    /// has ready, or a scenario's steps made at the same moment (`act_queued`).
    fn queued(in: *Touch) ?Action {
        if (in.script) |script| return script.queued(in);
        assert(in.touch >= 0);
        return in.waiting();
    }

    /// Follows the finger of the last tap until it lifts.
    pub fn begin_drag(in: *Touch) void {
        assert(in.last_touched < slots_count);
        in.drag_slot = in.last_touched;
    }

    /// Skips to the newest finger position already waiting, if any, and keeps the first
    /// action that's no drag for the next call to `poll`.
    pub fn latest_drag(in: *Touch) ?Point {
        assert(in.stashed == null);
        var latest: ?Point = null;
        for (0..panel_reads_max) |_| {
            if (in.stashed != null) break;
            const action = in.queued() orelse return latest;
            switch (action) {
                .drag => |point| latest = point,
                .tap, .hold, .pull, .swipe, .drag_end, .tick, .charger => in.stashed = action,
                .page_key, .lock, .unlock, .computer, .stop => in.stashed = action,
            }
        }
        return latest;
    }

    /// The page a turn from page `current` leads to, `first` (1 on, -1 back) summed with the
    /// turns already waiting behind it, within the first page and the last.
    pub fn take_turn(
        in: *Touch,
        comptime Error: type,
        turns: actions.Turns(Error),
        first: i32,
        current: u32,
    ) Error!PageTurn {
        assert(first == 1 or first == -1);
        const wanted: i64 = @as(i64, current) + first + in.take_turns(Error, turns);
        const asked: u32 = @intCast(std.math.clamp(wanted, 0, std.math.maxInt(u32)));
        const last = if (asked > 0) try turns.last_page(turns.context, asked) else 0;
        const past_last = wanted > last;
        const target = @min(asked, last);
        if (target == current) return .{ .to = null, .past_last = past_last };
        in.drop_stashed_touch();
        if (past_last) assert(target > current);
        return .{ .to = target, .past_last = past_last };
    }

    /// Sums the page turns already waiting behind the one being handled, up to the first
    /// action that isn't one, kept for the next `poll`.
    fn take_turns(in: *Touch, comptime Error: type, turns: actions.Turns(Error)) i32 {
        assert(in.stashed == null);
        var delta: i32 = 0;
        for (0..panel_reads_max) |_| {
            const action = in.queued() orelse return delta;
            const direction = turns.turn_of(turns.context, action) orelse {
                in.stashed = action;
                return delta;
            };
            assert(direction == 1 or direction == -1);
            delta += direction;
        }
        assert(in.stashed == null);
        return delta;
    }

    /// Drops what `take_turns` kept if a finger made it, once the page it was aimed at has
    /// been turned from: what no finger made (a lock, a tick) is of no page.
    fn drop_stashed_touch(in: *Touch) void {
        const action = in.stashed orelse return;
        if (!action.by_finger()) return;
        log.info("input: {s} touched on the page turned from, dropped", .{@tagName(action)});
        in.stashed = null;
        in.invariants();
    }

    /// Notes an action handed out: one of the reader's or the device's leaves noface busy
    /// (`busy`), a tick or the charger's bolt doesn't.
    pub fn handed(in: *Touch, action: Action) void {
        switch (action) {
            .tick, .charger => {},
            .tap, .hold, .pull, .drag, .swipe, .drag_end => in.busy = true,
            .page_key, .lock, .unlock, .computer, .stop => in.busy = true,
        }
        if (action != .tick and action != .charger) assert(in.busy);
        in.invariants();
    }

    /// Notes any finger's lift, watched or ignored, at `up_us` by the panel's clock: a device
    /// test waits for noface to have read it (`busy`).
    pub fn note_lift(in: *Touch, up_us: u64) void {
        in.lifted_us = up_us;
        in.busy = true;
        in.invariants();
    }

    /// Notes that a tick drew on its own, a refresh the device tests wait for as for a
    /// touch's (`busy`).
    pub fn tick_drew(in: *Touch) void {
        in.busy = true;
        in.invariants();
    }

    /// Says once in the log, in a test run, that noface is waiting with everything it read
    /// handled.
    pub fn say_idle(in: *Touch) void {
        if (!in.says_idle) return;
        if (!in.busy) return;
        in.busy = false;
        idle.say(in.lifted_us);
    }

    /// An action already known, without waiting: a request to stop, one kept back, the
    /// script's, a touch already read, or a press held long enough.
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
        assert(every > 0);
        const now = now_us();
        assert(in.last_tick <= now);
        return now - in.last_tick >= every;
    }

    /// Stops following the finger: its hold was taken for something else, as a picture shown.
    pub fn end_drag(in: *Touch) void {
        in.drag_slot = null;
        in.invariants();
    }

    /// Counts now as the reader's doing, as a touch would, so what waits on idleness waits
    /// from now.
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

    /// How long a wait may last: till the next look at a press that may become a hold, or
    /// what's next due; `locked_ms`, the device's own (-1 for no end), when nothing is.
    pub fn wait_ms(in: *const Touch, locked_ms: i32, loop_at_us: ?u64) i32 {
        if (in.top != null) return hold_poll_ms;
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
/// locked, and when the last touch was read.
pub const Moment = struct { now_us: u64, locked: bool, last_input_us: u64 };

/// How the lock screen is drawn again after the device's own software drew over it:
/// how many times, this far apart. None on a device whose software leaves it alone.
pub const LockRepaints = struct { count: u32, gap_us: u64 };

/// What the device's own sources said after one wait (a family's `after_wait`), in the
/// order it's handed out in, one action each turn.
pub const Told = struct {
    actions: [told_max]Action = undefined,
    count: u32 = 0,
    /// How many have been handed out (`take`).
    next: u32 = 0,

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
/// wait, which beats the heartbeat of the launcher's watchdog (sys/heartbeat.zig).
pub fn Input(comptime E: type) type {
    return struct {
        const I = @This();

        panel: Touch,
        sources: E.Sources,
        /// When the watchdog last heard noface is alive, on the monotonic clock.
        heartbeat_us: u64 = 0,

        pub const lock_repaints: LockRepaints = E.lock_repaints;

        /// The next action, if one comes, after one wait at most: till something happens,
        /// the next tick is due or one of `wakes` ends it.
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
/// nothing coming.
pub const Wakes = struct {
    /// The screen's: its refresh in flight done, another kept to send (epd/screen.zig).
    screen: ?i32,
    /// The worker's: a job done beside the event loop (sys/worker.zig).
    work: ?i32,
    /// When the event loop next has work of its own, on the monotonic clock, which is no
    /// tick of the front's (screens/screen.zig `Stack.look`).
    loop_at_us: ?u64,

    pub const none: Wakes = .{ .screen = null, .work = null, .loop_at_us = null };
};

/// The next action, as `Input.poll` says. A tick due, or the loop's own work, waits for the
/// device's news already in, which short ticks would leave unread for seconds.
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
    const refresh_and_work_done = wakes.screen == null and wakes.work == null;
    if (refresh_and_work_done) in.panel.say_idle();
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

/// Beats for the watchdog as the device wakes: it counts the time slept, on the boot clock,
/// which the monotonic clock of `heartbeat_us` stood still for.
fn beat_awake(comptime I: type, in: *I) void {
    const now = now_us();
    assert(now >= in.heartbeat_us);
    in.heartbeat_us = now;
    heartbeat.beat_to(heartbeat.path);
}

/// Sleeps until a touch, one of `wakes` or one of the device's sources has something, or
/// something is next due (`Touch.wait_ms`).
fn wait_for_events(comptime E: type, comptime I: type, in: *I, wakes: Wakes) void {
    if (wakes.screen) |fd| assert(fd >= 0);
    if (wakes.work) |fd| assert(fd >= 0);
    var fds: [3 + E.slots]linux.pollfd = undefined;
    fds[0] = .{ .fd = in.panel.touch, .events = linux.POLL.IN, .revents = 0 };
    const passed_over = -1;
    fds[1] = .{ .fd = wakes.screen orelse passed_over, .events = linux.POLL.IN, .revents = 0 };
    fds[2] = .{ .fd = wakes.work orelse passed_over, .events = linux.POLL.IN, .revents = 0 };
    E.poll_fds(&in.sources, in.panel.moment(), fds[3..]);
    const timeout = in.panel.wait_ms(E.locked_wait_ms(&in.sources), wakes.loop_at_us);
    assert(timeout == -1 or timeout >= 1);
    const rc = linux.poll(&fds, fds.len, timeout);
    if (failed(rc) and !os.interrupted(rc)) {
        log.warn("input: a wait failed: {t}", .{os.errno_of(rc)});
    }
}

/// The panel found by what the device reports, opened and taken from its other readers, and
/// then the device's own sources.
fn open_input(comptime E: type, comptime I: type, width: u32, height: u32) !I {
    const found = E.find_inputs();
    const touch_path = E.touch_path(found);
    log.info("input: touch {s}", .{touch_path});
    const touch = try evdev.open_input(touch_path);
    errdefer close_touch(touch);
    if (failed(linux.ioctl(touch, eviocgrab, 1))) return error.GrabFailed;
    var sources = try E.open(found);
    errdefer E.release(&sources);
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

/// Closes the touch panel, which ends a grab of it too.
fn close_touch(touch: i32) void {
    const rc = linux.close(touch);
    if (failed(rc)) log.warn("input: the touch panel didn't close: {t}", .{os.errno_of(rc)});
}

/// Gives the touchscreen `open_input` took back to the device's own software.
fn release_touch(in: *const Touch) void {
    assert(in.touch >= 0);
    assert(in.script == null);
    const rc = linux.ioctl(in.touch, eviocgrab, 0);
    if (failed(rc)) log.warn("input: the touch panel stays ours: {t}", .{os.errno_of(rc)});
}

/// A pretend family's event sources, to test the loop's turn on any computer: a pipe a test
/// writes the device's news into, and each of its points in the turn noted, in order.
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

/// A panel on a pipe nothing is written into, and the pretend sources on another, whose
/// write end is `pipes[1][1]`. The test closes `pipes`.
fn test_input(told: *TestEvents.Heard, pipes: *[2][2]i32) !TestInput {
    for (pipes) |*pipe| {
        if (failed(linux.pipe2(pipe, .{ .CLOEXEC = true }))) return error.NoPipe;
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
        for (pipe) |fd| assert(!failed(linux.close(fd)));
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
    try std.testing.expectEqual(Action.unlock, next_action(TestEvents, TestInput, &in, .none).?);
    try std.testing.expectEqual(waited, told.count);
}

test "a tick due is taken at once with no news in, and waits for news already in" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    in.panel.tick_us = 1;
    in.panel.last_tick = 0;
    const ticked = next_action(TestEvents, TestInput, &in, .none);
    try std.testing.expectEqual(Action.tick, ticked.?);
    const asked = told.points[0..told.count];
    try std.testing.expectEqualSlices(TestEvents.Turn, &.{.news_waiting}, asked);
    told.count = 0;
    in.panel.last_tick = 0;
    try std.testing.expectEqual(@as(usize, 1), linux.write(pipes[1][1], "!", 1));
    const news = next_action(TestEvents, TestInput, &in, .none);
    try std.testing.expectEqual(Action.lock, news.?);
    try std.testing.expectEqual(TestEvents.Turn.news_waiting, told.points[0]);
    try std.testing.expectEqual(TestEvents.Turn.after_wait, told.points[told.count - 1]);
}

test "the event loop's own work due ends the wait, and the front's ticks keep their time" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    var wakes: Wakes = .none;
    in.panel.tick_us = std.time.us_per_hour;
    in.panel.last_tick = now_us();
    const counted_from = in.panel.last_tick;
    wakes.loop_at_us = now_us();
    try std.testing.expectEqual(null, next_action(TestEvents, TestInput, &in, wakes));
    try std.testing.expectEqual(counted_from, in.panel.last_tick);
}

test "the event loop's own work goes before a tick due no sooner, which is due still" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    in.panel.last_tick = 0;
    in.panel.tick_us = 1;
    var wakes: Wakes = .none;
    wakes.loop_at_us = in.panel.last_tick + in.panel.tick_us.?;
    try std.testing.expectEqual(null, next_action(TestEvents, TestInput, &in, wakes));
    wakes.loop_at_us = null;
    const ticked = next_action(TestEvents, TestInput, &in, wakes);
    try std.testing.expectEqual(Action.tick, ticked.?);
}

test "work always due and ticks always due are each done every other turn" {
    const saved_us = os.fake_us;
    defer os.fake_us = saved_us;
    os.fake_us = std.time.us_per_s;
    const every_us = 1;
    const turn_takes_us = 10 * every_us;
    var panel = gestures.test_input();
    panel.last_tick = now_us();
    panel.tick_us = every_us;
    var loop_at_us = now_us() + every_us;
    var ticks: u32 = 0;
    const turns = 10;
    for (0..turns) |_| {
        os.fake_us = now_us() + turn_takes_us;
        if (panel.take_due(loop_at_us) == null) {
            loop_at_us = now_us() + every_us;
        } else {
            ticks += 1;
        }
    }
    try std.testing.expectEqual(turns / 2, ticks);
}

test "a wait lasts no longer than until the event loop's own work is due" {
    const panel = gestures.test_input();
    try std.testing.expect(panel.wait_ms(-1, now_us()) < wait_ms_max);
    try std.testing.expectEqual(wait_ms_max, panel.wait_ms(-1, null));
}

test "the screen's wake ends the wait at once, with nothing to act on" {
    var told: TestEvents.Heard = .{};
    var pipes: [2][2]i32 = undefined;
    var in = try test_input(&told, &pipes);
    defer test_close(&pipes);
    var wake: [2]i32 = undefined;
    try std.testing.expect(!failed(linux.pipe2(&wake, .{ .CLOEXEC = true })));
    defer for (wake) |fd| assert(!failed(linux.close(fd)));
    try std.testing.expectEqual(@as(usize, 1), linux.write(wake[1], "!", 1));
    try std.testing.expectEqual(null, in.panel.tick_us);
    const before = now_us();
    const wakes: Wakes = .{ .screen = wake[0], .work = null, .loop_at_us = null };
    const action = next_action(TestEvents, TestInput, &in, wakes);
    try std.testing.expectEqual(@as(?Action, null), action);
    const waited_ms = (now_us() - before) / std.time.us_per_ms;
    try std.testing.expect(waited_ms < wait_ms_max);
    try std.testing.expectEqual(TestEvents.Turn.after_wait, told.points[told.count - 1]);
}

/// A screen of `last` + 1 pages whose taps turn by the part they land in, below the top
/// edge, and whose swipes turn as they go: the reader's way.
const TestPages = struct {
    width: i32,
    last: u32,

    fn turns(p: *TestPages) actions.Turns(error{}) {
        assert(p.width > 0);
        assert(p.last > 0);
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
        assert(page > 0);
        return p.last;
    }
};

/// A scenario's steps on a small screen of `TestPages`, its first step played as `poll` plays
/// it, for a turn from there.
const TestTurns = struct {
    const width = 600;
    const on: Action = .{ .tap = .{ .x = width - 1, .y = touch_zones.top_zone * 2, .us = 0 } };
    const back: Action = .{ .swipe = .{ .direction = -1, .us = 0, .held_us = 0 } };
    const swiped_on: Action = .{ .swipe = .{ .direction = 1, .us = 0, .held_us = 0 } };
    const toolbar: Action = .{ .tap = .{ .x = width - 1, .y = 0, .us = 0 } };
    const last_page = 9;

    script: Script,
    panel: Touch = .{ .touch = -1, .width = width, .height = width, .x_max = 1, .y_max = 1 },
    pages: TestPages = .{ .width = width, .last = last_page },

    fn play(t: *TestTurns) void {
        assert(os.fake_us != null);
        assert(t.panel.script == null);
        t.panel.script = &t.script;
        t.panel.take(.{ .grips = false, .deferred = false, .edge_zones = true });
    }

    /// Plays the next step, a turn `direction`'s way made on page `at`.
    fn turn(t: *TestTurns, direction: i32, at: u32) !PageTurn {
        const action = t.panel.ready().?;
        try std.testing.expectEqual(direction, TestPages.turn_of(&t.pages, action));
        return t.panel.take_turn(error{}, t.pages.turns(), direction, at);
    }
};

/// What a turn from page `at` comes to when `steps` are all made at one moment.
fn test_turn(steps: []const Step, direction: i32, at: u32) !PageTurn {
    assert(steps.len > 0);
    const saved_us = os.fake_us;
    defer os.fake_us = saved_us;
    os.fake_us = 1;
    var t: TestTurns = .{ .script = .{ .steps = steps } };
    t.play();
    return t.turn(direction, at);
}

test "turns waiting are summed up to the first that isn't one" {
    const turned = try test_turn(&.{
        .{ .act = TestTurns.on },
        .{ .act_queued = TestTurns.on },
        .{ .act_queued = TestTurns.swiped_on },
        .{ .act_queued = TestTurns.back },
        .{ .act_queued = TestTurns.on },
        .{ .act_queued = TestTurns.toolbar },
        .{ .act_queued = TestTurns.on },
    }, 1, 4);
    try std.testing.expectEqual(PageTurn{ .to = 7, .past_last = false }, turned);
}

test "a touch aimed at a page turned from is dropped, what no finger made and what follows kept" {
    const saved_us = os.fake_us;
    defer os.fake_us = saved_us;
    os.fake_us = 1;
    const steps = [_]Step{
        .{ .act = TestTurns.on },
        .{ .act_queued = TestTurns.toolbar },
        .{ .act_queued = TestTurns.on },
        .{ .act_queued = .lock },
        .{ .act_queued = TestTurns.toolbar },
    };
    var t: TestTurns = .{ .script = .{ .steps = &steps } };
    t.play();
    try std.testing.expectEqual(PageTurn{ .to = 5, .past_last = false }, try t.turn(1, 4));
    try std.testing.expect(t.panel.stashed == null);
    try std.testing.expectEqual(PageTurn{ .to = 6, .past_last = false }, try t.turn(1, 5));
    try std.testing.expectEqual(Action.lock, t.panel.ready().?);
    try std.testing.expectEqual(TestTurns.toolbar.tap.y, t.panel.ready().?.tap.y);
}

test "a touch behind a turn that led nowhere is played, its page still the one shown" {
    const saved_us = os.fake_us;
    defer os.fake_us = saved_us;
    os.fake_us = 1;
    const steps = [_]Step{
        .{ .act = TestTurns.on },
        .{ .act_queued = TestTurns.on },
        .{ .act_queued = TestTurns.toolbar },
    };
    var t: TestTurns = .{ .script = .{ .steps = &steps } };
    t.play();
    const stuck = try t.turn(1, TestTurns.last_page);
    try std.testing.expectEqual(PageTurn{ .to = null, .past_last = true }, stuck);
    try std.testing.expectEqual(TestTurns.toolbar.tap.y, t.panel.ready().?.tap.y);
}

test "turns run past the last page by their sum, not by the first of them" {
    const on: Step = .{ .act = TestTurns.on };
    const queued_on: Step = .{ .act_queued = TestTurns.on };
    const queued_back: Step = .{ .act_queued = TestTurns.back };
    const last = TestTurns.last_page;
    const two_on = try test_turn(&.{ on, queued_on }, 1, last - 1);
    try std.testing.expectEqual(PageTurn{ .to = last, .past_last = true }, two_on);
    const on_back = try test_turn(&.{ on, queued_back }, 1, last);
    try std.testing.expectEqual(PageTurn{ .to = null, .past_last = false }, on_back);
    const back: Step = .{ .act = TestTurns.back };
    const back_two_on = try test_turn(&.{ back, queued_on, queued_on }, -1, last);
    try std.testing.expectEqual(PageTurn{ .to = null, .past_last = true }, back_two_on);
}

test "turns back past the first page lead to the first" {
    const back: Step = .{ .act_queued = TestTurns.back };
    const turned = try test_turn(&.{ .{ .act = TestTurns.back }, back, back }, -1, 1);
    try std.testing.expectEqual(PageTurn{ .to = 0, .past_last = false }, turned);
}

test "a turn made after a wait isn't summed with the one before it" {
    const later: Step = .{ .act_queued = TestTurns.on };
    const turned = try test_turn(&.{ .{ .act = TestTurns.on }, .{ .wait_ms = 1 }, later }, 1, 3);
    try std.testing.expectEqual(PageTurn{ .to = 4, .past_last = false }, turned);
}
