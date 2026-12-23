//! Browsing an OPDS catalog (OPDS 1.2), opened from the Sources page: one of the
//! catalog's pages at a time, fetched (article_download.zig `fetch`) and read
//! (web/feed.zig), its entries a list of rows of two lines (ui/goto.zig `two_lines`),
//! each its title and who wrote it, with Download at its end where it gives something
//! to download (feed.zig `Feed.offered`): its file got at once, or its complete entry
//! fetched beside the page shown and the first file it gives freely got. An entry
//! leading to another page of the catalog opens it, a section, or a book's page of its
//! editions, as Project Gutenberg lists its books; the pages the server splits a list
//! into are rows of their own, Previous page and Next page; the back link goes back up
//! the pages opened, each fetched again, so only the page shown is ever in memory, in
//! the book's region, free while the library is in front (`budget`). A fetch that fails
//! leaves the page shown as it was, saying why on the line under the heading. Any other
//! entry opens its card, its author and what it's about, with Download when it offers
//! a book freely: got into the catalog's folder in the Catalogs folder of the documents
//! (article_download.zig `Book`). A page of a catalog whose line gives its search
//! (opds_catalogs.zig `Listed`), or saying itself how the catalog is searched, has a
//! Search row first: the words typed (screens/opds_search.zig) go into the line's
//! template, else the page's, or into the one its OpenSearch description gives
//! (web/opensearch.zig), and the results open as a page. Ends with how many books were
//! saved from it.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.opds_browse);
const line_of = @import("../text/line.zig").of;
const path_in = @import("../base/path.zig").path_in;
const app = @import("../app.zig");
const display = @import("../display.zig");
const card = @import("../ui/card.zig");
const card_screen = @import("card.zig");
const cover_card = @import("cover_card.zig");
const opds_catalogs = @import("../opds_catalogs.zig");
const goto = @import("../ui/goto.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");
const memory = @import("../base/memory.zig");
const file = @import("../sys/file.zig");
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const article_download = @import("../article_download.zig");
const source_lines = @import("../source_lines.zig");
const opds_search = @import("opds_search.zig");
const opensearch = @import("../web/opensearch.zig");
const search_model = @import("../model/search.zig");
const feed = @import("../web/feed.zig");
const url = @import("../web/url.zig");
const fetched = @import("../model/fetched.zig");
const unicode = @import("../text/unicode.zig");
const screen = @import("screen.zig");
const online = @import("online.zig");
const wifi_pause = @import("../model/wifi_pause.zig");

/// The folder in the data folder a page is fetched into, and the file the page shown
/// is kept as, read again should the next page fetched be no page.
const fetch_folder = "opds-new";
const shown_name = "opds-shown";
/// The longest a page's fetch may take, once Wi-Fi is on.
const page_us_max = @as(u64, article_download.fetch_s_max) * std.time.us_per_s;
/// How many pages the back link goes back through: a catalog's sections nest a few
/// deep (its root, a section, a subsection, a page of books, the next pages of it), and
/// deeper the oldest after the root are let go of, the root kept, as the way out.
pub const trail_max = 8;

comptime {
    // The screen says it's waiting at least once before a fetch is given up on
    assert(Browsing.tick_us < wifi_pause.connect_us_max);
    assert(Browsing.tick_us < page_us_max);
    assert(trail_max >= 2); // The root, and a page under it
}

/// Browsing the catalog `listed`, named `title`, from its first page.
pub fn make(a: *app.App, listed: opds_catalogs.Listed, title: []const u8) Browsing {
    assert(url.fetchable(listed.address));
    assert(listed.address.len <= url.address_bytes_max);
    assert(listed.search.len <= url.address_bytes_max);
    // A line's search is one noface searches by, else none (`opds_catalogs.listed`)
    if (listed.search.len > 0) assert(opensearch.searchable(listed.search));
    assert(a.regions.book.empty()); // No book open beside the library
    var b: Browsing = .{
        .a = a,
        .budget = .{
            .name = "catalog",
            .region = &a.regions.book,
            .limit = a.regions.book.bytes.len,
        },
    };
    b.title_len = @intCast(unicode.copy_cut(&b.title_buffer, title).len);
    b.catalog_key = source_lines.key(listed.address);
    const store = opds_catalogs.store;
    const folder = store.folder_of(a.state_dir, b.catalog_key, title, &b.folder_buffer);
    b.folder_len = @intCast(folder.len);
    @memcpy(b.line_search_buffer[0..listed.search.len], listed.search);
    b.line_search_len = @intCast(listed.search.len);
    b.aim(listed.address, .open);
    return b;
}

/// A browsing ended by a lock or noface leaving, which close it without a word to it:
/// stopped as the back link at its root would, by the library it was over. How many
/// books it saved.
pub fn interrupted(b: *Browsing) u32 {
    assert(b.title_len > 0);
    const saved = b.ended();
    assert(b.a.regions.book.empty());
    return saved;
}

/// The pages opened, the way back up them: each's address, and the page of its rows
/// it was left on. The first is always the catalog's root.
const Trail = struct {
    addresses: [trail_max][url.address_bytes_max]u8 = undefined,
    lens: [trail_max]u32 = @splat(0),
    left_on: [trail_max]u32 = @splat(0),
    count: u32 = 0,

    /// `address` opened from the page on top, left on its rows' page `rows_page`: the
    /// oldest after the root let go of, when it's full.
    fn push(t: *Trail, address: []const u8, rows_page: u32) void {
        assert(t.count <= trail_max);
        assert(address.len <= url.address_bytes_max);
        if (t.count > 0) t.left_on[t.count - 1] = rows_page;
        if (t.count == trail_max) {
            for (1..trail_max - 1) |at| {
                t.addresses[at] = t.addresses[at + 1];
                t.lens[at] = t.lens[at + 1];
                t.left_on[at] = t.left_on[at + 1];
            }
            t.count -= 1;
        }
        t.set(t.count, address);
        t.count += 1;
        assert(t.count <= trail_max);
    }

    /// The page on top given way to `address`: its next or previous.
    fn replace_top(t: *Trail, address: []const u8) void {
        assert(t.count > 0);
        assert(t.count <= trail_max);
        t.set(t.count - 1, address);
    }

    /// Back to the page under the top: the page of its rows it was left on.
    fn pop(t: *Trail) u32 {
        assert(t.count > 1); // Never the root
        assert(t.count <= trail_max);
        t.count -= 1;
        return t.left_on[t.count - 1];
    }

    fn top(t: *const Trail) []const u8 {
        assert(t.count > 0);
        return t.slot(t.count - 1);
    }

    /// The page the back link goes back to.
    fn parent(t: *const Trail) []const u8 {
        assert(t.count > 1);
        return t.slot(t.count - 2);
    }

    fn slot(t: *const Trail, index: u32) []const u8 {
        assert(index < t.count);
        assert(t.lens[index] > 0);
        return t.addresses[index][0..t.lens[index]];
    }

    fn set(t: *Trail, index: u32, address: []const u8) void {
        assert(index < trail_max);
        assert(url.fetchable(address));
        @memcpy(t.addresses[index][0..address.len], address);
        t.lens[index] = @intCast(address.len);
    }
};

/// What a page's rows are, in order: its search, when it has one, its previous page,
/// its entries, and its next page.
const Shape = struct { search: bool, previous: bool, entries: u32, next: bool };

/// What row `index` of a page of `shape` is.
const RowIs = union(enum) { search, previous, entry: u32, next };

fn row_count(shape: Shape) u32 {
    const links: u32 = @as(u32, @intFromBool(shape.search)) + @intFromBool(shape.previous) +
        @intFromBool(shape.next);
    const count = links + shape.entries;
    assert(count >= shape.entries);
    return count;
}

fn row_at(shape: Shape, index: u32) RowIs {
    assert(index < row_count(shape));
    var rest = index;
    if (shape.search) {
        if (rest == 0) return .search;
        rest -= 1;
    }
    if (shape.previous) {
        if (rest == 0) return .previous;
        rest -= 1;
    }
    if (rest < shape.entries) return .{ .entry = rest };
    assert(shape.next); // The one row left
    return .next;
}

/// What a row of an entry's card does: nothing (Cancel, or saying it offers no book),
/// or get its book.
const Option = enum { none, download };
/// An entry's card's rows: Download, else that it offers none, then Cancel.
pub const card_rows_count = 2;
/// The card over a book being got.
const cancel_rows = [_]card.Row{.{ .label = "Cancel" }};
/// What the line under the heading says when Wi-Fi can't be had.
const airplane_said = "Airplane mode is on. Turn it off in the light panel.";
const no_wifi_said = "No Wi-Fi. Connect to a network, then try again.";

comptime {
    assert(card_rows_count <= card.rows_under_about); // Under the entry's summary
}

/// What a fetch is for, once it's read: a page opened from the one shown, the one shown
/// given way to its next or previous, the page under it gone back to, or the catalog's
/// search description, read for the address of a search's results (`described`).
const Wanted = enum { open, replace, back, describe };
/// What the line under the heading says of a search the catalog can't be asked.
const search_unusable = "This catalog's search couldn't be used.";

pub const Browsing = struct {
    pub const Result = u32;
    pub const touches = input_modes.Modes.held;
    pub const tick_us = std.time.us_per_s;
    a: *app.App,
    budget: memory.Budget,
    going: online.Going = .{},
    step: enum { connecting, fetching, shown, downloading } = .connecting,
    /// The page being fetched, and what for, and its fetch while it runs.
    target_buffer: [url.address_bytes_max]u8 = undefined,
    target_len: u32 = 0,
    wanted: Wanted = .open,
    job: ?article_download.Fetch = null,
    trail: Trail = .{},
    /// The page shown, read into `budget`: null till the first is.
    page: ?feed.Feed = null,
    rows: goto.Pages(goto.two_lines) = .{},
    /// What the line under the heading says of the last thing done, when it says more
    /// than how many entries there are.
    about_buffer: [about_bytes_max]u8 = undefined,
    about_len: u32 = 0,
    /// The catalog's name, as Sources lists it.
    title_buffer: [source_lines.title_bytes_max]u8 = undefined,
    title_len: u32 = 0,
    /// Its key (source_lines.zig `key`), and the name of its folder in the Catalogs
    /// folder, kept for it by it (source_lines.zig `Store.folder_of`).
    catalog_key: u64 = 0,
    folder_buffer: [source_lines.folder_bytes_max]u8 = undefined,
    folder_len: u32 = 0,
    /// The template its line gives its search (opds_catalogs.zig `Listed`), empty for
    /// none: its pages' own searches then.
    line_search_buffer: [url.address_bytes_max]u8 = undefined,
    line_search_len: u32 = 0,
    /// How many books were saved from it.
    saved: u32 = 0,
    /// The entry whose card is open, or whose book is being got, by its index on the
    /// page shown, and its getting.
    entry: u32 = 0,
    book: article_download.Book = .{},
    /// What a Download gets, at the address kept: a file, or the book's
    /// complete entry first, its first file then (`feed.Feed.offered`).
    getting: enum { file, complete } = .file,
    getting_buffer: [url.address_bytes_max]u8 = undefined,
    getting_len: u32 = 0,
    /// The page as it was drawn under the card, and the card, its rows' text the page's.
    under: display.Backdrop = undefined,
    card: cover_card.CoverCard = undefined,
    card_rows: [card_rows_count]card.Row = undefined,
    card_options: [card_rows_count]Option = undefined,
    card_ending: ?screen.Ending(u32) = null,
    /// The words the catalog is searched for, typed (screens/opds_search.zig), and kept
    /// while its description is read; and which screen over it is open.
    search: opds_search.Entry = undefined,
    search_ending: ?screen.Ending(search_model.Query) = null,
    terms: search_model.Query = .{},
    over: enum { card, search } = .card,

    fn target(b: *const Browsing) []const u8 {
        assert(b.target_len > 0);
        return b.target_buffer[0..b.target_len];
    }

    /// How the page shown is searched: by the template the catalog's line gives, on
    /// every page, else as the page itself says, if it does.
    fn search_of(b: *const Browsing) ?feed.Search {
        assert(b.page != null); // A page's search
        assert(b.line_search_len <= b.line_search_buffer.len);
        const line_search = b.line_search_buffer[0..b.line_search_len];
        if (line_search.len > 0) return .{ .template = line_search };
        return b.page.?.search;
    }

    /// The rows of the page shown: none before one is.
    fn shape(b: *const Browsing) Shape {
        const none: Shape = .{ .search = false, .previous = false, .entries = 0, .next = false };
        const page = b.page orelse return none;
        assert(page.items.len <= feed.items_max);
        const s: Shape = .{
            .search = b.search_of() != null,
            .previous = page.previous != null,
            .entries = @intCast(page.items.len),
            .next = page.next != null,
        };
        assert(row_count(s) <= feed.items_max + 3); // Its search, previous and next besides
        return s;
    }

    pub fn draw(b: *Browsing, _: screen.Part) !void {
        assert(b.title_len > 0);
        if (b.step == .downloading) return b.draw_downloading();
        const a = b.a;
        const page = a.display.on_screen();
        const name = b.title_buffer[0..b.title_len];
        const titled = if (b.page) |shown| shown.title.len > 0 else false;
        const heading = if (titled) b.page.?.title else name;
        const back_label = if (b.trail.count > 1) "Back" else "Sources"; // Opened from it
        var about_buffer: [about_bytes_max]u8 = undefined;
        try goto.render_header(a.ui, page, back_label, heading, b.about(&about_buffer));
        const s = b.shape();
        const count = row_count(s);
        const first = @min(b.rows.page * goto.two_lines.rows, count);
        const end = @min(first + goto.two_lines.rows, count);
        assert(end - first <= goto.two_lines.rows); // Only the page of rows shown is made
        var rows: [goto.two_lines.rows]goto.Entry = undefined;
        var notes: [goto.two_lines.rows][isbn_note_bytes_max]u8 = undefined;
        var abouts: [goto.two_lines.rows][about_bytes_max]u8 = undefined;
        for (rows[0 .. end - first], notes[0 .. end - first], 0..) |*row, *note, i| {
            const index: u32 = @intCast(first + i);
            row.* = b.entry_of(row_at(s, index), note, &abouts[i]);
        }
        const empty = "Nothing to show here.";
        try goto.render_entries(a.ui, page, rows[0 .. end - first], count, b.rows.page, empty);
        try a.display.show_band(0, a.display.screen.height);
    }

    /// Row `row` as it's drawn: its label, and for an entry, its ISBN beside it when the
    /// catalog gives one, written in `note`, the line under it (`about_of`), written in
    /// `about_line`, and Download, when it gives something to download
    /// (`feed.Feed.offered`), or Saved, quiet, once its book is (`saved_already`).
    fn entry_of(
        b: *const Browsing,
        row: RowIs,
        note: *[isbn_note_bytes_max]u8,
        about_line: *[about_bytes_max]u8,
    ) goto.Entry {
        assert(b.page != null); // Rows are a page's
        const label = b.label_of(row);
        const index = switch (row) {
            .search, .previous, .next => return .{ .label = label },
            .entry => |index| index,
        };
        const item = b.page.?.items[index];
        const offered = b.page.?.offered(index) != .none;
        const button: goto.Button = if (!offered)
            .none
        else if (b.saved_already(index)) .{ .done = "Saved" } else .{ .offered = "Download" };
        const about_text = about_of(item, about_line);
        const isbn = item.isbn orelse "";
        assert(isbn.len <= feed.isbn_len_max);
        @memcpy(note[0..isbn_note.len], isbn_note);
        @memcpy(note[isbn_note.len..][0..isbn.len], isbn);
        const aside = if (isbn.len > 0) note[0 .. isbn_note.len + isbn.len] else "";
        const entry: goto.Entry = .{
            .label = label,
            .aside = aside,
            .about = about_text,
            .button = button,
        };
        assert(entry.label.len > 0);
        return entry;
    }

    /// A book being got: a card over the page it was chosen on, saying which, with
    /// Cancel, as following a list's is drawn (screens/list_follow.zig).
    fn draw_downloading(b: *Browsing) !void {
        assert(b.step == .downloading);
        const a = b.a;
        assert(b.under.holds(&a.display));
        const page = a.display.compose(b.under);
        const title = b.entry_title(b.entry);
        try card.render_with(a.ui, page, "Downloading", title, &cancel_rows, .{});
        a.display.put_composed();
        try a.display.show_band(0, a.display.screen.height);
    }

    /// The catalog's folder in the Catalogs folder of the documents, its books saved in,
    /// into `buffer`.
    fn saved_in(b: *const Browsing, buffer: *[file.own_path_bytes_max]u8) ![]const u8 {
        assert(b.folder_len > 0);
        const name = b.folder_buffer[0..b.folder_len];
        const folder = opds_catalogs.folder_name;
        const path = try article_download.titled_folder(buffer, b.a.documents, folder, name);
        assert(path.len > b.a.documents.len);
        return path;
    }

    /// Whether entry `index`'s book is saved already, noted by its address, and still in
    /// the Catalogs folder (opds_catalogs.zig `was_saved`): its row says so, never
    /// Download again.
    fn saved_already(b: *const Browsing, index: u32) bool {
        assert(b.page != null);
        assert(index < b.page.?.items.len);
        var catalogs_buffer: [file.own_path_bytes_max]u8 = undefined;
        const catalogs = path_in(&catalogs_buffer, b.a.documents, opds_catalogs.folder_name) catch
            return false; // Never saved in
        const address = b.page.?.items[index].address;
        return opds_catalogs.was_saved(b.a.state_dir, b.catalog_key, address, catalogs);
    }

    /// What entry `index` of the page shown is called: its title, or its site.
    fn entry_title(b: *const Browsing, index: u32) []const u8 {
        assert(b.page != null);
        assert(index < b.page.?.items.len);
        const item = b.page.?.items[index];
        return if (item.title.len > 0) item.title else url.host(item.address);
    }

    /// What row `row` says.
    fn label_of(b: *const Browsing, row: RowIs) []const u8 {
        assert(b.page != null); // Rows are a page's
        if (row == .entry) assert(row.entry < b.page.?.items.len);
        return switch (row) {
            .search => "Search",
            .previous => "Previous page",
            .next => "Next page",
            .entry => |index| b.entry_title(index),
        };
    }

    /// The line under the heading: what's under way, else what came of the last thing
    /// done, else how many entries the page has.
    fn about(b: *const Browsing, buffer: *[about_bytes_max]u8) []const u8 {
        const line = switch (b.step) {
            .connecting => "Connecting to Wi-Fi\u{2026}",
            .fetching => "Opening\u{2026}",
            .downloading => "Downloading\u{2026}", // Under its card
            .shown => if (b.about_len > 0) b.about_buffer[0..b.about_len] else counted: {
                const entries = b.shape().entries;
                const plural = if (entries == 1) "y" else "ies";
                break :counted line_of(buffer, "{d} entr{s}", .{ entries, plural });
            },
        };
        assert(line.len > 0);
        assert(b.about_len <= b.about_buffer.len);
        return line;
    }

    pub fn on_tap(b: *Browsing, t: screen.Tap) !screen.Step(u32) {
        assert(b.title_len > 0);
        if (b.step == .downloading) {
            // Its card's Cancel; anything else on it, or above it, does nothing
            if (card.hit_with(t.y, cancel_rows.len, .{}) != 0) return .stay;
            if (b.book.job != null) b.book.cancel();
            if (b.job) |*job| job.cancel(); // Its complete entry's
            b.job = null;
            return b.said("Not saved.");
        }
        const s = b.shape();
        assert(b.rows.page < goto.two_lines.page_count(row_count(s))); // A page of rows there is
        return switch (b.rows.tap(t.x, t.y, row_count(s))) {
            .none, .tab => .stay,
            .close => b.back(),
            .turned => .{ .redraw = .all },
            // While another page comes, the one shown is only to look at
            .row => |index| if (b.step == .shown) b.tapped(row_at(s, index), t.x) else .stay,
        };
    }

    /// Row `row` tapped at `x`: its Download, on an entry offering one not saved yet,
    /// got at once, without its card; else the row chosen, an entry's card offering it
    /// again.
    fn tapped(b: *Browsing, row: RowIs, x: i32) screen.Step(u32) {
        assert(b.page != null); // Rows are a page's
        assert(b.step == .shown);
        switch (row) {
            .search, .previous, .next => {},
            .entry => |index| if (goto.row_button.hit(x)) {
                const offered = b.page.?.offered(index) != .none;
                if (offered and !b.saved_already(index)) return b.download(index);
            },
        }
        return b.chose(row);
    }

    /// A row held is taken as tapped: nothing is held for.
    pub fn on_action(b: *Browsing, action: input_mod.Action) !screen.Step(u32) {
        assert(b.title_len > 0);
        if (action != .hold) return .stay; // A finger followed after a hold does nothing
        return b.on_tap(.{ .x = action.hold.x, .y = action.hold.y, .us = 0 });
    }

    /// The back link: a fetch under way stopped, the page shown kept; else the page
    /// under it opened again; else, at the root, the catalog left.
    fn back(b: *Browsing) screen.Step(u32) {
        assert(b.title_len > 0);
        assert(b.trail.count <= trail_max);
        assert(b.step != .downloading); // Its card takes the taps
        if (b.step != .shown) {
            if (b.job) |*job| job.cancel();
            b.job = null;
            b.going.give_back(b.a);
            b.step = .shown;
            b.about_len = 0;
            if (b.page == null) return .{ .done = b.ended() }; // Nothing shown to go back to
            return .{ .redraw = .all };
        }
        if (b.trail.count > 1) return b.ask(b.trail.parent(), .back);
        return .{ .done = b.ended() };
    }

    /// Row `row` tapped: another page of the catalog opened, or an entry's card.
    fn chose(b: *Browsing, row: RowIs) screen.Step(u32) {
        assert(b.page != null); // Rows are a page's
        assert(b.step == .shown); // A page's rows are tapped once it's read
        const page = b.page.?;
        switch (row) {
            .search => {
                b.search = opds_search.make(b.a, b.title_buffer[0..b.title_len]);
                b.over = .search;
                return .{ .push = screen.open(&b.search, &b.search_ending) };
            },
            .previous => return b.ask(page.previous.?, .replace),
            .next => return b.ask(page.next.?, .replace),
            .entry => |index| {
                const item = page.items[index];
                // A section, offering no book: its page; a book, or anything else: its card
                if (item.file == null) {
                    if (item.catalog) |leads| return b.ask(leads, .open);
                }
                return b.open_card(index);
            },
        }
    }

    /// Entry `index`'s card: its title, its author (or its site), its summary under them,
    /// then Download, when it offers a book freely, and Cancel.
    /// Its cover beside its title once it comes (screens/cover_card.zig), where it gives
    /// one. Its rows' text is the page's, kept in the budget while the card is open.
    fn open_card(b: *Browsing, index: u32) screen.Step(u32) {
        assert(b.page != null);
        const a = b.a;
        const item = b.page.?.items[index];
        b.entry = index;
        // Its file, or its complete entry's: one leading to a page opens it (`chose`)
        const offered = b.page.?.offered(index) != .none;
        b.card_rows[0] = if (offered)
            .{ .label = "Download" }
        else
            .{ .label = "Not offered to download freely", .quiet = true };
        b.card_options[0] = if (offered) .download else .none;
        b.card_rows[1] = .{ .label = "Cancel" };
        b.card_options[1] = .none;
        const subtitle = if (item.author.len > 0) item.author else url.host(item.address);
        b.under = a.display.keep_screen();
        const title = b.entry_title(index);
        b.card = cover_card.over(a, b.under, title, subtitle, &b.card_rows, .{
            .picture = item.cover,
            .about = item.summary,
        });
        b.over = .card;
        return .{ .push = screen.open(&b.card, &b.card_ending) };
    }

    /// The screen over it ended: an entry's card, or the words to search for.
    pub fn on_resume(b: *Browsing) !screen.Step(u32) {
        assert(b.step == .shown);
        assert(b.page != null); // Both open over a page
        return switch (b.over) {
            .card => b.card_ended(),
            .search => b.search_ended(),
        };
    }

    /// The words to search for typed, or not: the catalog's results for them fetched,
    /// from its template, or once its description says where (`described`).
    fn search_ended(b: *Browsing) screen.Step(u32) {
        assert(b.search_ending != null);
        const search = b.search_of().?; // Offered only for a page with a search
        const query = switch (b.search_ending.?) {
            .done => |query| query,
            .closed, .interrupted => return .{ .redraw = .all },
        };
        b.terms = query;
        switch (search) {
            .description => |address| return b.ask(address, .describe),
            .template => |address| {
                var buffer: [opensearch.fill_bytes_max]u8 = undefined;
                const t: opensearch.Template = .{ .address = address };
                const filled = opensearch.fill_into(&buffer, t, b.terms.slice());
                return b.ask(filled orelse return b.said(search_unusable), .open);
            },
        }
    }

    /// The card of an entry ended: its book got, if Download was tapped, else the page
    /// as it was.
    fn card_ended(b: *Browsing) screen.Step(u32) {
        assert(b.card_ending != null); // Its card ended
        assert(b.step == .shown);
        cover_card.ended(&b.card);
        card_screen.closed_quietly(b.a, b.under);
        const picked = card_screen.picked(Option, b.card_ending.?, &b.card_options) orelse .none;
        switch (picked) {
            .none => return .{ .redraw = .all },
            .download => return b.download(b.entry),
        }
    }

    /// What entry `index` of the page shown gives to download got (`feed.Feed.offered`),
    /// under a card saying so over the page.
    fn download(b: *Browsing, index: u32) screen.Step(u32) {
        assert(b.step == .shown);
        assert(b.book.job == null);
        const address = switch (b.page.?.offered(index)) {
            .none => unreachable, // Download is offered only for an entry giving one
            .file => |address| set: {
                b.getting = .file;
                break :set address;
            },
            .entry => |address| set: {
                b.getting = .complete;
                break :set address;
            },
        };
        if (address.len > b.getting_buffer.len) return b.not_opened(.other); // Past any fetched
        @memcpy(b.getting_buffer[0..address.len], address);
        b.getting_len = @intCast(address.len);
        b.entry = index;
        b.under = b.a.display.keep_screen();
        b.step = .downloading;
        b.about_len = 0;
        return b.download_ticked(os.now_us());
    }

    /// The book being got a step on: Wi-Fi asked for, then its complete entry fetched,
    /// where that's what's got, then its fetch started, then, once it's over,
    /// what came of it said.
    fn download_ticked(b: *Browsing, now: u64) screen.Step(u32) {
        assert(b.step == .downloading);
        assert(b.page != null);
        if (b.book.job == null and b.job == null) {
            switch (b.going.poll(b.a, now)) {
                .airplane => return b.said(airplane_said),
                .no_wifi => return b.said(no_wifi_said),
                .waiting => return .{ .redraw = .all },
                .connected => return b.download_started(now),
            }
        }
        if (b.job != null) return b.complete_ticked(now);
        if (b.book.waiting(now)) return .stay;
        const outcome = b.book.tick(now) orelse return .stay;
        log.info("catalog book: {s}", .{@tagName(outcome)});
        switch (outcome) {
            .book => {
                b.saved += 1;
                const item = b.page.?.items[b.entry];
                const folder = b.folder_buffer[0..b.folder_len]; // As `saved_in` names it
                const kept_as = b.book.saved_file();
                opds_catalogs.note_saved(
                    b.a.state_dir,
                    b.catalog_key,
                    item.address,
                    folder,
                    kept_as,
                );
                var buffer: [about_bytes_max]u8 = undefined;
                const title = b.entry_title(b.entry);
                return b.said(line_of(&buffer, "Saved in Catalogs: {s}", .{title}));
            },
            .not_book => return b.said("What came wasn't a book noface opens."),
            .not_fetched => |failure| return b.said(failure.said()),
            .too_long => return b.said("The book took too long to fetch."),
            .not_saved => return b.said("The book couldn't be saved."),
        }
    }

    /// Wi-Fi on: the entry's complete entry fetched, as a page's fetch is; or the book
    /// got fetched into the catalog's folder of the Catalogs folder, named after the
    /// entry.
    fn download_started(b: *Browsing, now: u64) screen.Step(u32) {
        assert(b.step == .downloading);
        assert(b.book.job == null);
        const a = b.a;
        const getting = b.getting_buffer[0..b.getting_len];
        switch (b.getting) {
            .complete => {
                var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
                const folder = path_in(&folder_buffer, a.state_dir, fetch_folder) catch
                    return b.not_opened(.other);
                const most = feed.list_bytes_max;
                b.job = article_download.fetch(folder, getting, most, now + page_us_max) orelse
                    return b.not_opened(.other);
                return .{ .redraw = .all };
            },
            .file => {},
        }
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = b.saved_in(&folder_buffer) catch
            return b.said("The book couldn't be saved.");
        const title = b.entry_title(b.entry);
        if (!b.book.start(a.state_dir, folder, getting, title, now)) {
            return b.said("The book couldn't be saved.");
        }
        return .{ .redraw = .all };
    }

    /// The entry's complete entry a tick on: once it's fetched, the file it gives freely
    /// got, as its own Download would (`feed.Feed.offered`), or why none is.
    fn complete_ticked(b: *Browsing, now: u64) screen.Step(u32) {
        assert(b.getting == .complete);
        assert(b.job != null);
        const result = b.job.?.tick(now) orelse return .stay;
        b.job = null;
        switch (result) {
            .done => {},
            .failure => |failure| return b.not_opened(failure),
            .too_long => return b.not_opened(.too_slow),
        }
        if (!b.complete_file()) return b.said("The catalog doesn't give this book freely.");
        b.getting = .file;
        return b.download_started(now);
    }

    /// The file the complete entry fetched carries made what's got: the entry read as a
    /// feed of its one entry (feed.zig `read`), over the page shown, and let go of
    /// after, so only it stays. Whether there's one: never another entry's, as what
    /// came may be a feed of other books.
    fn complete_file(b: *Browsing) bool {
        assert(b.getting == .complete);
        assert(b.job == null);
        var fetched_buffer: [file.own_path_bytes_max]u8 = undefined;
        var shown_buffer: [file.own_path_bytes_max]u8 = undefined;
        const paths = b.page_paths(&fetched_buffer, &shown_buffer) catch return false;
        const mark = b.budget.mark();
        defer b.budget.rewind(mark);
        const complete = b.read_page(paths.fetched, b.getting_buffer[0..b.getting_len]) orelse
            return false;
        if (complete.items.len != 1) return false; // No one entry
        const given = complete.items[0].file orelse return false;
        if (given.len > b.getting_buffer.len) return false; // Past any fetched
        @memcpy(b.getting_buffer[0..given.len], given);
        b.getting_len = @intCast(given.len);
        return true;
    }

    /// The page at `address` fetched, for `wanted`, as soon as Wi-Fi is on.
    fn ask(b: *Browsing, address: []const u8, wanted: Wanted) screen.Step(u32) {
        assert(b.step == .shown);
        assert(url.fetchable(address));
        if (address.len > b.target_buffer.len) return b.not_opened(.other); // Past any fetched
        b.aim(address, wanted);
        return b.connect(os.now_us());
    }

    /// The page at `address`, for `wanted`, the next fetched.
    fn aim(b: *Browsing, address: []const u8, wanted: Wanted) void {
        assert(address.len <= b.target_buffer.len);
        assert(b.job == null);
        @memcpy(b.target_buffer[0..address.len], address); // May be in the budget, reset
        b.target_len = @intCast(address.len);
        b.wanted = wanted;
        b.step = .connecting;
        b.about_len = 0;
    }

    /// Every second: Wi-Fi waited for, then the page's fetch.
    pub fn on_tick(b: *Browsing) !screen.Step(u32) {
        assert(b.title_len > 0);
        // A page's fetch runs while one's fetched, or a complete entry's while a book's got
        if (b.step == .shown or b.step == .connecting) assert(b.job == null);
        const now = os.now_us();
        return switch (b.step) {
            .shown => .stay,
            .connecting => b.connect(now),
            .fetching => b.fetch_ticked(now),
            .downloading => b.download_ticked(now),
        };
    }

    /// Wi-Fi asked for, or waited for: once it's on, the page's fetch started.
    fn connect(b: *Browsing, now: u64) screen.Step(u32) {
        assert(b.step == .connecting);
        assert(b.job == null);
        switch (b.going.poll(b.a, now)) {
            .airplane => return b.said(airplane_said),
            .no_wifi => return b.said(no_wifi_said),
            .waiting => return .{ .redraw = .all },
            .connected => {},
        }
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = path_in(&folder_buffer, b.a.state_dir, fetch_folder) catch
            return b.not_opened(.other);
        const most = feed.list_bytes_max;
        b.job = article_download.fetch(folder, b.target(), most, now + page_us_max) orelse
            return b.not_opened(.other);
        b.step = .fetching;
        return .{ .redraw = .all };
    }

    /// The page's fetch a tick on: once it's over, the page read, or why it couldn't be.
    fn fetch_ticked(b: *Browsing, now: u64) screen.Step(u32) {
        assert(b.step == .fetching);
        assert(b.job != null);
        const result = b.job.?.tick(now) orelse return .stay;
        b.job = null;
        return switch (result) {
            .done => b.arrived(),
            .failure => |failure| b.not_opened(failure),
            .too_long => b.not_opened(.too_slow),
        };
    }

    /// The page fetched read in place of the one shown, and kept as the page shown; one
    /// that's no catalog's page leaves the one shown, read again.
    fn arrived(b: *Browsing) screen.Step(u32) {
        assert(b.job == null);
        assert(b.step == .fetching);
        if (b.wanted == .describe) return b.described();
        b.budget.reset(.give_back); // Only one page in memory
        b.page = null;
        var fetched_buffer: [file.own_path_bytes_max]u8 = undefined;
        var shown_buffer: [file.own_path_bytes_max]u8 = undefined;
        const paths = b.page_paths(&fetched_buffer, &shown_buffer) catch
            return b.not_opened(.other);
        b.page = b.read_page(paths.fetched, b.target());
        if (b.page == null) {
            log.info("catalog: no page", .{});
            if (b.trail.count > 0) b.page = b.read_page(paths.shown, b.trail.top());
            return b.said("There's no catalog page at that address.");
        }
        // Ignored: unkept, a page read badly next shows nothing in its place
        _ = linux.rename(paths.fetched, paths.shown);
        b.moved();
        log.info("catalog page: {d} entries", .{b.page.?.items.len});
        b.step = .shown;
        b.going.give_back(b.a);
        return .{ .redraw = .all };
    }

    /// The catalog's search description fetched: the address of its results for the
    /// words typed worked out from it (web/opensearch.zig), and fetched as a page opened.
    /// Read in the budget over the page shown, which stays till the results come.
    fn described(b: *Browsing) screen.Step(u32) {
        assert(b.wanted == .describe);
        assert(b.terms.len > 0);
        const alloc = b.budget.allocator();
        var fetched_buffer: [file.own_path_bytes_max]u8 = undefined;
        var shown_buffer: [file.own_path_bytes_max]u8 = undefined;
        const paths = b.page_paths(&fetched_buffer, &shown_buffer) catch
            return b.said(search_unusable);
        if (file.size_of(paths.fetched) > feed.list_bytes_max) return b.said(search_unusable);
        const data = file.read_whole(alloc, paths.fetched) catch return b.said(search_unusable);
        const read = opensearch.template(alloc, data, b.target()) catch null;
        const t = read orelse return b.said(search_unusable);
        const results = opensearch.filled(alloc, t, b.terms.slice()) catch null;
        log.info("catalog search: {s}", .{if (results != null) "found" else "unusable"});
        b.step = .shown; // Asked for anew
        return b.ask(results orelse return b.said(search_unusable), .open);
    }

    /// The trail moved as the page read was wanted, and its rows shown from the page
    /// of them it was left on, or their first.
    fn moved(b: *Browsing) void {
        assert(b.page != null);
        assert(b.wanted != .describe); // Read as a description, never a page (`described`)
        switch (b.wanted) {
            .describe => unreachable, // Asserted above
            .open => {
                b.trail.push(b.target(), b.rows.page);
                b.rows.page = 0;
            },
            .replace => {
                b.trail.replace_top(b.target());
                b.rows.page = 0;
            },
            .back => {
                const left_on = b.trail.pop();
                b.rows.page = @min(left_on, goto.two_lines.page_count(row_count(b.shape())) - 1);
            },
        }
        assert(b.rows.page < goto.two_lines.page_count(row_count(b.shape())));
    }

    /// The paths of a page fetched, and of the page shown.
    fn page_paths(
        b: *const Browsing,
        fetched_buffer: *[file.own_path_bytes_max]u8,
        shown_buffer: *[file.own_path_bytes_max]u8,
    ) !struct { fetched: [:0]const u8, shown: [:0]const u8 } {
        assert(b.a.state_dir.len > 0);
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = try path_in(&folder_buffer, b.a.state_dir, fetch_folder);
        const fetched_path = try path_in(fetched_buffer, folder, fetched.fetched_name);
        const shown_path = try path_in(shown_buffer, b.a.state_dir, shown_name);
        assert(fetched_path.len > folder.len);
        return .{ .fetched = fetched_path, .shown = shown_path };
    }

    /// The page in the file at `path`, fetched from `address`, read into the budget:
    /// null for one that's no list, past a list's most, or can't be read.
    fn read_page(b: *Browsing, path: [:0]const u8, address: []const u8) ?feed.Feed {
        assert(url.fetchable(address));
        if (file.size_of(path) > feed.list_bytes_max) return null;
        const alloc = b.budget.allocator();
        const data = file.read_whole(alloc, path) catch return null;
        const page = feed.read(alloc, data, address) catch return null;
        if (page) |read| assert(read.items.len <= feed.items_max);
        return page;
    }

    /// A fetch that failed with `failure`: the page shown kept, saying why.
    fn not_opened(b: *Browsing, failure: fetched.Failure) screen.Step(u32) {
        assert(b.job == null);
        log.info("catalog: {s}", .{@tagName(failure)});
        return b.said(failure.said());
    }

    /// `text` said under the heading, the page shown kept, what was asked for done
    /// with.
    fn said(b: *Browsing, text: []const u8) screen.Step(u32) {
        assert(text.len > 0);
        assert(b.job == null);
        b.about_len = @intCast(unicode.copy_cut(&b.about_buffer, text).len);
        b.step = .shown;
        b.going.give_back(b.a);
        return .{ .redraw = .all };
    }

    /// The end, however it came: a fetch stopped, the region given back, Wi-Fi and the
    /// device as they were, the pages' files taken out. How many books it saved.
    fn ended(b: *Browsing) u32 {
        assert(b.title_len > 0);
        if (b.job) |*job| job.cancel();
        b.job = null;
        if (b.book.job != null) b.book.cancel();
        b.budget.reset(.give_back);
        b.page = null;
        b.going.give_back(b.a);
        var fetched_buffer: [file.own_path_bytes_max]u8 = undefined;
        var shown_buffer: [file.own_path_bytes_max]u8 = undefined;
        if (b.page_paths(&fetched_buffer, &shown_buffer)) |paths| {
            _ = linux.unlink(paths.fetched); // Ignored: the next fetch empties its folder
            _ = linux.unlink(paths.shown); // Ignored: written over by the next page shown
        } else |_| {} // Ignored: never written, with paths too long to make
        assert(b.a.regions.book.empty());
        log.info("catalog: {d} saved", .{b.saved});
        return b.saved;
    }
};

/// The line under an entry's title: who wrote it, else what's said of it (as Project
/// Gutenberg's lists give a book's author), then what its file's link names the file, as
/// a book's editions differ by it (feed.zig `Item`), the two written in `out`.
fn about_of(item: feed.Item, out: *[about_bytes_max]u8) []const u8 {
    const said = if (item.author.len > 0) item.author else item.summary;
    if (item.file_name.len == 0) return said;
    if (said.len == 0) return item.file_name;
    const first = unicode.copy_cut(out, said);
    const between = unicode.copy_cut(out[first.len..], about_between);
    const rest = unicode.copy_cut(out[first.len + between.len ..], item.file_name);
    const length = first.len + between.len + rest.len;
    assert(length <= out.len);
    assert(length > 0);
    return out[0..length];
}

/// The most the line under the heading takes, a failure's words or a title saved, and
/// the line under an entry's title (`about_of`): past it, cut, as the line is anyway.
const about_bytes_max = 160;
/// Between who wrote an entry and its file's name, as the library writes its bylines.
const about_between = "  \u{b7}  ";
/// An entry's note of its ISBN, beside its title: the word, and the number.
const isbn_note = "ISBN ";
const isbn_note_bytes_max = isbn_note.len + feed.isbn_len_max;

test "the trail keeps its root, drops the oldest after it when full, and goes back" {
    var trail: Trail = .{};
    trail.push("https://c.example/", 0);
    for (1..trail_max) |i| {
        var buffer: [32]u8 = undefined;
        trail.push(try std.fmt.bufPrint(&buffer, "https://c.example/{d}", .{i}), @intCast(i));
    }
    try std.testing.expectEqual(@as(u32, trail_max), trail.count);
    trail.push("https://c.example/deep", 9);
    try std.testing.expectEqual(@as(u32, trail_max), trail.count);
    try std.testing.expectEqualStrings("https://c.example/", trail.slot(0)); // The root kept
    try std.testing.expectEqualStrings("https://c.example/2", trail.slot(1)); // 1 let go of
    try std.testing.expectEqualStrings("https://c.example/deep", trail.top());
    trail.replace_top("https://c.example/deep?page=2");
    try std.testing.expectEqualStrings("https://c.example/deep?page=2", trail.top());
    try std.testing.expectEqualStrings("https://c.example/7", trail.parent());
    try std.testing.expectEqual(@as(u32, 9), trail.pop()); // The rows' page it was left on
    try std.testing.expectEqualStrings("https://c.example/7", trail.top());
}

test "a page's rows are its search, its previous page, its entries, then its next" {
    const all: Shape = .{ .search = true, .previous = true, .entries = 2, .next = true };
    try std.testing.expectEqual(@as(u32, 5), row_count(all));
    try std.testing.expectEqual(RowIs.search, row_at(all, 0));
    try std.testing.expectEqual(RowIs.previous, row_at(all, 1));
    try std.testing.expectEqual(RowIs{ .entry = 0 }, row_at(all, 2));
    try std.testing.expectEqual(RowIs{ .entry = 1 }, row_at(all, 3));
    try std.testing.expectEqual(RowIs.next, row_at(all, 4));
    const plain: Shape = .{ .search = false, .previous = false, .entries = 1, .next = false };
    try std.testing.expectEqual(@as(u32, 1), row_count(plain));
    try std.testing.expectEqual(RowIs{ .entry = 0 }, row_at(plain, 0));
}

test "an entry's line says who wrote it, then its file's name when its link gives one" {
    var out: [about_bytes_max]u8 = undefined;
    const plain: feed.Item = .{ .address = "https://c.example/1", .title = "T", .author = "A" };
    try std.testing.expectEqualStrings("A", about_of(plain, &out));
    var named = plain;
    named.file_name = "EPUB3";
    try std.testing.expectEqualStrings("A  \u{b7}  EPUB3", about_of(named, &out));
    named.author = "";
    try std.testing.expectEqualStrings("EPUB3", about_of(named, &out));
    const many: [about_bytes_max]u8 = @splat('a');
    var long = plain;
    long.author = &many;
    long.file_name = "EPUB3";
    try std.testing.expectEqual(about_bytes_max, about_of(long, &out).len); // Cut, as shown
}
