//! Getting a dictionary that isn't on the device: asked the first time a word is held
//! in a book whose dictionary is missing, or from "Get dictionary" on the sheet. It
//! downloads over Wi-Fi, showing how far it's got, and can be cancelled.
const std = @import("std");
const assert = std.debug.assert;
const line_of = @import("../../text/line.zig").of;
const card_screen = @import("../card.zig");
const input_modes = @import("../../input/modes.zig");
const app = @import("../../app.zig");
const languages = @import("../../languages.zig");
const display = @import("../../display.zig");
const card = @import("../../ui/card.zig");
const hyphen = @import("../../layout/hyphen.zig");
const platform = @import("../../platform.zig");
const dict_download = @import("../../dict_download.zig");
const os = @import("../../sys/os.zig");
const screen = @import("../screen.zig");

const wifi_saver = platform.wifi_saver;

/// How long to wait for Wi-Fi to connect before giving up.
const connect_us_max = 30 * std.time.us_per_s;

comptime {
    // The card shows how far it's got every second, many times before the deadline
    assert(Progress.tick_us == std.time.us_per_s);
    // The card shows the wait at least once before giving up
    assert(Progress.tick_us < connect_us_max);
}

/// The download for a book's language.
pub fn language_of(lang: hyphen.Lang) dict_download.Language {
    const language: dict_download.Language = switch (lang) {
        .english => .{
            .file = languages.dictionary_file(.english),
            .name = "English",
            .download_mb = 27,
            .size_mb = 94,
        },
        .portuguese => .{
            .file = languages.dictionary_file(.portuguese),
            .name = "Portuguese",
            .download_mb = 6,
            .size_mb = 38,
        },
    };
    // Compressed for the download, so smaller than on the device
    assert(language.download_mb > 0);
    assert(language.download_mb < language.size_mb);
    return language;
}

pub const Answer = enum { download, not_now, dismissed };

/// The first time, the card asking whether to download it, to open over `background`
/// (`screen.open`), its text in `ask`. Once it has ended, `asked` says the answer.
pub fn ask(
    a: *app.App,
    background: display.Backdrop,
    lang: hyphen.Lang,
    asking: *Asking,
) card_screen.Card {
    assert(background.holds(&a.display));
    const l = language_of(lang);
    const title = line_of(&asking.title_buffer, "Get the {s} dictionary?", .{
        l.name,
    });
    const subtitle = line_of(
        &asking.subtitle_buffer,
        "A {d} MB download over Wi-Fi, {d} MB on the " ++ platform.device_word ++
            ". Definitions from Wiktionary.",
        .{ l.download_mb, l.size_mb },
    );
    assert(title.len > 0);
    return card_screen.over(a, background, title, subtitle, &ask_rows, null);
}

/// The answer to the card from `ask`, which has ended. "Not now" stops the asking; the
/// sheet still offers it.
pub fn asked(a: *app.App, background: display.Backdrop, ending: screen.Ending(u32)) !Answer {
    assert(background.holds(&a.display));
    try card_screen.closed(a, background);
    const picked = switch (ending) {
        .done => |picked| picked,
        .closed, .interrupted => return .dismissed,
    };
    assert(picked < ask_rows.len);
    if (picked == 0) return .download;
    // Only "Not now" itself stops the asking; a tap beside the card, or locking, doesn't
    a.user.settings.offer_dictionary = false;
    a.user.save_settings();
    return .not_now;
}

const ask_rows = [_]card.Row{ .{ .label = "Download" }, .{ .label = "Not now" } };

/// What `ask`'s card says, kept while it's open.
pub const Asking = struct {
    title_buffer: [64]u8 = undefined,
    subtitle_buffer: [128]u8 = undefined,
};

/// Starts getting the dictionary for `lang` in `g`, where it stays while it's open
/// (`screen.open`), over `background`: a card saying how far it's got, connecting and
/// then downloading, which Cancel stops, and a card saying what went wrong if it did.
/// Done with true when the dictionary is in place and ready to use.
pub fn begin(g: *Getting, a: *app.App, background: display.Backdrop, lang: hyphen.Lang) void {
    assert(background.holds(&a.display));
    g.* = .{ .a = a, .background = background, .lang = lang, .l = language_of(lang) };
    assert(g.phase == .starting);
    assert(g.wifi_lifted == null);
}

pub const Getting = struct {
    pub const Result = bool; // In place and ready
    a: *app.App,
    background: display.Backdrop,
    lang: hyphen.Lang,
    l: dict_download.Language,
    phase: enum { starting, waiting, telling } = .starting,
    /// Whether it lifted noface's own Wi-Fi pause to download, to pause again as it
    /// ends; null until it starts.
    wifi_lifted: ?bool = null,
    progress: Progress = undefined,
    progress_ending: ?screen.Ending(Waited) = null,
    told: card_screen.Card = undefined,
    told_ending: ?screen.Ending(u32) = null,

    /// Never shown itself: its cards are.
    pub fn draw(g: *Getting, part: screen.Part) !void {
        assert(part == .all);
        assert(g.phase == .starting);
    }

    pub fn on_tap(g: *Getting, _: screen.Tap) !screen.Step(bool) {
        assert(g.phase == .starting);
        unreachable; // Never in front: one of its cards always is
    }

    /// Up to half a minute to connect, then the download, each shown on the card.
    pub fn on_open(g: *Getting) !screen.Step(bool) {
        const a = g.a;
        assert(g.phase == .starting);
        assert(g.background.holds(&a.display));
        // The reader's own airplane mode is theirs to turn off. Unknown: tried, and the
        // connection's wait says if Wi-Fi came
        switch (wifi_saver.airplane(&a.wifi_note)) {
            .reader => return g.tell(
                "Airplane mode is on",
                "Turn it off in the light panel, then try again.",
            ),
            .noface, .off, .unknown => {},
        }
        // The pause noface made, known by its note whatever the device answered, is undone
        const paused = wifi_saver.marked(&a.wifi_note);
        if (paused) wifi_saver.restore(&a.wifi_note);
        g.wifi_lifted = paused;
        // Held awake while it comes down, which can take longer than the device waits
        // untouched before it locks, and a lock would end it. Running mode, the one other
        // holder, never looks a word up, so the two never overlap
        platform.power.hold_awake(true);
        g.phase = .waiting;
        var title_buffer: [64]u8 = undefined;
        const title_format = "Getting the {s} dictionary";
        const title = line_of(&title_buffer, title_format, .{g.l.name});
        g.progress = .{
            .a = a,
            .background = g.background,
            .l = g.l,
            .title_buffer = title_buffer,
            .title_size = @intCast(title.len),
            .connect_until = os.now_us() + connect_us_max,
        };
        // No answer: not yet, and the card asks again each second
        if (platform.status.wifi_connected() orelse false) {
            if (!g.progress.start()) return g.cant_start();
        }
        return .{ .push = screen.open(&g.progress, &g.progress_ending) };
    }

    pub fn on_resume(g: *Getting) !screen.Step(bool) {
        assert(g.background.holds(&g.a.display)); // What its cards sit over
        switch (g.phase) {
            .starting => unreachable, // Nothing is open before it starts
            .waiting => {
                const waited: Waited = switch (g.progress_ending.?) {
                    .done => |waited| waited,
                    // Locked, or leaving: stopped, as Cancel does
                    .closed, .interrupted => .cancelled,
                };
                if (waited == .cancelled) g.progress.cancel();
                std.debug.print("dictionary {s} download: {s}\n", .{ g.l.file, @tagName(waited) });
                return g.after_waiting(waited);
            },
            .telling => {
                try card_screen.closed(g.a, g.background);
                return g.finish(false);
            },
        }
    }

    fn after_waiting(g: *Getting, w: Waited) screen.Step(bool) {
        assert(g.phase == .waiting);
        assert(g.wifi_lifted != null); // Waiting has Wi-Fi on for it
        return switch (w) {
            .finished => {
                g.a.languages.forget_dictionary(g.lang);
                return g.finish(g.a.languages.dictionary_for(g.lang) != null);
            },
            .cancelled => g.finish(false),
            .cant_start => g.cant_start(),
            .no_wifi => g.tell(
                "No Wi-Fi connection",
                "Connect to Wi-Fi and try again, or copy the dictionary over USB " ++
                    "(see noface's release page).",
            ),
            .failed => g.tell("The download didn't finish", "Check the Wi-Fi and try again."),
            .too_long => g.tell(
                "The download took too long",
                "The Wi-Fi may be too slow. Try again somewhere faster.",
            ),
        };
    }

    fn cant_start(g: *Getting) screen.Step(bool) {
        assert(g.wifi_lifted != null);
        assert(g.phase == .waiting);
        return g.tell("Couldn't start the download", "Try again in a moment.");
    }

    /// A card saying what went wrong, with OK.
    fn tell(g: *Getting, title: []const u8, subtitle: []const u8) screen.Step(bool) {
        assert(title.len > 0);
        assert(g.phase != .telling);
        g.phase = .telling;
        g.told = card_screen.over(g.a, g.background, title, subtitle, &ok_rows, null);
        return .{ .push = screen.open(&g.told, &g.told_ending) };
    }

    /// Done: noface's Wi-Fi pause put back, if it lifted it, and the device let sleep
    /// again, if it was held awake for the download.
    fn finish(g: *Getting, ready: bool) screen.Step(bool) {
        assert(g.phase != .starting); // Something it opened has ended
        assert(g.background.holds(&g.a.display));
        if (g.wifi_lifted != null) platform.power.hold_awake(false); // Held as it started waiting
        // Off again for reading, by the book's timer, which tries again until it can
        if (g.wifi_lifted orelse false) g.a.wifi_pause.resume_soon(os.now_us());
        return .{ .done = ready };
    }
};

const ok_rows = [_]card.Row{.{ .label = "OK" }};
const cancel_rows = [_]card.Row{.{ .label = "Cancel" }};

/// How waiting for a download ended.
const Waited = enum { finished, failed, cancelled, too_long, no_wifi, cant_start };

/// The download's card, how far it's got in its subtitle: connecting, then the
/// megabytes downloaded, looked at again every second. Cancel is its only row. It
/// ends when the download does, when Wi-Fi doesn't connect in time, or when the
/// download runs past `download_s_max`, when it's stopped.
const Progress = struct {
    pub const Result = Waited;
    pub const touches = input_modes.Modes.sheet;
    pub const tick_us = std.time.us_per_s;
    a: *app.App,
    background: display.Backdrop,
    l: dict_download.Language,
    title_buffer: [64]u8,
    title_size: u32,
    connect_until: u64,
    /// Once started, the download and when it's given up on.
    running: ?struct { download: dict_download.Download, deadline_us: u64 } = null,
    subtitle_buffer: [64]u8 = undefined,

    pub fn draw(p: *Progress, _: screen.Part) !void {
        const a = p.a;
        assert(p.background.holds(&a.display));
        const title = p.title_buffer[0..p.title_size];
        const page = a.display.compose(p.background);
        try card.render_with(a.ui, page, title, p.subtitle(), &cancel_rows, null);
        a.display.put_composed();
        try a.display.show_band(0, a.display.screen.height);
    }

    fn subtitle(p: *Progress) []const u8 {
        const r = p.running orelse return "Connecting to Wi-Fi\u{2026}";
        const d = r.download;
        assert(d.pid > 0);
        assert(r.deadline_us > 0); // Set as it started
        return line_of(
            &p.subtitle_buffer,
            "{d} MB of about {d}",
            .{ d.megabytes(), p.l.download_mb },
        );
    }

    pub fn on_tap(p: *Progress, t: screen.Tap) !screen.Step(Waited) {
        assert(std.mem.eql(u8, cancel_rows[0].label, "Cancel"));
        assert(p.title_size > 0);
        const rows: u32 = cancel_rows.len;
        assert(rows == 1);
        return if (card.hit_with(t.y, rows, null) == 0) .{ .done = .cancelled } else .stay;
    }

    /// Every second: connected yet, or the download further along, or over.
    pub fn on_tick(p: *Progress) !screen.Step(Waited) {
        const now = os.now_us();
        assert(p.connect_until > 0);
        assert(p.background.holds(&p.a.display)); // What its card is drawn over
        const r = p.running orelse {
            // No answer: not yet, asked again next second until `connect_until`
            if (platform.status.wifi_connected() orelse false) {
                if (!p.start()) return .{ .done = .cant_start };
            } else if (now >= p.connect_until) {
                return .{ .done = .no_wifi };
            }
            return .{ .redraw = .all };
        };
        if (r.download.done()) |ok| return .{ .done = if (ok) .finished else .failed };
        if (now >= r.deadline_us) {
            r.download.cancel();
            return .{ .done = .too_long };
        }
        return .{ .redraw = .all };
    }

    /// Starts the download. False when it couldn't.
    fn start(p: *Progress) bool {
        assert(p.running == null);
        const a = p.a;
        const d = dict_download.start(a.state_dir, a.dictionary_base, p.l) orelse return false;
        const download_us = @as(u64, dict_download.download_s_max) * std.time.us_per_s;
        p.running = .{ .download = d, .deadline_us = os.now_us() + download_us };
        assert(d.pid > 0);
        return true;
    }

    /// Stops the download, if it started.
    fn cancel(p: *const Progress) void {
        const r = p.running orelse return;
        assert(r.download.pid > 0);
        assert(r.deadline_us > 0); // Set as it started
        r.download.cancel();
    }
};
