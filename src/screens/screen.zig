//! Every screen of noface, and the one loop that runs them (`run_root`): how a screen
//! works, and what each thing it declares is for, is in docs/ARCHITECTURE.md, "How a screen
//! works". The test at the end of this file is a screen to copy from.
const std = @import("std");
const assert = std.debug.assert;
/// Which screen opened, which ended and what ended it: noface.log on the device, quiet
/// in the unit tests.
const log = std.log.scoped(.screen);
const app = @import("../app.zig");
const input_mod = @import("../input/input.zig");
const Wakes = input_mod.Wakes;
const Worker = @import("../sys/worker.zig").Worker;
const platform = @import("../platform.zig");
const online = @import("online.zig");
const input_modes = @import("../input/modes.zig");
const os = @import("../sys/os.zig");
const device = @import("../model/device.zig");
const style = @import("../ui/style.zig");

pub const Tap = input_mod.Tap;
pub const Action = input_mod.Action;

/// What to draw: everything (the first time, or after a big change), or only what changes
/// as the screen is used (a field, a list), quicker, leaving a keyboard as it is.
pub const Part = enum { all, changing };

/// What a screen wants after an action.
pub fn Step(comptime Result: type) type {
    return union(enum) {
        /// Nothing changed on screen.
        stay,
        /// Drawn anew by the screen itself, no touch asking, or without what a tap on it put away.
        /// A tap touched before it's shown was meant for what was there before, and is dropped.
        shown,
        /// Draw it again.
        redraw: Part,
        /// Finished, with this result.
        done: Result,
        /// Finished with nothing: cancelled, or tapped outside it.
        close,
        /// Open another screen over it (see `open`); when that one ends, this one's
        /// `on_resume` is called.
        push: Frame,
    };
}

/// What a screen may declare `pub`, as a compile error lists it.
const hooks_said = said: {
    var text: []const u8 = hooks[0];
    for (hooks[1..]) |h| text = text ++ ", " ++ h;
    break :said text;
};

const hooks = [_][]const u8{
    "Result",
    "host",
    "touches",
    "tick_us",
    "takes",
    "leaves_strip",
    "strip_setting",
    "on_strip_tick",
    "on_strip_charger",
    "draw",
    "setting",
    "on_tap",
    "on_tick",
    "on_action",
    "on_resume",
    "on_open",
};

/// The actions that end the screens in front of the one that takes them, each
/// `interrupted`: the device locking, and noface being told to leave.
pub const Takes = struct { lock: bool = false, leave: bool = false };

/// Whether a screen that takes `t` gets `action`, which ends the ones in front of it.
fn takes_it(t: Takes, action: Action) bool {
    return switch (action) {
        .lock => t.lock,
        .computer, .stop => t.leave,
        .tap, .hold, .pull, .drag, .swipe, .page_key, .drag_end, .tick, .charger => false,
        .unlock => false,
    };
}

/// Whether `action` ends the screens in front of the one that takes it.
fn interrupts(action: Action) bool {
    const all = Takes{ .lock = true, .leave = true };
    return takes_it(all, action);
}

/// What a chore done with no touch asking may keep one waiting: as long as the panel's
/// quickest refresh takes, worth saying in the log past that, with which it was.
const slow_chore_us: u64 = @as(u64, quickest_refresh_ms) * std.time.us_per_ms;
const quickest_refresh_ms = device.refreshes(device.target).quickest_ms;

/// How long since `started_us`, in ms, when that's longer than `slow_chore_us`; null
/// for a chore that kept no touch waiting long.
pub fn chore_took_long(started_us: u64) ?u64 {
    const now = os.now_us();
    assert(now >= started_us);
    const took_us = now - started_us;
    if (took_us <= slow_chore_us) return null;
    return took_us / std.time.us_per_ms;
}

/// How soon after a screen is shown it does what can wait for that, as reading the status:
/// done while drawing, it would lose the taps of a reader who saw the screen and went on.
pub const after_shown_us = 1000;

/// What the log says once a wake has been handled and the screen it left is shown, with
/// how long after the wake was read, in ms: a test run's measure of the wake's redraw.
pub const woke_log = "woken, shown in ";

/// The most screens open at once: the library, a book, a card over it, a list from the card, a
/// list from that, the keyboard and the lock screen over them all, with room to spare.
pub const depth_max = 8;

comptime {
    assert(depth_max >= 3);
    assert(interrupts(.lock));
    assert(!interrupts(.unlock));
    assert(!interrupts(.{ .tap = .{ .x = 0, .y = 0, .us = 0 } }));
}

/// An open screen, whatever its type: where it is, where its ending goes, and how
/// it's run. Made by `open`, kept on the stack while the screen is up.
pub const Frame = struct {
    screen: *anyopaque,
    ending: *anyopaque,
    kind: *const Kind,
    /// The touches of the screen it opened over, kept when it opens.
    inherited: ?input_modes.Modes = null,

    /// What `run_root` needs of a screen, for its type.
    const Kind = struct {
        name: []const u8,
        takes: Takes,
        /// Its own touches, or null to keep those of the screen it opens over.
        touches: ?input_modes.Modes,
        /// Null for no ticks.
        tick_us: ?u64,
        /// It draws nothing over the status strip of the screen under it.
        leaves_strip: bool,
        /// Its status strip's ticks, while a screen over it leaves the strip showing;
        /// null for a screen with no strip.
        strip: ?Strip,

        /// It has `on_resume`, so it may open others.
        resumes: bool,
        /// It has `on_open`, called once it's drawn as it opens.
        opens: bool,
        call: *const fn (screen: *anyopaque, ending: *anyopaque, c: Call) anyerror!Turn,
        setting: ?*const fn (screen: *anyopaque) input_modes.Scope,
    };

    /// What `run_root` asks of a screen whose status strip shows under the one in front:
    /// how soon it next wants a tick, a tick, and the charger come or gone.
    const Strip = struct {
        setting: *const fn (screen: *anyopaque) u64,
        tick: *const fn (screen: *anyopaque) anyerror!void,
        charger: *const fn (screen: *anyopaque) void,
    };

    /// What `run_root` asks of a screen: draw it, hand it an action, tell it it has opened
    /// or the one over it ended, or end it, interrupted.
    const Call = union(enum) {
        draw: Part,
        act: Action,
        open,
        @"resume",
        interrupt: Action,
    };

    fn draw(f: *const Frame, part: Part) !void {
        assert(f.kind.name.len > 0);
        const t = try f.kind.call(f.screen, f.ending, .{ .draw = part });
        assert(t == .stay);
    }
};

/// A step with its result kept: what the stack does next.
const Turn = union(enum) { stay, shown, redraw: Part, push: Frame, end };

/// Screen `s`, to open with `.push` (or `run_root`): how it ends is written to
/// `ending`, null until then, for the screen under it to read in its `on_resume`.
pub fn open(s: anytype, ending: *?Ending(@TypeOf(s.*).Result)) Frame {
    const S = @TypeOf(s.*);
    comptime check(S);
    ending.* = null;
    const kind = if (@hasDecl(S, "host")) &HostKinds(S).kind else &Kinds(S).kind;
    assert(kind.name.len > 0);
    assert(ending.* == null);
    return .{ .screen = s, .ending = ending, .kind = kind };
}

/// What runs a screen of type `S` through `Frame`.
fn Kinds(comptime S: type) type {
    const R = S.Result;
    return struct {
        const kind = Frame.Kind{
            .name = short_name(@typeName(S)),
            .takes = if (@hasDecl(S, "takes")) S.takes else .{},
            .touches = if (@hasDecl(S, "touches")) S.touches else null,
            .tick_us = if (@hasDecl(S, "tick_us")) S.tick_us else null,
            .leaves_strip = @hasDecl(S, "leaves_strip"),
            .strip = if (@hasDecl(S, "on_strip_tick")) StripKinds(S).strip else null,

            .resumes = @hasDecl(S, "on_resume"),
            .opens = @hasDecl(S, "on_open"),
            .call = call,
            .setting = if (@hasDecl(S, "setting")) setting else null,
        };

        /// Calls the hook for `c`, and keeps how the screen ended, if it did, where the
        /// screen under it reads it.
        fn call(screen: *anyopaque, ending: *anyopaque, c: Frame.Call) anyerror!Turn {
            const s: *S = @ptrCast(@alignCast(screen));
            const e: *?Ending(R) = @ptrCast(@alignCast(ending));
            assert(e.* == null);
            const step: Step(R) = switch (c) {
                .draw => |part| {
                    try s.draw(part);
                    return .stay;
                },
                .act => |action| try call_act(S, s, action),
                .@"resume" => if (@hasDecl(S, "on_resume")) try s.on_resume() else unreachable,
                .open => if (@hasDecl(S, "on_open")) try s.on_open() else unreachable,
                .interrupt => |action| {
                    return ended_as(R, e, .{ .interrupted = action }, kind.name, c);
                },
            };
            assert(e.* == null);
            switch (step) {
                .stay => return .stay,
                .shown => return .shown,
                .redraw => |p| return .{ .redraw = p },
                .push => |f| {
                    assert(@hasDecl(S, "on_resume"));
                    assert_another(f, screen, &kind);
                    return .{ .push = f };
                },
                .done => |result| return ended_as(R, e, .{ .done = result }, kind.name, c),
                .close => return ended_as(R, e, .closed, kind.name, c),
            }
        }

        fn setting(screen: *anyopaque) input_modes.Scope {
            const s: *S = @ptrCast(@alignCast(screen));
            const scope = s.setting();
            if (scope.locked) assert(kind.takes.lock);
            for ([_]?style.Rect{ scope.grip_exempt, scope.held_zone }) |given| {
                const zone = given orelse continue;
                assert(zone.w > 0);
                assert(zone.h > 0);
            }
            return scope;
        }
    };
}

/// What runs the status strip of a screen of type `S` that has one (`on_strip_tick`)
/// through `Frame.Strip`.
fn StripKinds(comptime S: type) type {
    return struct {
        const strip = Frame.Strip{ .setting = setting, .tick = tick, .charger = charger };

        fn setting(screen: *anyopaque) u64 {
            const s: *S = @ptrCast(@alignCast(screen));
            const tick_us = s.strip_setting();
            assert(tick_us > 0);
            return tick_us;
        }

        fn tick(screen: *anyopaque) anyerror!void {
            const s: *S = @ptrCast(@alignCast(screen));
            return s.on_strip_tick();
        }

        fn charger(screen: *anyopaque) void {
            const s: *S = @ptrCast(@alignCast(screen));
            s.on_strip_charger();
        }
    };
}

/// What runs a host of type `S` (`pub const host = true`) through `Frame`: never in front,
/// it takes no touches, ticks or actions, and shows only what it opens.
fn HostKinds(comptime S: type) type {
    const R = S.Result;
    return struct {
        const kind = Frame.Kind{
            .name = short_name(@typeName(S)),
            .takes = .{},
            .touches = null,
            .tick_us = null,
            .leaves_strip = false,
            .strip = null,

            .resumes = true,
            .opens = true,
            .call = call,
            .setting = null,
        };

        /// Calls the hook for `c`. Drawn once, showing nothing, it opens another or ends at
        /// every step: never left in front, it's handed no action.
        fn call(screen: *anyopaque, ending: *anyopaque, c: Frame.Call) anyerror!Turn {
            const s: *S = @ptrCast(@alignCast(screen));
            const e: *?Ending(R) = @ptrCast(@alignCast(ending));
            assert(e.* == null);
            const step: Step(R) = switch (c) {
                .draw => |part| {
                    assert(part == .all);
                    return .stay;
                },
                .act => unreachable,
                .@"resume" => try s.on_resume(),
                .open => try s.on_open(),
                .interrupt => |action| {
                    return ended_as(R, e, .{ .interrupted = action }, kind.name, c);
                },
            };
            assert(e.* == null);
            switch (step) {
                .stay, .shown, .redraw => unreachable,
                .push => |f| {
                    assert_another(f, screen, &kind);
                    return .{ .push = f };
                },
                .done => |result| return ended_as(R, e, .{ .done = result }, kind.name, c),
                .close => return ended_as(R, e, .closed, kind.name, c),
            }
        }
    };
}

/// Asserts that `f`, opened by the screen at `opener` of kind `kind`, is another: one held in
/// its opener's first field has its address, and is told from it by its kind.
fn assert_another(f: Frame, opener: *const anyopaque, kind: *const Frame.Kind) void {
    assert(f.kind.name.len > 0);
    if (f.screen == opener) assert(f.kind != kind);
}

/// Keeps how screen `name` ended, `how`, where the screen under it reads it, and logs it
/// with `c`, the call it ended on.
fn ended_as(
    comptime R: type,
    e: *?Ending(R),
    how: Ending(R),
    name: []const u8,
    c: Frame.Call,
) Turn {
    assert(e.* == null);
    e.* = how;
    log_ending(name, @tagName(how), c);
    assert(e.* != null);
    return .end;
}

/// Hands `action` to screen `s`'s hook for it, for `Kinds.call`: taps and ticks to
/// their own, the rest to `on_action`, or to nothing when it has no such hook.
fn call_act(comptime S: type, s: *S, action: Action) !Step(S.Result) {
    return switch (action) {
        .tap => |t| s.on_tap(t),
        .tick => if (@hasDecl(S, "on_tick")) s.on_tick() else .stay,
        .hold,
        .pull,
        .drag,
        .swipe,
        .page_key,
        .drag_end,
        .charger,
        .lock,
        .unlock,
        .computer,
        .stop,
        => if (@hasDecl(S, "on_action")) s.on_action(action) else .stay,
    };
}

/// Logs how screen `name` ended, and by what: a tap's place, so a log tells which
/// screen each tap went to.
fn log_ending(name: []const u8, how: []const u8, c: Frame.Call) void {
    assert(name.len > 0);
    assert(how.len > 0);
    const action = switch (c) {
        .act, .interrupt => |action| action,
        .draw, .open, .@"resume" => {
            log.info("screen: {s} {s}", .{ name, how });
            return;
        },
    };
    switch (action) {
        .tap => |t| log.info("screen: {s} {s} by tap {d},{d}", .{ name, how, t.x, t.y }),
        .hold,
        .pull,
        .drag,
        .swipe,
        .page_key,
        .drag_end,
        .tick,
        .charger,
        .lock,
        .unlock,
        .computer,
        .stop,
        => log.info("screen: {s} {s} by {s}", .{ name, how, @tagName(action) }),
    }
}

/// The last part of a type's name: `Stats` of `screens.stats.Stats`, and `Drag` of
/// `drag.Drag(screens.panel.Follow)`.
fn short_name(comptime full: []const u8) []const u8 {
    const plain = comptime full[0 .. std.mem.indexOfScalar(u8, full, '(') orelse full.len];
    const dot = comptime std.mem.lastIndexOfScalar(u8, plain, '.');
    const name = if (dot) |d| plain[d + 1 ..] else plain;
    comptime assert(name.len > 0);
    comptime assert(name.len <= full.len);
    return name;
}

/// Fails the build when `S` isn't a screen as described above.
fn check(comptime S: type) void {
    const name = @typeName(S);
    for (std.meta.declarations(S)) |decl| {
        for (hooks) |h| {
            if (std.mem.eql(u8, decl, h)) break;
        } else @compileError(name ++ ": a screen has no `" ++ decl ++ "` (it may have " ++
            hooks_said ++ "); make a helper private");
    }
    if (@hasDecl(S, "host")) return check_host(S);
    for ([_][]const u8{ "Result", "draw", "on_tap" }) |needed| {
        if (!@hasDecl(S, needed)) {
            @compileError(name ++ ": a screen needs a pub `" ++ needed ++ "`");
        }
    }
    const ticks = @hasDecl(S, "tick_us") or @hasDecl(S, "setting");
    if (ticks != @hasDecl(S, "on_tick")) {
        @compileError(name ++ ": `tick_us` (or `setting`) and `on_tick` go together");
    }
    if (@hasDecl(S, "touches") and @TypeOf(S.touches) != input_modes.Modes) {
        @compileError(name ++ ": `touches` is an input_modes.Modes");
    }
    if (@hasDecl(S, "takes") and @TypeOf(S.takes) != Takes) {
        @compileError(name ++ ": `takes` is a screen.Takes");
    }
    if (@hasDecl(S, "setting") and (@hasDecl(S, "touches") or @hasDecl(S, "tick_us"))) {
        @compileError(name ++ ": `setting` says the touches and the tick itself");
    }
    check_strip(S);
}

/// Fails the build when `S`'s status strip declarations don't go together, or when a screen
/// leaving the strip under it showing has one of its own.
fn check_strip(comptime S: type) void {
    const name = @typeName(S);
    if (@hasDecl(S, "leaves_strip")) {
        if (@TypeOf(S.leaves_strip) != bool or !S.leaves_strip) {
            @compileError(name ++ ": `leaves_strip` is `true`");
        }
    }
    if (@hasDecl(S, "strip_setting") != @hasDecl(S, "on_strip_tick")) {
        @compileError(name ++ ": `strip_setting` and `on_strip_tick` go together");
    }
    if (@hasDecl(S, "on_strip_charger") != @hasDecl(S, "on_strip_tick")) {
        @compileError(name ++ ": `on_strip_charger` and `on_strip_tick` go together");
    }
    if (@hasDecl(S, "leaves_strip") and @hasDecl(S, "on_strip_tick")) {
        @compileError(name ++ ": a screen leaving the strip under it showing has none");
    }
}

/// Fails the build when `S`, a host, isn't one: it opens its first screen as it opens
/// and hears how each ends, and has nothing an action, a tick or a drawing would reach.
fn check_host(comptime S: type) void {
    const name = @typeName(S);
    if (@TypeOf(S.host) != bool or !S.host) @compileError(name ++ ": `host` is `true`");
    for ([_][]const u8{ "Result", "on_open", "on_resume" }) |needed| {
        if (!@hasDecl(S, needed)) {
            @compileError(name ++ ": a host needs a pub `" ++ needed ++ "`");
        }
    }
    const never = [_][]const u8{
        "draw",  "on_tap",       "on_tick",       "on_action",     "tick_us",          "setting",
        "takes", "leaves_strip", "strip_setting", "on_strip_tick", "on_strip_charger",
    };
    for (never) |hook| {
        if (@hasDecl(S, hook)) {
            @compileError(name ++ ": a host, never in front, has no `" ++ hook ++ "`");
        }
    }
}

/// A screen opened over another, kept by the one under it together with how it ended:
/// what a parent holds of each screen it opens, in one place, so the two can't part.
pub fn Child(comptime S: type) type {
    return struct {
        const C = @This();
        screen: S,
        ending: ?Ending(S.Result) = null,

        /// The frame to open it with: its ending is written here.
        pub fn frame(c: *C) Frame {
            const f = open(&c.screen, &c.ending);
            assert(c.ending == null);
            return f;
        }

        /// How it ended: asked only once its parent resumes.
        pub fn ended(c: *const C) Ending(S.Result) {
            return c.ending orelse unreachable;
        }
    };
}

/// How a screen ended.
pub fn Ending(comptime Result: type) type {
    return union(enum) {
        /// Finished, with this result.
        done: Result,
        /// Cancelled, or tapped outside it.
        closed,
        /// The device locked, or noface was told to leave: taken by a screen underneath.
        interrupted: Action,
    };
}

/// The screens open, each over the one before; the last is in front, and takes every
/// action but those a screen under it takes (`Takes`).
const Stack = struct {
    frames: [depth_max]Frame = undefined,
    /// What every screen shares: the sync waiting for Wi-Fi among it, and the downloads
    /// watched, which the stack looks at by itself (`look`).
    a: *app.App,
    input: *platform.Input,
    /// The screen they're drawn on, whose refreshes a screen put up waits for before
    /// it's counted shown (`mark_shown`).
    eink: *platform.Screen,
    /// The work done beside the loop, whose job done ends a wait as the panel's does.
    work: *Worker,
    depth: u32 = 0,
    /// Screens opened and ended, counting on (wrapping).
    changes: u32 = 0,
    /// When the screen in front was put up: a tap touched before then wasn't meant
    /// for it.
    shown_us: u64 = 0,

    /// The most turns settling one action can take: each opens or ends a screen, the last
    /// aside, and a screen ended may have one opened in its place a few times.
    const settle_turns_max = 4 * depth_max;
    /// The most turns ending the screens in front of one taking a lock or a stop: a
    /// screen under one ended may open another, which ends at once, a few times.
    const unwind_turns_max = 4 * depth_max;

    fn top(stack: *const Stack) *const Frame {
        assert(stack.depth > 0);
        assert(stack.depth <= depth_max);
        return &stack.frames[stack.depth - 1];
    }

    /// The input as the screen in front wants it, its ticks its own alone: what the loop
    /// does by itself (`look`) wakes it apart (`next_look_us`).
    fn scope(stack: *const Stack) input_modes.Scope {
        const f = stack.top();
        if (f.kind.setting) |setting| return setting(f.screen);
        assert(f.inherited != null);
        const modes = f.kind.touches orelse f.inherited.?;
        if (f.kind.touches) |own| assert(std.meta.eql(modes, own));
        return .{ .modes = modes, .tick_us = f.kind.tick_us };
    }

    /// The screen whose status strip shows under the one in front, which keeps it up to date
    /// meanwhile: the first that doesn't leave it to the one under. Null when that one has none.
    fn strip_shown(stack: *const Stack) ?*const Frame {
        assert(stack.depth > 0);
        assert(stack.depth <= depth_max);
        if (!stack.top().kind.leaves_strip) return null;
        for (1..stack.depth) |back| {
            const f = &stack.frames[stack.depth - 1 - back];
            if (f.kind.leaves_strip) continue;
            return if (f.kind.strip != null) f else null;
        }
        unreachable;
    }

    /// When the stack next has something of its own to do (`look`), on the monotonic clock: the
    /// soonest of what waits, and of the strip shown under the front. Null for none, or asleep.
    fn next_look_us(stack: *const Stack) ?u64 {
        assert(stack.depth > 0);
        if (stack.input.panel.locked) return null;
        var soonest: ?u64 = stack.a.sync_wait.looks.next_look_us();
        for ([_]?u64{
            stack.a.health_watch.next_look_us(),
            stack.a.restart_look_us,
            stack.a.download_wait.looks.next_look_us(),
        }) |look_at| {
            if (look_at) |at| soonest = @min(at, soonest orelse at);
        }
        const shown = stack.strip_shown() orelse return soonest;
        assert(shown != stack.top());
        const strip_at = os.now_us() + shown.kind.strip.?.setting(shown.screen);
        return @min(strip_at, soonest orelse strip_at);
    }

    /// What the stack does by itself as it falls due (`next_look_us`), never as a tick of the
    /// front's: looks at what waits on Wi-Fi or the device, and a step of reading the strip.
    fn look(stack: *Stack) !void {
        assert(stack.depth > 0);
        if (stack.input.panel.locked) return;
        const sent_before = stack.eink.sent();
        const now = os.now_us();
        if (stack.a.restart_look_us) |at| if (now >= at) online.look_at_restart(stack.a, now);
        look_to_wifi(stack.a, now);
        if (stack.a.health_watch.due(now)) online.look_at_downloads(stack.a, now);
        assert(stack.eink.sent() == sent_before);
        const shown = stack.strip_shown() orelse return;
        try shown.kind.strip.?.tick(shown.screen);
        if (stack.eink.sent() != sent_before) stack.input.tick_drew();
    }

    /// Looks at what waits for Wi-Fi: the downloads held, asked for before a sync that waits
    /// for the same Wi-Fi.
    fn look_to_wifi(a: *app.App, now: u64) void {
        assert(now > 0);
        if (a.download_wait.looks.due(now)) {
            online.look_to_downloads(a, now);
        } else if (a.sync_wait.looks.due(now)) {
            online.look_to_sync(a, now);
        }
    }

    /// Opens `f` in front, and draws it whole.
    fn push(stack: *Stack, f: Frame) !void {
        assert(stack.depth < depth_max);
        assert(f.inherited == null);
        stack.frames[stack.depth] = f;
        stack.frames[stack.depth].inherited = stack.input.modes();
        stack.depth += 1;
        stack.changes +%= 1;
        assert(stack.top().screen == f.screen);
        log.info("screen: {s} opened", .{f.kind.name});
        stack.input.apply(stack.scope(), true);
        if (f.kind.leaves_strip and stack.strip_shown() == null) try stack.clear_band();
        try f.draw(.all);
    }

    /// Clears to white the band along the top that the front leaves showing over a screen with no
    /// strip, and keeps it (`keep_soon`) to be shown in one refresh with the front's own drawing.
    fn clear_band(stack: *Stack) !void {
        assert(stack.top().kind.leaves_strip);
        assert(stack.strip_shown() == null);
        const eink = stack.eink;
        const band = style.status_height;
        assert(band <= eink.height);
        assert(band * eink.stride <= eink.pixels.len);
        @memset(eink.pixels[0 .. band * eink.stride], style.white);
        try eink.keep_soon(0, 0, eink.width, band, .page);
    }

    /// Takes the screen in front off, its ending written already, and gives the one under
    /// it its input back, before that hears how it ended.
    fn pop(stack: *Stack) Frame {
        assert(stack.depth > 0);
        const f = stack.top().*;
        stack.depth -= 1;
        stack.changes +%= 1;
        assert(stack.depth < depth_max);
        if (stack.depth > 0) stack.input.apply(stack.scope(), false);
        return f;
    }

    /// The screen in front is drawn, and its panel refresh waited for, one shown soon
    /// too: taps touched from now on are meant for it, and earlier ones are dropped.
    fn mark_shown(stack: *Stack) !void {
        assert(stack.depth <= depth_max);
        try stack.eink.settle();
        assert(stack.eink.in_flight == null);
        const now = os.now_us();
        assert(now >= stack.shown_us);
        stack.shown_us = now;
    }

    /// Hands `action` to the screen that takes it, those in front of it ended first. When
    /// another screen is in front after it, only taps touched from then on are meant for it.
    fn route(stack: *Stack, action: Action) !void {
        assert(stack.depth > 0);
        const changes_before = stack.changes;
        const handed_us = os.now_us();
        try stack.hand(action);
        assert(stack.depth <= depth_max);
        if (stack.changes != changes_before) try stack.mark_shown();
        if (action != .unlock) return;
        const took_ms = (os.now_us() - handed_us) / std.time.us_per_ms;
        log.info(woke_log ++ "{d} ms", .{took_ms});
    }

    /// `route`'s hand-off: exactly one screen gets the action, those it opens or ends drawn
    /// by its end. The charger is told to the strip shown under the front too.
    fn hand(stack: *Stack, action: Action) !void {
        assert(stack.depth > 0);
        if (interrupts(action)) try stack.unwind(action);
        if (stack.depth == 0) return;
        const f = stack.top().*;
        if (interrupts(action)) assert(takes_it(f.kind.takes, action));
        switch (action) {
            .tap => |t| if (stack.meant_before(t.x, t.y, t.us)) return,
            .hold => |h| if (stack.meant_before(h.x, h.y, h.us)) {
                stack.input.panel.end_drag();
                return;
            },
            .pull,
            .drag,
            .swipe,
            .page_key,
            .drag_end,
            .tick,
            .charger,
            .lock,
            .unlock,
            .computer,
            .stop,
            => {},
        }
        if (action == .charger) {
            if (stack.strip_shown()) |shown| shown.kind.strip.?.charger(shown.screen);
        }
        const sent_before = stack.eink.sent();
        const turn = try f.kind.call(f.screen, f.ending, .{ .act = action });
        const redrawn_whole = action == .tick and turn == .redraw and turn.redraw == .all;
        const redrawn_unasked = turn == .shown or redrawn_whole;
        try stack.settle(turn);
        if (action == .tick and stack.eink.sent() != sent_before) stack.input.tick_drew();
        if (redrawn_unasked) try stack.mark_shown();
    }

    /// Whether a finger that touched (`x`, `y`) at `us` did while another screen was in
    /// front: what it did was meant for that one, which has ended, never for this one.
    fn meant_before(stack: *const Stack, x: i32, y: i32, us: u64) bool {
        assert(stack.depth > 0);
        if (us >= stack.shown_us) return false;
        const early_ms = (stack.shown_us - us) / std.time.us_per_ms;
        const front = stack.top().kind.name;
        assert(front.len > 0);
        log.info("tap {d},{d} dropped: touched {d} ms before {s} was shown", .{
            x, y, early_ms, front,
        });
        return true;
    }

    /// Does what the screen in front asked: and as each screen ends, what the one
    /// under it asks on resuming.
    fn settle(stack: *Stack, first: Turn) !void {
        if (first != .push) assert(stack.depth > 0);
        var t = first;
        for (0..settle_turns_max) |_| {
            switch (t) {
                .stay, .shown => return,
                .redraw => |p| return stack.top().draw(p),
                .push => |f| {
                    try stack.push(f);
                    const opened = stack.top().*;
                    if (!opened.kind.opens) return;
                    t = try opened.kind.call(opened.screen, opened.ending, .open);
                },
                .end => {
                    _ = stack.pop();
                    if (stack.depth == 0) return;
                    t = try stack.resume_top();
                },
            }
        }
        unreachable;
    }

    /// The screen in front again, the one over it ended.
    fn resume_top(stack: *Stack) !Turn {
        assert(stack.depth < depth_max);
        const f = stack.top().*;
        assert(f.kind.resumes);
        return f.kind.call(f.screen, f.ending, .@"resume");
    }

    /// Ends every screen in front of the first that takes `action`, each `interrupted` by
    /// it, the one under each resuming. One that opens then is ended at once, never drawn.
    fn unwind(stack: *Stack, action: Action) !void {
        assert(interrupts(action));
        assert(stack.depth > 0);
        var ended_itself = false;
        for (0..unwind_turns_max) |_| {
            if (!ended_itself and takes_it(stack.top().kind.takes, action)) return;
            const f = stack.pop();
            if (!ended_itself) {
                const t = try f.kind.call(f.screen, f.ending, .{ .interrupt = action });
                assert(t == .end);
            }
            if (stack.depth == 0) {
                assert(ended_itself);
                return;
            }
            ended_itself = false;
            switch (try stack.resume_top()) {
                .stay, .shown => {},
                .redraw => |p| try stack.top().draw(p),
                .push => |opened| {
                    assert(stack.depth < depth_max);
                    stack.frames[stack.depth] = opened;
                    stack.depth += 1;
                    stack.changes +%= 1;
                },
                .end => ended_itself = true,
            }
        }
        unreachable;
    }

    /// However the loop ends: ends every screen still open, as after an error, each letting go of
    /// what it holds, then waits for the last refresh, which would collide with the launcher's.
    fn finish(stack: *Stack) void {
        assert(stack.depth <= depth_max);
        for (0..depth_max) |_| {
            if (stack.depth == 0) break;
            stack.route(.stop) catch |err| {
                log.err("screen: a stop after an error failed too: {s}", .{@errorName(err)});
            };
        }
        if (stack.depth > 0) log.err("screen: {d} screens left open", .{stack.depth});
        stack.eink.settle() catch |err| {
            log.err("screen: the last refresh not finished: {s}", .{@errorName(err)});
        };
    }
};

/// Runs `root` (the library) and everything it opens until it ends: noface's one event loop.
/// Each turn waits once, and hands what happened to one screen, or does what's due by itself.
pub fn run_root(a: *app.App, root: anytype) !Ending(@TypeOf(root.*).Result) {
    const R = @TypeOf(root.*).Result;
    comptime {
        const takes: Takes = @TypeOf(root.*).takes;
        assert(takes.lock);
        assert(takes.leave);
        assert(!@hasDecl(@TypeOf(root.*), "leaves_strip"));
    }
    var ending: ?Ending(R) = null;
    var stack = Stack{ .a = a, .input = a.input, .eink = a.display.screen, .work = a.work };
    defer stack.finish();
    try stack.settle(.{ .push = open(root, &ending) });
    try stack.mark_shown();
    while (stack.depth > 0) {
        try stack.eink.catch_up();
        stack.work.catch_up();
        stack.input.apply(stack.scope(), false);
        const wakes: Wakes = .{
            .screen = stack.eink.wake_fd(),
            .work = stack.work.wake_fd(),
            .loop_at_us = stack.next_look_us(),
        };
        if (stack.input.poll(wakes)) |action| {
            try stack.route(action);
        } else {
            try stack.look();
        }
    }
    assert(stack.depth == 0);
    return ending.?;
}

/// A screen to copy from: a counter that finishes on its third tap. A real one draws
/// in `draw` (see battery.zig, the smallest), and keeps what it shows in its fields.
const Example = struct {
    /// What it ends with when it's done.
    pub const Result = u32;
    /// Optional: how it takes touches.
    pub const touches = input_modes.Modes.sheet;

    taps: u32 = 0,
    /// How often each part was drawn, for the test.
    drawn: [2]u32 = .{ 0, 0 },

    const taps_max = 3;

    /// `.all` the first time and when a step asks; `.changing` for what taps change.
    pub fn draw(e: *Example, part: Part) !void {
        assert(e.taps < taps_max);
        if (e.taps == 0) assert(part == .all);
        e.drawn[@backingInt(part)] += 1;
    }

    /// Every tap comes here; holds, swipes and ticks go to `on_action` and `on_tick`.
    pub fn on_tap(e: *Example, _: Tap) !Step(u32) {
        assert(e.taps < taps_max);
        e.taps += 1;
        assert(e.taps <= taps_max);
        if (e.taps == taps_max) return .{ .done = e.taps };
        return .{ .redraw = .changing };
    }
};

/// The root for the test: it opens an Example over itself at once, and ends with how
/// that one ended, or on a stop.
const ExampleRoot = struct {
    pub const Result = ?Ending(u32);
    pub const takes = Takes{ .lock = true, .leave = true };
    example: Example = .{},
    ending: ?Ending(u32) = null,

    pub fn draw(r: *ExampleRoot, part: Part) !void {
        assert(part == .all);
        assert(r.example.taps == 0);
    }

    pub fn on_open(r: *ExampleRoot) !Step(?Ending(u32)) {
        assert(r.example.taps == 0);
        assert(r.ending == null);
        return .{ .push = open(&r.example, &r.ending) };
    }

    pub fn on_resume(r: *ExampleRoot) !Step(?Ending(u32)) {
        assert(r.ending != null);
        assert(r.example.taps <= Example.taps_max);
        return .{ .done = r.ending };
    }

    pub fn on_tap(r: *ExampleRoot, _: Tap) !Step(?Ending(u32)) {
        assert(r.ending == null);
        unreachable;
    }

    pub fn on_action(r: *ExampleRoot, action: Action) !Step(?Ending(u32)) {
        assert(action == .stop);
        assert(r.ending != null);
        return .{ .done = r.ending };
    }
};

/// The screen the tests' fake input reports.
const test_screen = device.screen(device.target);

/// A tap in the middle of the screen, clear of the thumb zones.
const test_middle: input_mod.Tap = .{
    .x = @intCast(test_screen.width_px / 2),
    .y = @intCast(test_screen.height_px / 2),
    .us = 0,
};

/// What a test runs the loop on: a screen in memory, touches played from a script, which
/// moves the test clock, and an App with nothing to do beside or by itself.
const TestRun = struct {
    script: input_mod.Script,
    input: platform.Input,
    work: Worker,
    eink: platform.Screen,
    a: app.App,

    fn start(run: *TestRun, steps: []const input_mod.Step) !void {
        run.script = .{ .steps = steps };
        run.input = platform.Input.scripted(.{
            .touch = -1,
            .width = test_screen.width_px,
            .height = test_screen.height_px,
            .x_max = test_screen.width_px,
            .y_max = test_screen.height_px,
            .script = &run.script,
        });
        run.work = .{ .runs = .in_turn };
        const allocator = std.testing.allocator;
        run.eink = try .fake(allocator, test_screen.width_px, test_screen.height_px);
        run.a.input = &run.input;
        run.a.work = &run.work;
        run.a.display.screen = &run.eink;
        run.a.sync_wait = .{};
        run.a.health_watch = .{};
        run.a.restart_look_us = null;
    }

    /// Gives back the screen, and the real clock for the tests that follow.
    fn stop(run: *TestRun) void {
        assert(run.eink.in_flight == null);
        std.testing.allocator.free(run.eink.map);
        os.fake_us = null;
    }
};

test "a screen draws whole once, takes taps until done, and gives back its result" {
    const middle: input_mod.Step = .{ .act = .{ .tap = test_middle } };
    var run: TestRun = undefined;
    try run.start(&.{ middle, middle, middle });
    defer run.stop();
    const touches_before = run.input.modes();
    var root = ExampleRoot{};
    const ended = (try run_root(&run.a, &root)).done.?;
    try std.testing.expectEqual(@as(u32, Example.taps_max), ended.done);
    const drawn = root.example.drawn;
    try std.testing.expectEqual(@as(u32, 1), drawn[@backingInt(Part.all)]);
    try std.testing.expectEqual(@as(u32, 2), drawn[@backingInt(Part.changing)]);
    try std.testing.expectEqual(touches_before, run.input.modes());
}

test "noface told to stop interrupts the screen in front, and the root takes the stop" {
    var run: TestRun = undefined;
    const stopped_at_once = [_]input_mod.Step{};
    try run.start(&stopped_at_once);
    defer run.stop();
    var root = ExampleRoot{};
    const ended = (try run_root(&run.a, &root)).done.?;
    try std.testing.expect(ended.interrupted == .stop);
}

/// A screen whose drawing fails, as one does when its memory runs out.
const Failing = struct {
    pub const Result = void;
    pub const touches = input_modes.Modes.sheet;

    pub fn draw(_: *Failing, _: Part) !void {
        return error.OutOfMemory;
    }

    pub fn on_tap(_: *Failing, _: Tap) !Step(void) {
        unreachable;
    }
};

/// A root that opens a Failing screen over itself at once, and lets go of what it
/// holds (as a book does its memory) when noface leaves.
const FailingRoot = struct {
    pub const Result = void;
    pub const takes = Takes{ .lock = true, .leave = true };
    child: Failing = .{},
    child_ending: ?Ending(void) = null,
    released: bool = false,

    pub fn draw(r: *FailingRoot, part: Part) !void {
        assert(part == .all);
        assert(!r.released);
    }

    pub fn on_open(r: *FailingRoot) !Step(void) {
        assert(!r.released);
        return .{ .push = open(&r.child, &r.child_ending) };
    }

    pub fn on_resume(r: *FailingRoot) !Step(void) {
        assert(!r.released);
        assert(r.child_ending.? == .interrupted);
        return .stay;
    }

    pub fn on_tap(r: *FailingRoot, _: Tap) !Step(void) {
        assert(!r.released);
        unreachable;
    }

    pub fn on_action(r: *FailingRoot, action: Action) !Step(void) {
        assert(action == .stop);
        assert(!r.released);
        r.released = true;
        return .{ .done = {} };
    }
};

/// A root that ends as it opens, as a book whose first page fails does.
const EndsAtOnce = struct {
    pub const Result = u32;
    pub const takes = Takes{ .lock = true, .leave = true };
    drawn: bool = false,

    pub fn draw(r: *EndsAtOnce, part: Part) !void {
        assert(part == .all);
        r.drawn = true;
    }

    pub fn on_open(r: *EndsAtOnce) !Step(u32) {
        assert(r.drawn);
        return .{ .done = 7 };
    }

    pub fn on_tap(_: *EndsAtOnce, _: Tap) !Step(u32) {
        unreachable;
    }
};

test "a root that ends as it opens ends the loop, with no touch waited for" {
    var run: TestRun = undefined;
    const no_touch = [_]input_mod.Step{};
    try run.start(&no_touch);
    defer run.stop();
    var root = EndsAtOnce{};
    try std.testing.expectEqual(@as(u32, 7), (try run_root(&run.a, &root)).done);
}

test "an error out of the loop still ends every screen, and waits for a refresh in flight" {
    var run: TestRun = undefined;
    const no_touch = [_]input_mod.Step{};
    try run.start(&no_touch);
    defer run.stop();
    var root = FailingRoot{};
    try run.eink.show(.page);
    try std.testing.expect(run.eink.in_flight != null);
    try std.testing.expectError(error.OutOfMemory, run_root(&run.a, &root));
    try std.testing.expectEqual(@as(?u32, null), run.eink.in_flight);
    try std.testing.expect(root.child_ending.? == .interrupted);
    try std.testing.expect(root.released);
}

/// A screen that leaves the strip under it showing, ended by a tap, which counts the
/// charger events it's handed: none should come to it while a strip shows under it.
const LeavesStrip = struct {
    pub const Result = void;
    pub const touches = input_modes.Modes.sheet;
    pub const leaves_strip = true;
    chargers: u32 = 0,

    pub fn draw(_: *LeavesStrip, _: Part) !void {}

    pub fn on_tap(_: *LeavesStrip, _: Tap) !Step(void) {
        return .{ .done = {} };
    }

    pub fn on_action(s: *LeavesStrip, action: Action) !Step(void) {
        if (action == .charger) s.chargers += 1;
        return .stay;
    }
};

/// A screen over the strip, covering it, which counts the charger events it's handed.
const CoversStrip = struct {
    pub const Result = void;
    pub const touches = input_modes.Modes.sheet;
    chargers: u32 = 0,

    pub fn draw(_: *CoversStrip, _: Part) !void {}

    pub fn on_tap(_: *CoversStrip, _: Tap) !Step(void) {
        return .{ .done = {} };
    }

    pub fn on_action(s: *CoversStrip, action: Action) !Step(void) {
        if (action == .charger) s.chargers += 1;
        return .stay;
    }
};

/// A root with a status strip, opening `Over` over itself at once, which counts the
/// charger events its strip hears.
fn StripRoot(comptime Over: type) type {
    return struct {
        pub const Result = void;
        pub const takes = Takes{ .lock = true, .leave = true };
        child: Over = .{},
        child_ending: ?Ending(void) = null,
        chargers: u32 = 0,
        strip_ticks: u32 = 0,

        pub fn draw(_: *@This(), _: Part) !void {}

        pub fn on_open(r: *@This()) !Step(void) {
            return .{ .push = open(&r.child, &r.child_ending) };
        }

        pub fn on_resume(r: *@This()) !Step(void) {
            assert(r.child_ending != null);
            return .{ .done = {} };
        }

        pub fn on_tap(_: *@This(), _: Tap) !Step(void) {
            unreachable;
        }

        pub fn on_action(_: *@This(), action: Action) !Step(void) {
            assert(action == .stop);
            return .{ .done = {} };
        }

        pub fn strip_setting(_: *const @This()) u64 {
            return after_shown_us;
        }

        pub fn on_strip_tick(r: *@This()) !void {
            r.strip_ticks += 1;
        }

        pub fn on_strip_charger(r: *@This()) void {
            r.chargers += 1;
        }
    };
}

/// Runs `root`, a `StripRoot`, `steps` played to the last.
fn run_strip(root: anytype, steps: []const input_mod.Step) !void {
    assert(steps.len > 0);
    var run: TestRun = undefined;
    try run.start(steps);
    defer run.stop();
    _ = try run_root(&run.a, root);
    assert(run.script.at == steps.len);
}

/// A screen leaving the strip under it showing, which counts its own ticks and holds
/// each to the time it asked for.
const TicksOverStrip = struct {
    pub const Result = void;
    pub const touches = input_modes.Modes.sheet;
    pub const leaves_strip = true;
    pub const tick_us: u64 = 10 * after_shown_us;
    ticks: u32 = 0,
    /// When it was last ticked, or drawn.
    ticked_us: ?u64 = null,

    pub fn draw(t: *TicksOverStrip, _: Part) !void {
        assert(t.ticked_us == null);
        t.ticked_us = os.now_us();
    }

    pub fn on_tap(_: *TicksOverStrip, _: Tap) !Step(void) {
        return .{ .done = {} };
    }

    pub fn on_tick(t: *TicksOverStrip) !Step(void) {
        try std.testing.expectEqual(tick_us, os.now_us() - t.ticked_us.?);
        t.ticked_us = os.now_us();
        t.ticks += 1;
        return .stay;
    }
};

test "a screen is ticked only as often as it asked, however often the strip under it is" {
    os.fake_us = std.time.us_per_s;
    const ticks = 5;
    const strip_goes_first_us = after_shown_us;
    const wait_us = ticks * TicksOverStrip.tick_us + strip_goes_first_us;
    const wait_ms = wait_us / std.time.us_per_ms;
    var root = StripRoot(TicksOverStrip){};
    try run_strip(&root, &.{ .{ .wait_ms = wait_ms }, .{ .act = .{ .tap = test_middle } } });
    try std.testing.expectEqual(@as(u32, ticks), root.child.ticks);
    try std.testing.expect(root.strip_ticks > root.child.ticks);
}

test "the charger come or gone is told to the strip a screen leaves showing, and to it" {
    var root = StripRoot(LeavesStrip){};
    try run_strip(&root, &.{ .{ .act = .charger }, .{ .act = .{ .tap = test_middle } } });
    try std.testing.expectEqual(@as(u32, 1), root.chargers);
    try std.testing.expectEqual(@as(u32, 1), root.child.chargers);
    try std.testing.expect(root.child_ending.? == .done);
}

test "the charger come or gone is the front's alone when it covers the strip under it" {
    var root = StripRoot(CoversStrip){};
    try run_strip(&root, &.{ .{ .act = .charger }, .{ .act = .{ .tap = test_middle } } });
    try std.testing.expectEqual(@as(u32, 0), root.chargers);
    try std.testing.expectEqual(@as(u32, 1), root.child.chargers);
}

/// A screen that leaves the strip showing, as the PIN pad does, ended by a tap: it shows
/// the screen under the band by the page's refresh as it opens.
const ShowsBelowStrip = struct {
    pub const Result = void;
    pub const touches = input_modes.Modes.sheet;
    pub const leaves_strip = true;
    /// Set before the run.
    eink: ?*platform.Screen = null,

    pub fn draw(s: *ShowsBelowStrip, part: Part) !void {
        assert(part == .all);
        const eink = s.eink.?;
        const top = style.status_height;
        try eink.show_soon(0, top, eink.width, eink.height - top, .page);
    }

    pub fn on_tap(s: *ShowsBelowStrip, _: Tap) !Step(void) {
        assert(s.eink != null);
        assert(s.eink.?.in_flight == null);
        return .{ .done = {} };
    }
};

/// A root with no status strip, opening `Over`, a screen that leaves the strip showing,
/// over itself at once, as a hidden book opens its PIN.
fn BareRoot(comptime Over: type) type {
    comptime assert(@hasDecl(Over, "leaves_strip"));
    comptime assert(!@hasDecl(Over, "on_strip_tick"));
    return struct {
        pub const Result = void;
        pub const takes = Takes{ .lock = true, .leave = true };
        child: Over = .{},
        child_ending: ?Ending(void) = null,

        pub fn draw(r: *@This(), part: Part) !void {
            assert(part == .all);
            assert(r.child_ending == null);
        }

        pub fn on_open(r: *@This()) !Step(void) {
            assert(r.child_ending == null);
            return .{ .push = open(&r.child, &r.child_ending) };
        }

        pub fn on_resume(r: *@This()) !Step(void) {
            assert(r.child_ending != null);
            assert(r.child_ending.? != .closed);
            return .{ .done = {} };
        }

        pub fn on_tap(_: *@This(), _: Tap) !Step(void) {
            unreachable;
        }

        pub fn on_action(r: *@This(), action: Action) !Step(void) {
            assert(action == .stop);
            assert(r.child_ending != null);
            return .{ .done = {} };
        }
    };
}

/// What a run left: the band along the top black still, or cleared to white, and how
/// many updates it sent.
const BandRun = struct { band: enum { black, white }, updates: u32 };

/// Runs `root` on a screen first drawn all black, as a lock's cover leaves it, with a tap
/// in its middle.
fn band_after_run(root: anytype) !BandRun {
    const middle: input_mod.Step = .{ .act = .{ .tap = test_middle } };
    var run: TestRun = undefined;
    try run.start(&.{middle});
    defer run.stop();
    const eink = &run.eink;
    if (@hasField(@TypeOf(root.child), "eink")) root.child.eink = eink;
    const black = 0;
    @memset(eink.pixels, black);
    assert(eink.updates == 0);
    _ = try run_root(&run.a, root);
    const band = eink.pixels[0 .. style.status_height * eink.stride];
    const below_band = eink.pixels[band.len];
    try std.testing.expectEqual(@as(u8, black), below_band);
    const updates = eink.updates;
    if (std.mem.allEqual(u8, band, style.white)) return .{ .band = .white, .updates = updates };
    try std.testing.expect(std.mem.allEqual(u8, band, black));
    return .{ .band = .black, .updates = updates };
}

const band_cleared: BandRun = .{ .band = .white, .updates = 1 };

test "the band a screen leaves over one without a strip is cleared by the screen's refresh" {
    var bare = BareRoot(ShowsBelowStrip){};
    try std.testing.expectEqual(band_cleared, try band_after_run(&bare));
}

test "the band is cleared by a refresh of its own under a screen that shows nothing" {
    var bare = BareRoot(LeavesStrip){};
    try std.testing.expectEqual(band_cleared, try band_after_run(&bare));
}

test "the band a screen leaves over a strip is the strip's, and left as it is" {
    var with_strip = StripRoot(LeavesStrip){};
    const untouched: BandRun = .{ .band = .black, .updates = 0 };
    try std.testing.expectEqual(untouched, try band_after_run(&with_strip));
}

/// A root whose tick sends a refresh and says `said`, as the library's page drawn again
/// on a tick does, counting the taps it's handed.
const DrawsOnTick = struct {
    pub const Result = void;
    pub const takes = Takes{ .lock = true, .leave = true };
    pub const touches = input_modes.Modes.sheet;
    pub const tick_us: u64 = after_shown_us;
    eink: *platform.Screen,
    said: Step(void),
    taps: u32 = 0,

    pub fn draw(_: *DrawsOnTick, _: Part) !void {}

    pub fn on_tap(r: *DrawsOnTick, _: Tap) !Step(void) {
        r.taps += 1;
        return .stay;
    }

    pub fn on_tick(r: *DrawsOnTick) !Step(void) {
        try r.eink.show(.page);
        return r.said;
    }

    pub fn on_action(_: *DrawsOnTick, action: Action) !Step(void) {
        assert(action == .stop);
        return .{ .done = {} };
    }
};

/// How many taps reach a root whose tick draws and says `said`: one tap, touched as
/// the tick came, before its refresh was done.
fn taps_after_tick(said: Step(void)) !u32 {
    const touched: input_mod.Step = .{ .act_queued = .{ .tap = test_middle } };
    var run: TestRun = undefined;
    try run.start(&.{ .{ .act = .tick }, touched });
    defer run.stop();
    run.eink.memory_refresh_us = after_shown_us;
    var root = DrawsOnTick{ .eink = &run.eink, .said = said };
    _ = try run_root(&run.a, &root);
    const ticks_own = 1;
    assert(run.eink.updates == ticks_own);
    assert(root.taps <= 1);
    return root.taps;
}

test "a tap touched while a tick drew the screen anew is dropped, as the screen moved" {
    try std.testing.expectEqual(@as(u32, 0), try taps_after_tick(.shown));
}

test "a tap touched while a tick drew nothing that taps land on is the screen's" {
    try std.testing.expectEqual(@as(u32, 1), try taps_after_tick(.stay));
}
