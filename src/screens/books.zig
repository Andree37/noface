//! The books in the library: the device's own, listed by its catalog (the family's,
//! src/platform.zig `catalog`), and EPUBs copied over the cable, found here.
//!
//! They're kept in an index on the user drive (library/index.zig), built when what
//! it's built from changes, and mapped; their ids are sorted in memory, 8 bytes a book,
//! so there's no number of books the library won't list. The screens see a `Library`:
//! its arrangement (`Look`), the book to continue, and the books of a page read back
//! into the caller's `PageBooks`, each an entry with its texts beside it.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.books);
const memory = @import("../base/memory.zig");
const catalog = @import("../model/catalog.zig");
const search = @import("../model/search.zig");
const journal = @import("../model/journal.zig");
const file = @import("../sys/file.zig");
const calls = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const process = @import("../sys/process.zig");
const test_paths = @import("../sys/test_paths.zig");
const state = @import("../sys/state.zig");
const platform = @import("../platform.zig");
const heartbeat = @import("../sys/heartbeat.zig");
const hidden = @import("../model/hidden.zig");
const overrides = @import("../model/series_override.zig");
const files = @import("../library/files.zig");
const index = @import("../library/index.zig");
const builder = @import("../library/builder.zig");
const view = @import("../library/view.zig");
const library_ui = @import("../ui/library.zig");
const covers = @import("../ui/covers.zig");
const page_cache = @import("../layout/page_cache.zig");
const Fonts = @import("../ui/fonts.zig").Fonts;
const style = @import("../ui/style.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const Page = @import("../gfx/page.zig").Page;
const png_write = @import("../gfx/png_write.zig");
const pdf_cover = @import("../render/cover.zig");
const zip_write = @import("../epub/zip_write.zig");
const decoder_memory = @import("../gfx/decoder_memory.zig");
const worker = @import("../sys/worker.zig");
const picture_header = @import("../gfx/picture_header.zig");
const formats = @import("../formats.zig");
const app = @import("../app.zig");
const setup = @import("../setup.zig");

/// The most books the library takes: past any device's storage (see index.zig).
pub const books_max = index.books_max;

/// What the library takes of the library's region, beside the shared buffers: its
/// books read back, a page and a few more, each with its texts.
pub const library_bytes = @sizeOf(State);

/// What the shared buffers take of the library's region, at most.
pub const shared_bytes_max: u64 = view.Shared.bytes_max;

/// The size a book's cover is saved at: the hero's, the largest the library shows.
const cover_size: builder.CoverSize = .{
    .width = style.cover.hero_width,
    .height = style.cover.hero_height,
};

/// Where a library is read from, and the memory it's read into.
pub const Sources = struct {
    shared: *view.Shared,
    budget: *memory.Budget, // The library's: outlives it
    scratch: *memory.Budget, // Bump: each EPUB as it's read, and a walk's folders
    cover_scratch: *memory.Budget, // Bump: a cover being made, lent to it alone
    cover_decoders: *memory.Budget, // Bump: where that cover's pictures are decoded
    work: *worker.Worker, // Where a cover is made: beside the event loop, or in turn
    catalog: catalog.Source, // The device's own list of books, and how it's read
    documents: []const u8, // Where EPUBs are found
    state_dir: []const u8, // Each book's place and cover, and the index's folder
    heartbeat: ?[*:0]const u8, // As `builder.Places.heartbeat`: null in the tests
};

/// What tells that the device's catalog changed without reading it: the size and change
/// time of each file it has watched (none where there's no catalog).
pub const CatalogFacts = struct {
    files: [watched.len]?calls.Facts = @splat(null),

    const watched = platform.catalog.watched;

    pub fn read() CatalogFacts {
        var facts: CatalogFacts = .{};
        for (watched, &facts.files) |path, *facts_now| facts_now.* = file.facts_of(path);
        assert(facts.files.len == watched.len);
        return facts;
    }
};

/// What a download being watched is up to.
pub const Download = enum {
    /// No file it has as coming is whole, and the catalog hasn't changed since the list
    /// was exported.
    waiting,
    /// A file it has as coming is whole: build the index again to list it as here.
    arrived,
    /// The catalog changed: export the list and read it again to learn what, if anything.
    catalog_changed,
};

/// What tells two readings of the library apart on screen: the build, and how many
/// books are on the device and coming down.
pub const Shelf = struct { generation: u64, local: u32, downloading: u32 };

/// A page of books read back (`Library.read_page`), the caller's: each book's record
/// with its texts, and the books as entries to draw, the first `filled` of each, of
/// library page `page`.
pub const PageBooks = struct {
    slots: [library_ui.page_books_max]index.Slot = @splat(.{}),
    entries: [library_ui.page_books_max]catalog.Entry = undefined,
    filled: u32 = 0,
    page: ?u32 = null, // Null: none read into it yet

    /// The books read back, as entries to draw.
    pub fn books(p: *PageBooks) []catalog.Entry {
        assert(p.filled <= p.entries.len);
        if (p.filled > 0) assert(p.slots[p.filled - 1].holds());
        return p.entries[0..p.filled];
    }

    /// Book `i` of them, picked to read or act on.
    pub fn picked(p: *PageBooks, i: u32) Picked {
        const entry = p.book(i);
        return .{ .id = p.slots[i].id.?, .entry = entry }; // `book` asserts it holds one
    }

    /// Book `i` of them, as read back.
    pub fn book(p: *PageBooks, i: u32) *catalog.Entry {
        assert(i < p.filled);
        assert(p.slots[i].holds());
        return &p.entries[i];
    }
};

/// A book picked from the library to read or act on: its record's id, which what it
/// changes is saved back by, and its entry as read back.
/// Its entry is the library's or the caller's `PageBooks`', read only, and good until
/// that slot is read again (another page, search or next book).
pub const Picked = struct { id: u32, entry: *const catalog.Entry };

/// How the library's books are arranged: in what order, and which of them a filter and
/// a search (`words`, none when empty) let through, the hidden filter the hidden books
/// alone (`part`). The library's own, one for its life, which the screens read
/// (`Library.look`) and change whole (`Library.arrange`, `Library.unlock_hidden`).
pub const Look = struct {
    order: catalog.Order = .recent,
    filter: catalog.Filter = .all,
    words: search.Query = .{},
    /// The reading lists the articles shown are of, and whose waiting items the
    /// Articles' button counts and gets: every list's, or one's alone.
    lists: catalog.Lists = .every,

    /// What holds of a look: a search looks through the books listed, never the hidden,
    /// and one reading list is shown of the articles alone.
    fn invariants(look: *const Look) void {
        assert(look.words.len <= look.words.buf.len);
        if (look.filter == .hidden) assert(look.words.len == 0);
        if (look.lists == .one) assert(look.filter == .articles);
    }

    /// The index's run of ids the look's books are among: the hidden filter's, the
    /// hidden books' own, which no other look ever meets (library/index.zig `Part`).
    fn part(look: *const Look) index.Part {
        look.invariants();
        return switch (look.filter) {
            .hidden => .hidden,
            .all, .unread, .read, .downloaded, .articles => .listed,
        };
    }
};

/// The most covers a library page shows: its grid's and the first page's hero's.
pub const page_covers_max = library_ui.page_books_max + covers.hero_per_page;

/// The most covers the library screen asks to have made while one page is shown: those
/// of every page it keeps drawn, the one shown and those either side
/// (screens/library.zig `prepare_near`), each asked by a step of its own.
pub const covers_asked_max = page_cache.slots * page_covers_max;

/// The books whose cover couldn't be made for now (`builder.Made.later`: no memory, a
/// full drive), by id, the latest over the oldest: not tried again while they're here,
/// so a cover that won't make isn't tried at every step, each a picture decoded or a
/// PDF's page drawn. As many as the library screen asks for while one page is shown
/// (`covers_asked_max`), so those of every page it keeps drawn fit at once, none pushed
/// out to be tried again before the rest are. An id names another book once the
/// library is read again: emptied then (`clear`).
const CoversLater = struct {
    ids: [covers_asked_max]?u32 = @splat(null),
    next: u32 = 0,

    /// Notes that book `id`'s cover couldn't be made for now.
    fn note(later: *CoversLater, id: u32) void {
        assert(later.next < later.ids.len);
        assert(!later.has(id));
        later.ids[later.next] = id;
        later.next = (later.next + 1) % @as(u32, later.ids.len);
    }

    /// Whether book `id`'s cover couldn't be made for now, lately.
    fn has(later: *const CoversLater, id: u32) bool {
        assert(later.next < later.ids.len);
        for (later.ids) |noted| {
            if (noted == id) return true;
        }
        return false;
    }

    /// None noted, as the library is read again: its ids are that reading's.
    fn clear(later: *CoversLater) void {
        later.* = .{};
        assert(later.next == 0);
    }
};

/// A library's index open, its arrangement, and its books read back: one block of the
/// library's region.
/// A book's cover being made by the worker (`Library.make_cover`): what it's made from,
/// copied in, and the memory it's made in, lent to it alone, so the worker touches
/// nothing the event loop does; and what came of it, read once it's taken back.
const CoverJob = struct {
    id: u32 = 0, // The book's record, its cover written into it once made
    /// The build of the index `id` is a record of (`index.Header.generation`): an index
    /// built again meanwhile may give it to another book.
    generation: u64 = 0,
    book: Path = .{},
    cover: Path = .{},
    scratch: ?*memory.Budget = null, // The covers' scratch, while it's posted
    decoders: ?*memory.Budget = null, // The covers' decoders, while it's posted
    made: builder.Made = .later,

    /// A path copied in: as long as the index keeps one (`files.path_bytes_max`).
    const Path = struct {
        bytes: [files.path_bytes_max + 1]u8 = undefined,
        len: u32 = 0,

        fn of(text: []const u8) Path {
            assert(text.len > 0);
            assert(text.len <= files.path_bytes_max); // Cut to it as the index keeps it
            var p: Path = .{ .len = @intCast(text.len) };
            @memcpy(p.bytes[0..text.len], text);
            p.bytes[text.len] = 0;
            return p;
        }

        fn path(p: *const Path) [:0]const u8 {
            assert(p.len > 0);
            assert(p.bytes[p.len] == 0);
            return p.bytes[0..p.len :0];
        }
    };

    fn job(j: *CoverJob) worker.Job {
        assert(j.scratch != null);
        assert(j.decoders != null);
        assert(j.made == .later); // Nothing made yet
        return .{ .context = j, .run = run };
    }

    /// Makes the cover, on the worker's thread where it runs beside.
    fn run(context: *anyopaque) void {
        const j: *CoverJob = @ptrCast(@alignCast(context));
        const scratch = j.scratch.?;
        const decoders = j.decoders.?;
        assert(scratch.live == 0);
        assert(decoders.live == 0);
        const book = j.book.path();
        const cover = j.cover.path();
        j.made = builder.make_cover(scratch, decoders, book, cover, cover_size, formats.kind);
        assert(scratch.live == 0); // Rewound as it returned
        assert(decoders.live == 0);
    }
};

const State = struct {
    ix: ?index.Index = null, // Null for a library whose index won't read
    dir_buffer: [files.path_bytes_max]u8 = undefined,
    dir_len: u32 = 0,
    /// The device's catalog as it was just before the book list was last exported, the
    /// list read from it since: a change after that is new. None as a library opens, so
    /// its first look at the catalog exports the list once, whatever came meanwhile.
    catalog_seen: CatalogFacts = .{},
    /// A book the index has as coming down is whole: the next load builds the index
    /// again, which lists it as here, though nothing it's built from changed.
    build_again: bool = false,
    look: Look = .{},
    /// The shared items hold every book of the look's part in its order: false once
    /// they're sorted otherwise, or a book saved may have moved.
    sorted: bool = false,
    count: u32 = 0, // Books let through
    hero_slot: index.Slot = .{},
    next_slot: index.Slot = .{}, // The book after the one just read
    search_slots: [search_sheet.max_rows]index.Slot = @splat(.{}),
    search_entries: [search_sheet.max_rows]catalog.Entry = undefined,
    search_filled: u32 = 0,
    /// The books whose cover couldn't be made for now (`CoversLater`).
    covers_later: CoversLater = .{},
    /// The cover being made, the worker's while it's posted (`Library.make_cover`).
    cover_job: CoverJob = .{},

    fn dir(s: *const State) []const u8 {
        assert(s.dir_len > 0);
        assert(s.dir_len <= s.dir_buffer.len);
        return s.dir_buffer[0..s.dir_len];
    }

    /// The index, when one is open.
    fn opened(s: *State) ?*index.Index {
        if (s.ix) |*ix| return ix;
        return null;
    }

    /// What the look lets through, with the articles in `documents`, as
    /// `view.count_through` tests each book.
    fn through(s: *const State, documents: []const u8) catalog.Through {
        s.look.invariants();
        assert(documents.len > 0);
        return .{
            .filter = s.look.filter,
            .words = s.look.words.words(),
            .documents = documents,
            .lists = &s.look.lists,
        };
    }
};

pub const Library = struct {
    shared: *view.Shared,
    sources: Sources,
    state: *State, // In the library's region, on its budget

    pub fn deinit(l: *Library) void {
        assert(l.sources.budget.live >= @sizeOf(State));
        assert(l.shared.in_use);
        l.settle_cover(); // Its record written in the index, before it closes
        if (l.state.opened()) |ix| ix.close();
        l.sources.budget.allocator().destroy(l.state);
        l.shared.in_use = false;
    }

    pub fn count(l: *const Library) u32 {
        assert(l.state.count <= books_max);
        return l.state.count;
    }

    pub fn local_count(l: *const Library) u32 {
        return l.shelf().local;
    }

    pub fn downloading_count(l: *const Library) u32 {
        return l.shelf().downloading;
    }

    pub fn shelf(l: *const Library) Shelf {
        const ix = l.state.ix orelse return .{ .generation = 0, .local = 0, .downloading = 0 };
        const header = &ix.header;
        assert(header.local <= header.records());
        assert(header.downloading <= header.records());
        return .{
            .generation = header.generation(),
            .local = header.local,
            .downloading = header.downloading,
        };
    }

    /// Whether a download watched has arrived: a file the index says is coming now
    /// whole, or the catalog changed at all (it may not have marked one when the library
    /// was read, a book may have come by a sync, and a flag can stay stuck on one long
    /// done). The whole catalog is exported and read again only once either says so.
    pub fn watch_download(l: *Library) Download {
        const s = l.state;
        assert(l.shared.in_use);
        // No index: it was tried as the library was read, and a timer doesn't build again
        // what failed; the next reload (an action, a wake) tries once more
        const ix = s.opened() orelse return .waiting;
        assert(ix.header.downloading <= ix.header.records());
        if (ix.header.downloading > 0) {
            for (0..ix.header.records()) |id| {
                // Its number first: the texts (a page of the drive each) only of one coming
                if (ix.numbers(@intCast(id)).availability != .downloading) continue;
                const e = ix.entry(@intCast(id));
                if (l.sources.catalog.downloaded(e.path)) return .arrived;
            }
        }
        if (!l.catalog_changed()) return .waiting;
        return .catalog_changed;
    }

    /// The device's catalog taken as seen as it is now: an export found nothing new in it.
    /// `before`, the catalog as read just before an export, taken as seen: what the
    /// export wrote out is the list read now. Never the catalog read after it, which a
    /// book landing during the export would leave unseen.
    pub fn saw_catalog(l: *Library, before: CatalogFacts) void {
        assert(l.shared.in_use);
        l.state.catalog_seen = before;
    }

    /// The index built again at the next reload: a download it has as coming is whole.
    pub fn arrived(l: *Library) void {
        assert(l.shared.in_use);
        l.state.build_again = true;
    }

    /// Whether the device's catalog changed since the library was read: a look at each
    /// of its files' size and time, cheap enough for every tick.
    pub fn catalog_changed(l: *const Library) bool {
        assert(l.shared.in_use);
        return !std.meta.eql(CatalogFacts.read(), l.state.catalog_seen);
    }

    /// How the books are arranged now.
    pub fn look(l: *const Library) *const Look {
        l.state.look.invariants();
        return &l.state.look;
    }

    /// Arranges the books by `look_new`: which are let through, how many, and the book
    /// to continue, which only the books listed lead with. The hidden books are kept in
    /// sight here only while they show already, never brought into it: that's
    /// `unlock_hidden`'s, once their PIN is entered, and any other filter puts them
    /// behind it again.
    pub fn arrange(l: *Library, look_new: Look) void {
        if (look_new.filter == .hidden) assert(l.state.look.filter == .hidden);
        l.arranged(look_new);
    }

    /// The hidden books shown, arranged by `look_new`, whose filter is theirs: called by
    /// the library screen alone, once their PIN was entered (screens/pin.zig). The one
    /// way they come into sight.
    pub fn unlock_hidden(l: *Library, look_new: Look) void {
        assert(look_new.filter == .hidden);
        assert(l.state.look.filter != .hidden); // Behind their PIN till now
        l.arranged(look_new);
    }

    /// The books laid out by `look_new`, as `arrange` and `unlock_hidden` allow it.
    fn arranged(l: *Library, look_new: Look) void {
        look_new.invariants();
        assert(l.shared.in_use);
        const s = l.state;
        // Another filter or search lets other books through, in the same order
        if (look_new.order != s.look.order or look_new.part() != s.look.part()) s.sorted = false;
        s.look = look_new;
        l.lay_out();
    }

    /// Sorts the books, unless they are already, and counts those the look lets through:
    /// the look as it is, never changed here. The one way a library is laid out.
    fn lay_out(l: *Library) void {
        const s = l.state;
        s.look.invariants();
        s.count = 0;
        s.hero_slot.id = null;
        // No index: loading or reloading tried to build one, and a drive that won't
        // take it leaves the library empty till the next reload
        const ix = s.opened() orelse return;
        const part = s.look.part();
        const all = l.shared.items[0..ix.header.ids(part).len];
        const in_order = if (s.sorted) all else view.sort(ix, l.shared.items, s.look.order, part);
        // The hidden books are shown on their own: none of them leads
        const hero_id = switch (part) {
            .listed => pick: {
                const listed: view.InPart = .{ .ix = ix, .part = .listed };
                const place = catalog.pick_hero(listed) orelse break :pick null;
                break :pick listed.id(place);
            },
            .hidden => null,
        };
        if (hero_id) |h| ix.read(h, &s.hero_slot);
        // While searching, every match is listed, the hero too
        // A heading in the hero's place lists every book, the hero's too
        const headed = library_ui.heads(s.look.filter, s.look.words.words());
        const leave_out = if (headed) null else hero_id;
        const by_id: view.ById = .{ .ix = ix };
        s.count = view.count_through(by_id, in_order, s.through(l.sources.documents), leave_out);
        s.sorted = true;
        assert(s.count <= in_order.len);
        // The hero leads, ahead of the list, unless a search lists every match
        if (leave_out != null) assert(s.count < in_order.len);
    }

    /// The shared items sorted and counted for this library's arrangement, as each
    /// change to it lays it out again at once (`lay_out`).
    fn sorted(l: *const Library, ix: *const index.Index) []const index.Item {
        const s = l.state;
        assert(&s.ix.? == ix); // This library's own index, open
        assert(s.sorted);
        return l.shared.items[0..ix.header.ids(s.look.part()).len];
    }

    /// The hero, picked to read or act on.
    pub fn hero_picked(l: *const Library) ?Picked {
        const slot = &l.state.hero_slot;
        const entry = l.hero() orelse return null;
        assert(entry == &slot.entry);
        return .{ .id = slot.id.?, .entry = entry }; // `hero` said it holds one
    }

    /// Match `i` of the last search (`matches`), picked to read.
    pub fn match_picked(l: *Library, i: u32) Picked {
        const s = l.state;
        assert(i < s.search_filled);
        assert(s.search_slots[i].holds());
        return .{ .id = s.search_slots[i].id.?, .entry = &s.search_entries[i] };
    }

    /// The book to continue, when there is one: always on this device. Whether a page
    /// draws it is `hero_on`'s.
    pub fn hero(l: *const Library) ?*catalog.Entry {
        const slot = &l.state.hero_slot;
        if (!slot.holds()) return null;
        assert(slot.entry.is_local()); // A cloud book can't be opened from the hero
        return &slot.entry;
    }

    /// The book to continue where page `page_view` draws it (`View.draws_hero`), else null.
    fn hero_on(l: *const Library, page_view: library_ui.View) ?*catalog.Entry {
        assert(page_view.index < library_ui.page_count(l.state.count));
        if (!page_view.draws_hero()) return null;
        return l.hero();
    }

    /// What's set over library page `page_index` of the books as arranged, `foot`
    /// at its foot, on `today`: the one place a view is made from the look.
    pub fn view_of(
        l: *const Library,
        page_index: u32,
        foot: library_ui.Foot,
        today: library_ui.Day,
    ) library_ui.View {
        const look_now = l.look();
        assert(page_index < library_ui.page_count(l.state.count));
        return .{
            .index = page_index,
            .filter = look_now.filter,
            .query = look_now.words.words(),
            .foot = foot,
            .today = today,
            .list = switch (look_now.lists) {
                .every => "",
                .one => |*one| one.name(),
            },
        };
    }

    /// The books on library page `page_view` of those let through, read back into
    /// `into`, the caller's, with the hero resolved for that page and view.
    pub fn read_page(
        l: *Library,
        page_view: library_ui.View,
        into: *PageBooks,
    ) library_ui.Books {
        const s = l.state;
        const page_index = page_view.index;
        assert(page_index < library_ui.page_count(s.count));
        into.filled = 0;
        into.page = page_index;
        const ix = s.opened() orelse return l.books_of(page_view, into);
        const range = library_ui.page_range(page_index, s.count);
        var ids: [library_ui.page_books_max]u32 = undefined;
        const filled = view.page(l.sorted(ix), range.first, range.end, &ids);
        for (ids[0..filled], into.slots[0..filled], into.entries[0..filled]) |id, *slot, *e| {
            ix.read(id, slot);
            e.* = slot.entry;
        }
        into.filled = filled;
        assert(filled == range.end - range.first);
        return l.books_of(page_view, into);
    }

    /// The books of page `page_view` as `read` holds them, read back by `read_page`, the
    /// hero resolved for that page and view: what's drawn of them.
    pub fn books_of(
        l: *const Library,
        page_view: library_ui.View,
        read: *PageBooks,
    ) library_ui.Books {
        assert(read.page.? == page_view.index); // Read for this page
        const result: library_ui.Books = .{
            .shown = read.books(),
            .hero = l.hero_on(page_view),
            .count = l.count(),
        };
        assert(result.shown.len <= result.count);
        return result;
    }

    /// Gets the next cover of library page `page_view` ready, so turning to it doesn't
    /// wait: saves the first whose picture isn't saved yet (`make_cover`), else makes the
    /// first not kept yet (its picture decoded, or its title set in `fonts`), those
    /// before it kept as just used. False once every one is ready. One at a time, so the
    /// caller can stop between them. For a page not shown: its books are read back again
    /// as it's drawn.
    pub fn prepare_cover(
        l: *Library,
        pool: *covers.Pool,
        fonts: Fonts,
        page_view: library_ui.View,
    ) bool {
        const s = l.state;
        const page_index = page_view.index;
        assert(page_index < library_ui.page_count(s.count)); // A page there is
        const ix = s.opened() orelse return false;
        if (l.make_cover(page_view, null)) return true;
        // A cover being made beside: the rest wait for it, each made before it's prepared
        if (l.sources.work.busy()) return false;
        var ids: [library_ui.page_books_max]u32 = undefined;
        for (l.page_ids(ix, page_index, &ids)) |id| {
            const e = ix.entry(id);
            // Made above, each before any is prepared, or to be tried again later
            if (e.cover == .unmade) assert(s.covers_later.has(id));
            if (pool.prepare_grid(fonts, .of(&e))) return true;
        }
        assert(!l.covers_unmade(page_view));
        return false;
    }

    /// The ids of the books on library page `page_index`, into `ids`.
    fn page_ids(
        l: *const Library,
        ix: *const index.Index,
        page_index: u32,
        ids: *[library_ui.page_books_max]u32,
    ) []const u32 {
        const s = l.state;
        assert(page_index < library_ui.page_count(s.count));
        const range = library_ui.page_range(page_index, s.count);
        const filled = view.page(l.sorted(ix), range.first, range.end, ids);
        assert(filled == range.end - range.first);
        assert(range.end <= s.count);
        return ids[0..filled];
    }

    /// Makes the cover of the first book on library page `page_view` (the hero first,
    /// where it draws it) whose picture isn't saved at the library's size yet
    /// (`catalog.CoverState.unmade`), and writes its record so: drawn from then on, the
    /// cover shows the picture, where it showed the title set in type. Its copy in
    /// `read_back`, the caller's books of that page if it keeps them, is read again with
    /// the library's own. One a call: each decodes a picture, or draws a PDF's first page.
    ///
    /// The cover is made by the worker (`Sources.work`): beside the event loop, its record
    /// written by the call after it's done; or in turn, made and written by this call. A
    /// call that takes one back done writes its record, and makes no other. False when
    /// none is left to make, or one is still being made beside (`worker.Worker.busy`).
    pub fn make_cover(l: *Library, page_view: library_ui.View, read_back: ?*PageBooks) bool {
        const s = l.state;
        assert(page_view.index < library_ui.page_count(s.count)); // A page there is
        if (read_back) |r| assert(r.page.? == page_view.index);
        if (l.take_cover(read_back)) return true;
        if (l.sources.work.busy()) return false; // Still being made beside
        const ix = s.opened() orelse return false;
        const id = l.unmade_on(ix, page_view) orelse return false;
        assert(id < ix.header.records()); // Listed or hidden: a book on the device
        l.post_cover(ix, id);
        // In turn, it was made as it was posted: its record written now. Beside, written
        // now only if it's done already, else by a call after
        _ = l.take_cover(read_back);
        return true;
    }

    /// Whether a cover is being made, or made and its record not written yet.
    pub fn making_cover(l: *const Library) bool {
        return l.sources.work.busy();
    }

    /// Whether a cover made beside is done, its record not written yet: the next
    /// `make_cover` writes it.
    pub fn cover_done(l: *const Library) bool {
        return l.sources.work.done();
    }

    /// The cover being made, waited for if it's still being made beside, and its record
    /// written: before the index is closed, or a book is opened, as the cover's scratch
    /// and the book's regions are never in use at once (setup.zig).
    pub fn settle_cover(l: *Library) void {
        const work = l.sources.work;
        if (!work.busy()) return;
        work.finish();
        l.cover_made(null);
        assert(!work.busy());
    }

    /// Whether a cover of library page `page_view` is still to be made (`make_cover`).
    pub fn covers_unmade(l: *const Library, page_view: library_ui.View) bool {
        assert(page_view.index < library_ui.page_count(l.state.count)); // A page there is
        const ix = l.state.opened() orelse return false;
        return l.unmade_on(ix, page_view) != null;
    }

    /// The first book of page `page_view`, the hero first where the page draws it, whose
    /// cover is still to be made and wasn't put off lately (`State.covers_later`): by
    /// its record alone, no text read.
    fn unmade_on(l: *const Library, ix: *const index.Index, page_view: library_ui.View) ?u32 {
        const page_index = page_view.index;
        assert(page_index < library_ui.page_count(l.state.count));
        if (l.hero_on(page_view) != null) {
            const id = l.state.hero_slot.id.?; // Read as the hero
            if (l.to_make(ix, id)) return id;
        }
        var ids: [library_ui.page_books_max]u32 = undefined;
        for (l.page_ids(ix, page_index, &ids)) |id| {
            if (l.to_make(ix, id)) return id;
        }
        return null;
    }

    /// Whether book `id`'s cover is to be made now: unmade, and not put off lately.
    fn to_make(l: *const Library, ix: *const index.Index, id: u32) bool {
        assert(id < ix.header.records());
        const unmade = ix.record(id).flags.cover == .unmade;
        return unmade and !l.state.covers_later.has(id);
    }

    /// Lends the worker the job of making book `id`'s cover, which isn't yet: its book's
    /// and its cover's paths copied in, and the covers' scratch to make it in.
    fn post_cover(l: *Library, ix: *const index.Index, id: u32) void {
        const e = ix.entry(id);
        assert(e.cover == .unmade);
        assert(e.origin == .walked); // Only noface's own books have covers it makes
        assert(!l.sources.work.busy());
        assert(l.sources.cover_scratch.live == 0); // Emptied after each cover
        assert(l.sources.cover_decoders.live == 0);
        const job = &l.state.cover_job;
        job.* = .{
            .id = id,
            .generation = ix.header.generation(),
            .scratch = l.sources.cover_scratch,
            .decoders = l.sources.cover_decoders,
        };
        job.book = CoverJob.Path.of(e.path);
        job.cover = CoverJob.Path.of(e.thumbnail.?);
        l.sources.work.post(job.job());
    }

    /// Takes back the cover posted, if it's done, and writes its record: false while
    /// it's still being made beside, or none was posted.
    fn take_cover(l: *Library, read_back: ?*PageBooks) bool {
        if (!l.sources.work.take()) return false;
        l.cover_made(read_back);
        return true;
    }

    /// Writes the record of the cover just taken back as it came out: saved, none, or
    /// one that can't be made, never tried again till its file changes. One that
    /// couldn't be made for now stays to be made, put off for a while
    /// (`State.covers_later`). Its copies read back (the hero, a search's, and the
    /// caller's in `read_back`) are read again. Written only into the build it was posted
    /// in: an index built again since (or none that reads) found the cover's file as it
    /// was built (builder.zig `cover_state`), and one not saved is made again.
    fn cover_made(l: *Library, read_back: ?*PageBooks) void {
        const job = &l.state.cover_job;
        assert(!l.sources.work.busy()); // The poster's again
        assert(job.scratch.?.live == 0); // Let go of as it was made
        assert(job.decoders.?.live == 0);
        const id = job.id;
        const ix = l.state.opened() orelse return;
        if (ix.header.generation() != job.generation) return;
        assert(id < ix.header.records());
        assert(ix.record(id).flags.cover == .unmade); // As it was posted
        const cover: catalog.CoverState = switch (job.made) {
            .later => return l.state.covers_later.note(id),
            .saved => .saved,
            .none => .none,
            .failed => .failed,
        };
        // None made: no older picture saved there (an older noface's) is left behind
        if (cover != .saved) files.remove(job.cover.path());
        var r = ix.record(id);
        r.flags.cover = cover;
        ix.write_record(id, &r) catch |err| {
            log.info("library: a cover's record not written ({s})", .{@errorName(err)});
            return l.state.covers_later.note(id);
        };
        l.read_again(ix, id, read_back);
    }

    /// Every copy of book `id` read back (the hero, a search's, and the caller's in
    /// `read_back`) read again from its record, just written.
    fn read_again(l: *Library, ix: *const index.Index, id: u32, read_back: ?*PageBooks) void {
        const s = l.state;
        assert(id < ix.header.records());
        assert(ix.record(id).flags.cover != .unmade); // As just written
        if (s.hero_slot.id == id) ix.read(id, &s.hero_slot);
        if (read_back) |shown| {
            for (shown.slots[0..shown.filled], shown.entries[0..shown.filled]) |*slot, *e| {
                if (slot.id != id) continue;
                ix.read(id, slot);
                e.* = slot.entry;
            }
        }
        const found = s.search_filled;
        for (s.search_slots[0..found], s.search_entries[0..found]) |*slot, *e| {
            if (slot.id != id) continue;
            ix.read(id, slot);
            e.* = slot.entry;
        }
    }

    /// Saves what reading (or marking) a book changed of it into record `id`, which it
    /// was picked by: written in place, and the books laid out again, as it may have
    /// moved, or become the book to continue.
    pub fn save(l: *Library, id: u32, progress: catalog.Progress) void {
        const s = l.state;
        const ix = s.opened() orelse return;
        assert(id < ix.header.records());
        var r = ix.record(id);
        // Only a book on the device is read or marked
        assert(r.flags.availability == @backingInt(catalog.Availability.local));
        r.percent = @intCast(@min(progress.percent, 100));
        r.last = progress.last;
        r.seconds_read = progress.seconds_read;
        r.set_words_left(progress.words_left);
        r.set_wpm(progress.wpm);
        r.flags.finished = progress.finished;
        ix.write_record(id, &r) catch |err| {
            // What reading changed is in its state file too, saved as the book closed:
            // every load merges those into the index (`builder.merge_states`), so the
            // next one puts it right, the index and every EPUB it has read kept as is
            log.info("library: place not saved ({s}), merged at the next load", .{@errorName(err)});
            return;
        };
        s.sorted = false;
        l.lay_out();
    }

    /// The next book of series `mine` after its place, among the books of `part` (a
    /// series stays within its part, as `local_books` lists it), not read yet, read
    /// back and picked, or null. `mine` is the caller's: never in a slot this reads into.
    pub fn next_in_series(l: *Library, mine: catalog.Series, part: index.Part) ?Picked {
        const s = l.state;
        const ix = s.opened() orelse return null;
        const slot = &s.next_slot;
        const in_part: view.InPart = .{ .ix = ix, .part = part };
        const place = catalog.next_in_series(in_part, mine) orelse return null;
        const id = in_part.id(place);
        ix.read(id, slot);
        assert(!slot.entry.is_read());
        assert(index.Part.of(&slot.entry) == part);
        return .{ .id = id, .entry = &slot.entry };
    }

    pub const Matches = struct { entries: []catalog.Entry, more: bool };

    /// The books whose title, author or series has `words`, in the order last arranged:
    /// the first `search_sheet.max_rows`, and whether more matched.
    pub fn matches(l: *Library, words: []const u8) Matches {
        const s = l.state;
        assert(words.len > 0);
        assert(s.look.part() == .listed); // A search finds among the books listed
        s.search_filled = 0;
        const ix = s.opened() orelse return .{ .entries = &.{}, .more = false };
        var ids: [search_sheet.max_rows]u32 = undefined;
        const found = view.first_matches(ix, l.sorted(ix), words, &ids);
        const shown = @min(found, ids.len);
        for (ids[0..shown], s.search_slots[0..shown], s.search_entries[0..shown]) |id, *slot, *e| {
            ix.read(id, slot);
            e.* = slot.entry;
        }
        s.search_filled = shown;
        assert(shown <= search_sheet.max_rows);
        return .{ .entries = s.search_entries[0..shown], .more = found > shown };
    }

    /// What the stats screen counts of the library, this year being from `year_start`.
    pub fn totals(l: *Library, year_start: i32, utc_offset: i64) view.Totals {
        const s = l.state;
        const ix = s.opened() orelse return .{};
        const t = view.totals(ix, year_start, utc_offset, journal.day_of);
        assert(t.books == ix.header.count);
        return t;
    }

    /// The books on this device beside `e`, one of them, by their ids in the open index
    /// (`LocalBooks`), the ids in `alloc`: those listed for a book listed, those hidden
    /// for a hidden one, so a series of hidden books never shows among the books
    /// listed, nor one listed among the hidden. For the series screens, which list them
    /// all. An error when `alloc` runs out of room.
    pub fn local_books(
        l: *Library,
        alloc: std.mem.Allocator,
        e: *const catalog.Entry,
    ) !LocalBooks {
        assert(e.is_local());
        const s = l.state;
        const ix = s.opened().?; // `e` was read from it
        assert(ix.header.local <= ix.header.records());
        const run = ix.header.ids(.of(e));
        const ids = try alloc.alloc(u32, @min(run.len, ix.header.local));
        var found: u32 = 0;
        var beside = false;
        for (run.first..run.first + run.len) |id| {
            if (ix.numbers(@intCast(id)).availability != .local) continue;
            ids[found] = @intCast(id);
            found += 1;
            if (!beside) beside = std.mem.eql(u8, ix.entry(@intCast(id)).path, e.path);
        }
        assert(found <= ix.header.local);
        assert(beside); // `e` among them, so its series' list always has a row
        return .{ .ix = ix, .ids = ids[0..found] };
    }

    /// Reads the library again, in place: its index built again first if what it's
    /// built from changed; then arranged as it was. Books read back before it are read
    /// again by whoever keeps them: their ids may name others now.
    /// `exported_from` is the catalog as it was just before the book list was exported
    /// for this reload, or null when it wasn't: then what was seen of it stays.
    pub fn reload(l: *Library, exported_from: ?CatalogFacts) void {
        if (exported_from) |before| l.saw_catalog(before);
        const s = l.state;
        assert(l.shared.in_use);
        // Not waited for: the cover being made names its book by the build it was posted
        // in, its record written only into that one (`cover_made`)
        if (s.opened()) |ix| ix.close();
        s.ix = null;
        s.sorted = false;
        open_index(l.sources, s);
        l.lay_out();
        assert(s.sorted == (s.ix != null)); // Laid out once there's an index to lay out
    }
};

/// The books on this device as ids in the library's open index, read from it as they're
/// asked for, so nothing of them is copied but their ids: good while the library stays
/// open, as it does under the screens given them.
pub const LocalBooks = struct {
    ix: *const index.Index,
    ids: []const u32,

    pub fn count(b: LocalBooks) u32 {
        assert(b.ids.len <= b.ix.header.local);
        return @intCast(b.ids.len);
    }

    /// Book `i` of them, its texts in the index's mapped files.
    pub fn get(b: LocalBooks, i: u32) catalog.Entry {
        assert(i < b.ids.len);
        const e = b.ix.entry(b.ids[i]);
        assert(e.is_local());
        return e;
    }
};

/// The library's folder, `buffer` its path's, in `state_dir`: where its index is.
fn index_folder(buffer: *[files.path_bytes_max]u8, state_dir: []const u8) ![:0]const u8 {
    assert(state_dir.len > 0);
    const folder = try path_in(buffer, state_dir, "library");
    assert(folder.len > state_dir.len);
    return folder;
}

/// The library's index as it was last built, mapped apart from any library open, for a
/// screen over the library or a book to look through its books (screens/sync_page.zig):
/// the caller's to close before the library is in front again, which may build it anew.
/// An error where there's none that reads as whole. `buffer` outlives it.
pub fn index_apart(buffer: *[files.path_bytes_max]u8, state_dir: []const u8) !index.Index {
    const ix = try index.Index.open(try index_folder(buffer, state_dir));
    assert(ix.header.count <= books_max);
    return ix;
}

pub fn load_library(a: *app.App) !Library {
    assert(a.regions.library_budget.limit > 0);
    assert(a.regions.library_scratch_budget.region == &a.regions.library_scratch);
    // Never beside an open book's regions, as setup.zig counts them
    assert(a.regions.book.empty());
    return load(.{
        .shared = &a.regions.library_shared,
        .budget = &a.regions.library_budget,
        .scratch = &a.regions.library_scratch_budget,
        .cover_scratch = &a.regions.cover_scratch_budget,
        .cover_decoders = &a.regions.cover_decoders_budget,
        .work = a.work,
        .catalog = .{
            .path = std.mem.span(a.library_path),
            .parse_row = platform.catalog.parse_row,
            .downloaded = platform.catalog.downloaded,
        },
        .documents = a.documents,
        .state_dir = a.state_dir,
        .heartbeat = heartbeat.path,
    });
}

/// The library: its index, built again first if what it's built from changed, or it
/// doesn't read as whole; then what noface saved of each book merged in.
pub fn load(sources: Sources) !Library {
    assert(sources.scratch.live == 0);
    assert(sources.state_dir.len > 0);
    assert(!sources.shared.in_use); // One library at a time: they share the items
    const s = try sources.budget.allocator().create(State);
    errdefer sources.budget.allocator().destroy(s);
    s.* = .{};
    const folder = try index_folder(&s.dir_buffer, sources.state_dir);
    _ = calls.mkdir(folder, 0o755); // Ignored: there already, or the build says it can't write
    s.dir_len = @intCast(folder.len);
    sources.shared.in_use = true;
    open_index(sources, s);
    var result: Library = .{ .shared = sources.shared, .sources = sources, .state = s };
    result.lay_out(); // Arranged as a look starts, before anything reads it
    return result;
}

/// Opens `s`'s index, built again first if what it's built from changed, or it doesn't
/// read as whole; then merges in what noface saved of each book.
fn open_index(sources: Sources, s: *State) void {
    assert(s.ix == null);
    assert(sources.scratch.live == 0);
    // The ids put off were the last reading's: a book there may be another one now
    s.covers_later.clear();
    const scratch = sources.scratch;
    scratch.restart(); // Its report this load's own
    // What the load took, said before it's let go of
    defer scratch.reset(.give_back);
    defer scratch.report();
    const places: builder.Places = .{
        .source = sources.catalog,
        .documents = sources.documents,
        .skipped_folders = platform.storage.skipped_folders,
        .state_dir = sources.state_dir,
        .dir = s.dir(),
        .heartbeat = sources.heartbeat,
        .cover = cover_size,
        .kind_of = formats.kind,
    };
    const items = sources.shared.items;
    const wanted = builder.sources_now(scratch, places);
    var last: ?index.Index = index.Index.open(places.dir) catch null;
    if (last) |*ix| {
        if (std.meta.eql(ix.header.sources, wanted) and !s.build_again) s.ix = ix.*;
    }
    s.build_again = false; // Built again below, or the last build kept
    if (s.ix == null) {
        const t0 = os.now_us();
        const buffers = &sources.shared.buffers;
        const was = if (last) |*ix| ix else null;
        const built = builder.build(buffers, items, scratch, places, wanted, was) catch |err| {
            log.info("library: no index ({s})", .{@errorName(err)});
            return;
        };
        s.ix = built;
        const ms = (os.now_us() - t0) / std.time.us_per_ms;
        log.info("library: index built, {d} books in {d} ms", .{ built.header.count, ms });
    }
    const ix = s.opened().?; // Opened as it was, or just built
    // Every place merged, and the files an older noface named by a book's file name
    // moved to its whole path's, before any book's files are read. The old ones go only
    // from an index of every book: one built with some missed says so by its sources
    const complete = std.meta.eql(ix.header.sources, wanted);
    builder.sync_states(ix, items, places, scratch, complete) catch |err| {
        log.info("library: places not all merged or moved ({s}), again at the next load", .{
            @errorName(err),
        });
    };
    mark_read_by_percent(ix, sources.state_dir);
    s.sorted = false; // The items were sorted by state key
    assert(ix.header.count <= books_max);
}

/// Books whose mark the device's store keeps (`platform.store.keeps_mark`), read to
/// their end in noface 0.5.9 or before, when 99% counted as read (sys/state.zig
/// `read_by_percent`), and not marked in the store: marked read there once, with the
/// store's own Mark as read, as the menu's marks them (book_actions.zig `mark_read`),
/// and shown so at once. Their state file is saved first, as now, which says it's done:
/// a mark sent but not recorded would be sent at every load, and a later Mark as
/// unread wouldn't stay. One whose file can't be saved is tried at the next load. The
/// journal isn't told, as Mark as read tells it: they weren't finished today. Only a
/// book whose record is that far in has its file read: the drive is slow.
fn mark_read_by_percent(ix: *const index.Index, state_dir: []const u8) void {
    assert(state_dir.len > 0);
    var marked: u32 = 0;
    for (0..ix.header.records()) |i| {
        const id: u32 = @intCast(i);
        const e = ix.entry(id);
        if (!e.is_local() or e.is_read() or !platform.store.keeps_mark(&e)) continue;
        if (e.percent < state.read_percent_by_percent) continue;
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = state.path_for(&path_buffer, state_dir, e.path) catch continue;
        var kept = file.Kept.at(path);
        const saved = state.load(&kept);
        if (!kept.known or !state.read_by_percent(saved)) continue;
        if (!state.save(&kept, saved)) continue;
        platform.store.mark_read(&e, true);
        var r = ix.record(id);
        r.flags.finished = true; // As the store's catalog will list it
        ix.write_record(id, &r) catch |err| {
            log.info("library: mark not shown ({s}), shown once listed", .{@errorName(err)});
        };
        marked += 1;
    }
    assert(marked <= ix.header.records());
    if (marked > 0) log.info("library: {d} read by their percent marked read", .{marked});
}

/// What's set over `library`'s page `page_index`, as a test looks at it.
fn test_view(library: *const Library, page_index: u32) library_ui.View {
    assert(page_index < library_ui.page_count(library.count()));
    const today: library_ui.Day = .of(std.time.s_per_day, 0);
    return library.view_of(page_index, .none, today);
}

/// One cover of `library`'s page `page_index` made, as the library screen makes them.
fn test_make_cover(library: *Library, page_index: u32) bool {
    const page_view = test_view(library, page_index);
    assert(page_view.index == page_index);
    return library.make_cover(page_view, null);
}

/// Whether a cover of `library`'s page `page_index` is still to be made.
fn test_covers_unmade(library: *Library, page_index: u32) bool {
    const page_view = test_view(library, page_index);
    assert(page_view.index == page_index);
    return library.covers_unmade(page_view);
}

/// The books a test reads back, as a screen keeps those of the page it shows.
var test_read: PageBooks = .{};

/// `library` arranged as a test asks: in `order`, through `filter` and `words`, the
/// hidden books unlocked as the library screen unlocks them once their PIN is entered.
fn test_arrange(
    library: *Library,
    order: catalog.Order,
    filter: catalog.Filter,
    words: []const u8,
) void {
    assert(words.len <= search.query_bytes_max);
    var look: Look = .{ .order = order, .filter = filter };
    @memcpy(look.words.buf[0..words.len], words);
    look.words.len = @intCast(words.len);
    if (filter == .hidden and library.look().filter != .hidden) {
        library.unlock_hidden(look);
    } else {
        library.arrange(look);
    }
    assert(library.look().order == order);
}

/// The books of `library`'s page `page_index`, read back into `test_read`.
fn test_page(library: *Library, page_index: u32) []catalog.Entry {
    const page_view = test_view(library, page_index);
    const books = library.read_page(page_view, &test_read);
    assert(books.shown.len == test_read.filled);
    return books.shown;
}

/// A cover picture `bytes` long, made in `alloc`: a small gray PNG, the rest after its
/// end, which a decoder never reads, as long as a large cover's file.
fn test_cover(alloc: std.mem.Allocator, bytes: u32) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var pixels: [test_cover_side * test_cover_side * 4 / 3]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @truncate(i);
    const side = test_cover_side;
    const page: Page = .{ .buf = &pixels, .width = side, .height = side * 4 / 3, .stride = side };
    const picture = try png_write.gray(arena.allocator(), page, &.{pdf_cover.drawn_by_note});
    assert(picture.len <= bytes); // Asked for at least a small picture's
    const cover = try alloc.alloc(u8, bytes);
    @memcpy(cover[0..picture.len], picture);
    @memset(cover[picture.len..], 0);
    return cover;
}

/// The test cover's width: a picture of a cover's shape, too small to be anything else.
const test_cover_side = 12;

/// An EPUB titled `title` with a cover of `cover_bytes`, in Calibre's `series` if one
/// is given, its files stored as they are.
fn test_epub(
    alloc: std.mem.Allocator,
    title: []const u8,
    cover_bytes: u32,
    series: ?[]const u8,
) ![]u8 {
    assert(title.len > 0);
    assert(cover_bytes > 0);
    var meta_buffer: [128]u8 = undefined;
    const meta_format = "<meta name=\"calibre:series\" content=\"{s}\"/>";
    const meta = if (series) |s| try std.fmt.bufPrint(&meta_buffer, meta_format, .{s}) else "";
    const opf = try std.fmt.allocPrint(alloc,
        \\<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>{s}</dc:title>
        \\<dc:creator>Test Author</dc:creator>{s}</metadata><manifest>
        \\<item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
        \\<item id="cover" href="cover.jpg" media-type="image/jpeg" properties="cover-image"/>
        \\</manifest><spine><itemref idref="c1"/></spine></package>
    , .{ title, meta });
    defer alloc.free(opf);
    const cover = try test_cover(alloc, cover_bytes);
    defer alloc.free(cover);
    const container = "<?xml version=\"1.0\"?><container version=\"1.0\" " ++
        "xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles>" ++
        "<rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>";
    const parts = [_][2][]const u8{
        .{ "mimetype", "application/epub+zip" },
        .{ "META-INF/container.xml", container },
        .{ "OEBPS/content.opf", opf },
        .{ "OEBPS/c1.xhtml", "<html><body><p>Text.</p></body></html>" },
        .{ "OEBPS/cover.jpg", cover },
    };
    var archive: zip_write.Archive = .{};
    errdefer archive.deinit(alloc);
    for (parts) |part| {
        try archive.add(alloc, .{
            .name = part[0],
            .contents = part[1],
            .method = .store,
            .data = part[1],
            .mode = zip_write.mode_file | 0o644,
            .time = 0,
            .sizes_after = false,
        });
    }
    return archive.finish(alloc);
}

/// A test library's folder in /tmp: its catalog with `kindle_rows` Kindle books, and
/// `epubs` EPUBs with covers of `cover_bytes`. Removed by `test_paths.remove_folder`.
fn test_folder(buffer: []u8, kindle_rows: u32, epubs: u32, cover_bytes: u32) ![:0]const u8 {
    assert(buffer.len >= 64);
    const alloc = std.testing.allocator;
    const root = try test_paths.folder_path(buffer, "library-test");
    var path: [file.own_path_bytes_max]u8 = undefined;
    // Ignored: the writes below say if it's missing
    _ = calls.mkdir(try path_in(&path, root, "documents"), 0o755);
    // Ignored: the writes below say if it's missing
    _ = calls.mkdir(try path_in(&path, root, "state"), 0o755);
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    try rows.appendSlice(alloc, "\n");
    for (0..kindle_rows) |i| {
        const row = "/mnt/us/documents/Kindle {d}.azw3\tKindle {d}\tAn Author\t0\t0\t0\t\t0\t0\n";
        try rows.print(alloc, row, .{ i, i });
    }
    try std.testing.expect(file.write_small(try path_in(&path, root, "catalog"), rows.items));
    for (0..epubs) |i| {
        var title: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&title, "Book {d}", .{i});
        const data = try test_epub(alloc, name, cover_bytes, null);
        defer alloc.free(data);
        var file_name: [48]u8 = undefined;
        const in_documents = try std.fmt.bufPrint(&file_name, "documents/{s}.epub", .{name});
        const at = try path_in(&path, root, in_documents);
        try std.testing.expect(file.write_small(at, data));
    }
    assert(std.mem.startsWith(u8, root, "/tmp/noface-library-test-"));
    return root;
}

/// A line of the lists the tests write, read into a book: the leading columns of the
/// Kindle's list (kindle/catalog.zig), as many as the library's tests need, so they run
/// on every family. Its path, title, author, percent, last opened, a column passed, its
/// cover, when added, where it is (0 here, 1 in the cloud, 2 coming down), and its ids.
fn test_parse_row(alloc: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?catalog.Entry {
    assert(line.len > 0);
    var fields = std.mem.splitScalar(u8, line, '\t');
    const path = try alloc.dupeSentinel(u8, fields.first(), 0);
    const title = fields.next() orelse return null;
    const author = fields.next() orelse return null;
    const percent = @min(test_number(u32, fields.next()), 100);
    const last = test_number(u64, fields.next());
    _ = fields.next(); // The device's own read mark: none in the tests
    _ = fields.next(); // A cover: none in the tests
    const added = test_number(u64, fields.next());
    const availability: catalog.Availability = switch (test_number(u32, fields.next())) {
        1 => .cloud,
        2 => .downloading,
        else => .local,
    };
    return .{
        .path = path,
        .title = try alloc.dupe(u8, title),
        .author = try alloc.dupe(u8, author),
        .percent = percent,
        .last = last,
        .device_percent = percent,
        .device_last = last,
        .added = added,
        .availability = availability,
        .key = try alloc.dupe(u8, fields.next() orelse ""),
        .kind = try alloc.dupe(u8, fields.next() orelse ""),
        .guid = try alloc.dupe(u8, fields.next() orelse ""),
        .series = catalog.series_from_file_name(path),
    };
}

/// A number column of the tests' lists, 0 when it isn't there.
fn test_number(comptime T: type, field: ?[]const u8) T {
    return std.fmt.parseInt(T, field orelse "0", 10) catch 0;
}

/// What a test book being downloaded holds once whole.
const test_whole_book = "a whole book";

/// Whether a test book being downloaded is whole: its file holds `test_whole_book`.
fn test_downloaded(path: [:0]const u8) bool {
    const data = file.map(path) catch return false;
    defer file.unmap(data);
    return std.mem.eql(u8, data, test_whole_book);
}

/// A library read from `root`, as `test_folder` made it, in the regions the device has.
const TestLibrary = struct {
    region: memory.Region,
    budget: memory.Budget,
    scratch: memory.Region,
    scratch_budget: memory.Budget,
    cover_scratch: memory.Region,
    cover_scratch_budget: memory.Budget,
    cover_decoders: memory.Region,
    cover_decoders_budget: memory.Budget,
    work: worker.Worker,
    shared: *view.Shared,
    paths: [3][file.own_path_bytes_max]u8,
    sources: Sources,
    /// The decoders' memory, as the app gives them theirs: an EPUB's cover is decoded
    /// as it's saved.
    decoders: memory.Budget,

    /// Its covers made as `runs` says: in turn, as the scenarios make them, or beside.
    fn init(t: *TestLibrary, root: []const u8, runs: worker.Runs) !void {
        assert(root.len > 0);
        t.decoders = .{ .name = "decoders", .child = std.testing.allocator, .limit = 16 << 20 };
        decoder_memory.use(&t.decoders);
        t.region = try .reserve("library", .heap, setup.region_bytes.library);
        t.budget = .{ .name = "library", .region = &t.region, .limit = t.region.bytes.len };
        t.scratch = try .reserve("library scratch", .bump, setup.region_bytes.library_scratch);
        t.scratch_budget = .{
            .name = "library scratch",
            .region = &t.scratch,
            .limit = t.scratch.bytes.len,
        };
        t.cover_scratch = try .reserve("cover scratch", .bump, setup.region_bytes.cover_scratch);
        t.cover_scratch_budget = .{
            .name = "cover scratch",
            .region = &t.cover_scratch,
            .limit = t.cover_scratch.bytes.len,
        };
        t.cover_decoders = try .reserve("cover decoders", .bump, setup.region_bytes.cover_decoders);
        t.cover_decoders_budget = .{
            .name = "cover decoders",
            .region = &t.cover_decoders,
            .limit = t.cover_decoders.bytes.len,
        };
        t.work = .{ .runs = runs };
        try t.work.start();
        t.shared = try t.budget.allocator().create(view.Shared);
        try t.shared.init(&t.budget);
        t.sources = .{
            .shared = t.shared,
            .budget = &t.budget,
            .scratch = &t.scratch_budget,
            .cover_scratch = &t.cover_scratch_budget,
            .cover_decoders = &t.cover_decoders_budget,
            .work = &t.work,
            .catalog = .{
                .path = try path_in(&t.paths[0], root, "catalog"),
                .parse_row = test_parse_row,
                .downloaded = test_downloaded,
            },
            .documents = try path_in(&t.paths[1], root, "documents"),
            .state_dir = try path_in(&t.paths[2], root, "state"),
            .heartbeat = null,
        };
        assert(t.budget.live > 0); // The shared buffers, for good
    }

    fn deinit(t: *TestLibrary) void {
        assert(t.scratch.empty());
        assert(t.cover_scratch.empty());
        assert(t.cover_decoders.empty());
        assert(!t.shared.in_use);
        t.work.stop();
        decoder_memory.stop_using(&t.decoders);
        t.cover_decoders.release();
        t.cover_scratch.release();
        t.scratch.release();
        t.region.release();
    }

    /// A path in the test library's data folder.
    fn data_path(t: *const TestLibrary, buffer: []u8, name: []const u8) ![:0]const u8 {
        return path_in(buffer, t.sources.state_dir, name);
    }
};

/// Every book of `library` in its arrangement, by title, for the tests.
fn test_titles(library: *Library, alloc: std.mem.Allocator) ![][]const u8 {
    assert(library.shared.in_use);
    var titles: std.ArrayList([]const u8) = .empty;
    for (0..library_ui.page_count(library.count())) |p| {
        for (test_page(library, @intCast(p))) |e| {
            try titles.append(alloc, try alloc.dupe(u8, e.title));
        }
    }
    assert(titles.items.len == library.count());
    return titles.items;
}

test "hundreds of EPUBs list in memory that doesn't grow with them, read once" {
    const epubs = 300;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, epubs, 256 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const before = t.budget.live;
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    const listed = library.count() + @intFromBool(library.hero() != null);
    try std.testing.expectEqual(@as(u32, epubs), listed);
    // Its cover found, to be made as it's first shown
    try std.testing.expectEqual(catalog.CoverState.unmade, test_page(&library, 0)[0].cover);
    // A library takes the same, whatever it holds
    try std.testing.expectEqual(before + library_bytes, t.budget.live);
    // Built again (an EPUB more), with every book read before now unreadable: what the
    // last build read of each is kept, so none is opened again
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    var name_buffer: [32]u8 = undefined;
    for (0..epubs) |i| {
        const name = try std.fmt.bufPrint(&name_buffer, "documents/Book {d}.epub", .{i});
        const path = try path_in(&path_buffer, root, name);
        _ = std.c.chmod(path, 0); // Ignored: a book still readable is read again, and listed
    }
    const extra = try test_epub(std.testing.allocator, "Extra", 1 << 10, null);
    defer std.testing.allocator.free(extra);
    const extra_path = try path_in(&path_buffer, root, "documents/Extra.epub");
    try std.testing.expect(file.write_small(extra_path, extra));
    library.reload(null);
    test_arrange(&library, .title, .all, "");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const titles = try test_titles(&library, arena.allocator());
    try std.testing.expectEqual(@as(u32, epubs + 1), library.count() + 1); // The hero too
    for (titles) |title| try std.testing.expect(std.mem.startsWith(u8, title, "Book ") or
        std.mem.eql(u8, title, "Extra"));
}

test "a build beats the watchdog only once a beat's interval has passed since it started" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 20, 3, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var beat_buffer: [file.own_path_bytes_max]u8 = undefined;
    const beat_path = try t.data_path(&beat_buffer, "alive");
    t.sources.heartbeat = beat_path;
    // Its clock starts with the build, not at 0: a build quicker than a beat's interval
    // (every one in the tests) never writes it, so the scenarios leave the device's alone
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    try std.testing.expectEqual(23, library.count() + @intFromBool(library.hero() != null));
    try std.testing.expect(!file.exists(beat_path));
}

test "an EPUB whose cover can't be saved for now stays to be made, put off, then made" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    // A folder where the cover's new file goes: writing it fails, as on a full drive
    var cover_buffer: [file.own_path_bytes_max]u8 = undefined;
    var tmp_buffer: [file.own_path_bytes_max]u8 = undefined;
    const cover = try test_cover_path(&t, &cover_buffer, root, "Book 0.epub");
    const tmp = try file.Beside.path_of(&tmp_buffer, cover);
    try std.testing.expect(!os.failed(calls.mkdir(tmp, 0o755)));
    var library = try load(t.sources);
    test_arrange(&library, .title, .all, "");
    const listed = library.hero() orelse &test_page(&library, 0)[0];
    try std.testing.expectEqualStrings("Book 0", listed.title);
    // Listed, its cover not made yet: shown in type till it is
    try std.testing.expectEqual(catalog.CoverState.unmade, listed.cover);
    try std.testing.expectEqual(null, listed.cover_picture());
    try std.testing.expect(test_make_cover(&library, 0));
    // Put off: not tried again at once, and still to be made, its record as it was
    try std.testing.expect(!test_covers_unmade(&library, 0));
    try std.testing.expect(!test_make_cover(&library, 0));
    try std.testing.expectEqual(catalog.CoverState.unmade, test_cover_state(&library, "Book 0"));
    try std.testing.expect(!file.exists(cover));
    // Read again: the ids put off were that reading's, so it's tried again, once
    library.reload(null);
    test_arrange(&library, .title, .all, "");
    try std.testing.expect(test_covers_unmade(&library, 0));
    try std.testing.expect(test_make_cover(&library, 0));
    try std.testing.expect(!test_covers_unmade(&library, 0));
    library.deinit();
    // The drive has room again: the next library made, with no build, makes it
    try std.testing.expect(std.c.rmdir(tmp) == 0);
    library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    try std.testing.expect(test_make_cover(&library, 0));
    try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, "Book 0"));
    try std.testing.expect(file.exists(cover));
}

test "covers made beside the event loop come out as those made in turn" {
    var sums: [2]u64 = undefined;
    for ([_]worker.Runs{ .in_turn, .beside }, &sums) |runs, *sum| {
        var buffer: [64]u8 = undefined;
        const root = try test_folder(&buffer, 0, test_covers_made, 1 << 10);
        defer test_paths.remove_folder(root);
        var t: TestLibrary = undefined;
        try t.init(root, runs);
        defer t.deinit();
        var library = try load(t.sources);
        defer library.deinit();
        test_arrange(&library, .title, .all, "");
        // Each made, beside or in turn: a call making none while one is made beside
        // waits for it, as the library does when it must
        for (0..4 * test_covers_made) |_| {
            if (!library.making_cover() and !test_covers_unmade(&library, 0)) break;
            if (!test_make_cover(&library, 0)) library.settle_cover();
        }
        try std.testing.expect(!library.making_cover());
        try std.testing.expect(!test_covers_unmade(&library, 0));
        sum.* = try test_covers_sum(&t, root);
    }
    try std.testing.expectEqual(sums[0], sums[1]);
}

test "a library read again while a cover is made beside takes it back without waiting" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .beside);
    defer t.deinit();
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    try std.testing.expect(test_make_cover(&library, 0));
    // Read again from the same build: the cover's book keeps its id
    library.reload(null);
    test_arrange(&library, .title, .all, "");
    library.settle_cover();
    try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, "Book 0"));
    try std.testing.expect(!test_covers_unmade(&library, 0));
}

/// How many books the test of covers made beside makes covers of.
const test_covers_made = 3;

/// A sum of the bytes of every cover the test of covers made beside saved, in order.
fn test_covers_sum(t: *const TestLibrary, root: []const u8) !u64 {
    var hash = std.hash.Wyhash.init(0);
    for (0..test_covers_made) |i| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "Book {d}.epub", .{i});
        var cover_buffer: [file.own_path_bytes_max]u8 = undefined;
        const cover = try test_cover_path(t, &cover_buffer, root, name);
        const data = try file.map(cover);
        defer file.unmap(data);
        hash.update(data);
    }
    return hash.final();
}

/// Where the test library at `root` keeps the cover of its book `name`, in documents.
fn test_cover_path(
    t: *const TestLibrary,
    buffer: *[file.own_path_bytes_max]u8,
    root: []const u8,
    name: []const u8,
) ![:0]const u8 {
    assert(name.len > 0);
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    var state_buffer: [file.own_path_bytes_max]u8 = undefined;
    var in_documents: [file.own_path_bytes_max]u8 = undefined;
    const book_name = try std.fmt.bufPrint(&in_documents, "documents/{s}", .{name});
    const book = try path_in(&book_buffer, root, book_name);
    const state_path = try state.path_for(&state_buffer, t.sources.state_dir, book);
    return state.sibling(buffer, state_path, .cover);
}

/// The cover state of the book titled `title`, as its record has it now.
fn test_cover_state(library: *Library, title: []const u8) catalog.CoverState {
    return test_book_titled(library, title).cover;
}

test "a PDF is listed by its own title or its file's name, a locked one kept so, without a cover" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var path: [file.own_path_bytes_max]u8 = undefined;
    const plain = try path_in(&path, root, "documents/Plain.pdf");
    try std.testing.expect(file.write_small(plain, @embedFile("../testdata/pages.pdf")));
    var locked_path: [file.own_path_bytes_max]u8 = undefined;
    const locked_name = "documents/Locked -- A Writer -- Saga #2 -- Press.pdf";
    const locked = try path_in(&locked_path, root, locked_name);
    try std.testing.expect(file.write_small(locked, @embedFile("../testdata/locked.pdf")));
    var library = try load(t.sources);
    test_arrange(&library, .title, .all, "");
    try std.testing.expectEqual(@as(u32, 2), test_listed(&library));
    // The locked one by its file's name, as a shared library writes it, series and all,
    // kept as locked: opening it asks for its password first
    const named = test_book_titled(&library, "Locked");
    try std.testing.expectEqual(catalog.Origin{ .walked = .locked_pdf }, named.origin);
    try std.testing.expect(named.needs_password());
    try std.testing.expectEqualStrings("Saga", named.series.?.name);
    // No cover for the locked one, whose first page can't be drawn without its password;
    // the plain one's drawn as it's first shown, not by the build
    try std.testing.expectEqual(catalog.CoverState.none, named.cover);
    try std.testing.expect(test_make_cover(&library, 0));
    try std.testing.expect(!test_make_cover(&library, 0));
    // Copied: what the library read back goes with it
    var title_buffer: [index.text_bytes_max]u8 = undefined;
    const own_title = test_own_title(&library, "Locked");
    const plain_title = title_buffer[0..own_title.len];
    @memcpy(plain_title, own_title);
    try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, plain_title));
    library.deinit();
    // Built again (a book more): neither read again, as their files are as they were,
    // their covers as made, and the two still listed
    try test_add_epub(root, "Book 1");
    try std.testing.expect(std.c.chmod(plain, 0) == 0);
    try std.testing.expect(std.c.chmod(locked, 0) == 0);
    library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    try std.testing.expectEqual(@as(u32, 3), test_listed(&library));
    try std.testing.expect(test_book_titled(&library, "Locked").needs_password());
    try std.testing.expectEqual(catalog.CoverState.none, test_cover_state(&library, "Locked"));
    try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, plain_title));
}

test "a build keeps each cover as made while its file is the same, but one removed since" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    // A PDF whose pages can't be found, so its first page can't be drawn: what it says of
    // itself read all the same
    var pageless = @embedFile("../testdata/pages.pdf").*;
    test_mangle(&pageless, "/Page", "/Pagx");
    const unmakeable = try test_write_book(root, "Pageless.pdf", &pageless);
    // Its series set by hand: the book is read again for its own
    var line_buffer: [file.own_path_bytes_max]u8 = undefined;
    const series: catalog.Series = .{ .name = "Saga", .index = 1 };
    const line = try overrides.format_line(&line_buffer, unmakeable, series);
    var series_buffer: [file.own_path_bytes_max]u8 = undefined;
    const written = try overrides.file_path(&series_buffer, t.sources.state_dir);
    try std.testing.expect(file.write_small(written, line));
    var cover_buffer: [file.own_path_bytes_max]u8 = undefined;
    const cover = try test_cover_path(&t, &cover_buffer, root, "Book 0.epub");
    {
        var library = try load(t.sources);
        defer library.deinit();
        test_arrange(&library, .title, .all, "");
        try std.testing.expect(test_make_cover(&library, 0));
        try std.testing.expect(test_make_cover(&library, 0));
        const failed = test_cover_state(&library, "Three Pages");
        try std.testing.expectEqual(catalog.CoverState.failed, failed);
        try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, "Book 0"));
    }
    // The saved picture removed behind noface's back, and a build (a book more)
    try std.testing.expect(!os.failed(calls.unlink(cover)));
    try test_add_epub(root, "Book 1");
    var library = try load(t.sources);
    defer library.deinit();
    // Never tried again after every build, though read again for its own series
    const pageless_cover = test_cover_state(&library, "Three Pages");
    try std.testing.expectEqual(catalog.CoverState.failed, pageless_cover);
    const pageless_series = test_book_titled(&library, "Three Pages").series.?;
    try std.testing.expectEqualStrings("Saga", pageless_series.name);
    // Made again as it's next shown, not shown as saved from a file that's gone
    try std.testing.expectEqual(catalog.CoverState.unmade, test_cover_state(&library, "Book 0"));
}

test "a book replaced under the same name shows its own cover, made again, not the old one" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var cover_buffer: [file.own_path_bytes_max]u8 = undefined;
    const cover = try test_cover_path(&t, &cover_buffer, root, "Book 0.epub");
    // Its cover's source as first made: copied, as the library it's read from closes
    var picture_before: []const u8 = undefined;
    var picture_from_before: u64 = undefined;
    {
        var library = try load(t.sources);
        defer library.deinit();
        test_arrange(&library, .title, .all, "");
        try std.testing.expect(test_make_cover(&library, 0));
        const made = test_book_titled(&library, "Book 0");
        try std.testing.expectEqual(catalog.CoverState.saved, made.cover);
        const source = covers.Source.of(made);
        picture_before = try alloc.dupe(u8, source.picture.?);
        picture_from_before = source.picture_from;
    }
    const old_cover = try file.read_whole(alloc, cover);
    // Written over in place by another book: a PDF, its first page its cover
    _ = try test_write_book(root, "Book 0.epub", @embedFile("../testdata/pages.pdf"));
    // Built again, for a book more: the one replaced is read again
    try test_add_epub(root, "Book 1");
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    const replaced_title = "Three Pages"; // The PDF's own
    // Its old picture gone with the file it was made from: made as it's first shown
    const state_now = test_cover_state(&library, replaced_title);
    try std.testing.expectEqual(catalog.CoverState.unmade, state_now);
    try std.testing.expect(!file.exists(cover));
    // Both covers made, the new book's and the replaced one's
    try std.testing.expect(test_make_cover(&library, 0));
    try std.testing.expect(test_make_cover(&library, 0));
    try std.testing.expect(!test_make_cover(&library, 0));
    const remade = test_book_titled(&library, replaced_title);
    try std.testing.expectEqual(catalog.CoverState.saved, remade.cover);
    const new_cover = try file.read_whole(alloc, cover);
    try std.testing.expect(!std.mem.eql(u8, old_cover, new_cover));
    // At the same path, but another cover: the pool never shows the old one's pixels
    const source_after = covers.Source.of(remade);
    try std.testing.expectEqualStrings(picture_before, source_after.picture.?);
    try std.testing.expect(picture_from_before != source_after.picture_from);
}

/// How many books `library` lists, the hero among them.
fn test_listed(library: *Library) u32 {
    return library.count() + @intFromBool(library.hero() != null);
}

/// The title of the one book of `library` not titled `other`.
fn test_own_title(library: *Library, other: []const u8) []const u8 {
    const hero = library.hero() orelse &test_page(library, 0)[0];
    if (!std.mem.eql(u8, hero.title, other)) return hero.title;
    return test_page(library, 0)[0].title;
}

test "a book the walk finds that can't be read whole is listed by its name, never dropped" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    // A PDF damaged past reading: still a PDF by its bytes, listed by its name
    var path: [file.own_path_bytes_max]u8 = undefined;
    const damaged = try path_in(&path, root, "documents/Torn.pdf");
    try std.testing.expect(file.write_small(damaged, "%PDF-1.7\n1 0 obj nothing more"));
    // A file named an EPUB that's no book at all: its bytes say so, and it's left out
    var junk_path: [file.own_path_bytes_max]u8 = undefined;
    const junk = try path_in(&junk_path, root, "documents/Junk.epub");
    try std.testing.expect(file.write_small(junk, "not a book"));
    // A zip without an EPUB's container: no EPUB, left out too
    const alloc = std.testing.allocator;
    const zip_only = try test_epub(alloc, "Zip", 1 << 10, null);
    defer alloc.free(zip_only);
    test_mangle(zip_only, "container.xml", "containex.xml");
    _ = try test_write_book(root, "Zip.epub", zip_only);
    // An EPUB whose package lists nothing to read: damaged, listed by its name
    const spineless = try test_epub(alloc, "Own Title", 1 << 10, null);
    defer alloc.free(spineless);
    test_mangle(spineless, "<itemref", "<itemrex");
    _ = try test_write_book(root, "Spineless.epub", spineless);
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    try std.testing.expectEqual(@as(u32, 2), test_listed(&library));
    const torn = test_book_titled(&library, "Torn");
    try std.testing.expectEqual(catalog.Origin{ .walked = .by_name }, torn.origin);
    const by_name = test_book_titled(&library, "Spineless");
    try std.testing.expectEqual(catalog.Origin{ .walked = .by_name }, by_name.origin);
}

/// Writes `data` as the book `name` in the test library at `root`'s documents: its
/// path, in `test_book_path`.
fn test_write_book(root: []const u8, name: []const u8, data: []const u8) ![:0]const u8 {
    assert(name.len > 0);
    var in_documents: [file.own_path_bytes_max]u8 = undefined;
    const book_name = try std.fmt.bufPrint(&in_documents, "documents/{s}", .{name});
    const path = try path_in(&test_book_path, root, book_name);
    try std.testing.expect(file.write_small(path, data));
    return path;
}

/// The path of the book `test_write_book` wrote last.
var test_book_path: [file.own_path_bytes_max]u8 = undefined;

/// Every `from` in `bytes` made `to`, the same length: a test book damaged in place.
fn test_mangle(bytes: []u8, from: []const u8, to: []const u8) void {
    assert(from.len == to.len);
    assert(std.mem.indexOf(u8, bytes, from) != null); // Something to damage
    var at: usize = 0; // usize: a place in a test's bytes
    while (std.mem.indexOfPos(u8, bytes, at, from)) |found| {
        @memcpy(bytes[found..][0..to.len], to);
        at = found + to.len;
    }
}

/// `path`'s change time set to a fixed one, whenever it was written: a file written
/// again reads as unchanged by its size and time.
fn test_touch(path: [:0]const u8) !void {
    var out: [64]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/touch", "-t", "202001010000", path };
    _ = process.run(&argv, &out) orelse return error.CantTouch;
}

test "a book listed by its name is read again at the next build, till it reads whole" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const alloc = std.testing.allocator;
    const whole = try test_epub(alloc, "Own Title", 1 << 10, null);
    defer alloc.free(whole);
    const damaged = try alloc.dupe(u8, whole);
    defer alloc.free(damaged);
    test_mangle(damaged, "<itemref", "<itemrex");
    const path = try test_write_book(root, "Mended.epub", damaged);
    try test_touch(path);
    {
        var library = try load(t.sources);
        defer library.deinit();
        const named = test_book_titled(&library, "Mended");
        try std.testing.expectEqual(catalog.Origin{ .walked = .by_name }, named.origin);
    }
    // Mended in place, its size and time as they were: only a book listed by its name
    // is read again, as the next build happens (a book more)
    try std.testing.expect(file.write_small(path, whole));
    try test_touch(path);
    try test_add_epub(root, "Book 1");
    var library = try load(t.sources);
    defer library.deinit();
    const read = test_book_titled(&library, "Own Title");
    try std.testing.expectEqual(catalog.Origin{ .walked = .epub }, read.origin);
}

/// An EPUB titled `title` with a small cover added to the test library at `root`.
fn test_add_epub(root: []const u8, title: []const u8) !void {
    assert(title.len > 0);
    assert(root.len > 0);
    const alloc = std.testing.allocator;
    const data = try test_epub(alloc, title, 1 << 10, null);
    defer alloc.free(data);
    var path: [file.own_path_bytes_max]u8 = undefined;
    var in_documents: [file.own_path_bytes_max]u8 = undefined;
    const book_name = try std.fmt.bufPrint(&in_documents, "documents/{s}.epub", .{title});
    try std.testing.expect(file.write_small(try path_in(&path, root, book_name), data));
}

test "an EPUB is added when its file was put here, for the newest first" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, root, "documents/Book 0.epub");
    const facts = file.facts_of(book).?;
    try std.testing.expect(facts.modified_s > 0);
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .added, .all, "");
    const listed = library.hero() orelse &test_page(&library, 0)[0];
    try std.testing.expectEqualStrings("Book 0", listed.title);
    try std.testing.expectEqual(@as(u64, @intCast(facts.modified_s)), listed.added);
}

test "an EPUB's cover is saved at the library's size as it's first shown, over one larger" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Its cover as an older noface saved it: the book's own picture, larger than shown
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    var state_buffer: [file.own_path_bytes_max]u8 = undefined;
    var cover_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, root, "documents/Book 0.epub");
    const state_path = try state.path_for(&state_buffer, t.sources.state_dir, book);
    const cover = try state.sibling(&cover_buffer, state_path, .cover);
    const large: Page = .{
        .buf = try alloc.alloc(u8, 4 * style.cover.hero_width * style.cover.hero_height),
        .width = 2 * style.cover.hero_width,
        .height = 2 * style.cover.hero_height,
        .stride = 2 * style.cover.hero_width,
    };
    @memset(large.buf, style.white);
    const drawn = try png_write.gray(alloc, large, &.{pdf_cover.drawn_by_note});
    try std.testing.expect(file.write_small(cover, drawn));
    var library = try load(t.sources);
    test_arrange(&library, .title, .all, "");
    const listed = library.hero() orelse &test_page(&library, 0)[0];
    // The build decoded no picture: the older one is kept from showing till it's made
    try std.testing.expectEqualStrings(cover, listed.thumbnail.?);
    try std.testing.expectEqual(null, listed.cover_picture());
    try std.testing.expect(test_make_cover(&library, 0));
    try std.testing.expect(!test_make_cover(&library, 0)); // None left
    try std.testing.expectEqualStrings(cover, listed.cover_picture().?); // Read again
    // Made again from the book's own, as large as fits the hero's cover, in its shape
    const saved = picture_header.size(try file.read_whole(alloc, cover)).?;
    // The test picture is a cover's usual 3 by 4, narrower than the hero's box
    try std.testing.expectEqual(style.cover.hero_height, saved.height);
    try std.testing.expectEqual(style.cover.hero_height * 3 / 4, saved.width);
    library.deinit();
    // Kept as made by the next build, which needn't read the book again
    try test_add_epub(root, "Book 1");
    library = try load(t.sources);
    defer library.deinit();
    try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, "Book 0"));
    try std.testing.expectEqual(catalog.CoverState.unmade, test_cover_state(&library, "Book 1"));
}

test "an EPUB's own cover is read from the book, as the lock screen shows it at its size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const book = try test_epub(alloc, "Book", 1 << 10, null);
    const own = (try formats.cover(alloc, book, formats.kind(book).?)).?;
    try std.testing.expectEqualSlices(u8, try test_cover(alloc, 1 << 10), own);
    try std.testing.expect(formats.kind("not a book") == null);
}

test "a page's books have the hero on the first page alone, and none while searching" {
    var buffer: [64]u8 = undefined;
    // Books past a first page, one of them in progress: the book to continue
    const root = try test_folder(&buffer, 2 * library_ui.page_books_max, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const kindle = "/mnt/us/documents/Kindle 1.azw3";
    const kindle_state = try state.path_for(&path_buffer, t.sources.state_dir, kindle);
    const place: state.State = .{ .para = 3, .percent = 42, .opened = 1000 };
    try std.testing.expect(state.save(&file.Kept.at(kindle_state), place));
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .recent, .all, "");
    try std.testing.expect(library_ui.page_count(library.count()) > 1);
    const first = library.read_page(test_view(&library, 0), &test_read);
    try std.testing.expectEqualStrings(kindle, first.hero.?.path);
    // Past the first page none is drawn, so none is in what those pages are drawn from
    const second = library.read_page(test_view(&library, 1), &test_read);
    try std.testing.expectEqual(@as(?*catalog.Entry, null), second.hero);
    // A search's heading takes its place: the hero is listed among the matches instead
    test_arrange(&library, .recent, .all, "Kindle");
    const searched = library.read_page(test_view(&library, 0), &test_read);
    try std.testing.expectEqual(@as(?*catalog.Entry, null), searched.hero);
    try std.testing.expectEqual(2 * library_ui.page_books_max, library.count());
}

test "a book's place is read from its state file, found by one listing of the folder" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 3, 2, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const kindle = "/mnt/us/documents/Kindle 1.azw3";
    const kindle_state = try state.path_for(&path_buffer, t.sources.state_dir, kindle);
    try std.testing.expect(state.save(&file.Kept.at(kindle_state), .{
        .para = 3,
        .percent = 42,
        .opened = 1000,
    }));
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .recent, .all, "");
    // The one in progress leads, as the book to continue
    const hero = library.hero().?;
    try std.testing.expectEqualStrings(kindle, hero.path);
    try std.testing.expectEqual(@as(u32, 42), hero.percent);
    for (test_page(&library, 0)) |e| try std.testing.expectEqual(@as(u32, 0), e.percent);
}

test "files an older noface named by a book's file name move to its whole path's, once" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var path: [file.own_path_bytes_max]u8 = undefined;
    // Two books of one file name in two folders, and another
    const dune = "/mnt/us/documents/Dune.azw3";
    const old_dune = "/mnt/us/documents/old/Dune.azw3";
    const other = "/mnt/us/documents/Other.azw3";
    const rows = "\n" ++ dune ++ "\tDune\tA\t0\t0\t0\t\t0\t0\n" ++
        old_dune ++ "\tDune\tA\t0\t0\t0\t\t0\t0\n" ++
        other ++ "\tOther\tA\t0\t0\t0\t\t0\t0\n";
    try std.testing.expect(file.write_small(try path_in(&path, root, "catalog"), rows));
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const dir = t.sources.state_dir;
    // As 0.2 named them: Dune's place and notes, shared by both; Other's, old and new
    try test_old_file(dir, .state, dune, "para 3\npercent 42\nopened 1000\n");
    try test_old_file(dir, .notes, dune, "highlight 1 0 5\n");
    try test_old_file(dir, .state, other, "para 3\npercent 77\nopened 1000\n");
    const other_state = try state.path_for(&path, dir, other);
    const other_place: state.State = .{ .para = 1, .percent = 10, .opened = 2000 };
    try std.testing.expect(state.save(&file.Kept.at(other_state), other_place));
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .recent, .all, "");
    for ([_][]const u8{ dune, old_dune }) |book| {
        const saved = state.look(try state.path_for(&path, dir, book));
        try std.testing.expectEqual(@as(?u32, 42), saved.percent);
        var notes_buffer: [file.own_path_bytes_max]u8 = undefined;
        const own_state = try state.path_for(&path, dir, book);
        const notes = try state.sibling(&notes_buffer, own_state, .notes);
        try std.testing.expect(file.exists(notes));
    }
    // Merged in the load that moved them, under the names the listing hadn't seen
    _ = test_page(&library, 0);
    var placed: u32 = 0;
    for (0..library.count()) |i| {
        const e = test_read.book(@intCast(i));
        if (std.mem.eql(u8, e.title, "Dune") and e.percent == 42) placed += 1;
    }
    if (library.hero()) |h| {
        if (std.mem.eql(u8, h.title, "Dune") and h.percent == 42) placed += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), placed);
    // Other's newer place is kept, its old one left where it was
    const other_now = state.look(try state.path_for(&path, dir, other));
    try std.testing.expectEqual(@as(?u32, 10), other_now.percent);
    // Moved: Dune's old files are gone
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .state, dune)));
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .notes, dune)));
}

test "0.2.0's shared files stay for a book of the same name still downloading, and its cover goes" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var path: [file.own_path_bytes_max]u8 = undefined;
    const here = "/mnt/us/documents/A/Vol 1.azw3";
    const coming = "/mnt/us/documents/B/Vol 1.azw3";
    var catalog_buffer: [file.own_path_bytes_max]u8 = undefined;
    const catalog_file = try path_in(&catalog_buffer, root, "catalog");
    const row = "{s}\tVol 1\tA\t0\t0\t0\t\t0\t{d}\n";
    var rows_buffer: [256]u8 = undefined;
    const rows = "\n" ++ row ++ row;
    const downloading = try std.fmt.bufPrint(&rows_buffer, rows, .{ here, 0, coming, 2 });
    try std.testing.expect(file.write_small(catalog_file, downloading));
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const dir = t.sources.state_dir;
    try test_old_file(dir, .state, here, "para 3\npercent 42\nopened 1000\n");
    try test_old_file(dir, .cover, here, "a cover");
    {
        var library = try load(t.sources);
        defer library.deinit();
    }
    // The one here has its copy; the one coming will want the old one, which stays
    const here_now = state.look(try state.path_for(&path, dir, here));
    try std.testing.expectEqual(@as(?u32, 42), here_now.percent);
    try std.testing.expect(file.exists(try test_old_path(&path, dir, .state, here)));
    // A cover's made again from the book: the old one goes now
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .cover, here)));
    // Downloaded: it takes its copy, and the old one is no one's. The catalog exported
    // again, a line longer, so the library sees it's changed within the same second
    const both_here = try std.fmt.bufPrint(&rows_buffer, "\n" ++ rows, .{ here, 0, coming, 0 });
    try std.testing.expect(file.write_small(catalog_file, both_here));
    {
        var library = try load(t.sources);
        defer library.deinit();
    }
    const coming_now = state.look(try state.path_for(&path, dir, coming));
    try std.testing.expectEqual(@as(?u32, 42), coming_now.percent);
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .state, here)));
}

test "a folder of books that can't be listed builds the library once, not at every load" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try path_in(&folder_buffer, root, "documents/Shut");
    try std.testing.expect(!os.failed(calls.mkdir(folder, 0o755)));
    const data = try test_epub(std.testing.allocator, "Inside", 1 << 10, null);
    defer std.testing.allocator.free(data);
    _ = try test_write_book(root, "Shut/Inside.epub", data);
    // There, but can't be listed: built from what can be, the book outside it
    try test_chmod("000", folder);
    errdefer test_chmod("755", folder) catch {}; // Ignored: only /tmp is left fuller
    var first = try load(t.sources);
    test_arrange(&first, .title, .all, "");
    try std.testing.expectEqual(@as(u32, 1), test_listed(&first));
    const generation = first.shelf().generation;
    first.deinit();
    // Still so: the index stands, never built again at every load
    var again = try load(t.sources);
    try std.testing.expectEqual(generation, again.shelf().generation);
    again.deinit();
    // Listed again: built again, the book in it found
    try test_chmod("755", folder);
    var listed = try load(t.sources);
    defer listed.deinit();
    test_arrange(&listed, .title, .all, "");
    try std.testing.expect(listed.shelf().generation != generation);
    try std.testing.expectEqual(@as(u32, 2), test_listed(&listed));
}

test "a catalog that couldn't be read is read again at the next load, unchanged" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 3, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var path: [file.own_path_bytes_max]u8 = undefined;
    const catalog_file = try path_in(&path, root, "catalog");
    try test_chmod("000", catalog_file); // There, but can't be read: none of its books
    var unread = try load(t.sources);
    test_arrange(&unread, .recent, .all, "");
    try std.testing.expectEqual(@as(u32, 0), unread.count());
    unread.deinit();
    // Readable again, its size and time as they were: built again all the same
    try test_chmod("644", catalog_file);
    var read = try load(t.sources);
    defer read.deinit();
    test_arrange(&read, .recent, .all, "");
    try std.testing.expectEqual(@as(u32, 3), read.count() + @intFromBool(read.hero() != null));
}

fn test_chmod(mode: [:0]const u8, path: [:0]const u8) !void {
    var out: [64]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{ "/bin/chmod", mode, path };
    _ = process.run(&argv, &out) orelse return error.CantChmod;
}

test "a move of a book's files cut short goes on at the next load, from what's left" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var path: [file.own_path_bytes_max]u8 = undefined;
    const dune = "/mnt/us/documents/Dune.azw3";
    const rows = "\n" ++ dune ++ "\tDune\tA\t0\t0\t0\t\t0\t0\n";
    try std.testing.expect(file.write_small(try path_in(&path, root, "catalog"), rows));
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const dir = t.sources.state_dir;
    // Cut short after the place moved: only the notes still have the old name
    const dune_state = try state.path_for(&path, dir, dune);
    const dune_place: state.State = .{ .para = 3, .percent = 42, .opened = 1000 };
    try std.testing.expect(state.save(&file.Kept.at(dune_state), dune_place));
    try test_old_file(dir, .notes, dune, "highlight 1 0 5\n");
    var library = try load(t.sources);
    defer library.deinit();
    var notes_buffer: [file.own_path_bytes_max]u8 = undefined;
    const own_state = try state.path_for(&path, dir, dune);
    try std.testing.expect(file.exists(try state.sibling(&notes_buffer, own_state, .notes)));
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .notes, dune)));
    const dune_now = state.look(try state.path_for(&path, dir, dune));
    try std.testing.expectEqual(@as(?u32, 42), dune_now.percent);
}

test "a place there but unreadable leaves the book's record as it was, never shown unread" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var path: [file.own_path_bytes_max]u8 = undefined;
    const dune = "/mnt/us/documents/Dune.azw3";
    const rows = "\n" ++ dune ++ "\tDune\tA\t0\t0\t0\t\t0\t0\n";
    try std.testing.expect(file.write_small(try path_in(&path, root, "catalog"), rows));
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const dune_state = try state.path_for(&path, t.sources.state_dir, dune);
    const place: state.State = .{ .para = 3, .percent = 42, .opened = 1000 };
    try std.testing.expect(state.save(&file.Kept.at(dune_state), place));
    {
        var library = try load(t.sources);
        defer library.deinit();
        try std.testing.expectEqual(@as(u32, 42), test_percent_of(&library, "Dune"));
    }
    // Unreadable at the next load, as on a drive failing a read
    _ = calls.unlink(dune_state); // Ignored: checked by the link made in its place
    try std.testing.expect(!os.failed(calls.symlink(dune_state, dune_state)));
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expectEqual(@as(u32, 42), test_percent_of(&library, "Dune"));
}

test "an EPUB whose place can't be read keeps how far it was through a rebuild" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var path: [file.own_path_bytes_max]u8 = undefined;
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const book = try path_in(&path, root, "documents/Book 0.epub");
    var state_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book_state = try state.path_for(&state_buffer, t.sources.state_dir, book);
    const place: state.State = .{ .para = 3, .percent = 42, .opened = 1000 };
    try std.testing.expect(state.save(&file.Kept.at(book_state), place));
    {
        var library = try load(t.sources);
        defer library.deinit();
        try std.testing.expectEqual(@as(u32, 42), test_percent_of(&library, "Book 0"));
    }
    // Unreadable at the next load, as on a drive failing a read
    _ = calls.unlink(book_state); // Ignored: checked by the link made in its place
    try std.testing.expect(!os.failed(calls.symlink(book_state, book_state)));
    // And a new EPUB, so the index is built again, its records made afresh
    const data = try test_epub(std.testing.allocator, "Book 1", 1 << 10, null);
    defer std.testing.allocator.free(data);
    const written = try path_in(&path, root, "documents/Book 1.epub");
    try std.testing.expect(file.write_small(written, data));
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expectEqual(@as(u32, 42), test_percent_of(&library, "Book 0"));
}

test "a listed book whose place can't be read keeps how far it was through a rebuild" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var path: [file.own_path_bytes_max]u8 = undefined;
    const dune = "/mnt/us/documents/Dune.azw3";
    // And a book in the cloud, which has no file, so no path
    const rows = "\n" ++ dune ++ "\tDune\tA\t0\t0\t0\t\t0\t0\n" ++
        "\tAway\tB\t0\t0\t0\t\t0\t1\tKEYAWAY\tPDOC\n";
    try std.testing.expect(file.write_small(try path_in(&path, root, "catalog"), rows));
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var state_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dune_state = try state.path_for(&state_buffer, t.sources.state_dir, dune);
    const place: state.State = .{ .para = 3, .percent = 42, .opened = 1000 };
    try std.testing.expect(state.save(&file.Kept.at(dune_state), place));
    {
        var library = try load(t.sources);
        defer library.deinit();
        try std.testing.expectEqual(@as(u32, 42), test_percent_of(&library, "Dune"));
    }
    // Unreadable at the next load, as on a drive failing a read
    _ = calls.unlink(dune_state); // Ignored: checked by the link made in its place
    try std.testing.expect(!os.failed(calls.symlink(dune_state, dune_state)));
    // And an EPUB new to the library, so the index is built again, its records afresh
    const data = try test_epub(std.testing.allocator, "Book 1", 1 << 10, null);
    defer std.testing.allocator.free(data);
    const written = try path_in(&path, root, "documents/Book 1.epub");
    try std.testing.expect(file.write_small(written, data));
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expectEqual(@as(u32, 42), test_percent_of(&library, "Dune"));
}

test "books on the device are hidden by their paths, read on among the hidden books" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 1, 2, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expect(test_shows(&library, "Book 0"));
    try std.testing.expect(test_shows(&library, "Kindle 0"));
    const local = library.local_count();
    // The walked EPUB and the device's book the store doesn't know, each by its path
    var hidden_buffer: [file.own_path_bytes_max]u8 = undefined;
    const hidden_path = try hidden.file_path(&hidden_buffer, t.sources.state_dir);
    var epub_buffer: [file.own_path_bytes_max]u8 = undefined;
    const epub_path = try path_in(&epub_buffer, root, "documents/Book 0.epub");
    try std.testing.expect(file.append_line(hidden_path, epub_path));
    try std.testing.expect(file.append_line(hidden_path, "/mnt/us/documents/Kindle 0.azw3"));
    library.reload(null);
    try std.testing.expect(!test_shows(&library, "Book 0"));
    try std.testing.expect(!test_shows(&library, "Kindle 0"));
    try std.testing.expect(test_shows(&library, "Book 1"));
    try std.testing.expect(test_shows_in(&library, .hidden, "Book 0"));
    try std.testing.expect(test_shows_in(&library, .hidden, "Kindle 0"));
    try std.testing.expectEqual(@as(u32, 2), library.count());
    // Still on the device, counted so, and read on there: its place saved
    try std.testing.expectEqual(local, library.local_count());
    _ = test_page(&library, 0);
    const read_on = test_read.picked(0);
    try std.testing.expect(read_on.entry.hidden);
    try std.testing.expect(read_on.entry.is_local());
    var progress: catalog.Progress = .of(read_on.entry.*);
    progress.percent = 40;
    library.save(read_on.id, progress);
    try std.testing.expect(test_shows_in(&library, .hidden, "Book 0"));
}

test "a cloud book hidden from its card is left out, and stays hidden once downloaded" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var path: [file.own_path_bytes_max]u8 = undefined;
    const catalog_path = try path_in(&path, root, "catalog");
    // Two in the cloud, by their keys
    const away_cloud = "\tAway\tB\t0\t0\t0\t\t0\t1\tKEYAWAY\tPDOC\tg\n";
    const kept_cloud = "\tKept\tC\t0\t0\t0\t\t0\t1\tKEYKEPT\tPDOC\tg\n";
    try std.testing.expect(file.write_small(catalog_path, away_cloud ++ kept_cloud));
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expect(test_shows(&library, "Away"));
    // Hidden, as the card hides it, and the library read again, as the card has it read
    var hidden_buffer: [file.own_path_bytes_max]u8 = undefined;
    const hidden_path = try hidden.file_path(&hidden_buffer, t.sources.state_dir);
    try std.testing.expect(file.append_line(hidden_path, "KEYAWAY\tPDOC"));
    library.reload(null);
    try std.testing.expect(!test_shows(&library, "Away"));
    try std.testing.expect(test_shows(&library, "Kept"));
    // Under no other filter, nor found by a search
    for ([_]catalog.Filter{ .unread, .read, .downloaded }) |f| {
        try std.testing.expect(!test_shows_in(&library, f, "Away"));
    }
    try std.testing.expectEqual(@as(u32, 0), library.matches("Away").entries.len);
    // Among the hidden books alone, marked so, none of them leading
    try std.testing.expect(test_shows_in(&library, .hidden, "Away"));
    try std.testing.expect(!test_shows_in(&library, .hidden, "Kept"));
    try std.testing.expect(library.hero() == null);
    try std.testing.expect(test_read.book(0).hidden);
    // Downloaded: on the device, still hidden by its key, and its line kept
    const away_here = "/mnt/us/documents/Away.kfx\tAway\tB\t0\t0\t0\t\t0\t0\tKEYAWAY\tPDOC\tg\n";
    try std.testing.expect(file.write_small(catalog_path, kept_cloud ++ away_here));
    library.reload(null);
    try std.testing.expect(!test_shows(&library, "Away"));
    try std.testing.expect(test_shows_in(&library, .hidden, "Away"));
    try std.testing.expect(test_read.book(0).is_local());
    // Its download removed later, in the cloud again: hidden still
    try std.testing.expect(file.write_small(catalog_path, kept_cloud ++ away_cloud));
    library.reload(null);
    try std.testing.expect(!test_shows(&library, "Away"));
}

/// Whether the library shows the book titled `title`, as the hero or in its list.
fn test_shows(library: *Library, title: []const u8) bool {
    return test_shows_in(library, .all, title);
}

/// Whether the books `filter` lets through include the one titled `title`, hero or not.
fn test_shows_in(library: *Library, filter: catalog.Filter, title: []const u8) bool {
    assert(title.len > 0);
    test_arrange(library, .recent, filter, "");
    if (library.hero()) |h| assert(h.title.len > 0); // Every test names its books
    if (library.hero()) |h| {
        if (std.mem.eql(u8, h.title, title)) return true;
    }
    _ = test_page(library, 0);
    for (0..library.count()) |i| {
        if (std.mem.eql(u8, test_read.book(@intCast(i)).title, title)) return true;
    }
    return false;
}

/// The percent the library shows for the book titled `title`, hero or not.
fn test_percent_of(library: *Library, title: []const u8) u32 {
    return test_book_titled(library, title).percent;
}

/// The book titled `title`, the hero or on the first page, which the tests' fit on.
fn test_book_titled(library: *Library, title: []const u8) *catalog.Entry {
    assert(title.len > 0);
    assert(library.shared.in_use);
    test_arrange(library, .recent, .all, "");
    if (library.hero()) |h| {
        if (std.mem.eql(u8, h.title, title)) return h;
    }
    _ = test_page(library, 0);
    for (0..library.count()) |i| {
        const e = test_read.book(@intCast(i));
        if (std.mem.eql(u8, e.title, title)) return e;
    }
    unreachable; // Every test names one of its books
}

/// Where noface 0.2 kept a `kind` of file about `book`.
fn test_old_path(buffer: []u8, dir: []const u8, kind: state.Kind, book: []const u8) ![:0]u8 {
    return state.file_path(buffer, dir, kind, state.key_by_name(book));
}

fn test_old_file(dir: []const u8, kind: state.Kind, book: []const u8, text: []const u8) !void {
    var buffer: [file.own_path_bytes_max]u8 = undefined;
    try std.testing.expect(file.write_small(try test_old_path(&buffer, dir, kind, book), text));
}

test "a book read and saved moves up, and keeps its place through a reload" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 30, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var library = try load(t.sources);
    test_arrange(&library, .recent, .all, "");
    _ = test_page(&library, 0);
    // Not the hero: page one's last
    const last = test_read.picked(test_read.filled - 1);
    const e = last.entry;
    var progress: catalog.Progress = .of(e.*);
    const title = try std.testing.allocator.dupe(u8, e.title);
    defer std.testing.allocator.free(title);
    progress.percent = 50;
    progress.last = 5000;
    progress.seconds_read = 60;
    progress.words_left = 1234;
    library.save(last.id, progress);
    test_arrange(&library, .recent, .all, "");
    try std.testing.expectEqualStrings(title, library.hero().?.title);
    try std.testing.expectEqual(@as(?u64, 1234), library.hero().?.words_left);
    library.deinit();
    var again = try load(t.sources);
    defer again.deinit();
    test_arrange(&again, .progress, .unread, "");
    try std.testing.expectEqualStrings(title, again.hero().?.title);
    try std.testing.expectEqual(@as(u32, 50), again.hero().?.percent);
    try std.testing.expectEqual(@as(?u64, 1234), again.hero().?.words_left);
}

test "a book with a long path is listed, where one past 320 bytes was silently dropped" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const name: [600]u8 = @splat('x');
    var row_buffer: [800]u8 = undefined;
    const row = try std.fmt.bufPrint(&row_buffer, "/mnt/us/documents/{s}.kfx\tLong\tx\n", .{
        &name,
    });
    try std.testing.expect(file.write_small(t.sources.catalog.path, row));
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .recent, .all, "");
    _ = test_page(&library, 0);
    const listed = library.hero() orelse test_read.book(0);
    try std.testing.expectEqualStrings("Long", listed.title);
    try std.testing.expectEqual(@as(usize, 618 + 4), listed.path.len);
}

test "an EPUB's own series is listed when its package is stored, not deflated" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    // Its package read in the book's file itself, which is let go of before it's listed
    const data = try test_epub(std.testing.allocator, "Dune", 1 << 10, "The Dune Saga");
    defer std.testing.allocator.free(data);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const written = try path_in(&path_buffer, root, "documents/Dune.epub");
    try std.testing.expect(file.write_small(written, data));
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    _ = test_page(&library, 0);
    const listed = library.hero() orelse test_read.book(0);
    try std.testing.expectEqualStrings("Dune", listed.title);
    try std.testing.expectEqualStrings("The Dune Saga", listed.series.?.name);
}

test "a download is watched by its own file, not by reading the whole catalog again" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, root, "documents/B.kfx");
    var row_buffer: [400]u8 = undefined;
    const row = try std.fmt.bufPrint(&row_buffer, "{s}\tB\tx\t0\t0\t0\t\t0\t2\n", .{book});
    try std.testing.expect(file.write_small(t.sources.catalog.path, row));
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expectEqual(@as(u32, 1), library.downloading_count());
    // Its file not there yet, or partial: still coming, and nothing else is read
    try std.testing.expectEqual(Download.waiting, library.watch_download());
    try std.testing.expect(file.write_small(book, "not " ++ test_whole_book));
    try std.testing.expectEqual(Download.waiting, library.watch_download());
    // Whole: it has arrived, though the list still has it coming
    try std.testing.expect(file.write_small(book, test_whole_book));
    try std.testing.expectEqual(Download.arrived, library.watch_download());
}

test "an EPUB the device's list gives is listed once, as the device's, not found again" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 2, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var row_buffer: [400]u8 = undefined;
    const row = try std.fmt.bufPrint(&row_buffer, "{s}/documents/Book 0.epub\tListed\tx\n", .{
        root,
    });
    try std.testing.expect(file.write_small(t.sources.catalog.path, row));
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    const listed = library.count() + @intFromBool(library.hero() != null);
    try std.testing.expectEqual(@as(u32, 2), listed);
    try std.testing.expect(test_shows(&library, "Listed"));
    try std.testing.expect(test_shows(&library, "Book 1"));
    try std.testing.expect(!test_shows(&library, "Book 0"));
}

test "a walked EPUB whose path shares its key with one the device lists is listed too" {
    const alloc = std.testing.allocator;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    // Two names whose paths share a key: among a few hundred thousand, some do
    const Named = struct { key: u32, number: u32 };
    const candidates_count = 1 << 18;
    const named = try alloc.alloc(Named, candidates_count);
    defer alloc.free(named);
    var path: [file.own_path_bytes_max]u8 = undefined;
    for (named, 0..) |*n, number| {
        var in_documents: [32]u8 = undefined;
        const book_name = try std.fmt.bufPrint(&in_documents, "documents/C{d}.epub", .{number});
        const at = try path_in(&path, root, book_name);
        n.* = .{ .key = builder.test_given_key(at), .number = @intCast(number) };
    }
    const by_key = struct {
        fn less(_: void, a: Named, b: Named) bool {
            return a.key < b.key;
        }
    }.less;
    std.mem.sort(Named, named, {}, by_key);
    const pair = for (named[1..], named[0 .. named.len - 1]) |n, before| {
        if (n.key == before.key) break .{ before.number, n.number };
    } else return error.NoPathsShareAKey;
    var titles: [2][16]u8 = undefined;
    const listed_name = try std.fmt.bufPrint(&titles[0], "C{d}", .{pair[0]});
    const walked_name = try std.fmt.bufPrint(&titles[1], "C{d}", .{pair[1]});
    try test_add_epub(root, listed_name);
    try test_add_epub(root, walked_name);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    // The listed one after another book's line, so its own is read back where it starts
    var rows_buffer: [600]u8 = undefined;
    const rows = try std.fmt.bufPrint(&rows_buffer, "/mnt/us/documents/K.azw3\tOther\tx\n" ++
        "{s}/documents/{s}.epub\tListed\tx\n", .{ root, listed_name });
    try std.testing.expect(file.write_small(t.sources.catalog.path, rows));
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    try std.testing.expect(test_shows(&library, "Listed"));
    try std.testing.expect(!test_shows(&library, listed_name)); // The device's, once
    try std.testing.expect(test_shows(&library, walked_name)); // Its key shared, walked
    try std.testing.expect(test_shows(&library, "Other"));
}

test "an index torn, damaged or cut short is built again as it's loaded" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 50, 3, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var good = try load(t.sources);
    test_arrange(&good, .author, .all, "");
    const count = good.count();
    const generation = good.shelf().generation;
    good.deinit();
    var records_buffer: [file.own_path_bytes_max]u8 = undefined;
    var header_buffer: [file.own_path_bytes_max]u8 = undefined;
    const records_path = try t.data_path(&records_buffer, "library/records");
    const header_path = try t.data_path(&header_buffer, "library/header");
    // Half a record written over, as by power lost in the middle of saving a place; a
    // header changed by a byte; records cut short, as by a crash writing them
    const torn: [32]u8 = @splat(0x55);
    const record_bytes = @sizeOf(index.Record);
    const damage = [_]struct { path: [:0]const u8, at: u64, bytes: []const u8 }{
        .{ .path = records_path, .at = index.file_head_bytes + 7 * record_bytes, .bytes = &torn },
        .{ .path = header_path, .at = 20, .bytes = "x" },
    };
    var last = generation;
    for (damage) |d| {
        try std.testing.expect(files.write_at(d.path, d.at, d.bytes));
        var rebuilt = try load(t.sources);
        defer rebuilt.deinit();
        test_arrange(&rebuilt, .author, .all, "");
        try std.testing.expectEqual(count, rebuilt.count());
        try std.testing.expect(rebuilt.shelf().generation != last);
        last = rebuilt.shelf().generation;
    }
    const records = try file.map(records_path);
    const shorter = try std.testing.allocator.dupe(u8, records[0 .. records.len - 10]);
    file.unmap(records);
    defer std.testing.allocator.free(shorter);
    try std.testing.expect(file.write_small(records_path, shorter));
    var rebuilt = try load(t.sources);
    defer rebuilt.deinit();
    test_arrange(&rebuilt, .author, .all, "");
    try std.testing.expectEqual(count, rebuilt.count());
}

test "a build whose files can't be put in place leaves the library empty, not crashed" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 5, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    // A folder where the records go: renaming the new ones over it fails, as on a
    // drive that's full, after both new files were written and closed
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    var records_buffer: [file.own_path_bytes_max]u8 = undefined;
    _ = calls.mkdir(try t.data_path(&dir_buffer, "library"), 0o755);
    const records_path = try t.data_path(&records_buffer, "library/records");
    _ = calls.mkdir(records_path, 0o755);
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expect(library.state.ix == null);
    try std.testing.expectEqual(0, library.count());
    // Built once as it loaded: arranging it, or watching a download by a timer, doesn't
    // build again what failed, though now it would take
    try std.testing.expectEqual(0, std.c.rmdir(records_path));
    test_arrange(&library, .title, .all, "");
    try std.testing.expect(library.state.ix == null);
    try std.testing.expectEqual(Download.waiting, library.watch_download());
    try std.testing.expect(library.state.ix == null);
    // A reload, as an action or a wake makes, tries once more
    library.reload(null);
    try std.testing.expect(library.state.ix != null);
    try std.testing.expectEqual(5, library.count() + @intFromBool(library.hero() != null));
}

test "every order lists the books as the catalog sorts the same books in a list" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Series by file name, authors, places and dates mixed, some on the cloud
    var rows: std.ArrayList(u8) = .empty;
    for (0..120) |i| {
        const row = "{s}/documents/T{d} -- A -- Saga {d} #{d} -- Z.kfx\tTitle {d}\t" ++
            "Author{d}, Some\t{d}\t{d}\t0\t\t{d}\t{d}\n";
        const percent = (i * 37) % 120;
        const series = .{ i % 7, i % 5 + 1 };
        const cloud = @intFromBool(i % 9 == 0);
        // Some read past 2106, as only a broken catalog says: they sort alike either way
        const last: u64 = if (i % 13 == 0) (1 << 32) + @as(u64, i) else i * 997 % 5000;
        try rows.print(alloc, row, .{
            root, i, series[0], series[1], i, i % 11, percent, last, i * 31, cloud,
        });
    }
    try std.testing.expect(file.write_small(t.sources.catalog.path, rows.items));
    var library = try load(t.sources);
    defer library.deinit();
    const entries = blk: {
        test_arrange(&library, .recent, .all, "");
        var all: std.ArrayList(catalog.Entry) = .empty;
        const ix = library.state.ix.?;
        for (0..ix.header.count) |id| {
            const e = ix.entry(@intCast(id));
            var copy = e;
            copy.title = try alloc.dupe(u8, e.title);
            copy.path = try alloc.dupeSentinel(u8, e.path, 0);
            copy.author = try alloc.dupe(u8, e.author);
            if (e.series) |series| {
                copy.series = .{ .name = try alloc.dupe(u8, series.name), .index = series.index };
            }
            try all.append(alloc, copy);
        }
        break :blk all.items;
    };
    for (std.enums.values(catalog.Order)) |order| {
        test_arrange(&library, order, .all, "");
        const listed = try test_titles(&library, alloc);
        catalog.sort(entries, order);
        const hero_title = library.hero().?.title;
        var at: u32 = 0;
        for (entries) |e| {
            if (std.mem.eql(u8, e.title, hero_title)) continue; // The hero, ahead of them
            try std.testing.expectEqualStrings(e.title, listed[at]);
            at += 1;
        }
        try std.testing.expectEqual(listed.len, at);
    }
}

test "a large library takes the same memory as a small one, and is looked through quickly" {
    var sizes: [2]u64 = undefined;
    for ([_]u32{ 1000, 20_000 }, &sizes) |books, *live| {
        var buffer: [64]u8 = undefined;
        const root = try test_folder(&buffer, books, 0, 1 << 10);
        defer test_paths.remove_folder(root);
        var t: TestLibrary = undefined;
        try t.init(root, .in_turn);
        defer t.deinit();
        const t0 = os.now_us();
        var library = try load(t.sources);
        defer library.deinit();
        const t1 = os.now_us();
        test_arrange(&library, .title, .unread, "");
        const t2 = os.now_us();
        test_arrange(&library, .title, .unread, "17");
        const t3 = os.now_us();
        _ = test_page(&library, library_ui.page_count(library.count()) - 1);
        const t4 = os.now_us();
        live.* = t.budget.peak;
        try std.testing.expect(library.count() > 0);
        if (std.c.getenv("NOFACE_BENCH") != null) {
            const format = "{d} books: load {d} ms, sort {d} ms, search {d} ms, page {d} ms\n";
            std.debug.print(format, .{
                books,
                (t1 - t0) / 1000,
                (t2 - t1) / 1000,
                (t3 - t2) / 1000,
                (t4 - t3) / 1000,
            });
        }
    }
    try std.testing.expectEqual(sizes[0], sizes[1]);
}
