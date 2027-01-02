//! The library's books: the device's own, by its catalog, and EPUBs and PDFs found on its
//! drive, in an index there (library/index.zig) built when what it's built from changes.
//! The screens see a `Library`: how it's arranged, the book to continue, and a page's
//! books.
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
const sorter = @import("../library/sorter.zig");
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

/// What the library takes of its region beside the shared buffers: its books read back, a
/// page and a few more, each with its texts.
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
    /// The library's: outlives it.
    budget: *memory.Budget,
    /// Bump: each EPUB as it's read, and a walk's folders.
    scratch: *memory.Budget,
    /// Bump: a cover being made, lent to it alone.
    cover_scratch: *memory.Budget,
    /// Bump: where that cover's pictures are decoded.
    cover_decoders: *memory.Budget,
    /// Where a cover is made: beside the event loop, or in turn.
    work: *worker.Worker,
    /// The device's own list of books, and how it's read.
    catalog: catalog.Source,
    /// Where EPUBs are found.
    documents: []const u8,
    /// Each book's place and cover, and the index's folder.
    state_dir: []const u8,
    /// As `builder.Places.reading`.
    reading: index.Reading,
};

/// What tells that the device's catalog changed without reading it: the size and change
/// time of each file it has watched, none where there's no catalog.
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
    /// No file it has as coming is whole, and the catalog hasn't changed since the list was
    /// exported.
    waiting,
    /// A file it has as coming is whole: build the index again to list it as here.
    arrived,
    /// The catalog changed: export the list and read it again to learn what did, if
    /// anything.
    catalog_changed,
    /// The last build failed, and it's time to try again.
    rebuild_due,
};

/// A build that failed: tried again after a gap, each twice the one before, up to
/// `gap_us_max`.
const FailedBuild = struct {
    gap_us: u64,
    due_us: u64,

    const gap_us_min = std.time.us_per_min;
    const gap_us_max = 32 * std.time.us_per_min;

    /// A build that failed at `now`, after `last` failed: one tried ahead of its time leaves it.
    fn after(last: ?FailedBuild, now: u64) FailedBuild {
        const gap_us = if (last) |l| gap: {
            if (now < l.due_us) return l;
            break :gap @min(2 * l.gap_us, gap_us_max);
        } else gap_us_min;
        assert(gap_us >= gap_us_min);
        assert(gap_us <= gap_us_max);
        return .{ .gap_us = gap_us, .due_us = now + gap_us };
    }
};

/// What tells two readings of the library apart on screen: the build, and how many books
/// are here and coming down.
pub const Shelf = struct { generation: u64, local: u32, downloading: u32 };

/// A page of books read back (`Library.read_page`), the caller's: each book's record with
/// its texts, and the first `filled` of them as entries to draw.
pub const PageBooks = struct {
    slots: [library_ui.page_books_max]index.Slot = @splat(.{}),
    entries: [library_ui.page_books_max]catalog.Entry = undefined,
    filled: u32 = 0,
    /// Null with none read into it yet.
    page: ?u32 = null,

    /// The books read back, as entries to draw.
    pub fn books(p: *PageBooks) []catalog.Entry {
        assert(p.filled <= p.entries.len);
        if (p.filled > 0) assert(p.slots[p.filled - 1].holds());
        return p.entries[0..p.filled];
    }

    /// Book `i` of them, picked to read or act on.
    pub fn picked(p: *PageBooks, i: u32) Picked {
        const entry = p.book(i);
        return .{ .id = p.slots[i].id.?, .entry = entry };
    }

    /// Book `i` of them, as read back.
    pub fn book(p: *PageBooks, i: u32) *catalog.Entry {
        assert(i < p.filled);
        assert(p.slots[i].holds());
        return &p.entries[i];
    }
};

/// A book picked to read or act on: its record's id, which what it changes is saved back
/// by, and its entry, read only, good until the slot it's in is read again.
pub const Picked = struct { id: u32, entry: *const catalog.Entry };

/// How the books are arranged: their order, and those a filter and a search let through. The
/// library's own, which the screens read (`Library.look`) and change whole (`Library.arrange`).
pub const Look = struct {
    order: catalog.Order = .recent,
    filter: catalog.Filter = .all,
    words: search.Query = .{},
    /// The reading lists the articles shown are of, whose waiting items the Articles'
    /// button counts and gets.
    lists: catalog.Lists = .every,

    /// A search looks through the books listed, never the hidden, and one reading list is
    /// shown of the articles alone.
    fn invariants(look: *const Look) void {
        assert(look.words.len <= look.words.buf.len);
        if (look.filter == .hidden) assert(look.words.len == 0);
        if (look.lists == .one) assert(look.filter == .articles);
    }

    /// The index's run of ids the look's books are among: the hidden filter's is its own,
    /// which no other look ever meets.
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

/// The most covers asked to be made while one page is shown: those of every page kept drawn
/// (screens/library.zig `prepare_near`), a step for each.
pub const covers_asked_max = page_cache.slots * page_covers_max;

/// The books whose cover couldn't be made yet (`builder.Made.later`: no memory, a full drive),
/// by id, the latest over the oldest: room for every cover asked, so none is tried twice.
const CoversLater = struct {
    ids: [covers_asked_max]?u32 = @splat(null),
    next: u32 = 0,

    /// Notes that book `id`'s cover couldn't be made yet.
    fn note(later: *CoversLater, id: u32) void {
        assert(later.next < later.ids.len);
        assert(!later.has(id));
        later.ids[later.next] = id;
        later.next = (later.next + 1) % @as(u32, later.ids.len);
    }

    /// Whether book `id`'s cover couldn't be made yet, lately.
    fn has(later: *const CoversLater, id: u32) bool {
        assert(later.next < later.ids.len);
        for (later.ids) |noted| {
            if (noted == id) return true;
        }
        return false;
    }

    /// None noted: as the library is read again, whose ids may name other books.
    fn clear(later: *CoversLater) void {
        later.* = .{};
        assert(later.next == 0);
    }
};

/// A book's cover being made by the worker: what it's made from, copied in, the memory it's made
/// in, lent to it alone, and what came of it. The worker touches nothing the event loop does.
const CoverJob = struct {
    /// The book's record, its cover written into it once made.
    id: u32 = 0,
    /// The build of the index `id` is a record of: another may give it to another book.
    generation: u64 = 0,
    book: Path = .{},
    cover: Path = .{},
    /// The covers' scratch, while it's posted.
    scratch: ?*memory.Budget = null,
    /// The covers' decoders, while it's posted.
    decoders: ?*memory.Budget = null,
    made: builder.Made = .later,

    /// A path copied in, cut to `files.path_bytes_max` as the index keeps it.
    const Path = struct {
        bytes: [files.path_bytes_max + 1]u8 = undefined,
        len: u32 = 0,

        fn of(text: []const u8) Path {
            assert(text.len > 0);
            assert(text.len <= files.path_bytes_max);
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
        const nothing_made_yet = j.made == .later;
        assert(nothing_made_yet);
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
        assert(scratch.live == 0);
        assert(decoders.live == 0);
    }
};

/// A library's index open, its arrangement, and its books read back: one block of the library's
/// region.
const State = struct {
    /// Null for a library whose index won't read.
    ix: ?index.Index = null,
    dir_buffer: [files.path_bytes_max]u8 = undefined,
    dir_len: u32 = 0,
    /// The device's catalog as it was just before the book list was last exported: a change
    /// after that is new. None as a library opens, so its first look exports the list.
    catalog_seen: CatalogFacts = .{},
    /// A book the index has as coming down is whole: the next load builds the index again
    /// to list it as here, though nothing it's built from changed.
    build_again: bool = false,
    /// The last build, if it failed: whatever it was for is still to be listed.
    failed_build: ?FailedBuild = null,
    look: Look = .{},
    /// The ids of the books the look lets through, by rank in its order.
    arranged: sorter.Sorter,
    beats: heartbeat.Beats,
    hero_slot: index.Slot = .{},
    /// The book after the one just read.
    next_slot: index.Slot = .{},
    search_slots: [search_sheet.max_rows]index.Slot = @splat(.{}),
    search_entries: [search_sheet.max_rows]catalog.Entry = undefined,
    search_filled: u32 = 0,
    /// The books whose cover couldn't be made yet.
    covers_later: CoversLater = .{},
    /// The cover being made, the worker's while it's posted (`Library.make_cover`).
    cover_job: CoverJob = .{},

    fn dir(s: *const State) [:0]const u8 {
        assert(s.dir_len > 0);
        assert(s.dir_len <= s.dir_buffer.len);
        return s.dir_buffer[0..s.dir_len :0];
    }

    /// The index, when one is open.
    fn opened(s: *State) ?*index.Index {
        if (s.ix) |*ix| return ix;
        return null;
    }

    /// What the look lets through, the articles being those in `documents`.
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
    /// In the library's region, on its budget.
    state: *State,

    /// Closes the library, the record of a cover still being made written before its index goes.
    pub fn deinit(l: *Library) void {
        assert(l.sources.budget.live >= @sizeOf(State));
        assert(l.shared.in_use);
        l.settle_cover();
        l.state.arranged.reset();
        if (l.state.opened()) |ix| ix.close();
        l.sources.budget.allocator().destroy(l.state);
        l.shared.in_use = false;
    }

    pub fn count(l: *const Library) u32 {
        return l.state.arranged.pushed;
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

    /// Whether a download watched has arrived. The catalog changed at all counts too: a book may
    /// come by a sync, or its flag be stuck.
    pub fn watch_download(l: *Library) Download {
        assert(l.shared.in_use);
        if (l.rebuild_due()) return .rebuild_due;
        const acted_on_already = l.state.failed_build != null;
        if (!acted_on_already and l.download_whole()) return .arrived;
        if (!l.catalog_changed()) return .waiting;
        return .catalog_changed;
    }

    /// Whether a file the index has as coming is whole.
    fn download_whole(l: *Library) bool {
        assert(l.shared.in_use);
        const ix = l.state.opened() orelse return false;
        assert(ix.header.downloading <= ix.header.records());
        for (0..ix.header.downloading) |i| {
            const id = ix.coming(@intCast(i));
            if (l.sources.catalog.downloaded(ix.entry(id).path)) return true;
        }
        return false;
    }

    /// Whether the last build failed long enough ago to try again: the next reload does.
    fn rebuild_due(l: *const Library) bool {
        assert(l.shared.in_use);
        const failed = l.state.failed_build orelse return false;
        assert(failed.due_us >= failed.gap_us);
        return os.now_us() >= failed.due_us;
    }

    /// Whether reading the library again may list other books, no download being watched: cheap
    /// enough for every tick.
    pub fn may_have_changed(l: *const Library) bool {
        return l.rebuild_due() or l.catalog_changed();
    }

    /// The catalog taken as seen as it was read just `before` an export. Read after one, it
    /// would leave a book that landed during the export unseen.
    pub fn saw_catalog(l: *Library, before: CatalogFacts) void {
        assert(l.shared.in_use);
        l.state.catalog_seen = before;
    }

    /// The index built again at the next reload: a download it has as coming is whole.
    pub fn arrived(l: *Library) void {
        assert(l.shared.in_use);
        l.state.build_again = true;
    }

    /// Whether the device's catalog changed since the library was read, by its files' sizes
    /// and times.
    fn catalog_changed(l: *const Library) bool {
        assert(l.shared.in_use);
        return !std.meta.eql(CatalogFacts.read(), l.state.catalog_seen);
    }

    /// How the books are arranged now.
    pub fn look(l: *const Library) *const Look {
        l.state.look.invariants();
        return &l.state.look;
    }

    /// Arranges the books by `look_new`. The hidden books are kept in sight here only while
    /// they show already: bringing them into it is `unlock_hidden`'s.
    pub fn arrange(l: *Library, look_new: Look) void {
        if (look_new.filter == .hidden) assert(l.state.look.filter == .hidden);
        l.arranged(look_new);
    }

    /// The hidden books shown, arranged by `look_new`: called by the library screen alone,
    /// once their PIN was entered (screens/pin.zig). Nothing else brings them into sight.
    pub fn unlock_hidden(l: *Library, look_new: Look) void {
        assert(look_new.filter == .hidden);
        assert(l.state.look.filter != .hidden);
        l.arranged(look_new);
    }

    /// The books laid out by `look_new`, as `arrange` and `unlock_hidden` allow it.
    fn arranged(l: *Library, look_new: Look) void {
        look_new.invariants();
        assert(l.shared.in_use);
        const s = l.state;
        s.look = look_new;
        l.lay_out();
    }

    /// Sorts the books the look lets through: none without an index, which the next reload tries
    /// to build again, nor when they can't be sorted.
    fn lay_out(l: *Library) void {
        const s = l.state;
        s.look.invariants();
        s.arranged.reset();
        s.hero_slot.id = null;
        const ix = s.opened() orelse return;
        const part = s.look.part();
        const hero_id = hero_among(ix, part);
        if (hero_id) |h| ix.read(h, &s.hero_slot);
        const a_heading_takes_its_place = library_ui.heads(s.look.filter, s.look.words.words());
        const leave_out = if (a_heading_takes_its_place) null else hero_id;
        const through = s.through(l.sources.documents);
        view.arrange(&s.arranged, ix, part, s.look.order, through, leave_out) catch |err| {
            log.info("library: books not sorted ({s}), so none shown", .{@errorName(err)});
            s.arranged.reset();
        };
        assert(l.count() <= ix.header.ids(part).len);
    }

    /// The record of the book to continue among those of `part`, if there's one. The hidden books,
    /// shown on their own, have none lead.
    fn hero_among(ix: *index.Index, part: index.Part) ?u32 {
        switch (part) {
            .listed => {
                const listed: view.InPart = .{ .ix = ix, .part = .listed };
                const place = catalog.pick_hero(listed) orelse return null;
                assert(place < listed.count());
                return listed.id(place);
            },
            .hidden => return null,
        }
    }

    /// The hero, picked to read or act on.
    pub fn hero_picked(l: *const Library) ?Picked {
        const slot = &l.state.hero_slot;
        const entry = l.hero() orelse return null;
        assert(entry == &slot.entry);
        return .{ .id = slot.id.?, .entry = entry };
    }

    /// Match `i` of the last search (`matches`), picked to read.
    pub fn match_picked(l: *Library, i: u32) Picked {
        const s = l.state;
        assert(i < s.search_filled);
        assert(s.search_slots[i].holds());
        return .{ .id = s.search_slots[i].id.?, .entry = &s.search_entries[i] };
    }

    /// The book to continue, when there is one, always on this device: a book in the cloud
    /// can't be opened from its place. Whether a page draws it is `hero_on`'s.
    pub fn hero(l: *const Library) ?*catalog.Entry {
        const slot = &l.state.hero_slot;
        if (!slot.holds()) return null;
        assert(slot.entry.is_local());
        return &slot.entry;
    }

    /// The book to continue where page `page_view` draws it (`View.draws_hero`), or null.
    fn hero_on(l: *const Library, page_view: library_ui.View) ?*catalog.Entry {
        assert(page_view.index < library_ui.page_count(l.count()));
        if (!page_view.draws_hero()) return null;
        return l.hero();
    }

    /// What's set over library page `page_index` of the books as arranged, `foot` at its
    /// foot, on `today`. Views are made from the look here alone.
    pub fn view_of(
        l: *const Library,
        page_index: u32,
        foot: library_ui.Foot,
        today: library_ui.Day,
    ) library_ui.View {
        const look_now = l.look();
        assert(page_index < library_ui.page_count(l.count()));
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

    /// The books on library page `page_view` of those let through, read back into `into`,
    /// the caller's, with the hero where that page draws it.
    pub fn read_page(
        l: *Library,
        page_view: library_ui.View,
        into: *PageBooks,
    ) library_ui.Books {
        const s = l.state;
        const page_index = page_view.index;
        assert(page_index < library_ui.page_count(l.count()));
        into.filled = 0;
        into.page = page_index;
        const ix = s.opened() orelse return l.books_of(page_view, into);
        var ids_buffer: [library_ui.page_books_max]u32 = undefined;
        const ids = l.page_ids(page_index, &ids_buffer);
        for (ids, into.slots[0..ids.len], into.entries[0..ids.len]) |id, *slot, *e| {
            ix.read(id, slot);
            e.* = slot.entry;
        }
        into.filled = @intCast(ids.len);
        return l.books_of(page_view, into);
    }

    /// The books of page `page_view` as `read` holds them, read back by `read_page`, with
    /// the hero where that page draws it.
    pub fn books_of(
        l: *const Library,
        page_view: library_ui.View,
        read: *PageBooks,
    ) library_ui.Books {
        assert(read.page.? == page_view.index);
        const result: library_ui.Books = .{
            .shown = read.books(),
            .hero = l.hero_on(page_view),
            .count = l.count(),
        };
        assert(result.shown.len <= result.count);
        return result;
    }

    /// Gets the next cover of a page not shown ready: one not saved yet made, or the first not kept
    /// decoded. False with every one ready, or one being made beside, which the rest wait for.
    pub fn prepare_cover(
        l: *Library,
        pool: *covers.Pool,
        fonts: Fonts,
        page_view: library_ui.View,
    ) bool {
        const s = l.state;
        const page_index = page_view.index;
        assert(page_index < library_ui.page_count(l.count()));
        const ix = s.opened() orelse return false;
        if (l.make_cover(page_view, null)) return true;
        if (l.sources.work.busy()) return false;
        var ids: [library_ui.page_books_max]u32 = undefined;
        for (l.page_ids(page_index, &ids)) |id| {
            const e = ix.entry(id);
            const put_off = s.covers_later.has(id);
            if (e.cover == .unmade) assert(put_off);
            if (pool.prepare_grid(fonts, .of(&e))) return true;
        }
        assert(!l.covers_unmade(page_view));
        return false;
    }

    /// The ids of the books on library page `page_index`, into `ids`: fewer when they can't be
    /// read back.
    fn page_ids(
        l: *const Library,
        page_index: u32,
        ids: *[library_ui.page_books_max]u32,
    ) []const u32 {
        assert(page_index < library_ui.page_count(l.count()));
        const range = library_ui.page_range(page_index, l.count());
        const found = view.page(&l.state.arranged, range.first, range.end, ids);
        const missing = range.end - range.first - found.len;
        if (missing > 0) log.info("library: {d} books of a page not read back", .{missing});
        return found;
    }

    /// Makes the first cover of page `page_view` not saved yet, one a call, as each decodes a
    /// picture. Beside, a later call writes its record. False with none begun or taken back.
    pub fn make_cover(l: *Library, page_view: library_ui.View, read_back: ?*PageBooks) bool {
        const s = l.state;
        assert(page_view.index < library_ui.page_count(l.count()));
        if (read_back) |r| assert(r.page.? == page_view.index);
        if (l.take_cover(read_back)) return true;
        const still_made_beside = l.sources.work.busy();
        if (still_made_beside) return false;
        const ix = s.opened() orelse return false;
        const id = l.unmade_on(ix, page_view) orelse return false;
        assert(id < ix.header.records());
        l.post_cover(ix, id);
        const done_already = l.take_cover(read_back);
        if (l.sources.work.runs == .in_turn) assert(done_already);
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

    /// The cover being made finished, waited for if need be, and its record written: its
    /// scratch and an open book's regions are never in use at once (setup.zig).
    pub fn settle_cover(l: *Library) void {
        const work = l.sources.work;
        if (!work.busy()) return;
        work.finish();
        l.cover_made(null);
        assert(!work.busy());
    }

    /// Whether a cover of library page `page_view` is still to be made (`make_cover`).
    pub fn covers_unmade(l: *const Library, page_view: library_ui.View) bool {
        assert(page_view.index < library_ui.page_count(l.count()));
        const ix = l.state.opened() orelse return false;
        return l.unmade_on(ix, page_view) != null;
    }

    /// The first book of page `page_view`, the hero first where the page draws it, whose
    /// cover is to be made now: by its record alone, no text read.
    fn unmade_on(l: *const Library, ix: *index.Index, page_view: library_ui.View) ?u32 {
        const page_index = page_view.index;
        assert(page_index < library_ui.page_count(l.count()));
        if (l.hero_on(page_view) != null) {
            const id = l.state.hero_slot.id.?;
            if (l.to_make(ix, id)) return id;
        }
        var ids: [library_ui.page_books_max]u32 = undefined;
        for (l.page_ids(page_index, &ids)) |id| {
            if (l.to_make(ix, id)) return id;
        }
        return null;
    }

    /// Whether book `id`'s cover is to be made now: unmade, and not put off lately.
    fn to_make(l: *const Library, ix: *index.Index, id: u32) bool {
        assert(id < ix.header.records());
        const unmade = ix.record(id).flags.cover == .unmade;
        return unmade and !l.state.covers_later.has(id);
    }

    /// Lends the worker the job of making book `id`'s cover, the paths it needs copied in,
    /// and the covers' scratch. Only noface's own books have covers it makes.
    fn post_cover(l: *Library, ix: *index.Index, id: u32) void {
        const e = ix.entry(id);
        assert(e.cover == .unmade);
        assert(e.origin == .walked);
        assert(!l.sources.work.busy());
        assert(l.sources.cover_scratch.live == 0);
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

    /// Takes back the cover posted and writes its record: false while it's still being made
    /// beside, or none was posted.
    fn take_cover(l: *Library, read_back: ?*PageBooks) bool {
        if (!l.sources.work.take()) return false;
        l.cover_made(read_back);
        return true;
    }

    /// Writes how the cover just taken back came out into its record, and reads its copies again.
    /// Only in the build it was posted in: a later one found the cover's file as it was built.
    fn cover_made(l: *Library, read_back: ?*PageBooks) void {
        const job = &l.state.cover_job;
        assert(!l.sources.work.busy());
        assert(job.scratch.?.live == 0);
        assert(job.decoders.?.live == 0);
        const id = job.id;
        const ix = l.state.opened() orelse return;
        if (ix.header.generation() != job.generation) return;
        assert(id < ix.header.records());
        assert(ix.record(id).flags.cover == .unmade);
        const cover: catalog.CoverState = switch (job.made) {
            .later => return l.state.covers_later.note(id),
            .saved => .saved,
            .none => .none,
            .failed => .failed,
        };
        if (cover != .saved) l.forget_older_picture();
        var r = ix.record(id);
        r.flags.cover = cover;
        ix.write_record(id, &r) catch |err| {
            log.info("library: a cover's record not written ({s})", .{@errorName(err)});
            return l.state.covers_later.note(id);
        };
        l.read_again(ix, id, read_back);
    }

    /// Removes a picture saved for the cover just made by an older noface, now that there's none.
    fn forget_older_picture(l: *const Library) void {
        const job = &l.state.cover_job;
        assert(job.made == .none or job.made == .failed);
        files.remove(job.cover.path());
    }

    /// Every copy of book `id` read back, the hero, a search's, and the caller's in
    /// `read_back`, read again from its record, just written.
    fn read_again(l: *Library, ix: *index.Index, id: u32, read_back: ?*PageBooks) void {
        const s = l.state;
        assert(id < ix.header.records());
        assert(ix.record(id).flags.cover != .unmade);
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

    /// Saves what reading or marking a book changed into its record `id`, and lays the
    /// books out again. One not written is merged from its state file at the next load.
    pub fn save(l: *Library, id: u32, progress: catalog.Progress) void {
        const s = l.state;
        const ix = s.opened() orelse return;
        assert(id < ix.header.records());
        var r = ix.record(id);
        assert(r.flags.availability == @backingInt(catalog.Availability.local));
        r.percent = @intCast(@min(progress.percent, 100));
        r.last = progress.last;
        r.seconds_read = progress.seconds_read;
        r.set_words_left(progress.words_left);
        r.set_wpm(progress.wpm);
        r.flags.finished = progress.finished;
        ix.write_record(id, &r) catch |err| {
            log.info("library: place not saved ({s}), merged at the next load", .{@errorName(err)});
            return;
        };
        l.lay_out();
    }

    /// The next book of series `mine` after its place, not read yet, among the books of `part`,
    /// read back and picked. `mine` is the caller's: never in a slot this reads into.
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

    /// The books whose title, author or series has `words`, in the order last arranged: the
    /// first `search_sheet.max_rows`, and whether more matched.
    pub fn matches(l: *Library, words: []const u8) Matches {
        const s = l.state;
        assert(words.len > 0);
        const among_the_books_listed = s.look.part() == .listed;
        assert(among_the_books_listed);
        s.search_filled = 0;
        const ix = s.opened() orelse return .{ .entries = &.{}, .more = false };
        const through: catalog.Through = .{
            .filter = .all,
            .words = words,
            .documents = l.sources.documents,
            .lists = &.every,
        };
        var found = arrangement(l.shared.arenas[1], s, "found");
        defer found.reset();
        view.arrange(&found, ix, .listed, s.look.order, through, null) catch |err| {
            log.info("library: not searched ({s})", .{@errorName(err)});
            return .{ .entries = &.{}, .more = false };
        };
        var ids_buffer: [search_sheet.max_rows]u32 = undefined;
        const ids = view.page(&found, 0, @min(found.pushed, ids_buffer.len), &ids_buffer);
        for (ids, s.search_slots[0..ids.len], s.search_entries[0..ids.len]) |id, *slot, *e| {
            ix.read(id, slot);
            e.* = slot.entry;
        }
        s.search_filled = @intCast(ids.len);
        return .{ .entries = s.search_entries[0..ids.len], .more = found.pushed > ids.len };
    }

    /// What the stats screen counts of the library, this year being from `year_start`.
    pub fn totals(l: *Library, year_start: i32, utc_offset: i64) view.Totals {
        const s = l.state;
        const ix = s.opened() orelse return .{};
        const t = view.totals(ix, year_start, utc_offset, journal.day_of);
        assert(t.books == ix.header.count);
        return t;
    }

    /// The books on this device beside `e`: those listed for one listed, those hidden for one
    /// hidden, so neither shows in a series of the other.
    pub fn local_books(l: *Library, e: *const catalog.Entry) LocalBooks {
        assert(e.is_local());
        assert(l.shared.in_use);
        const ix = l.state.opened().?;
        return .{ .library = l.state, .part = .of(e), .ix = ix, .arena = l.shared.arenas[1] };
    }

    /// Reads the library again, in place, arranged as it was: books read back before may have other
    /// ids now. `exported_from` is the catalog just before an export for it, null for none.
    pub fn reload(l: *Library, exported_from: ?CatalogFacts) void {
        if (exported_from) |before| l.saw_catalog(before);
        const s = l.state;
        assert(l.shared.in_use);
        s.arranged.reset();
        if (s.opened()) |ix| ix.close();
        s.ix = null;
        open_index(l.sources, s);
        l.lay_out();
        if (s.ix == null) assert(l.count() == 0);
    }
};

/// The books on this device in one part of the library's open index, for a screen over the
/// library to list, sorted where a search is: good while the library stays open under it.
pub const LocalBooks = struct {
    library: *State,
    part: index.Part,
    ix: *index.Index,
    arena: []align(@alignOf(u32)) u8,

    /// The ids they're among.
    pub fn ids(b: *const LocalBooks) index.Ids {
        const among = b.ix.header.ids(b.part);
        assert(among.len > 0);
        return among;
    }

    /// Book `id`, if it's on this device, its texts in the index's mapped files.
    pub fn get(b: *const LocalBooks, id: u32) ?catalog.Entry {
        const among = b.ids();
        assert(id >= among.first);
        assert(id < among.first + among.len);
        const e = b.ix.entry(id);
        return if (e.is_local()) e else null;
    }

    /// Empty, for ids to be sorted in and found by rank: one at a time.
    pub fn sorted(b: *const LocalBooks) sorter.Sorter {
        return arrangement(b.arena, b.library, "picked");
    }
};

/// The library's folder, `buffer` its path's, in `state_dir`: where its index is.
fn index_folder(buffer: *[files.path_bytes_max]u8, state_dir: []const u8) ![:0]const u8 {
    assert(state_dir.len > 0);
    const folder = try path_in(buffer, state_dir, "library");
    assert(folder.len > state_dir.len);
    return folder;
}

/// The library's index as last built, mapped apart, for a screen over the library to look
/// through: the caller's to close before the library may build it anew. `buffer` outlives it.
pub fn index_apart(buffer: *[files.path_bytes_max]u8, state_dir: []const u8) !index.Index {
    const folder = try index_folder(buffer, state_dir);
    return index.Index.open(folder, .{ .heartbeat = heartbeat.path });
}

/// The library in the app's regions: never beside an open book's (setup.zig).
pub fn load_library(a: *app.App) !Library {
    assert(a.regions.library_budget.limit > 0);
    assert(a.regions.library_scratch_budget.region == &a.regions.library_scratch);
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
        .reading = .{ .heartbeat = heartbeat.path },
    });
}

/// The library, as a look starts: its index, built again first if what it's built from
/// changed or it doesn't read as whole, with what noface saved of each book merged in.
pub fn load(sources: Sources) !Library {
    assert(sources.scratch.live == 0);
    assert(sources.state_dir.len > 0);
    assert(!sources.shared.in_use);
    const s = try sources.budget.allocator().create(State);
    errdefer sources.budget.allocator().destroy(s);
    s.* = .{ .arranged = undefined, .beats = .start(sources.reading.heartbeat) };
    const folder = try index_folder(&s.dir_buffer, sources.state_dir);
    make_folder(folder);
    index.remove_others(folder);
    s.dir_len = @intCast(folder.len);
    s.arranged = arrangement(sources.shared.arenas[0], s, "arranged");
    sources.shared.in_use = true;
    open_index(sources, s);
    var result: Library = .{ .shared = sources.shared, .sources = sources, .state = s };
    result.lay_out();
    return result;
}

/// Books to be sorted in `arena`, their run files in `s`'s folder named `name`.
fn arrangement(arena: []align(@alignOf(u32)) u8, s: *State, name: []const u8) sorter.Sorter {
    assert(arena.len > view.element_bytes_max);
    return .start(arena, s.dir(), name, view.element_bytes_max, &s.beats);
}

/// Makes the index's folder, if it isn't there. Without one the build fails, and the library is
/// empty.
fn make_folder(folder: [:0]const u8) void {
    assert(folder.len > 0);
    const made = calls.mkdir(folder, 0o755);
    if (!os.failed(made) or os.errno_of(made) == .EXIST) return;
    log.info("library: no folder for its index ({s})", .{@tagName(os.errno_of(made))});
}

/// Opens `s`'s index, built again first if what it's built from changed or it doesn't read as
/// whole; then merges in what noface saved of each book. The scratch reports what this load took.
fn open_index(sources: Sources, s: *State) void {
    assert(s.ix == null);
    assert(sources.scratch.live == 0);
    s.covers_later.clear();
    const scratch = sources.scratch;
    scratch.restart();
    defer scratch.reset(.give_back);
    defer scratch.report();
    const places = places_of(&sources, s.dir());
    const arenas = &sources.shared.arenas;
    assert(s.arranged.pushed == 0);
    defer for (arenas) |arena| sources.budget.region.?.empty_block(arena);
    const wanted = builder.sources_now(scratch, places);
    s.ix = index.Index.open(places.dir, places.reading) catch null;
    const up_to_date = if (s.opened()) |ix| std.meta.eql(ix.header.sources, wanted) else false;
    if (up_to_date and !s.build_again) {
        s.failed_build = null;
    } else {
        build_index(sources, s, places, wanted);
    }
    const ix = s.opened() orelse return;
    const lists_every_book = std.meta.eql(ix.header.sources, wanted);
    builder.sync_states(ix, arenas[0], places, scratch, lists_every_book) catch |err| {
        log.info("library: places not all merged or moved ({s}), again at the next load", .{
            @errorName(err),
        });
    };
    mark_read_by_percent(ix, sources.state_dir);
    assert(s.arranged.pushed == 0);
}

/// Where the books of `sources` are, and `dir`, where their index is.
fn places_of(sources: *const Sources, dir: [:0]const u8) builder.Places {
    assert(dir.len > 0);
    assert(sources.documents.len > 0);
    return .{
        .source = sources.catalog,
        .documents = sources.documents,
        .skipped_folders = platform.storage.skipped_folders,
        .state_dir = sources.state_dir,
        .dir = dir,
        .reading = sources.reading,
        .cover = cover_size,
        .kind_of = formats.kind,
    };
}

/// Builds `s`'s index from `wanted`, over the one open, if any. A build that fails is noted, to be
/// tried again, and the index it was to replace opened again. Only one build's files are left.
fn build_index(sources: Sources, s: *State, places: builder.Places, wanted: index.Sources) void {
    assert(sources.scratch.live == 0);
    const last = s.opened();
    const t0 = os.now_us();
    const shared = sources.shared;
    const scratch = sources.scratch;
    if (builder.build(&shared.buffers, &shared.arenas, scratch, places, wanted, last)) |ix| {
        const ms = (os.now_us() - t0) / std.time.us_per_ms;
        log.info("library: index built, {d} books in {d} ms", .{ ix.header.count, ms });
        s.ix = ix;
        s.build_again = false;
        s.failed_build = null;
    } else |err| {
        s.failed_build = .after(s.failed_build, os.now_us());
        log.info("library: index not built ({s})", .{@errorName(err)});
        s.ix = kept_index(&places, &wanted);
    }
    index.remove_others(s.dir());
    assert(s.ix != null or s.failed_build != null);
}

/// The index at `places` from before a build that failed, where it's whole still and hides the
/// books `wanted` does: what it lists is shown until a build goes through.
fn kept_index(places: *const builder.Places, wanted: *const index.Sources) ?index.Index {
    assert(places.dir.len > 0);
    var ix = index.Index.open(places.dir, places.reading) catch return null;
    const from = &ix.header.sources;
    const same_size = from.hidden_size == wanted.hidden_size;
    if (same_size and from.hidden_modified == wanted.hidden_modified) return ix;
    ix.close();
    return null;
}

/// Marks books read to 99%, which noface 0.5.9 counted as read, in a store that keeps the
/// mark, once each: its state file, saved first, says it's done (docs/SAVED_DATA.md).
fn mark_read_by_percent(ix: *index.Index, state_dir: []const u8) void {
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
        ix.beats.when_due();
        if (!kept.known or !state.read_by_percent(saved)) continue;
        if (!state.save(&kept, saved)) continue;
        platform.store.mark_read(&e, true);
        var r = ix.record(id);
        r.flags.finished = true;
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

/// `library` arranged as a test asks: in `order`, through `filter` and `words`, the hidden
/// books unlocked as the library screen unlocks them.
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

/// A cover picture `bytes` long, made in `alloc`: a small gray PNG, and after its end,
/// which a decoder never reads past, zeros up to a large cover's size.
fn test_cover(alloc: std.mem.Allocator, bytes: u32) ![]u8 {
    assert(bytes > 0);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var pixels: [test_cover_side * test_cover_side * 4 / 3]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @truncate(i);
    const side = test_cover_side;
    const page: Page = .{ .buf = &pixels, .width = side, .height = side * 4 / 3, .stride = side };
    const picture = try png_write.gray(arena.allocator(), page, &.{pdf_cover.drawn_by_note});
    assert(picture.len <= bytes);
    const cover = try alloc.alloc(u8, bytes);
    @memcpy(cover[0..picture.len], picture);
    @memset(cover[picture.len..], 0);
    return cover;
}

/// The test cover's width: a picture of a cover's shape, too small to be anything else.
const test_cover_side = 12;

/// An EPUB titled `title` with a cover of `cover_bytes`, in Calibre's `series` if one is
/// given, its files stored as they are.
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
    for ([_][]const u8{ "documents", "state" }) |name| {
        const made = calls.mkdir(try path_in(&path, root, name), 0o755);
        try std.testing.expect(!os.failed(made));
    }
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
/// Kindle's list (kindle/catalog.zig) that they need, so they run on every family.
fn test_parse_row(alloc: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?catalog.Entry {
    assert(line.len > 0);
    var fields = std.mem.splitScalar(u8, line, '\t');
    const path = try alloc.dupeSentinel(u8, fields.first(), 0);
    const title = fields.next() orelse return null;
    const author = fields.next() orelse return null;
    const percent = @min(test_number(u32, fields.next()), 100);
    const last = test_number(u64, fields.next());
    const read_mark = fields.next();
    const cover = fields.next();
    if (read_mark) |mark| assert(mark.len <= 1);
    if (cover) |none| assert(none.len == 0);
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
    /// The decoders' memory, as the app gives them theirs: a cover is decoded as it's
    /// saved.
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
            .reading = test_least_windows,
        };
        const shared_buffers_stay = t.budget.live > 0;
        assert(shared_buffers_stay);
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
    try std.testing.expectEqual(catalog.CoverState.unmade, test_page(&library, 0)[0].cover);
    try std.testing.expectEqual(before + library_bytes, t.budget.live);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    var name_buffer: [32]u8 = undefined;
    for (0..epubs) |i| {
        const name = try std.fmt.bufPrint(&name_buffer, "documents/Book {d}.epub", .{i});
        const read_once = try path_in(&path_buffer, root, name);
        try std.testing.expectEqual(0, std.c.chmod(read_once, 0));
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
    try std.testing.expectEqual(@as(u32, epubs + 1), test_listed(&library));
    for (titles) |title| try std.testing.expect(std.mem.startsWith(u8, title, "Book ") or
        std.mem.eql(u8, title, "Extra"));
}

test "the library beats the watchdog once a beat's interval has passed, however it's read" {
    const books_past_a_window = 1000;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, books_past_a_window, 3, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var beat_buffer: [file.own_path_bytes_max]u8 = undefined;
    const beat_path = try t.data_path(&beat_buffer, "alive");
    t.sources.reading.heartbeat = beat_path;
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    const books = library.count() + @intFromBool(library.hero() != null);
    try std.testing.expectEqual(books_past_a_window + 3, books);
    try std.testing.expect(!file.exists(beat_path));
    const long_ago = 0;
    library.state.ix.?.beats.last_us = long_ago;
    test_arrange(&library, .title, .unread, "");
    try std.testing.expect(file.exists(beat_path));
}

test "an EPUB whose cover can't be saved for now stays to be made, put off, then made" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var cover_buffer: [file.own_path_bytes_max]u8 = undefined;
    var tmp_buffer: [file.own_path_bytes_max]u8 = undefined;
    const cover = try test_cover_path(&t, &cover_buffer, root, "Book 0.epub");
    const tmp = try file.Beside.path_of(&tmp_buffer, cover);
    try test_fail_writes_to(tmp);
    var library = try load(t.sources);
    test_arrange(&library, .title, .all, "");
    const listed = library.hero() orelse &test_page(&library, 0)[0];
    try std.testing.expectEqualStrings("Book 0", listed.title);
    try std.testing.expectEqual(catalog.CoverState.unmade, listed.cover);
    try std.testing.expectEqual(null, listed.cover_picture());
    try std.testing.expect(test_make_cover(&library, 0));
    const put_off = !test_covers_unmade(&library, 0);
    try std.testing.expect(put_off);
    try std.testing.expect(!test_make_cover(&library, 0));
    try std.testing.expectEqual(catalog.CoverState.unmade, test_cover_state(&library, "Book 0"));
    try std.testing.expect(!file.exists(cover));
    library.reload(null);
    test_arrange(&library, .title, .all, "");
    try std.testing.expect(test_covers_unmade(&library, 0));
    try std.testing.expect(test_make_cover(&library, 0));
    try std.testing.expect(!test_covers_unmade(&library, 0));
    library.deinit();
    try test_let_writes_to(tmp);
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
        try test_make_covers(&library);
        sum.* = try test_covers_sum(&t, root);
    }
    try std.testing.expectEqual(sums[0], sums[1]);
}

test "a cover made beside while the library is read again is written to its book's record" {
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
    library.reload(null);
    test_arrange(&library, .title, .all, "");
    library.settle_cover();
    try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, "Book 0"));
    try std.testing.expect(!test_covers_unmade(&library, 0));
}

/// Every cover of `library`'s first page made, those made beside waited for one at a time.
fn test_make_covers(library: *Library) !void {
    assert(library.shared.in_use);
    const calls_max = 4 * test_covers_made;
    for (0..calls_max) |_| {
        if (!library.making_cover() and !test_covers_unmade(library, 0)) break;
        if (!test_make_cover(library, 0)) library.settle_cover();
    }
    try std.testing.expect(!library.making_cover());
    try std.testing.expect(!test_covers_unmade(library, 0));
}

/// A folder made at `path`, where a file is to go: writing it fails, as on a full drive.
fn test_fail_writes_to(path: [:0]const u8) !void {
    assert(!file.exists(path));
    try std.testing.expect(!os.failed(calls.mkdir(path, 0o755)));
}

/// The path in `buffer` of the file of `data` the next build of `library` writes, while the time
/// stands still (`os.fake_us`).
fn test_next_data(library: *const Library, buffer: []u8, data: index.Data) ![:0]const u8 {
    assert(os.fake_us != null);
    assert(library.sources.scratch.live == 0);
    const folder = library.state.dir();
    const places = places_of(&library.sources, folder);
    const wanted = builder.sources_now(library.sources.scratch, places);
    const last = if (library.state.ix) |*ix| ix.header.generation() else null;
    return index.data_path(buffer, folder, data, builder.generation_of(&wanted, last));
}

/// The path in `buffer` of the file of `data` that `library` has open.
fn test_open_data(library: *const Library, buffer: []u8, data: index.Data) ![:0]const u8 {
    assert(library.shared.in_use);
    assert(library.state.ix != null);
    return index.data_path(buffer, library.state.dir(), data, library.shelf().generation);
}

/// How many files are in `library`'s index's folder.
fn test_index_files(library: *const Library) !u32 {
    const Count = struct {
        fn entry(count: *u32, _: []const u8, is_dir: bool) void {
            if (!is_dir) count.* += 1;
        }
    };
    assert(library.shared.in_use);
    var count: u32 = 0;
    const listing = calls.each_entry(library.state.dir(), &count, Count.entry);
    try std.testing.expectEqual(.whole, listing);
    return count;
}

/// The files of a whole index: its header, and its build's.
const test_index_files_whole = 1 + std.enums.values(index.Data).len;

/// The folder `test_fail_writes_to` made taken away: the drive has room again.
fn test_let_writes_to(path: [:0]const u8) !void {
    try std.testing.expectEqual(0, std.c.rmdir(path));
}

/// The file at `path` made to fail when it's read, as on a drive failing: a link to itself.
fn test_fail_reads_of(path: [:0]const u8) !void {
    assert(file.exists(path));
    try std.testing.expect(!os.failed(calls.unlink(path)));
    try std.testing.expect(!os.failed(calls.symlink(path, path)));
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
    const named = test_book_titled(&library, "Locked");
    try std.testing.expectEqual(catalog.Origin{ .walked = .locked_pdf }, named.origin);
    try std.testing.expect(named.needs_password());
    try std.testing.expectEqualStrings("Saga", named.series.?.name);
    const locked_cover = named.cover;
    try std.testing.expectEqual(catalog.CoverState.none, locked_cover);
    const plain_cover_made = test_make_cover(&library, 0);
    try std.testing.expect(plain_cover_made);
    try std.testing.expect(!test_make_cover(&library, 0));
    var title_buffer: [index.text_bytes_max]u8 = undefined;
    const own_title = test_own_title(&library, "Locked");
    const plain_title = title_buffer[0..own_title.len];
    @memcpy(plain_title, own_title);
    try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, plain_title));
    library.deinit();
    try test_add_epub(root, "Book 1");
    for ([_][:0]const u8{ plain, locked }) |read_already| {
        try std.testing.expectEqual(0, std.c.chmod(read_already, 0));
    }
    library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    try std.testing.expectEqual(@as(u32, 3), test_listed(&library));
    try std.testing.expect(test_book_titled(&library, "Locked").needs_password());
    try std.testing.expectEqual(catalog.CoverState.none, test_cover_state(&library, "Locked"));
    try std.testing.expectEqual(catalog.CoverState.saved, test_cover_state(&library, plain_title));
}

test "a build keeps each cover as it came out while its file is the same, and makes one removed" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var pageless = @embedFile("../testdata/pages.pdf").*;
    test_mangle(&pageless, "/Page", "/Pagx");
    const unmakeable = try test_write_book(root, "Pageless.pdf", &pageless);
    try test_set_series(&t, unmakeable, .{ .name = "Saga", .index = 1 });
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
    const removed_behind_its_back = !os.failed(calls.unlink(cover));
    try std.testing.expect(removed_behind_its_back);
    try test_add_epub(root, "Book 1");
    var library = try load(t.sources);
    defer library.deinit();
    const pageless_cover = test_cover_state(&library, "Three Pages");
    try std.testing.expectEqual(catalog.CoverState.failed, pageless_cover);
    const pageless_series = test_book_titled(&library, "Three Pages").series.?;
    try std.testing.expectEqualStrings("Saga", pageless_series.name);
    try std.testing.expectEqual(catalog.CoverState.unmade, test_cover_state(&library, "Book 0"));
}

/// `series` set by hand for the book at `path`, so each build reads the book again for its own.
fn test_set_series(t: *const TestLibrary, path: []const u8, series: catalog.Series) !void {
    assert(path.len > 0);
    var line_buffer: [file.own_path_bytes_max]u8 = undefined;
    const line = try overrides.format_line(&line_buffer, path, series);
    var series_buffer: [file.own_path_bytes_max]u8 = undefined;
    const written = try overrides.file_path(&series_buffer, t.sources.state_dir);
    try std.testing.expect(file.write_small(written, line));
}

test "series set by hand that can't be read at one load are shown at the next that can" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 1, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, root, "documents/Book 0.epub");
    try test_set_series(&t, book, .{ .name = "Saga", .index = 1 });
    var series_buffer: [file.own_path_bytes_max]u8 = undefined;
    const set = try overrides.file_path(&series_buffer, t.sources.state_dir);
    try std.testing.expectEqual(0, std.c.chmod(set, 0));
    var unread = try load(t.sources);
    unread.deinit();
    try std.testing.expectEqual(0, std.c.chmod(set, 0o644));
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    const series = test_book_titled(&library, "Book 0").series orelse return error.SeriesLost;
    try std.testing.expectEqualStrings("Saga", series.name);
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
    const other_book = @embedFile("../testdata/pages.pdf");
    _ = try test_write_book(root, "Book 0.epub", other_book);
    try test_add_epub(root, "Book 1");
    var library = try load(t.sources);
    defer library.deinit();
    test_arrange(&library, .title, .all, "");
    const replaced_title = "Three Pages";
    const state_now = test_cover_state(&library, replaced_title);
    try std.testing.expectEqual(catalog.CoverState.unmade, state_now);
    const old_picture_gone = !file.exists(cover);
    try std.testing.expect(old_picture_gone);
    const new_book_made = test_make_cover(&library, 0);
    const replaced_made = test_make_cover(&library, 0);
    try std.testing.expect(new_book_made and replaced_made);
    try std.testing.expect(!test_make_cover(&library, 0));
    const remade = test_book_titled(&library, replaced_title);
    try std.testing.expectEqual(catalog.CoverState.saved, remade.cover);
    const new_cover = try file.read_whole(alloc, cover);
    try std.testing.expect(!std.mem.eql(u8, old_cover, new_cover));
    const source_after = covers.Source.of(remade);
    const same_path = source_after.picture.?;
    try std.testing.expectEqualStrings(picture_before, same_path);
    const told_apart_in_the_pool = picture_from_before != source_after.picture_from;
    try std.testing.expect(told_apart_in_the_pool);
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

test "a book that can't be read whole is listed by its name, a file that's no book left out" {
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var path: [file.own_path_bytes_max]u8 = undefined;
    const damaged = try path_in(&path, root, "documents/Torn.pdf");
    try std.testing.expect(file.write_small(damaged, "%PDF-1.7\n1 0 obj nothing more"));
    var junk_path: [file.own_path_bytes_max]u8 = undefined;
    const junk = try path_in(&junk_path, root, "documents/Junk.epub");
    try std.testing.expect(file.write_small(junk, "not a book"));
    const alloc = std.testing.allocator;
    const no_container = try test_epub(alloc, "Zip", 1 << 10, null);
    defer alloc.free(no_container);
    test_mangle(no_container, "container.xml", "containex.xml");
    _ = try test_write_book(root, "Zip.epub", no_container);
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
    assert(std.mem.indexOf(u8, bytes, from) != null);
    var at: u32 = 0;
    while (std.mem.indexOfPos(u8, bytes, at, from)) |found| {
        @memcpy(bytes[found..][0..to.len], to);
        at = @intCast(found + to.len);
    }
}

/// `path`'s change time set to a fixed one: a file of the same size written again reads as
/// unchanged.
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
    try std.testing.expectEqualStrings(cover, listed.thumbnail.?);
    const older_picture_shown = listed.cover_picture() != null;
    try std.testing.expect(!older_picture_shown);
    try std.testing.expect(test_make_cover(&library, 0));
    try std.testing.expect(!test_make_cover(&library, 0));
    try std.testing.expectEqualStrings(cover, listed.cover_picture().?);
    const saved = picture_header.size(try file.read_whole(alloc, cover)).?;
    const three_by_four_width = style.cover.hero_height * 3 / 4;
    try std.testing.expectEqual(style.cover.hero_height, saved.height);
    try std.testing.expectEqual(three_by_four_width, saved.width);
    library.deinit();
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
    const past_a_first_page = 2 * library_ui.page_books_max;
    const root = try test_folder(&buffer, past_a_first_page, 0, 1 << 10);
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
    const second = library.read_page(test_view(&library, 1), &test_read);
    try std.testing.expectEqual(@as(?*catalog.Entry, null), second.hero);
    test_arrange(&library, .recent, .all, "Kindle");
    const searched = library.read_page(test_view(&library, 0), &test_read);
    try std.testing.expectEqual(@as(?*catalog.Entry, null), searched.hero);
    const every_match = library.count();
    try std.testing.expectEqual(past_a_first_page, every_match);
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
    try test_old_file(dir, .state, dune, "para 3\npercent 42\nopened 1000\n");
    try test_old_file(dir, .notes, dune, "highlight 1 0 5\n");
    try test_old_file(dir, .state, other, "para 3\npercent 77\nopened 1000\n");
    const other_state = try state.path_for(&path, dir, other);
    const newer_place: state.State = .{ .para = 1, .percent = 10, .opened = 2000 };
    try std.testing.expect(state.save(&file.Kept.at(other_state), newer_place));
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
    try std.testing.expectEqual(@as(u32, 2), test_count_at(&library, "Dune", 42));
    const other_now = state.look(try state.path_for(&path, dir, other));
    try std.testing.expectEqual(newer_place.percent, other_now.percent);
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .state, other)));
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .state, dune)));
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .notes, dune)));
}

/// How many books titled `title` the library shows read to `percent`, the hero among them.
fn test_count_at(library: *Library, title: []const u8, percent: u32) u32 {
    assert(title.len > 0);
    var found: u32 = 0;
    _ = test_page(library, 0);
    for (0..library.count()) |i| {
        const e = test_read.book(@intCast(i));
        if (std.mem.eql(u8, e.title, title) and e.percent == percent) found += 1;
    }
    if (library.hero()) |h| {
        if (std.mem.eql(u8, h.title, title) and h.percent == percent) found += 1;
    }
    return found;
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
    const here_now = state.look(try state.path_for(&path, dir, here));
    try std.testing.expectEqual(@as(?u32, 42), here_now.percent);
    const kept_for_the_one_coming = file.exists(try test_old_path(&path, dir, .state, here));
    try std.testing.expect(kept_for_the_one_coming);
    try std.testing.expect(!file.exists(try test_old_path(&path, dir, .cover, here)));
    const a_line_longer = "\n" ++ rows;
    const both_here = try std.fmt.bufPrint(&rows_buffer, a_line_longer, .{ here, 0, coming, 0 });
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
    try test_chmod("000", folder);
    errdefer test_chmod("755", folder) catch {};
    var first = try load(t.sources);
    test_arrange(&first, .title, .all, "");
    const those_outside_it = test_listed(&first);
    try std.testing.expectEqual(@as(u32, 1), those_outside_it);
    const generation = first.shelf().generation;
    first.deinit();
    var again = try load(t.sources);
    try std.testing.expectEqual(generation, again.shelf().generation);
    again.deinit();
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
    try test_chmod("000", catalog_file);
    var unread = try load(t.sources);
    test_arrange(&unread, .recent, .all, "");
    try std.testing.expectEqual(@as(u32, 0), unread.count());
    unread.deinit();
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
    const dune_state = try state.path_for(&path, dir, dune);
    const place_moved: state.State = .{ .para = 3, .percent = 42, .opened = 1000 };
    try std.testing.expect(state.save(&file.Kept.at(dune_state), place_moved));
    const notes_left = "highlight 1 0 5\n";
    try test_old_file(dir, .notes, dune, notes_left);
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
    try test_fail_reads_of(dune_state);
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
    try test_fail_reads_of(book_state);
    try test_add_epub(root, "Book 1");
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
    const in_the_cloud = "\tAway\tB\t0\t0\t0\t\t0\t1\tKEYAWAY\tPDOC\n";
    const rows = "\n" ++ dune ++ "\tDune\tA\t0\t0\t0\t\t0\t0\n" ++ in_the_cloud;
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
    try test_fail_reads_of(dune_state);
    try test_add_epub(root, "Book 1");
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
    const still_on_the_device = library.local_count();
    try std.testing.expectEqual(local, still_on_the_device);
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
    const away_cloud = "\tAway\tB\t0\t0\t0\t\t0\t1\tKEYAWAY\tPDOC\tg\n";
    const kept_cloud = "\tKept\tC\t0\t0\t0\t\t0\t1\tKEYKEPT\tPDOC\tg\n";
    try std.testing.expect(file.write_small(catalog_path, away_cloud ++ kept_cloud));
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expect(test_shows(&library, "Away"));
    var hidden_buffer: [file.own_path_bytes_max]u8 = undefined;
    const hidden_path = try hidden.file_path(&hidden_buffer, t.sources.state_dir);
    try std.testing.expect(file.append_line(hidden_path, "KEYAWAY\tPDOC"));
    library.reload(null);
    try std.testing.expect(!test_shows(&library, "Away"));
    try std.testing.expect(test_shows(&library, "Kept"));
    for ([_]catalog.Filter{ .unread, .read, .downloaded }) |f| {
        try std.testing.expect(!test_shows_in(&library, f, "Away"));
    }
    try std.testing.expectEqual(@as(u32, 0), library.matches("Away").entries.len);
    try std.testing.expect(test_shows_in(&library, .hidden, "Away"));
    try std.testing.expect(!test_shows_in(&library, .hidden, "Kept"));
    try std.testing.expect(library.hero() == null);
    try std.testing.expect(test_read.book(0).hidden);
    const away_here = "/mnt/us/documents/Away.kfx\tAway\tB\t0\t0\t0\t\t0\t0\tKEYAWAY\tPDOC\tg\n";
    try std.testing.expect(file.write_small(catalog_path, kept_cloud ++ away_here));
    library.reload(null);
    try std.testing.expect(!test_shows(&library, "Away"));
    try std.testing.expect(test_shows_in(&library, .hidden, "Away"));
    try std.testing.expect(test_read.book(0).is_local());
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
/// The test names one of its books.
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
    unreachable;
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
    const last = test_read.picked(test_read.filled - 1);
    try std.testing.expect(last.entry != library.hero());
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
    try std.testing.expectEqual(Download.waiting, library.watch_download());
    const partial = "not " ++ test_whole_book;
    try std.testing.expect(file.write_small(book, partial));
    try std.testing.expectEqual(Download.waiting, library.watch_download());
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
    var records_buffer: [file.own_path_bytes_max]u8 = undefined;
    const first_records = try test_open_data(&good, &records_buffer, .records);
    good.deinit();
    var header_buffer: [file.own_path_bytes_max]u8 = undefined;
    const header_path = try t.data_path(&header_buffer, "library/header");
    const torn: [32]u8 = @splat(0x55);
    comptime assert(torn.len < @sizeOf(index.Record));
    const eighth_record_at = index.file_head_bytes + 7 * @sizeOf(index.Record);
    const damage = [_]struct { path: [:0]const u8, at: u64, bytes: []const u8 }{
        .{ .path = first_records, .at = eighth_record_at, .bytes = &torn },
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
    var whole = try load(t.sources);
    const records_path = try test_open_data(&whole, &records_buffer, .records);
    whole.deinit();
    const records = try file.map(records_path);
    const shorter = try std.testing.allocator.dupe(u8, records[0 .. records.len - 10]);
    file.unmap(records);
    defer std.testing.allocator.free(shorter);
    try std.testing.expect(file.write_small(records_path, shorter));
    var rebuilt = try load(t.sources);
    defer rebuilt.deinit();
    test_arrange(&rebuilt, .author, .all, "");
    try std.testing.expectEqual(count, rebuilt.count());
    try std.testing.expect(rebuilt.shelf().generation != last);
}

test "a first build that fails leaves the library empty, tried again once it's due" {
    os.fake_us = std.time.us_per_s;
    defer os.fake_us = null;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 5, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try t.data_path(&dir_buffer, "library");
    try std.testing.expect(!os.failed(calls.mkdir(dir, 0o755)));
    var header_buffer: [file.own_path_bytes_max]u8 = undefined;
    const header_path = try t.data_path(&header_buffer, "library/header");
    try test_fail_writes_to(header_path);
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expect(library.state.ix == null);
    try std.testing.expectEqual(0, library.count());
    try std.testing.expectEqual(0, try test_index_files(&library));
    try test_let_writes_to(header_path);
    test_arrange(&library, .title, .all, "");
    try std.testing.expectEqual(Download.waiting, library.watch_download());
    try std.testing.expect(library.state.ix == null);
    os.fake_us.? += FailedBuild.gap_us_min;
    try std.testing.expectEqual(Download.rebuild_due, library.watch_download());
    library.reload(null);
    try std.testing.expectEqual(Download.waiting, library.watch_download());
    try std.testing.expectEqual(5, library.count() + @intFromBool(library.hero() != null));
}

test "a build that fails at any file leaves the last in use, and the next that goes through lists" {
    os.fake_us = std.time.us_per_s;
    defer os.fake_us = null;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 5, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var library = try load(t.sources);
    defer library.deinit();
    const Failure = struct { data: ?index.Data, as: []const u8 };
    const failures = [_]Failure{
        .{ .data = .records, .as = file.Beside.suffix }, .{ .data = .records, .as = "" },
        .{ .data = .text, .as = file.Beside.suffix },    .{ .data = .text, .as = "" },
        .{ .data = .coming, .as = file.Beside.suffix },  .{ .data = .coming, .as = "" },
        .{ .data = null, .as = file.Beside.suffix },
    };
    for (failures, 1..) |failure, more| {
        const before = library.shelf();
        var rows: [1 << 10]u8 = undefined;
        var w: std.Io.Writer = .fixed(&rows);
        for (0..5 + more) |i| try w.print("/mnt/us/documents/K{d}.azw3\tK{d}\tx\n", .{ i, i });
        try std.testing.expect(file.write_small(t.sources.catalog.path, w.buffered()));
        var target_buffer: [file.own_path_bytes_max]u8 = undefined;
        const target = if (failure.data) |data|
            try test_next_data(&library, &target_buffer, data)
        else
            try t.data_path(&target_buffer, "library/header");
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const parts = .{ target, failure.as };
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}{s}", parts, 0);
        try test_fail_writes_to(path);
        library.reload(null);
        try std.testing.expectEqual(before, library.shelf());
        try std.testing.expectEqual(before.local, test_shown(&library));
        try std.testing.expectEqual(test_index_files_whole, try test_index_files(&library));
        try test_let_writes_to(path);
        library.reload(null);
        try std.testing.expectEqual(5 + more, library.local_count());
        try std.testing.expectEqual(test_index_files_whole, try test_index_files(&library));
    }
}

/// How many books `library` shows, the one to continue among them.
fn test_shown(library: *const Library) u32 {
    assert(library.state.look.filter == .all);
    return library.count() + @intFromBool(library.hero() != null);
}

test "a download whose build fails is tried again after growing gaps, and listed once one can be" {
    os.fake_us = std.time.us_per_s;
    defer os.fake_us = null;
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
    try std.testing.expect(file.write_small(book, test_whole_book));
    try std.testing.expectEqual(Download.arrived, library.watch_download());
    var header_buffer: [file.own_path_bytes_max]u8 = undefined;
    const header_path = try t.data_path(&header_buffer, "library/header.tmp");
    try test_fail_writes_to(header_path);
    library.arrived();
    library.reload(null);
    var gap_us: u64 = FailedBuild.gap_us_min;
    for (0..8) |_| {
        try std.testing.expectEqual(1, library.downloading_count());
        try std.testing.expectEqual(Download.waiting, library.watch_download());
        os.fake_us.? += gap_us - 1;
        library.reload(null);
        try std.testing.expectEqual(Download.waiting, library.watch_download());
        os.fake_us.? += 1;
        try std.testing.expect(library.may_have_changed());
        try std.testing.expectEqual(Download.rebuild_due, library.watch_download());
        library.reload(null);
        gap_us = @min(2 * gap_us, FailedBuild.gap_us_max);
    }
    try std.testing.expectEqual(FailedBuild.gap_us_max, gap_us);
    try test_let_writes_to(header_path);
    os.fake_us.? += gap_us;
    try std.testing.expectEqual(Download.rebuild_due, library.watch_download());
    library.reload(null);
    try std.testing.expectEqual(0, library.downloading_count());
    try std.testing.expectEqual(1, library.local_count());
    try std.testing.expect(!library.may_have_changed());
    try std.testing.expectEqual(Download.waiting, library.watch_download());
}

test "a build holds nothing of the folders it walked" {
    const folders = 40;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    const data = try test_epub(std.testing.allocator, "Inside", 1 << 10, null);
    defer std.testing.allocator.free(data);
    for (0..folders) |i| {
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/documents/{d}", .{
            root, i,
        }, 0);
        try std.testing.expect(!os.failed(calls.mkdir(folder, 0o755)));
        var book_buffer: [file.own_path_bytes_max]u8 = undefined;
        const book = try path_in(&book_buffer, folder, "Inside.epub");
        try std.testing.expect(file.write_small(book, data));
    }
    var library = try load(t.sources);
    defer library.deinit();
    try std.testing.expectEqual(folders, library.local_count());
}

test "a build that fails shows no book hidden since the last" {
    os.fake_us = std.time.us_per_s;
    defer os.fake_us = null;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 5, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var library = try load(t.sources);
    defer library.deinit();
    var hidden_buffer: [file.own_path_bytes_max]u8 = undefined;
    const hidden_path = try hidden.file_path(&hidden_buffer, t.sources.state_dir);
    try std.testing.expect(file.write_small(hidden_path, "/mnt/us/documents/Kindle 1.azw3\n"));
    var text_buffer: [file.own_path_bytes_max]u8 = undefined;
    const text_path = try test_next_data(&library, &text_buffer, .text);
    try test_fail_writes_to(text_path);
    library.reload(null);
    try std.testing.expect(library.state.ix == null);
    try test_let_writes_to(text_path);
    library.reload(null);
    try std.testing.expectEqual(1, library.state.ix.?.header.hidden);
}

test "a build through the least memory writes the same index as through all of it" {
    const books = 300;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, books, 4, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, root, "documents/Book 2.epub");
    try test_set_series(&t, book, .{ .name = "Kindle 15", .index = 1 });
    const whole = t.shared.arenas;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const all_data = std.enums.values(index.Data);
    var written: [all_data.len][2][]const u8 = undefined;
    for ([_]builder.Arenas{ whole, test_least_of(whole) }, 0..) |lent, round| {
        t.shared.arenas = lent;
        var library = try load(t.sources);
        defer library.deinit();
        library.arrived();
        library.reload(null);
        for (all_data, &written) |data_of, *rounds| {
            var path_buffer: [file.own_path_bytes_max]u8 = undefined;
            const data = try file.map(try test_open_data(&library, &path_buffer, data_of));
            defer file.unmap(data);
            rounds[round] = try arena.allocator().dupe(u8, data[index.file_head_bytes..]);
        }
        const ix = &library.state.ix.?;
        const set_in_its_place = for (0..books) |i| {
            if (std.mem.eql(u8, ix.entry(@intCast(i)).title, "Kindle 15")) break i + 1;
        } else unreachable;
        try std.testing.expectEqualStrings("Book 2", ix.entry(@intCast(set_in_its_place)).title);
    }
    for (written) |rounds| try std.testing.expectEqualSlices(u8, rounds[0], rounds[1]);
}

/// The start of each of `arenas`, as small as one may be.
fn test_least_of(arenas: builder.Arenas) builder.Arenas {
    const least = std.mem.alignForward(u32, builder.arena_bytes_min, @sizeOf(u32));
    return .{ arenas[0][0..least], arenas[1][0..least] };
}

/// An index read through the smallest windows.
const test_least_windows: index.Reading = .{
    .records_window = index.records_window_min,
    .text_window = index.text_window_min,
    .heartbeat = null,
};

/// Every book of `library`'s index in `part`, in the order of their ids, copied into `alloc`.
fn test_entries(
    library: *Library,
    alloc: std.mem.Allocator,
    part: index.Part,
) ![]const catalog.Entry {
    var all: std.ArrayList(catalog.Entry) = .empty;
    const ix = library.state.opened().?;
    const ids = ix.header.ids(part);
    for (ids.first..ids.first + ids.len) |id| {
        const slot = try alloc.create(index.Slot);
        ix.read(@intCast(id), slot);
        try all.append(alloc, slot.entry);
    }
    assert(all.items.len == ids.len);
    return all.items;
}

/// `library`'s books in `order` through `filter` and `words` are those of a list, `entries`,
/// sorted and let through one by one.
fn test_expect_as_listed(
    library: *Library,
    alloc: std.mem.Allocator,
    entries: []const catalog.Entry,
    order: catalog.Order,
    filter: catalog.Filter,
    words: []const u8,
) !void {
    test_arrange(library, order, filter, words);
    const shown = try test_titles(library, alloc);
    const sorted = try alloc.dupe(catalog.Entry, entries);
    catalog.sort(sorted, order);
    const through = library.state.through(library.sources.documents);
    const hero = if (library_ui.heads(filter, words)) null else library.hero();
    var at: u32 = 0;
    for (sorted) |e| {
        const leads = if (hero) |h| std.mem.eql(u8, h.path, e.path) else false;
        if (leads or !catalog.lets_through(e, through)) continue;
        try std.testing.expectEqualStrings(e.title, shown[at]);
        at += 1;
    }
    try std.testing.expectEqual(shown.len, at);
    if (filter != .all or words.len == 0) return;
    const found = library.matches(words);
    try std.testing.expectEqual(at > found.entries.len, found.more);
    for (found.entries, shown[0..found.entries.len]) |e, title| {
        try std.testing.expectEqualStrings(title, e.title);
    }
}

/// The device's list of a library of `books`, some hidden, their dates, series and authors often
/// alike.
fn test_varied_rows(t: *const TestLibrary, alloc: std.mem.Allocator, books: u32) !void {
    assert(books > 0);
    var rows: std.ArrayList(u8) = .empty;
    var names: std.ArrayList(u8) = .empty;
    for (0..books) |i| {
        const path = "/d/T{d} -- A -- Saga {d} #{d} -- Z.kfx";
        const in_path = .{ i, i % 7, i % 5 + 1 };
        const past_2106 = (1 << 32) + @as(u64, i);
        const last: u64 = if (i % 13 == 0) past_2106 else i * 997 % 50;
        const row = path ++ "\tTitle {d}\tAuthor{d}, Some\t{d}\t{d}\t0\t\t{d}\t{d}\n";
        const cloud = @intFromBool(i % 9 == 0);
        try rows.print(alloc, row, in_path ++ .{
            i, i % 11, (i * 37) % 120, last, i * 31 % 40, cloud,
        });
        if (i % 17 == 0) try names.print(alloc, path ++ "\n", in_path);
    }
    try std.testing.expect(file.write_small(t.sources.catalog.path, rows.items));
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const hidden_path = try hidden.file_path(&path_buffer, t.sources.state_dir);
    try std.testing.expect(file.write_small(hidden_path, names.items));
}

test "every order, filter and search lists the books as a list of them is sorted and let through" {
    const more_than_the_least_memory_holds = 1500;
    var buffer: [64]u8 = undefined;
    const root = try test_folder(&buffer, 0, 0, 1 << 10);
    defer test_paths.remove_folder(root);
    var t: TestLibrary = undefined;
    try t.init(root, .in_turn);
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try test_varied_rows(&t, alloc, more_than_the_least_memory_holds);
    for ([_]builder.Arenas{ t.shared.arenas, test_least_of(t.shared.arenas) }, 0..) |lent, round| {
        t.shared.arenas = lent;
        if (round == 0) t.sources.reading = .{ .heartbeat = null };
        if (round == 1) t.sources.reading = test_least_windows;
        var library = try load(t.sources);
        defer library.deinit();
        const through_runs = library.state.arranged.ranked != null;
        try std.testing.expectEqual(round == 1, through_runs);
        const listed = try test_entries(&library, alloc, .listed);
        const hidden_books = try test_entries(&library, alloc, .hidden);
        for (std.enums.values(catalog.Order)) |order| {
            for ([_]catalog.Filter{ .all, .unread, .read, .downloaded, .articles }) |filter| {
                try test_expect_as_listed(&library, alloc, listed, order, filter, "");
            }
            for ([_][]const u8{ "title 1", "SAGA 3", "author5", "nowhere" }) |words| {
                try test_expect_as_listed(&library, alloc, listed, order, .all, words);
            }
            try test_expect_as_listed(&library, alloc, hidden_books, order, .hidden, "");
        }
    }
}

test "a large library takes the same memory as a small one" {
    var sizes: [2]u64 = undefined;
    for ([_]u32{ 1000, 20_000 }, &sizes) |books, *live| {
        var buffer: [64]u8 = undefined;
        const root = try test_folder(&buffer, books, 0, 1 << 10);
        defer test_paths.remove_folder(root);
        var t: TestLibrary = undefined;
        try t.init(root, .in_turn);
        defer t.deinit();
        t.shared.arenas = test_least_of(t.shared.arenas);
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
