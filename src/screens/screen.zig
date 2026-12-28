//! Every screen of noface, and the one loop that runs them. The library is at the
//! root of a stack of screens; a book opens over it, and a card, a sheet, a list, the
//! keyboard, the lock screen or a finger being followed opens over either. The one in
//! front gets every action, but for a lock or a stop, which ends the screens in front
//! of the first that takes it (`takes`). Each action goes to exactly one screen.
//!
//!     var go_to = goto.make(...);                         // Kept in the screen under it
//!     return .{ .push = screen.open(&go_to, &ending) };   // Opens it over that one
//!     ...
//!     pub fn on_resume(s) ... // It ended: `ending` says how (done, closed, interrupted)
//!
//! A screen is a struct that says what makes it different, and nothing else (its
//! functions `pub`, as they're called from here):
//!
//!   - `pub const Result = T;` what it gives back when it's done (`void` for none).
//!   - `pub const touches: input_modes.Modes = ...;` how it takes touches, usually
//!     `input_modes.Modes.sheet` (input/modes.zig). Optional: without it, touches
//!     stay as they were.
//!   - `pub const tick_us: u64 = ...;` a tick this often, for a screen that changes on
//!     its own. Optional: without it, no ticks.
//!   - `pub fn setting(s) input_modes.Scope` in place of both, for a screen whose touches or
//!     tick change as it's used (the library, a book, the lock screen).
//!   - `pub const takes: Takes = ...;` the lock, or leaving, for a screen that handles
//!     them itself rather than ending (the library, a book, the lock screen).
//!   - `fn draw(s, part: Part) !void` draws it: all of it, or what changes as it's used.
//!   - `fn on_tap(s, Tap) !Step(Result)` what a tap does.
//!   - `fn on_tick(s) !Step(Result)` what a tick does, if it asks for ticks.
//!   - `fn on_action(s, Action) !Step(Result)` holds, swipes and drags, if it cares.
//!   - `fn on_open(s) !Step(Result)` called once it's drawn as it opens, for a screen
//!     that only leads to others (a book's actions, setting a series): it opens its
//!     first at once.
//!   - `fn on_resume(s) !Step(Result)` the screen it opened over itself has ended.
//!   - `pub const leaves_strip = true;` for a screen that draws nothing over the status
//!     strip along the top (style.status_height) of the screen under it, so that
//!     one's strip shows still (the library's search, its stats). Over a screen with
//!     no strip (a hidden book's page under its PIN), the band is cleared to white as
//!     it opens, and shown by the same refresh as the front's own drawing (the page's
//!     kind, joined into its area), so nothing of what was there before stays.
//!   - `pub fn strip_setting(s) u64`, `fn on_strip_tick(s) !void` and
//!     `fn on_strip_charger(s) void`, for a screen with a strip a screen over it may
//!     leave showing (the library): how soon its strip next wants a tick, a tick for
//!     it, which does its step if one is due, and the charger come or gone, which its
//!     strip shows. While the screen in front leaves the strip showing, it goes on so.
//!   - `pub const host = true;` for a screen that only leads to others (a book's
//!     actions, setting a series): never in front, as its `on_open` and its
//!     `on_resume` each open another or end it, so it has neither `draw` nor `on_tap`,
//!     nor any other hook an action or a tick would reach.
//!
//! Anything else `pub` on it, or a name spelled wrong (`onTik`), doesn't compile, nor
//! does a tick without `on_tick`: a screen can't quietly miss what it meant to handle.
//! Helpers of its own stay private. The test at the end of this file is a screen to
//! copy from.
//!
//! A screen is drawn whole as it opens, and then as each step asks. When the device
//! locks or noface is told to leave, the screens in front of the one that takes it end
//! `interrupted`, each one under them resuming in turn (to put back what a card
//! covered, say), and the one that takes it gets the action. Touches and the tick are
//! the screen in front's, set before each wait: a tick comes to it only as it asked. What
//! the loop does by itself, reading a status strip the front leaves showing
//! (`leaves_strip`), looking at Wi-Fi for a sync waiting on it and at the downloads it
//! brings, has times of its own and is never a tick of the front's (`Stack.look`). The
//! charger is heard by the strip and by the front, as both may show it.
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

/// What to draw: everything (the first time, or after a big change), or only what
/// changes as the screen is used (a field, a list, a number), quicker and without
/// redrawing what stays, like a keyboard.
pub const Part = enum { all, changing };

/// What a screen wants after an action.
pub fn Step(comptime Result: type) type {
    return union(enum) {
        stay, // Nothing changed on screen
        /// Drawn anew by the screen itself, no touch asking (its list read again on a
        /// tick), or without what a tap on it put away: what taps land on may have moved,
        /// so a tap touched before it's shown was meant for what it showed before, and is
        /// dropped (`Stack.mark_shown`).
        shown,
        redraw: Part, // Draw it again
        done: Result, // Finished, with this result
        close, // Finished with nothing: cancelled, or tapped outside it
        /// Open another screen over it (see `open`); when that one ends, this one's
        /// `on_resume` is called.
        push: Frame,
    };
}

/// What a screen may declare `pub`.
/// The hooks, as a compile error lists them: from `hooks`, so never out of date.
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

/// The actions that end the screens in front of the one that takes them: the device
/// locking, and noface being told to leave. Only a screen that says so (`takes`) gets
/// them; every one in front of it is ended first, `interrupted` by the action.
pub const Takes = struct { lock: bool = false, leave: bool = false };

/// Whether a screen that takes `t` gets `action`, which ends the ones in front of it.
fn takes_it(t: Takes, action: Action) bool {
    return switch (action) {
        .lock => t.lock,
        .computer, .stop => t.leave,
        // Touches, ticks and waking go to the screen in front, whichever it is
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
    assert(now >= started_us); // The monotonic clock
    const took_us = now - started_us;
    if (took_us <= slow_chore_us) return null;
    return took_us / std.time.us_per_ms;
}

/// How soon after a screen is shown it does what can wait for it to be: reading the
/// status, writing out the book list. At once, once it's shown: a screen counts as shown
/// once it's drawn, and a tap touched before that is dropped, so doing it while drawing
/// would lose the taps of a reader who saw the screen and went on.
pub const after_shown_us = 1000;

/// What the log says once a wake has been handled and the screen it left is shown, with
/// how long after the wake was read, in ms: a test run's measure of the wake's redraw.
pub const woke_log = "woken, shown in ";

/// The most screens open at once, each over the one before: the library, a book, a
/// card over it, a list from the card, a list from that, the keyboard, and the lock
/// screen over them all, with room to spare.
pub const depth_max = 8;

comptime {
    // The library and a book, at least, with something over them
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
        tick_us: ?u64, // Null: no ticks
        /// It draws nothing over the status strip of the screen under it.
        leaves_strip: bool,
        /// Its status strip's ticks, while a screen over it leaves the strip showing;
        /// null for a screen with no strip.
        strip: ?Strip,

        resumes: bool, // It has `on_resume`, so it may open others
        opens: bool, // It has `on_open`, called once it's drawn as it opens
        call: *const fn (screen: *anyopaque, ending: *anyopaque, c: Call) anyerror!Turn,
        setting: ?*const fn (screen: *anyopaque) input_modes.Scope,
    };

    /// What `run_root` asks of a screen whose status strip shows under the one in
    /// front: how soon its strip next wants a tick, a tick for it, which does its step
    /// if one is due, and the charger come or gone.
    const Strip = struct {
        setting: *const fn (screen: *anyopaque) u64,
        tick: *const fn (screen: *anyopaque) anyerror!void,
        charger: *const fn (screen: *anyopaque) void,
    };

    /// What `run_root` asks of a screen: draw it, hand it an action, tell it it has
    /// opened or the one over it ended, or end it, interrupted by a lock or a stop it
    /// doesn't take.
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
        // Drawing changes nothing but the screen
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
    // A host, never in front, is run by its own: nothing of a screen in front reaches it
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
            // A screen still up hasn't ended, and ends once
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
            assert(e.* == null); // Its hooks never write how it ended: `ended_as` does
            switch (step) {
                .stay => return .stay,
                .shown => return .shown,
                .redraw => |p| return .{ .redraw = p },
                .push => |f| {
                    // Only a screen that hears how the one it opens ends may open one
                    assert(@hasDecl(S, "on_resume"));
                    // Another, over it: one it holds may sit at its start, its address
                    // its own, and is another by its kind
                    if (f.screen == screen) assert(f.kind != &kind);
                    return .{ .push = f };
                },
                .done => |result| return ended_as(R, e, .{ .done = result }, kind.name, c),
                .close => return ended_as(R, e, .closed, kind.name, c),
            }
        }

        fn setting(screen: *anyopaque) input_modes.Scope {
            const s: *S = @ptrCast(@alignCast(screen));
            const scope = s.setting();
            // Only the lock screen is up while the device sleeps, and it takes the lock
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
            assert(tick_us > 0); // A tick, when there is one, takes time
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

/// What runs a host of type `S` (`pub const host = true`) through `Frame`: never in
/// front, it takes no touches, ticks or actions, and shows nothing of its own, only what
/// it opens.
fn HostKinds(comptime S: type) type {
    const R = S.Result;
    return struct {
        const kind = Frame.Kind{
            .name = short_name(@typeName(S)),
            .takes = .{},
            .touches = null, // Those of the screen it opens over, for the moment it's up
            .tick_us = null,
            .leaves_strip = false, // Showing nothing, never in front
            .strip = null,

            .resumes = true,
            .opens = true,
            .call = call,
            .setting = null,
        };

        /// Calls the hook for `c`: it opens another or ends at every step, so it's never
        /// left in front.
        fn call(screen: *anyopaque, ending: *anyopaque, c: Frame.Call) anyerror!Turn {
            const s: *S = @ptrCast(@alignCast(screen));
            const e: *?Ending(R) = @ptrCast(@alignCast(ending));
            // A screen still up hasn't ended, and ends once
            assert(e.* == null);
            const step: Step(R) = switch (c) {
                // "Drawn" once, whole, as it opens, showing nothing: what it opens shows
                .draw => |part| {
                    assert(part == .all);
                    return .stay;
                },
                .act => unreachable, // Never in front, so no action reaches it
                .@"resume" => try s.on_resume(),
                .open => try s.on_open(),
                .interrupt => |action| {
                    return ended_as(R, e, .{ .interrupted = action }, kind.name, c);
                },
            };
            assert(e.* == null); // Its hooks never write how it ended: `ended_as` does
            switch (step) {
                .stay, .shown, .redraw => unreachable, // It would be left in front
                .push => |f| {
                    // Another, over it: one it holds may sit at its start, its address
                    // its own, and is another by its kind
                    if (f.screen == screen) assert(f.kind != &kind);
                    return .{ .push = f };
                },
                .done => |result| return ended_as(R, e, .{ .done = result }, kind.name, c),
                .close => return ended_as(R, e, .closed, kind.name, c),
            }
        }
    };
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
    assert(e.* == null); // Ends once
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
    // Ticks come every `tick_us`, or as `setting` says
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
    // A screen that sets its input itself says it all there
    if (@hasDecl(S, "setting") and (@hasDecl(S, "touches") or @hasDecl(S, "tick_us"))) {
        @compileError(name ++ ": `setting` says the touches and the tick itself");
    }
    check_strip(S);
}

/// Fails the build when `S`'s status strip declarations aren't as described above: a
/// strip's ticks come every `strip_setting`, to `on_strip_tick`, and the charger to
/// `on_strip_charger`; and a screen leaving the strip under it showing has none of its
/// own.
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

        /// How it ended, once it has.
        pub fn ended(c: *const C) Ending(S.Result) {
            return c.ending orelse unreachable; // Only asked once its parent resumes
        }
    };
}

/// How a screen ended.
pub fn Ending(comptime Result: type) type {
    return union(enum) {
        done: Result, // Finished, with this result
        closed, // Cancelled, or tapped outside it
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
    changes: u32 = 0, // Screens opened and ended, counting on (wrapping)
    /// When the screen in front was put up: a tap touched before then wasn't meant
    /// for it.
    shown_us: u64 = 0,

    /// The most turns settling one action can take: each opens or ends a screen, but
    /// for the last, and a screen ended may have one opened in its place a few times.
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
        // Without touches of its own, a screen keeps those it opened over, kept as it
        // opened
        assert(f.inherited != null);
        const modes = f.kind.touches orelse f.inherited.?;
        if (f.kind.touches) |own| assert(std.meta.eql(modes, own));
        return .{ .modes = modes, .tick_us = f.kind.tick_us };
    }

    /// The screen whose status strip shows under the one in front, which keeps it up to
    /// date meanwhile: the first under the front that doesn't leave the strip under it
    /// showing, when the front and every screen between do (`leaves_strip`), and it has
    /// a strip (`Kind.strip`). Null when the front covers the strip, or the screen
    /// showing there has none.
    fn strip_shown(stack: *const Stack) ?*const Frame {
        assert(stack.depth > 0);
        assert(stack.depth <= depth_max);
        if (!stack.top().kind.leaves_strip) return null;
        for (1..stack.depth) |back| {
            const f = &stack.frames[stack.depth - 1 - back];
            if (f.kind.leaves_strip) continue;
            return if (f.kind.strip != null) f else null;
        }
        unreachable; // The root leaves nothing showing, with nothing under it (`run_root`)
    }

    /// When the stack next has something of its own to do (`look`), on the monotonic
    /// clock: the sync, or the downloads, waiting for Wi-Fi, the downloads watched or the
    /// sync services being restarted looked at, or the strip shown under the front
    /// (`strip_shown`) read, the soonest; null for none.
    fn next_look_us(stack: *const Stack) ?u64 {
        assert(stack.depth > 0);
        // Asleep: no looks, the device's wake wanting the sync again (screens/lock.zig)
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
        assert(shown != stack.top()); // Under the front, never it
        const strip_at = os.now_us() + shown.kind.strip.?.setting(shown.screen);
        return @min(strip_at, soonest orelse strip_at);
    }

    /// What the stack does by itself while the loop has nothing to hand on, as it falls
    /// due (`next_look_us`): Wi-Fi looked at for the downloads and the sync waiting on it
    /// (screens/online.zig `look_to_downloads`, `look_to_sync`), what the device says of the
    /// downloads watched (`look_at_downloads`), its services being restarted
    /// (`look_at_restart`), and a step of reading the strip shown under the front.
    /// Never a tick of the front's, which hears nothing of it.
    fn look(stack: *Stack) !void {
        assert(stack.depth > 0);
        if (stack.input.panel.locked) return; // Asleep: see `next_look_us`
        const sent_before = stack.eink.sent();
        const now = os.now_us();
        if (stack.a.restart_look_us) |at| if (now >= at) online.look_at_restart(stack.a, now);
        // The downloads first, normally all asked before a sync that waits for the same
        // Wi-Fi: it can go first if that connects between a look at one and at the other
        if (stack.a.download_wait.looks.due(now)) {
            online.look_to_downloads(stack.a, now);
        } else if (stack.a.sync_wait.looks.due(now)) online.look_to_sync(stack.a, now);
        if (stack.a.health_watch.due(now)) online.look_at_downloads(stack.a, now);
        assert(stack.eink.sent() == sent_before); // None is a screen's: nothing drawn
        const shown = stack.strip_shown() orelse return;
        try shown.kind.strip.?.tick(shown.screen);
        // Shown with no touch asking: a refresh a test run waits on as on a touch's
        if (stack.eink.sent() != sent_before) stack.input.tick_drew();
    }

    /// Opens `f` in front, and draws it whole.
    fn push(stack: *Stack, f: Frame) !void {
        assert(stack.depth < depth_max);
        assert(f.inherited == null);
        stack.frames[stack.depth] = f;
        stack.frames[stack.depth].inherited = stack.input.modes(); // Those it opens over
        stack.depth += 1;
        stack.changes +%= 1;
        assert(stack.top().screen == f.screen);
        log.info("screen: {s} opened", .{f.kind.name});
        stack.input.apply(stack.scope(), true);
        if (f.kind.leaves_strip and stack.strip_shown() == null) try stack.clear_band();
        try f.draw(.all);
    }

    /// The band along the top that the screen in front leaves showing (`leaves_strip`),
    /// over a screen that shows no strip there: cleared to white, so nothing stale (a
    /// lock's cover, a hidden book's page) is left in it, and kept to show soon without
    /// being sent (`keep_soon`): the front's drawing, shown soon by the page's refresh
    /// as it opens, is joined with it into one area and one refresh. A front that shows
    /// none of that kind has it sent alone as the stack counts the front shown
    /// (`mark_shown`'s settle), before any tap counts.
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

    /// Takes the screen in front off, its ending written already.
    fn pop(stack: *Stack) Frame {
        assert(stack.depth > 0);
        const f = stack.top().*;
        stack.depth -= 1;
        stack.changes +%= 1;
        assert(stack.depth < depth_max);
        // The one under it takes input as it did, before it hears how this one ended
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
        assert(now >= stack.shown_us); // The monotonic clock
        stack.shown_us = now;
    }

    /// Hands `action` to the screen that takes it: the one in front, or for a lock or a
    /// stop the first under it that takes those, the ones in front of it ended first.
    fn route(stack: *Stack, action: Action) !void {
        assert(stack.depth > 0);
        const changes_before = stack.changes;
        const handed_us = os.now_us();
        try stack.hand(action);
        assert(stack.depth <= depth_max);
        // Another screen is in front, drawn: from now on taps are meant for it. A
        // failed hand-off leaves the loop, so nothing more is meant for any
        if (stack.changes != changes_before) try stack.mark_shown();
        if (action != .unlock) return;
        const took_ms = (os.now_us() - handed_us) / std.time.us_per_ms;
        log.info(woke_log ++ "{d} ms", .{took_ms});
    }

    /// `route`'s hand-off, the screens it opens or ends drawn by its end.
    fn hand(stack: *Stack, action: Action) !void {
        assert(stack.depth > 0);
        if (interrupts(action)) try stack.unwind(action);
        if (stack.depth == 0) return; // The root ended as the screens over it did
        const f = stack.top().*;
        if (interrupts(action)) assert(takes_it(f.kind.takes, action));
        switch (action) {
            .tap => |t| if (stack.meant_before(t.x, t.y, t.us)) return,
            .hold => |h| if (stack.meant_before(h.x, h.y, h.us)) {
                stack.input.panel.end_drag(); // Nor followed after
                return;
            },
            // Only a tap or a hold can have been meant for a screen that has since ended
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
        // The charger come or gone is told to the strip shown under the front, which
        // shows it, and is the front's still, which may show it too (a battery's bubble)
        if (action == .charger) {
            if (stack.strip_shown()) |shown| shown.kind.strip.?.charger(shown.screen);
        }
        // Exactly one screen gets it: the one in front, and only once
        const sent_before = stack.eink.sent();
        const turn = try f.kind.call(f.screen, f.ending, .{ .act = action });
        // Drawn anew, no touch asking (a list read again, say), or without what a tap put
        // away, by the screen itself or whole on a tick: a tap touched before was meant for
        // the screen as it was, whose places may have moved
        const redrawn_whole = action == .tick and turn == .redraw and turn.redraw == .all;
        const redrawn_unasked = turn == .shown or redrawn_whole;
        try stack.settle(turn);
        // Whatever a tick showed, by the screen itself or by the stack, is a refresh a
        // test run waits on as on a touch's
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
        // A screen asked, but for the root as it opens, with none under it
        if (first != .push) assert(stack.depth > 0);
        var t = first;
        for (0..settle_turns_max) |_| {
            switch (t) {
                .stay, .shown => return, // Shown already: `hand` counts it shown
                .redraw => |p| return stack.top().draw(p),
                .push => |f| {
                    try stack.push(f);
                    const opened = stack.top().*;
                    if (!opened.kind.opens) return;
                    // A screen that only leads to others opens its first at once
                    t = try opened.kind.call(opened.screen, opened.ending, .open);
                },
                .end => {
                    _ = stack.pop();
                    if (stack.depth == 0) return; // The root ended: noface is leaving
                    t = try stack.resume_top();
                },
            }
        }
        unreachable; // See `settle_turns_max`: every turn but the last opens or ends one
    }

    /// The screen in front again, the one over it ended.
    fn resume_top(stack: *Stack) !Turn {
        // One was just taken off over it
        assert(stack.depth < depth_max);
        const f = stack.top().*;
        // Only a screen that reads how the ones it opens end opens any
        assert(f.kind.resumes);
        return f.kind.call(f.screen, f.ending, .@"resume");
    }

    /// Ends every screen in front of the first that takes `action`, each `interrupted`
    /// by it, and lets the one under each do what it does on resuming: put back what
    /// was under a card, say. One it opens then is ended at once, never drawn.
    fn unwind(stack: *Stack, action: Action) !void {
        assert(interrupts(action));
        assert(stack.depth > 0);
        var ended = false; // The screen in front has ended on its own, resuming
        for (0..unwind_turns_max) |_| {
            if (!ended and takes_it(stack.top().kind.takes, action)) return;
            const f = stack.pop();
            if (!ended) {
                const t = try f.kind.call(f.screen, f.ending, .{ .interrupt = action });
                assert(t == .end);
            }
            if (stack.depth == 0) {
                // The root takes every interruption: it went only by ending itself
                assert(ended);
                return;
            }
            ended = false;
            switch (try stack.resume_top()) {
                .stay, .shown => {},
                .redraw => |p| try stack.top().draw(p),
                .push => |opened| {
                    // Opened as the device locks or noface leaves: ended before it shows
                    assert(stack.depth < depth_max);
                    stack.frames[stack.depth] = opened;
                    stack.depth += 1;
                    stack.changes +%= 1;
                },
                .end => ended = true,
            }
        }
        unreachable; // See `unwind_turns_max`
    }

    /// After an error out of the loop, ends every screen still open as noface leaving
    /// does, so each lets go of what it holds however the loop ends: a book its
    /// memory, which the next book, or the next scenario, expects to find empty. An
    /// error on the way is only logged, and the stop handed to the screens left: the
    /// first error is the one the loop's caller hears.
    fn end_all(stack: *Stack) void {
        assert(stack.depth <= depth_max);
        // Each stop ends at least the first screen that takes it, so as many stops as
        // screens end them all
        for (0..depth_max) |_| {
            if (stack.depth == 0) return;
            stack.route(.stop) catch |err| {
                log.err("screen: a stop after an error failed too: {s}", .{@errorName(err)});
            };
        }
        if (stack.depth > 0) log.err("screen: {d} screens left open", .{stack.depth});
    }
};

/// Runs `root` (the library) and everything it opens, one screen in front at a time,
/// until it ends: noface's event loop. Each action goes to exactly one screen.
pub fn run_root(a: *app.App, root: anytype) !Ending(@TypeOf(root.*).Result) {
    const R = @TypeOf(root.*).Result;
    comptime {
        // Nothing is under it to take a lock or a stop
        const takes: Takes = @TypeOf(root.*).takes;
        assert(takes.lock);
        assert(takes.leave);
        // Nothing is under it to leave a strip of showing
        assert(!@hasDecl(@TypeOf(root.*), "leaves_strip"));
    }
    var ending: ?Ending(R) = null;
    var stack = Stack{ .a = a, .input = a.input, .eink = a.display.screen, .work = a.work };
    // However the loop ends, the last refresh is waited for, after every screen has
    // ended (deferred first, so run last): one left running as noface exits would be
    // under the launcher's flash, and two at once can wedge the panel's driver
    defer a.display.screen.settle() catch |err| {
        log.err("screen: the last refresh not finished: {s}", .{@errorName(err)});
    };
    errdefer stack.end_all();
    try stack.settle(.{ .push = open(root, &ending) });
    try stack.mark_shown();
    // The event loop, noface's only one, which runs for as long as the reader reads:
    // each turn sends a refresh kept to show soon if the panel is free, waits once for
    // something to happen (the panel freed among them, while one is kept), and hands
    // what happened to the screen that takes it, or with nothing to hand on does what's
    // due of its own (`Stack.look`). The root can end as it opens (a book whose first
    // page fails), leaving nothing to wait for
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
    pub const Result = u32; // What it ends with when it's done
    pub const touches = input_modes.Modes.sheet; // Optional: how it takes touches

    taps: u32 = 0,
    drawn: [2]u32 = .{ 0, 0 }, // How often each part was drawn, for the test

    const taps_max = 3; // Done on this tap

    /// `.all` the first time and when a step asks; `.changing` for what taps change.
    pub fn draw(e: *Example, part: Part) !void {
        // Done on the third tap, so never drawn after it
        assert(e.taps < taps_max);
        // Whole the first time, before any tap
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
        unreachable; // The example is in front until it ends, and that ends this
    }

    pub fn on_action(r: *ExampleRoot, action: Action) !Step(?Ending(u32)) {
        assert(action == .stop); // The script runs out
        assert(r.ending != null); // The example ended first, interrupted by it
        return .{ .done = r.ending };
    }
};

/// The screen the tests' fake input reports, and a tap in its middle.
const test_screen = device.screen(device.target);

/// A screen in memory for the tests' App, which waits for what's in flight as it ends.
fn test_eink() !platform.Screen {
    const allocator = std.testing.allocator;
    return platform.Screen.fake(allocator, test_screen.width_px, test_screen.height_px);
}
const test_middle: input_mod.Tap = .{
    .x = @intCast(test_screen.width_px / 2),
    .y = @intCast(test_screen.height_px / 2),
    .us = 0,
};

test "a screen draws whole, takes taps until done, and gives back its result" {
    // Scripted taps move the test clock: the real one comes back after, for the tests that
    // follow
    defer os.fake_us = null;
    // Clear of the thumb zones
    const middle: input_mod.Step = .{ .act = .{ .tap = test_middle } };
    var steps = [_]input_mod.Step{ middle, middle, middle };
    var script = input_mod.Script{ .steps = &steps };
    var input = platform.Input.scripted(.{
        .touch = -1,
        .width = test_screen.width_px,
        .height = test_screen.height_px,
        .x_max = test_screen.width_px,
        .y_max = test_screen.height_px,
        .script = &script,
    });
    var a: app.App = undefined;
    a.input = &input;
    var work: Worker = .{ .runs = .in_turn }; // Nothing done beside: no job is posted
    a.work = &work;
    a.sync_wait = .{}; // No sync wanted
    a.health_watch = .{}; // Nor downloads watched
    a.restart_look_us = null; // Nor its services restarted
    var eink = try test_eink();
    defer std.testing.allocator.free(eink.map);
    a.display.screen = &eink;
    const before = input.modes();
    var root = ExampleRoot{};
    const ended = (try run_root(&a, &root)).done.?;
    try std.testing.expectEqual(@as(u32, 3), ended.done);
    try std.testing.expectEqual(@as(u32, 1), root.example.drawn[0]); // Whole, once, first
    try std.testing.expectEqual(@as(u32, 2), root.example.drawn[1]);
    try std.testing.expectEqual(before, input.modes()); // Touches as they were
    // A script that runs out stops noface: the example ends interrupted, and the root
    // takes the stop
    var none = [_]input_mod.Step{};
    script = .{ .steps = &none };
    root = .{};
    const stopped = (try run_root(&a, &root)).done.?;
    try std.testing.expect(stopped.interrupted == .stop);
}

/// A screen whose drawing fails, as one does when its memory runs out.
const Failing = struct {
    pub const Result = void;
    pub const touches = input_modes.Modes.sheet;

    pub fn draw(_: *Failing, _: Part) !void {
        return error.OutOfMemory;
    }

    pub fn on_tap(_: *Failing, _: Tap) !Step(void) {
        unreachable; // Never drawn, so never tapped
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
        unreachable; // The failing screen is in front until the loop ends
    }

    pub fn on_action(r: *FailingRoot, action: Action) !Step(void) {
        assert(action == .stop); // Only noface leaving comes here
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
        unreachable; // Ended before any tap could come
    }
};

test "a root that ends as it opens ends the loop, with no touch waited for" {
    var none = [_]input_mod.Step{};
    var script = input_mod.Script{ .steps = &none };
    var input = platform.Input.scripted(.{
        .touch = -1,
        .width = test_screen.width_px,
        .height = test_screen.height_px,
        .x_max = test_screen.width_px,
        .y_max = test_screen.height_px,
        .script = &script,
    });
    var a: app.App = undefined;
    a.input = &input;
    var work: Worker = .{ .runs = .in_turn }; // Nothing done beside: no job is posted
    a.work = &work;
    a.sync_wait = .{}; // No sync wanted
    a.health_watch = .{}; // Nor downloads watched
    a.restart_look_us = null; // Nor its services restarted
    var eink = try test_eink();
    defer std.testing.allocator.free(eink.map);
    a.display.screen = &eink;
    var root = EndsAtOnce{};
    try std.testing.expectEqual(@as(u32, 7), (try run_root(&a, &root)).done);
}

test "an error out of the loop still ends every screen, as leaving does" {
    var none = [_]input_mod.Step{};
    var script = input_mod.Script{ .steps = &none };
    var input = platform.Input.scripted(.{
        .touch = -1,
        .width = test_screen.width_px,
        .height = test_screen.height_px,
        .x_max = test_screen.width_px,
        .y_max = test_screen.height_px,
        .script = &script,
    });
    var a: app.App = undefined;
    a.input = &input;
    var work: Worker = .{ .runs = .in_turn }; // Nothing done beside: no job is posted
    a.work = &work;
    a.sync_wait = .{}; // No sync wanted
    a.health_watch = .{}; // Nor downloads watched
    a.restart_look_us = null; // Nor its services restarted
    var eink = try test_eink();
    defer std.testing.allocator.free(eink.map);
    a.display.screen = &eink;
    var root = FailingRoot{};
    try eink.show(.page); // Left in flight, as one is when a screen fails mid-refresh
    try std.testing.expectError(error.OutOfMemory, run_root(&a, &root));
    // Waited for on the way out, so nothing of noface's runs under the launcher's flash
    try std.testing.expectEqual(@as(?u32, null), eink.in_flight);
    // The screen that failed ended first, then the root took the stop and let go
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
            unreachable; // The screen over it is in front till it ends, and so does this
        }

        pub fn on_action(_: *@This(), action: Action) !Step(void) {
            assert(action == .stop); // A script that runs out stops noface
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

/// Runs `root`, a `StripRoot`, on a screen in memory, `steps` played.
fn run_strip(root: anytype, steps: []const input_mod.Step) !void {
    defer os.fake_us = null; // Scripted touches move the test clock
    var script = input_mod.Script{ .steps = steps };
    var input = platform.Input.scripted(.{
        .touch = -1,
        .width = test_screen.width_px,
        .height = test_screen.height_px,
        .x_max = test_screen.width_px,
        .y_max = test_screen.height_px,
        .script = &script,
    });
    var a: app.App = undefined;
    a.input = &input;
    var work: Worker = .{ .runs = .in_turn }; // Nothing done beside: no job is posted
    a.work = &work;
    a.sync_wait = .{}; // No sync wanted
    a.health_watch = .{}; // Nor downloads watched
    a.restart_look_us = null; // Nor its services restarted
    var eink = try test_eink();
    defer std.testing.allocator.free(eink.map);
    a.display.screen = &eink;
    assert(steps.len > 0);
    _ = try run_root(&a, root);
    assert(script.at == steps.len); // Every one played
}

/// A screen leaving the strip under it showing, which counts its own ticks and holds
/// each to the time it asked for.
const TicksOverStrip = struct {
    pub const Result = void;
    pub const touches = input_modes.Modes.sheet;
    pub const leaves_strip = true;
    pub const tick_us: u64 = 10 * after_shown_us;
    ticks: u32 = 0,
    ticked_us: ?u64 = null, // Its last, or when it was drawn

    pub fn draw(t: *TicksOverStrip, _: Part) !void {
        assert(t.ticked_us == null); // Drawn once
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
    os.fake_us = std.time.us_per_s; // The clock moved by the script alone
    const ticks = 5;
    // The last falls due with one of the strip's, which goes first: a moment more for it
    const wait_us = ticks * TicksOverStrip.tick_us + after_shown_us;
    const wait_ms = wait_us / std.time.us_per_ms;
    var root = StripRoot(TicksOverStrip){};
    try run_strip(&root, &.{ .{ .wait_ms = wait_ms }, .{ .act = .{ .tap = test_middle } } });
    try std.testing.expectEqual(@as(u32, ticks), root.child.ticks);
    // The strip's own meanwhile, sooner than the front's, are its alone
    try std.testing.expect(root.strip_ticks > root.child.ticks);
}

test "the charger come or gone is told to the strip a screen over it leaves showing" {
    var root = StripRoot(LeavesStrip){};
    try run_strip(&root, &.{ .{ .act = .charger }, .{ .act = .{ .tap = test_middle } } });
    try std.testing.expectEqual(@as(u32, 1), root.chargers); // The strip reads it again
    try std.testing.expectEqual(@as(u32, 1), root.child.chargers); // And the front hears it
    try std.testing.expect(root.child_ending.? == .done); // The tap was the front's
}

test "the charger come or gone is the covering front's alone, the strip under it hidden" {
    var root = StripRoot(CoversStrip){};
    try run_strip(&root, &.{ .{ .act = .charger }, .{ .act = .{ .tap = test_middle } } });
    try std.testing.expectEqual(@as(u32, 0), root.chargers); // Its strip unseen, untold
    try std.testing.expectEqual(@as(u32, 1), root.child.chargers); // The front's, in front
}

/// A screen that leaves the strip showing, as the PIN pad does: shows the screen
/// under the band by the page's refresh as it opens (drawing nothing of its own), and
/// is ended by a tap.
const ShowsBelowStrip = struct {
    pub const Result = void;
    pub const touches = input_modes.Modes.sheet;
    pub const leaves_strip = true;
    eink: ?*platform.Screen = null, // Set before the run

    pub fn draw(s: *ShowsBelowStrip, part: Part) !void {
        assert(part == .all);
        const eink = s.eink.?;
        const top = style.status_height;
        try eink.show_soon(0, top, eink.width, eink.height - top, .page);
    }

    pub fn on_tap(s: *ShowsBelowStrip, _: Tap) !Step(void) {
        assert(s.eink != null); // Drawn, so shown
        assert(s.eink.?.in_flight == null); // Every refresh waited for before a tap
        return .{ .done = {} };
    }
};

/// A root with no status strip, opening `Over`, a screen that leaves the strip showing,
/// over itself at once, as a hidden book opens its PIN.
fn BareRoot(comptime Over: type) type {
    comptime assert(@hasDecl(Over, "leaves_strip"));
    comptime assert(!@hasDecl(Over, "on_strip_tick")); // No strip of its own either
    return struct {
        pub const Result = void;
        pub const takes = Takes{ .lock = true, .leave = true };
        child: Over = .{},
        child_ending: ?Ending(void) = null,

        pub fn draw(r: *@This(), part: Part) !void {
            assert(part == .all); // Drawn once, as it opens, before what it opens
            assert(r.child_ending == null);
        }

        pub fn on_open(r: *@This()) !Step(void) {
            assert(r.child_ending == null); // Opened once
            return .{ .push = open(&r.child, &r.child_ending) };
        }

        pub fn on_resume(r: *@This()) !Step(void) {
            assert(r.child_ending != null);
            assert(r.child_ending.? != .closed); // Ended by its tap, or the stop
            return .{ .done = {} };
        }

        pub fn on_tap(_: *@This(), _: Tap) !Step(void) {
            unreachable; // The screen over it is in front till it ends, and so does this
        }

        pub fn on_action(r: *@This(), action: Action) !Step(void) {
            assert(action == .stop); // A script that runs out stops noface
            assert(r.child_ending != null);
            return .{ .done = {} };
        }
    };
}

/// What a run left: the band along the top black still, or cleared to white, and how
/// many updates it sent.
const BandRun = struct { band: enum { black, white }, updates: u32 };

/// Runs `root` on a screen in memory first drawn all black, as a lock's cover leaves
/// it, one tap in its middle played.
fn band_after_run(root: anytype) !BandRun {
    defer os.fake_us = null; // Scripted touches move the test clock
    const middle: input_mod.Step = .{ .act = .{ .tap = test_middle } };
    var steps = [_]input_mod.Step{middle};
    var script = input_mod.Script{ .steps = &steps };
    var input = platform.Input.scripted(.{
        .touch = -1,
        .width = test_screen.width_px,
        .height = test_screen.height_px,
        .x_max = test_screen.width_px,
        .y_max = test_screen.height_px,
        .script = &script,
    });
    var a: app.App = undefined;
    a.input = &input;
    var work: Worker = .{ .runs = .in_turn }; // Nothing done beside: no job is posted
    a.work = &work;
    a.sync_wait = .{}; // No sync wanted
    a.health_watch = .{}; // Nor downloads watched
    a.restart_look_us = null; // Nor its services restarted
    var eink = try test_eink();
    defer std.testing.allocator.free(eink.map);
    a.display.screen = &eink;
    if (@hasField(@TypeOf(root.child), "eink")) root.child.eink = &eink;
    @memset(eink.pixels, 0);
    assert(eink.updates == 0); // Counted from here
    _ = try run_root(&a, root);
    assert(eink.in_flight == null); // The last waited for as the loop ends
    const band = eink.pixels[0 .. style.status_height * eink.stride];
    // Below it, the front's own, which draws nothing here: as it was
    try std.testing.expectEqual(@as(u8, 0), eink.pixels[band.len]);
    const updates = eink.updates;
    if (std.mem.allEqual(u8, band, style.white)) return .{ .band = .white, .updates = updates };
    try std.testing.expect(std.mem.allEqual(u8, band, 0));
    return .{ .band = .black, .updates = updates };
}

test "a screen leaving the strip over one without a strip clears the band it leaves" {
    // Shown with the front's own refresh, joined into one
    const cleared: BandRun = .{ .band = .white, .updates = 1 };
    var bare = BareRoot(ShowsBelowStrip){};
    try std.testing.expectEqual(cleared, try band_after_run(&bare));
    // A front that shows nothing: the band shown alone
    var silent = BareRoot(LeavesStrip){};
    try std.testing.expectEqual(cleared, try band_after_run(&silent));
    // Over a strip, the band is the strip's, and left as it is
    var with_strip = StripRoot(LeavesStrip){};
    const left: BandRun = .{ .band = .black, .updates = 0 };
    try std.testing.expectEqual(left, try band_after_run(&with_strip));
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
        assert(action == .stop); // A script that runs out stops noface
        return .{ .done = {} };
    }
};

/// How many taps reach a root whose tick draws and says `said`: one tap, touched as
/// the tick came, before its refresh was done.
fn taps_after_tick(said: Step(void)) !u32 {
    defer os.fake_us = null; // Scripted touches move the test clock
    const touched: input_mod.Step = .{ .act_queued = .{ .tap = test_middle } };
    var steps = [_]input_mod.Step{ .{ .act = .tick }, touched };
    var script = input_mod.Script{ .steps = &steps };
    var input = platform.Input.scripted(.{
        .touch = -1,
        .width = test_screen.width_px,
        .height = test_screen.height_px,
        .x_max = test_screen.width_px,
        .y_max = test_screen.height_px,
        .script = &script,
    });
    var a: app.App = undefined;
    a.input = &input;
    var work: Worker = .{ .runs = .in_turn }; // Nothing done beside: no job is posted
    a.work = &work;
    a.sync_wait = .{}; // No sync wanted
    a.health_watch = .{}; // Nor downloads watched
    a.restart_look_us = null; // Nor its services restarted
    var eink = try test_eink();
    defer std.testing.allocator.free(eink.map);
    a.display.screen = &eink;
    eink.memory_refresh_us = after_shown_us; // A refresh takes time, as the panel's does
    var root = DrawsOnTick{ .eink = &eink, .said = said };
    _ = try run_root(&a, &root);
    assert(eink.updates == 1); // The tick's own, and nothing else
    assert(root.taps <= 1); // The one tap, or none
    return root.taps;
}

test "a tap touched while a tick drew the screen anew is dropped, as the screen moved" {
    try std.testing.expectEqual(@as(u32, 0), try taps_after_tick(.shown));
    // A tick that changed nothing taps land on: the tap is the screen's
    try std.testing.expectEqual(@as(u32, 1), try taps_after_tick(.stay));
}
