//! Holding a word without dragging: its definition, in a sheet over the page.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.define);
const card_screen = @import("../card.zig");
const input_modes = @import("../../input/modes.zig");
const definition = @import("../../ui/definition.zig");
const dictionary = @import("../../model/dictionary.zig");
const book_model = @import("../../model/book.zig");
const hyphen = @import("../../layout/hyphen.zig");
const app = @import("../../app.zig");
const display = @import("../../display.zig");
const platform = @import("../../platform.zig");
const sess = @import("session.zig");
const dict_get = @import("dict_get.zig");
const screen = @import("../screen.zig");

pub const Choice = enum { close, highlight };

/// The sheet with what the dictionary says, over the page. Highlight sits on the bottom
/// edge, so it takes touches as a sheet.
const Sheet = struct {
    pub const Result = Choice;
    pub const touches = input_modes.Modes.sheet;
    a: *app.App,
    s: *const sess.Session,
    word: book_model.Word,
    lang: ?hyphen.Lang,
    /// The page under it.
    page_copy: []const u8,
    found: definition.Found,
    /// Getting the dictionary from "Get dictionary", over the sheet.
    getting: dict_get.Getting = undefined,
    getting_ending: ?screen.Ending(bool) = null,

    pub fn draw(sh: *Sheet, _: screen.Part) !void {
        const a = sh.a;
        assert(sh.page_copy.len == a.display.screen.pixels.len);
        @memcpy(a.display.screen.pixels, sh.page_copy);
        try definition.render(platform.offers, a.ui, a.display.on_screen(), sh.found);
        try a.display.show_band(0, a.display.screen.height);
    }

    pub fn on_tap(sh: *Sheet, t: screen.Tap) !screen.Step(Choice) {
        assert(sh.page_copy.len == sh.a.display.screen.pixels.len);
        assert(sh.word.para < sh.s.paragraphs.len);
        return switch (definition.hit(sh.found, t.x, t.y)) {
            .close => .close,
            .highlight => .{ .done = .highlight },
            .get_dictionary => sh.get_dictionary(),
            .none => .stay,
        };
    }

    /// Downloads the book's dictionary from "Get dictionary", which is drawn only when
    /// there's one to get.
    fn get_dictionary(sh: *Sheet) screen.Step(Choice) {
        const g = definition.gettable(sh.found).?;
        dict_get.begin(&sh.getting, sh.a, .{ .pixels = sh.page_copy }, g.lang);
        return .{ .push = screen.open(&sh.getting, &sh.getting_ending) };
    }

    /// The download's cards were over it: drawn again, with the definition if it came.
    pub fn on_resume(sh: *Sheet) !screen.Step(Choice) {
        assert(sh.page_copy.len == sh.a.display.screen.pixels.len);
        const only_a_known_language_downloads = sh.lang != null;
        assert(only_a_known_language_downloads);
        const ready = switch (sh.getting_ending.?) {
            .done => |ready| ready,
            .closed, .interrupted => false,
        };
        if (ready) sh.found = find(sh.a, sh.s, sh.word, sh.lang);
        return .{ .redraw = .all };
    }
};

/// What the dictionary has for a word of the book, or the dictionary to get, when there's
/// none for the book's language and that's known.
pub fn find(
    a: *app.App,
    s: *const sess.Session,
    word: book_model.Word,
    lang: ?hyphen.Lang,
) definition.Found {
    assert(word.para < s.paragraphs.len);
    assert(word.start <= word.end);
    assert(word.end <= s.paragraphs[word.para].text.len);
    const text = dictionary.trimmed(s.paragraphs[word.para].text[word.start..word.end]);
    const d = a.languages.dictionary_for(lang) orelse {
        const gettable: ?definition.Gettable =
            if (lang) |l| .{ .lang = l, .name = dict_get.language_of(l).name } else null;
        return .{ .word = text, .looked_up = .{ .no_dictionary = gettable } };
    };
    const entry = d.lookup(text) orelse return .{ .word = text, .looked_up = .not_found };
    const base = if (entry.base_form()) |b| d.lookup(b) else null;
    return .{ .word = text, .looked_up = .{ .found = .{ .entry = entry, .base = base } } };
}

/// Starts looking up `word` in `d`, where it stays while it's open: the sheet with its
/// definition, after the question whether to get a dictionary that's missing.
pub fn begin(
    d: *Define,
    a: *app.App,
    s: *const sess.Session,
    word: book_model.Word,
    lang: ?hyphen.Lang,
) !void {
    assert(word.para < s.paragraphs.len);
    const found = find(a, s, word, lang);
    log.info("lookup: {s}", .{@tagName(found.looked_up)});
    const page_copy = try a.alloc.dupe(u8, a.display.screen.pixels);
    d.* = .{ .a = a, .s = s, .word = word, .lang = lang, .page_copy = page_copy, .found = found };
    assert(d.phase == .asking);
}

/// A word looked up, over a copy of the page. The copy isn't put back as it ends: that would
/// show the hold's underline again, which the page the reader draws has taken off.
pub const Define = struct {
    pub const Result = Choice;
    /// Never in front, nor drawn: the sheet and the cards are (screen.zig `host`).
    pub const host = true;
    a: *app.App,
    s: *const sess.Session,
    word: book_model.Word,
    lang: ?hyphen.Lang,
    /// Let go of as it ends.
    page_copy: []u8,
    found: definition.Found,
    phase: enum { asking, getting, sheet } = .asking,
    asking: dict_get.Asking = .{},
    ask_card: card_screen.Card = undefined,
    ask_ending: ?screen.Ending(u32) = null,
    getting: dict_get.Getting = undefined,
    getting_ending: ?screen.Ending(bool) = null,
    sheet: Sheet = undefined,
    sheet_ending: ?screen.Ending(Choice) = null,

    /// The page as it was, its own copy, for the cards over it.
    fn under(d: *const Define) display.Backdrop {
        return .{ .pixels = d.page_copy };
    }

    /// Without the dictionary, asks whether to get it, till that's answered "Not now": the
    /// sheet then offers it.
    pub fn on_open(d: *Define) !screen.Step(Choice) {
        assert(d.phase == .asking);
        assert(d.page_copy.len == d.a.display.screen.pixels.len);
        if (definition.gettable(d.found)) |g| {
            if (d.a.user.settings.offer_dictionary) {
                d.ask_card = dict_get.ask(d.a, d.under(), g.lang, &d.asking);
                return .{ .push = screen.open(&d.ask_card, &d.ask_ending) };
            }
        }
        return d.show_sheet();
    }

    pub fn on_resume(d: *Define) !screen.Step(Choice) {
        assert(d.page_copy.len == d.a.display.screen.pixels.len);
        switch (d.phase) {
            .asking => {
                const answer = try dict_get.asked(d.a, d.under(), d.ask_ending.?);
                if (answer != .download) return d.show_sheet();
                d.phase = .getting;
                dict_get.begin(&d.getting, d.a, d.under(), definition.gettable(d.found).?.lang);
                return .{ .push = screen.open(&d.getting, &d.getting_ending) };
            },
            .getting => {
                const ready = d.getting_ending.? == .done and d.getting_ending.?.done;
                if (ready) d.found = find(d.a, d.s, d.word, d.lang);
                return d.show_sheet();
            },
            .sheet => {
                const choice: Choice = switch (d.sheet_ending.?) {
                    .done => |choice| choice,
                    .closed, .interrupted => .close,
                };
                d.a.alloc.free(d.page_copy);
                return .{ .done = choice };
            },
        }
    }

    fn show_sheet(d: *Define) screen.Step(Choice) {
        assert(d.phase != .sheet);
        assert(d.page_copy.len == d.a.display.screen.pixels.len);
        d.phase = .sheet;
        d.sheet = .{
            .a = d.a,
            .s = d.s,
            .word = d.word,
            .lang = d.lang,
            .page_copy = d.page_copy,
            .found = d.found,
        };
        return .{ .push = screen.open(&d.sheet, &d.sheet_ending) };
    }
};
