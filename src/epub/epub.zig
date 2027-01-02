//! EPUB books, read into the same book.Book as Kindle books: paragraphs with their look, runs,
//! pictures and links, and the contents. Of the markup only what a reader needs is kept, by
//! its tags (tags.zig) and the book's style sheets (styles.zig). An SVG is a picture, whether
//! a file or written into a chapter (inline_svg.zig).
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const notes = @import("../model/notes.zig");
const zip = @import("zip.zig");
const xml = @import("../base/xml.zig");
const list_marker = @import("../text/list_marker.zig");
const quotes = @import("../text/quotes.zig");
const contents = @import("contents.zig");
const draft_mod = @import("draft.zig");
const elements_mod = @import("elements.zig");
const inline_svg = @import("inline_svg.zig");
const links_mod = @import("links.zig");
const lists = @import("lists.zig");
const math = @import("math.zig");
const package_mod = @import("package.zig");
const paths = @import("paths.zig");
const picture = @import("picture.zig");
const pictures_mod = @import("pictures.zig");
const shelves = @import("shelves.zig");
const styles_mod = @import("styles.zig");
const tables_mod = @import("tables.zig");
const tags = @import("tags.zig");
const zip_write = @import("zip_write.zig");
const memory = @import("../base/memory.zig");

const Package = package_mod.Package;
const Said = styles_mod.Said;

/// A chapter's markup, read in `scratch`, or in the book's own memory when it's too large for
/// that; null for one missing or damaged in the archive.
fn read_chapter(
    alloc: std.mem.Allocator,
    scratch: *memory.Budget,
    files: []const zip.Entry,
    path: []const u8,
) error{OutOfMemory}!?[]const u8 {
    assert(scratch.region.?.kind == .bump);
    assert(files.len <= zip.files_max);
    return zip.read_if_sound(scratch.allocator(), files, path) catch
        try zip.read_if_sound(alloc, files, path);
}

/// A chapter being read, and what's open where its markup has got to: all of it ends with
/// the chapter, whatever its markup leaves open.
const Chapter = struct {
    /// Its path in the archive.
    file: []const u8 = "",
    section: u32 = 0,
    /// 0.2.0 read none of it, a file it couldn't find or not the spine's own XHTML, so its
    /// paragraphs weren't in its numbering (`Paragraph.skipped_by_0_2`).
    skipped_by_0_2: bool = false,
    /// As its `<html>` or `<body>` says.
    language: []const u8 = "",
    in_body: bool = false,
    /// The `<head>`, `<style>` or `<script>` it's inside, which holds no text.
    skipping: ?[]const u8 = null,
    /// Those open in its body.
    elements: elements_mod.Elements = .{},
    /// How many tags raising text are open, a formula's raised parts among them.
    raised: u32 = 0,
    /// How many lowering it.
    lowered: u32 = 0,
    /// How many headings (<h1> to <h6>) are open: the blocks inside them are theirs.
    heading_depth: u32 = 0,
    /// How many `<pre>`s are, whose text keeps its lines and indents.
    preformatted: u32 = 0,
    /// How many `<q>`s are.
    quotations: u32 = 0,
    formula: math.Math = .{},
    /// The element whose contents the book hides: its name, how many of that name are open
    /// from it on, the blocks open inside it, and the gap it's in.
    hidden: ?struct { name: []const u8, open: u32, blocks: u32 } = null,
    /// What the link open goes to, as it's written.
    link_target: ?[]const u8 = null,
    lists: lists.Lists = .{},
    /// The marker for the first paragraph shown of the item just opened, and how many lists
    /// deep the item is.
    marker: ?struct { numbered: lists.Numbered, depth: u32 } = null,

    /// Its file's folder, which the paths in it are from.
    fn dir(c: *const Chapter) []const u8 {
        return std.fs.path.dirnamePosix(c.file) orelse "";
    }

    /// Where text stands now: a power inside an index is raised, as one step can't show both.
    fn level(c: *const Chapter) book.Level {
        if (c.raised > 0) return .raised;
        return if (c.lowered > 0) .lowered else .base;
    }

    /// The next paragraph, which looks as `look`, has the gap since the last, and its
    /// block's first line when that's still to come.
    fn place(c: *Chapter, look: *book.Look) void {
        assert(look.space_before == 0);
        const first_line = c.elements.block_style.first_line();
        look.first_line = if (c.elements.first_line) first_line else 0;
        look.hangs = first_line < 0;
        c.elements.first_line = false;
        look.space_before = c.elements.gap.tenths();
        look.rule_before = c.elements.gap.rule;
        c.elements.gap = .after_line;
        assert(c.elements.gap.tenths() == 0);
    }

    /// How the text being read is set apart from its block.
    fn setting(c: *const Chapter) draft_mod.Setting {
        const now = c.elements.style();
        assert(now.rem > 0);
        const block = &c.elements.block_style;
        if (c.elements.count == 0) assert(now == block);
        return .{
            .bold = if (now.bold != block.bold) now.bold else null,
            .italic = if (now.italic != block.italic) now.italic else null,
            .small_caps = if (now.small_caps != block.small_caps) now.small_caps else null,
            .case = if (now.case != block.case) now.case else null,
            .lines = if (now.lines != block.lines) now.lines else null,
            .level = c.level(),
        };
    }

    /// The marker of the list item just opened, for its first paragraph alone.
    fn take_marker(c: *Chapter) ?lists.Numbered {
        const waiting = c.marker orelse return null;
        assert(waiting.depth > 0);
        assert(waiting.depth <= c.lists.depth);
        c.marker = null;
        return waiting.numbered;
    }

    /// Goes into the list `tag` opens, or marks the item it does. A hidden item isn't counted,
    /// having no place in the list (CSS Lists 3, 4.4).
    fn start_list(
        c: *Chapter,
        alloc: std.mem.Allocator,
        counts: *lists.Counts,
        tag: *const xml.Tag,
    ) error{OutOfMemory}!void {
        assert(!tag.self_closing);
        if (lists.is_list(tag.name)) return c.lists.open(alloc, counts, tag);
        if (!std.mem.eql(u8, tag.name, "li")) return;
        if (c.hidden != null) return;
        c.marker = null;
        const numbered = c.lists.item(counts, tag, c.elements.style().marks) orelse return;
        c.marker = .{ .numbered = numbered, .depth = c.lists.depth };
        assert(c.lists.depth > 0);
    }

    /// Comes out of the list `name` closes, or of an item: one with no text marks none.
    fn end_list(c: *Chapter, name: []const u8) void {
        assert(tags.is_block(name));
        const depth_before = c.lists.depth;
        const list = lists.is_list(name);
        if (list) c.lists.close();
        if (!list and !std.mem.eql(u8, name, "li")) return;
        const waiting = c.marker orelse return;
        if (waiting.depth >= depth_before) c.marker = null;
        assert(c.lists.depth <= depth_before);
    }

    /// Whether `tag` opens an SVG written into the body's text, whose markup is a picture.
    fn opens_svg(c: *const Chapter, tag: *const xml.Tag) bool {
        if (c.skipping != null) assert(c.in_body);
        const in_text = c.in_body and c.skipping == null;
        const holds_drawing = !tag.self_closing;
        return in_text and holds_drawing and std.mem.eql(u8, tag.name, "svg");
    }
};

/// Builds a book's paragraphs, a chapter at a time.
const Builder = struct {
    /// The book's memory.
    alloc: std.mem.Allocator,
    /// Where the chapter's markup is read, and a link's path worked out, given back as soon as
    /// it's a place.
    scratch: *memory.Budget,
    files: []const zip.Entry,
    pictures: pictures_mod.Pictures,
    styles: styles_mod.Styles,
    /// The paragraph being read.
    draft: draft_mod.Draft,
    chapter: Chapter = .{},

    made: shelves.Shelves = .{},
    /// Of the chapter's lists.
    counts: lists.Counts = .{},
    links: links_mod.Links = .{},
    tables: tables_mod.Tables,
    usual: styles_mod.Usual = .{},
    /// Which paragraphs start a page.
    starts: book.PageStarts = .{},

    /// A book without paragraphs yet. What `styles` holds outlives the builder; `package`'s
    /// paths are listed.
    fn init(
        alloc: std.mem.Allocator,
        scratch: *memory.Budget,
        files: []const zip.Entry,
        package: *const Package,
        styles: styles_mod.Styles,
    ) Builder {
        assert(scratch.region.?.kind == .bump);
        assert(package.by_path.count() <= package.items.len);
        return .{
            .alloc = alloc,
            .scratch = scratch,
            .files = files,
            .pictures = .{
                .alloc = alloc,
                .scratch = scratch,
                .files = files,
                .package = package,
            },
            .styles = styles,
            .draft = .{ .alloc = alloc },
            .tables = .{ .alloc = alloc, .scratch = scratch },
        };
    }

    /// Begins the spine's `section`th file, at `file`, which starts a page and is a place
    /// links go to: the first paragraph after it, the next file's when it has none.
    fn begin(b: *Builder, file: []const u8, section: u32, skipped_by_0_2: bool) !void {
        assert(b.draft.is_empty());
        assert(section > 0);
        b.chapter = .{ .file = file, .section = section, .skipped_by_0_2 = skipped_by_0_2 };
        b.starts.section();
        try b.links.note(b.alloc, links_mod.place(file, null));
    }

    /// A spine item that is a picture, begun: a chapter of its one page, holding it (EPUB
    /// 3.3 Reading Systems, 5.4 Manifest: a core media type used in the spine).
    fn add_picture_chapter(b: *Builder, image: book.Image) !void {
        assert(image.width > 0);
        assert(b.chapter.skipped_by_0_2);
        try b.add_image(try b.pictures.with_parts(image, b.chapter.dir()), true);
    }

    /// Adds the text of the chapter begun: its paragraphs, with their styles, pictures,
    /// links and the places links can go to. Its markup, `xhtml`, may go after.
    fn add_chapter(b: *Builder, xhtml: []const u8) !void {
        assert(b.draft.is_empty());
        const c = &b.chapter;
        assert(!c.in_body);
        b.styles.read(xhtml, c.dir(), b.files, b.scratch);
        var t = xml.Tokenizer{ .data = xhtml };
        var svg: ?inline_svg.InlineSvg = null;
        while (t.next()) |tok| {
            if (svg) |*open| {
                if (!open.ends(tok)) continue;
                try b.add_inline_svg(xhtml, open.start, t.position);
                try b.end_hidden("svg");
                svg = null;
                continue;
            }
            switch (tok) {
                .text => |text| if (c.in_body and c.skipping == null) try b.add_text(text),
                .open => |tag| if (c.opens_svg(&tag)) {
                    svg = .{ .start = t.token_start };
                    const placed = b.styles.placed(&tag, c.elements.path());
                    const said = b.styles.of(&placed, c.elements.ancestors(), &.{});
                    b.start_hidden(&tag, said.hidden orelse false);
                    if (xml.attribute(tag.attributes, "id")) |id| try b.note_place(id);
                } else try b.open_tag(&tag),
                .close => |name| try b.close_tag(name),
            }
        }
        const left_open = svg;
        if (left_open) |open| try b.add_inline_svg(xhtml, open.start, t.position);
        try b.end_chapter();
    }

    /// The chapter's markup has ended: its last paragraph does, and what's left open in it, none
    /// of it reaching the next chapter.
    fn end_chapter(b: *Builder) !void {
        try b.draft.set(.{});
        try b.end_link();
        try b.flush();
        if (b.chapter.hidden != null) try b.draft.show();
        try b.tables.end_chapter(b.place(), &b.made);
        b.counts.settle(&b.made);
        b.chapter = .{};
        assert(b.draft.is_empty());
        assert(b.draft.hidden_start == null);
        assert(b.draft.link_start == null);
    }

    fn add_text(b: *Builder, raw: []const u8) !void {
        const c = &b.chapter;
        assert(c.in_body);
        assert(c.skipping == null);
        const start = b.draft.length();
        if (c.preformatted > 0) {
            try b.draft.add_preformatted(raw);
        } else {
            const spaced = try b.draft.add(raw);
            const space: math.Space = if (c.formula.inside())
                c.formula.space_in(b.draft.since(start))
            else
                .kept;
            try b.draft.space_out(start, space, spaced);
        }
        b.draft.measure(start, c.elements.style().rem);
        if (c.hidden == null) b.tables.add_text(b.draft.since(start), c.elements.style().alignment);
    }

    /// Where the text read next goes, in the draft that's to be the next paragraph.
    fn place(b: *const Builder) book.Pos {
        assert(b.draft.length() <= zip.size_max);
        return .{ .para = b.made.count, .byte = b.draft.length() };
    }

    /// Ends the paragraph being read, made if it has any text.
    fn flush(b: *Builder) !void {
        assert(b.tables.unsettled <= b.tables.cells.items.len);
        const ended = try b.draft.settle();
        const settled = if (ended) |*paragraph| paragraph else null;
        if (settled) |paragraph| try b.add_paragraph(paragraph);
        b.tables.settle(settled);
        b.draft.clear();
        assert(b.draft.is_empty());
    }

    fn add_paragraph(b: *Builder, settled: *const draft_mod.Settled) !void {
        assert(settled.text.len > 0);
        const c = &b.chapter;
        const in_heading = c.heading_depth > 0;
        const block = &c.elements.block_style;
        var look = block.look(settled.size orelse block.rem);
        look.heading = in_heading;
        const shown = !settled.hidden;
        if (shown) c.place(&look);
        if (shown and !in_heading) b.usual.count(&look, @intCast(settled.text.len));
        const numbered = if (shown) c.take_marker() else null;
        const index = try b.made.append(b.alloc, .{
            .text = try b.alloc.dupe(u8, settled.text),
            .look = look,
            .runs = try b.alloc.dupe(book.Run, settled.runs),
            .inserts = settled.inserts,
            .marker = if (numbered) |n| n.marker else null,
            .list_depth = @intCast(@min(c.lists.depth, std.math.maxInt(u8))),
            .cuts = settled.cuts,
            .hidden = settled.hidden,
            .section = c.section,
            .page_start = shown and b.starts.take(b.made.count, settled.text, in_heading),
            .skipped_by_0_2 = c.skipped_by_0_2,
        });
        if (numbered) |n| {
            if (n.over) |list| try b.counts.wait(b.alloc, index, list);
        }
        try b.links.add(b.alloc, index, settled.links);
        assert(b.made.count == index + 1);
    }

    /// A paragraph holding `image` alone; `skipped_by_0_2` when 0.2.0 didn't draw it.
    fn add_image(b: *Builder, image: book.Image, skipped_by_0_2: bool) !void {
        assert(image.width > 0);
        try b.flush();
        const c = &b.chapter;
        const shown = c.hidden == null;
        var look: book.Look = .{};
        if (shown) c.place(&look);
        const index = try b.made.append(b.alloc, .{
            .text = "",
            .image = image,
            .look = look,
            .hidden = !shown,
            .section = c.section,
            .page_start = shown and b.starts.take(b.made.count, "", c.heading_depth > 0),
            .skipped_by_0_2 = skipped_by_0_2,
        });
        try b.links.add(b.alloc, index, &.{});
        assert(b.made.count == index + 1);
    }

    /// An SVG written into the chapter's markup `xhtml`, from `start` to `end`, copied into the
    /// book's memory: not one past `pictures.svg_bytes_max`, or whose root never ends.
    fn add_inline_svg(b: *Builder, xhtml: []const u8, start: u32, end: u32) !void {
        const markup = xhtml[start..end];
        assert(std.mem.startsWith(u8, markup, "<"));
        if (markup.len > pictures_mod.svg_bytes_max) return;
        const found = picture.of_bytes(markup) orelse return;
        assert(found.svg);
        const at = b.scratch.mark();
        defer b.scratch.rewind(at);
        const c = &b.chapter;
        var image = found;
        image.data = try b.alloc.dupe(u8, markup);
        image.styles = try b.styles.kept_sheets(b.alloc);
        image = try b.pictures.with_parts(image, c.dir());
        const parts_drawn_by_0_2 = image.parts.len > 0;
        try b.add_image(image, c.skipped_by_0_2 or !parts_drawn_by_0_2);
    }

    fn open_tag(b: *Builder, tag: *const xml.Tag) !void {
        const c = &b.chapter;
        if (c.skipping != null) return;
        const is_body = std.mem.eql(u8, tag.name, "body");
        if (is_body) c.in_body = true;
        if (is_body or std.mem.eql(u8, tag.name, "html")) {
            if (xml.attribute(tag.attributes, "lang")) |language| c.language = language;
        }
        if (!c.in_body) {
            const rules_may_name = std.mem.eql(u8, tag.name, "html") and !tag.self_closing;
            if (rules_may_name) {
                c.elements.enter(&b.styles.placed(tag, c.elements.path()), &.{}, true);
            }
            return;
        }
        assert(c.section > 0);
        if (tags.eql_any(tag.name, &tags.skipped_names) and !tag.self_closing) {
            c.skipping = tag.name;
            return;
        }
        if (xml.attribute(tag.attributes, "id")) |id| try b.note_place(id);
        if (c.elements.left_open_before(tag.name)) |left_open| try b.close_tag(left_open);
        const usual = tags.tag_style(tag.name, c.heading_depth > 0);
        if (tags.is_block(tag.name)) try b.start_block(tag.name);
        const placed = b.styles.placed(tag, c.elements.path());
        const said = b.said_of(&placed, &usual);
        b.start_hidden(tag, said.hidden orelse false);
        if (tags.is_block(tag.name)) b.start_pages(tag.name, &said);
        const floats = c.hidden == null and !tags.is_block(tag.name) and
            (said.floats_right orelse false);
        if (floats) try b.draft.set_apart();
        const holds_text = !tag.self_closing;
        if (holds_text) try b.enter(tag, &placed, &said);
        if (tables_mod.Part.of(tag.name)) |part| try b.start_table_part(part, tag);
        const empty = tag.self_closing or tags.eql_any(tag.name, &tags.void_names);
        const leaves_space = empty and tags.is_block(tag.name) and c.hidden == null;
        if (leaves_space) b.pass_empty_block(tag.name, &said);
        if (leaves_space and (said.breaks_after orelse false)) b.start_page();
        if (c.formula.inside() or std.mem.eql(u8, tag.name, "math")) {
            try b.start_formula_part(tag);
        }
        if (holds_text) try b.start_text_part(tag);
        if (tags.eql_any(tag.name, &tags.picture_names)) {
            const src = xml.attribute(tag.attributes, "src") orelse
                xml.attribute(tag.attributes, "href");
            if (src) |named| if (try b.pictures.named(c.dir(), named)) |found| {
                try b.add_image(found.image, c.skipped_by_0_2 or !found.by_0_2);
            };
        }
        if (empty) try b.end_hidden(tag.name);
        if (tags.is_block(tag.name)) assert(b.draft.is_empty());
    }

    /// Goes into the element `tag` opens, said to be styled as `said`: one that can hold text
    /// styles it, and a list or its item marks it.
    fn enter(
        b: *Builder,
        tag: *const xml.Tag,
        placed: *const styles_mod.Placed,
        said: *const Said,
    ) !void {
        assert(!tag.self_closing);
        const c = &b.chapter;
        assert(c.in_body);
        if (!tags.eql_any(tag.name, &tags.void_names)) {
            c.elements.enter(placed, said, c.hidden == null);
            try b.draft.set(c.setting());
        }
        try c.start_list(b.alloc, &b.counts, tag);
        if (std.mem.eql(u8, tag.name, "pre")) c.preformatted += 1;
    }

    /// The block `name`, just opened and said to be styled as `said`, starts a page where its
    /// book has one before it; else a title does by the rule for every format.
    fn start_pages(b: *Builder, name: []const u8, said: *const Said) void {
        assert(tags.is_block(name));
        assert(b.draft.is_empty());
        const shown = b.chapter.hidden == null;
        if (shown and (said.breaks_before orelse false)) return b.start_page();
        const is_title = std.mem.eql(u8, name, "h1") and b.chapter.heading_depth == 1;
        if (!is_title) return;
        if (b.starts.top_heading()) |lead| b.made.at(lead).page_start = true;
    }

    /// Goes into the `part` of a table `tag` opens, and out of it again when it closes itself.
    fn start_table_part(b: *Builder, part: tables_mod.Part, tag: *const xml.Tag) !void {
        const c = &b.chapter;
        assert(c.in_body);
        assert(part != .row or b.draft.is_empty());
        const shown = c.hidden == null;
        const alignment = c.elements.style().alignment;
        b.tables.open(part, tag, b.place(), alignment, shown, &b.made);
        if (tag.self_closing) try b.tables.close(part, b.place(), &b.made);
    }

    /// The book has a page start here.
    fn start_page(b: *Builder) void {
        assert(b.draft.is_empty());
        b.starts.section();
        b.chapter.elements.gap.start_page();
    }

    /// Goes past a block that can't hold text: a line break, a rule, or one left empty. What
    /// comes after it is no first line of the block they're in.
    fn pass_empty_block(b: *Builder, name: []const u8, said: *const Said) void {
        const elements = &b.chapter.elements;
        assert(b.draft.is_empty());
        elements.first_line = false;
        if (std.mem.eql(u8, name, "br")) return elements.gap.end_line();
        if (std.mem.eql(u8, name, "hr")) return elements.pass_rule(said);
        elements.pass(said);
    }

    /// Starts what `tag` makes of the text in it: raised or lowered, a link, a quotation.
    fn start_text_part(b: *Builder, tag: *const xml.Tag) !void {
        assert(!tag.self_closing);
        const c = &b.chapter;
        assert(c.in_body);
        if (tags.eql_any(tag.name, &tags.raised_names)) try b.nest_level(.raised, .in);
        if (tags.eql_any(tag.name, &tags.lowered_names)) try b.nest_level(.lowered, .in);
        if (std.mem.eql(u8, tag.name, "a")) b.start_link(tag);
        if (std.mem.eql(u8, tag.name, "q") and c.elements.style().quoted) {
            try b.draft.insert(.before, quotes.of(c.language, c.quotations).open);
            c.quotations += 1;
        }
    }

    fn close_tag(b: *Builder, name: []const u8) !void {
        const c = &b.chapter;
        if (c.skipping) |skipped| {
            assert(c.in_body);
            if (std.mem.eql(u8, skipped, name)) c.skipping = null;
            return;
        }
        if (tags.eql_any(name, &tags.raised_names)) try b.nest_level(.raised, .out);
        if (tags.eql_any(name, &tags.lowered_names)) try b.nest_level(.lowered, .out);
        if (std.mem.eql(u8, name, "a")) try b.end_link();
        if (std.mem.eql(u8, name, "q") and c.quotations > 0 and c.elements.style().quoted) {
            c.quotations -= 1;
            try b.draft.insert_closing(quotes.of(c.language, c.quotations).close);
        }
        if (c.formula.inside()) try b.end_formula_part();
        if (tags.is_block(name)) {
            try b.flush();
            c.end_list(name);
            if (std.mem.eql(u8, name, "pre") and c.preformatted > 0) c.preformatted -= 1;
            if (tags.heading_style(name) != null and c.heading_depth > 0) c.heading_depth -= 1;
            assert(b.draft.is_empty());
        }
        if (tables_mod.Part.of(name)) |part| {
            try b.tables.close(part, b.place(), &b.made);
        }
        const closed_as_it_opened = tags.eql_any(name, &tags.void_names);
        if (closed_as_it_opened) return;
        const ends = c.elements.leave(name);
        if (ends.page and tags.is_block(name)) b.start_page();
        if (ends.apart) try b.draft.set_apart();
        try b.draft.set(c.setting());
        try b.end_hidden(name);
    }

    /// What's said of the element `placed`, just opened, by its tag alone `usual`. How far in a
    /// list or its item is set is the layout's, which leaves its markers room.
    fn said_of(b: *Builder, placed: *const styles_mod.Placed, usual: *const Said) Said {
        assert(b.chapter.in_body);
        const name = placed.element.name;
        var said = b.styles.of(placed, b.chapter.elements.ancestors(), usual);
        if (lists.is_list(name) or std.mem.eql(u8, name, "li")) {
            said.margin_left = null;
            said.padding_left = null;
            assert(tags.is_block(name));
        }
        // CSS 2.1, 8.3, 8.4
        if (std.mem.eql(u8, name, "tr")) said.leave_no_edges();
        return said;
    }

    /// Hides what `tag` holds when the book does, by its style, `unshown`, or `hides`, up to
    /// where it closes, or, left open, to where the block it's in does.
    fn start_hidden(b: *Builder, tag: *const xml.Tag, unshown: bool) void {
        const c = &b.chapter;
        assert(c.in_body);
        if (c.hidden) |*hidden| {
            assert(hidden.open > 0);
            if (std.mem.eql(u8, hidden.name, tag.name)) hidden.open += 1;
            if (tags.is_block(tag.name)) hidden.blocks += 1;
            return;
        }
        if (!unshown and !tags.hides(tag)) return;
        c.hidden = .{ .name = tag.name, .open = 1, .blocks = 0 };
        b.draft.hide();
    }

    /// Shows the text again once the element that hid it closes, as `name` does, or the block
    /// it's in, whose paragraphs have ended first.
    fn end_hidden(b: *Builder, name: []const u8) !void {
        const hidden = if (b.chapter.hidden) |*open| open else return;
        assert(b.chapter.in_body);
        assert(hidden.open > 0);
        if (std.mem.eql(u8, hidden.name, name)) hidden.open -= 1;
        const closed = hidden.open == 0 or (tags.is_block(name) and hidden.blocks == 0);
        if (tags.is_block(name)) hidden.blocks -|= 1;
        if (!closed) return;
        try b.draft.show();
        b.chapter.hidden = null;
    }

    /// Steps into a part of a formula, showing what its layout would (math.zig).
    fn start_formula_part(b: *Builder, tag: *const xml.Tag) !void {
        assert(b.chapter.in_body);
        const formula = &b.chapter.formula;
        const opening = try formula.open(b.alloc, tag);
        try b.draft.insert(.after, opening.after);
        try b.nest_level(opening.level, .in);
        for (opening.before) |sign| try b.draft.insert(.before, sign);
        assert(formula.inside());
        if (tag.self_closing) try b.end_formula_part();
    }

    fn end_formula_part(b: *Builder) !void {
        assert(b.chapter.formula.inside());
        const closing = b.chapter.formula.close();
        for (closing.after) |sign| try b.draft.insert_closing(sign);
        try b.nest_level(closing.level, .out);
    }

    const Way = enum { in, out };

    /// Text going to level `to`, or coming back from it.
    fn nest_level(b: *Builder, to: book.Level, way: Way) !void {
        const c = &b.chapter;
        if (way == .in) assert(c.in_body);
        const depth = switch (to) {
            .base => return,
            .raised => &c.raised,
            .lowered => &c.lowered,
        };
        const closes_none_open = way == .out and depth.* == 0;
        if (closes_none_open) return;
        if (way == .in) depth.* += 1 else depth.* -= 1;
        try b.draft.set(c.setting());
        assert(c.raised > 0 or c.lowered > 0 or c.level() == .base);
    }

    /// An element with an id, which links can go to: where the next paragraph starts, or
    /// partway into the one being read once it has text.
    fn note_place(b: *Builder, id: []const u8) !void {
        assert(b.chapter.in_body);
        const noted = links_mod.place(b.chapter.file, id);
        if (b.draft.is_empty()) return b.links.note(b.alloc, noted);
        try b.links.note_inside(b.alloc, noted);
    }

    /// A block begins a paragraph, a heading noted if it is one. A line break stays in its
    /// block's look.
    fn start_block(b: *Builder, name: []const u8) !void {
        assert(tags.is_block(name));
        try b.flush();
        assert(b.draft.is_empty());
        if (std.mem.eql(u8, name, "br")) return;
        if (tags.heading_style(name) == null) return;
        b.chapter.heading_depth += 1;
    }

    /// A link within the book (not to the web) starts here.
    fn start_link(b: *Builder, tag: *const xml.Tag) void {
        assert(std.mem.eql(u8, tag.name, "a"));
        const href = xml.attribute(tag.attributes, "href") orelse return;
        const goes_nowhere = href.len == 0;
        if (goes_nowhere) return;
        if (std.mem.indexOf(u8, href, "://") != null) return;
        b.chapter.link_target = href;
        b.draft.start_link();
        assert(b.draft.link_start != null);
    }

    /// The link that started ends here, its target found from this chapter: "#note1" or
    /// "notes.xhtml#note1".
    fn end_link(b: *Builder) !void {
        const c = &b.chapter;
        const href = c.link_target orelse return;
        assert(href.len > 0);
        c.link_target = null;
        const start = b.draft.end_link() orelse return;
        const at = b.scratch.mark();
        defer b.scratch.rewind(at);
        const file = if (href[0] == '#')
            c.file
        else
            try paths.resolve(b.scratch.allocator(), c.dir(), href);
        assert(c.section > 0);
        try b.draft.add_link(start, links_mod.place(file, paths.fragment_of(href)));
    }
};

/// What a spine item is read as: the first item of its manifest fallback chain noface reads
/// (EPUB 3.3 Reading Systems, 5.4 Manifest).
const Content = struct {
    item: Package.Item,
    /// In the archive.
    path: []const u8,
    /// A picture standing as a page; null for an XHTML chapter, its file not read yet, and
    /// maybe missing.
    picture: ?book.Image,
};

/// The content of the spine's `item`, its path made in `alloc`, a picture's header read in
/// `scratch`; null when noface reads nothing of its chain.
fn spine_content(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    files: []const zip.Entry,
    p: *const Package,
    item: Package.Item,
) !?Content {
    assert(p.items.len > 0);
    assert(p.spine.len > 0);
    var chain = p.chain(item);
    for (0..p.items.len) |_| {
        const candidate = chain.next() orelse break;
        const path = try paths.resolve(alloc, p.dir, candidate.href);
        const is_chapter = std.mem.indexOf(u8, candidate.media, "html") != null;
        if (is_chapter) {
            return .{ .item = candidate, .path = path, .picture = null };
        }
        const image = try pictures_mod.drawable(scratch, files, path) orelse continue;
        assert(image.width > 0);
        return .{ .item = candidate, .path = path, .picture = image };
    }
    return null;
}

/// Reads a whole EPUB into `alloc`, an arena kept as long as the book. Its pictures stay in
/// `data`, to be mapped as long; each chapter is read in `scratch`, left as it was found.
pub fn parse(alloc: std.mem.Allocator, scratch: *memory.Region, data: []const u8) !book.Book {
    assert(scratch.kind == .bump);
    const found_end = scratch.end;
    defer assert(scratch.end == found_end);
    var markup = memory.Budget{
        .name = "chapter",
        .region = scratch,
        .limit = scratch.bytes.len,
    };
    const start = markup.mark();
    defer markup.rewind(start);
    const files = try zip.entries(alloc, data);
    var p = try package_mod.read(alloc, files);
    try p.list_paths(alloc);
    const styles = styles_mod.Styles.init(markup.allocator()) catch
        try styles_mod.Styles.init(alloc);
    var b: Builder = .init(alloc, &markup, files, &p, styles);
    const past_styles = markup.mark();
    for (p.spine, 1..) |id, section| {
        const item = p.item(id) orelse continue;
        markup.rewind(past_styles);
        const content = try spine_content(alloc, markup.allocator(), files, &p, item) orelse
            continue;
        if (content.picture) |image| {
            try b.begin(content.path, @intCast(section), true);
            try b.add_picture_chapter(image);
            continue;
        }
        const xhtml = try read_chapter(alloc, &markup, files, content.path) orelse continue;
        const fallen_back = !std.mem.eql(u8, content.item.id, item.id);
        const missed = fallen_back or !try paths.found_by_0_2(alloc, files, p.dir, item.href);
        try b.begin(content.path, @intCast(section), missed);
        try b.add_chapter(xhtml);
    }
    if (b.made.count == 0) return error.EmptyBook;
    const paragraphs = try b.made.join(alloc);
    b.usual.settle(paragraphs);
    book.number_positions(paragraphs);
    try b.links.resolve(alloc, paragraphs);
    notes.mark_notes(paragraphs);
    const chapters = try contents.read(alloc, files, &p, &b.links);
    for (chapters) |c| assert(c.para < paragraphs.len);
    markup.rewind(past_styles);
    const tables = try b.tables.finish(paragraphs);
    return .{
        .paragraphs = paragraphs,
        .tables = tables,
        .chapters = chapters,
        .sections = @intCast(p.spine.len),
    };
}

const sample = @embedFile("testdata/sample.epub");
/// A picture stored in a test's book as "x.jpg".
const test_jpeg_file: zip.Entry = .{
    .name = "x.jpg",
    .method = .store,
    .data = &picture.test_jpeg,
    .size = picture.test_jpeg.len,
};

/// Room left in a test's scratch that no chapter of the sample fits.
const test_room_too_small = 16;

test "running out of memory anywhere fails the open, never drops a chapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    scratch.end = @intCast(scratch.bytes.len - test_room_too_small);
    defer scratch.end = 0;
    const whole = try parse(arena.allocator(), &scratch, sample);
    var counting = std.testing.FailingAllocator.init(arena.allocator(), .{});
    _ = try parse(counting.allocator(), &scratch, sample);
    for (0..counting.allocations) |fail_at| {
        const fail: std.testing.FailingAllocator.Config = .{ .fail_index = fail_at };
        var failing = std.testing.FailingAllocator.init(arena.allocator(), fail);
        const got = parse(failing.allocator(), &scratch, sample) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expectEqual(whole.paragraphs.len, got.paragraphs.len);
    }
}

test "a small EPUB reads into paragraphs, styles, links and contents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const about = try package_mod.info(alloc, sample, true);
    try std.testing.expectEqualStrings("A Test Book", about.title);
    try std.testing.expectEqualStrings("Ann Author", about.author);
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const b = try parse(alloc, &scratch, sample);
    try std.testing.expectEqualStrings("Chapter One", b.paragraphs[0].text);
    try std.testing.expect(b.paragraphs[0].look.bold);
    try std.testing.expect(b.paragraphs[0].look.size == 4);
    const body = b.paragraphs[1];
    try std.testing.expectEqualStrings("Some bold and italic text, with a note.1", body.text);
    try std.testing.expectEqual(@as(usize, 2), body.runs.len);
    try std.testing.expectEqual(true, body.runs[0].bold);
    try std.testing.expectEqual(null, body.runs[0].italic);
    try std.testing.expectEqualStrings("bold", body.text[body.runs[0].start..body.runs[0].end]);
    try std.testing.expectEqual(true, body.runs[1].italic);
    try std.testing.expectEqual(@as(usize, 1), body.links.len);
    try std.testing.expectEqual(@as(usize, 2), b.chapters.len);
    try std.testing.expectEqualStrings("Two", b.chapters[1].title);
    try std.testing.expect(b.paragraphs[b.chapters[1].para].section == 2);
    const last = b.paragraphs[b.paragraphs.len - 1];
    try std.testing.expectEqualStrings("Caf\u{e9} \u{2014} done", last.text);
    try std.testing.expectEqual(@as(u32, 1), b.paragraphs[0].position.?);
    try std.testing.expect(b.paragraphs[1].position.? > b.paragraphs[0].position.?);
}

test "a chapter's markup is read in scratch and gone from it, or in the book's memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const in_scratch = try parse(alloc, &scratch, sample);
    try std.testing.expect(scratch.empty());
    try std.testing.expect(scratch.end_peak > 0);
    const end_when_full: u32 = @intCast(scratch.bytes.len - test_room_too_small);
    scratch.end = end_when_full;
    defer scratch.end = 0;
    const in_memory = try parse(alloc, &scratch, sample);
    try std.testing.expectEqual(end_when_full, scratch.end);
    try std.testing.expectEqual(in_scratch.paragraphs.len, in_memory.paragraphs.len);
    const text = in_scratch.paragraphs[1].text;
    try std.testing.expectEqualStrings(text, in_memory.paragraphs[1].text);
}

test "many deflated pictures, each larger than the chapter scratch, are sized by their heads" {
    const gpa = std.testing.allocator;
    const picture_size: u32 = @intCast(2 * TestScratch.bytes);
    const jpeg = try gpa.alloc(u8, picture_size);
    defer gpa.free(jpeg);
    @memset(jpeg, 0);
    @memcpy(jpeg[0..picture.test_jpeg.len], &picture.test_jpeg);
    const deflated = try picture.test_stored_blocks(gpa, jpeg);
    defer gpa.free(deflated);
    const pictures_count = 64;
    var files: [pictures_count]zip.Entry = undefined;
    var names: [pictures_count][16]u8 = undefined;
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    try markup.appendSlice(gpa, "<html><body>");
    for (&files, &names, 0..) |*entry, *name, index| {
        const named = try std.fmt.bufPrint(name, "p{d}.jpg", .{index});
        entry.* = .{ .name = named, .method = .deflate, .data = deflated, .size = picture_size };
        try markup.print(gpa, "<p><img src=\"{s}\"/></p>", .{named});
    }
    try markup.appendSlice(gpa, "</body></html>");
    var t: TestChapter = undefined;
    try t.init(&files);
    defer t.deinit();
    const paragraphs = try t.read(markup.items);
    try std.testing.expectEqual(@as(usize, pictures_count), paragraphs.len);
    for (paragraphs) |p| {
        const image = p.image.?;
        try std.testing.expectEqual(@as(u32, 80), image.width);
        try std.testing.expectEqual(@as(?u32, picture_size), image.inflate_to);
    }
    const path_and_head_bytes_max = 1024;
    try std.testing.expect(t.scratch.region.end_peak < path_and_head_bytes_max);
}

test "a heading's text after a picture and a line break stays a heading" {
    var t: TestChapter = undefined;
    try t.init(&.{test_jpeg_file});
    defer t.deinit();
    const paragraphs = try t.read(
        "<html><body><h2><img src=\"x.jpg\"/><br/><br/>Chapter I.</h2>" ++
            "<p>It is a truth.</p></body></html>",
    );
    const image, const heading, const text = paragraphs[0..3].*;
    try std.testing.expect(image.image != null);
    try std.testing.expectEqualStrings("Chapter I.", heading.text);
    try std.testing.expect(heading.look.size != book.normal_size);
    try std.testing.expectEqual(book.normal_size, text.look.size);
}

test "preformatted text keeps its lines and indents, set apart, and the text after it doesn't" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><body>" ++
        "<pre>\nfn main() {\r\n  go();\n\tdone();\n}\n</pre>" ++
        "<p>After   it.</p></body></html>");
    const nbsp = "\u{00a0}";
    const indented = "fn main() {\n" ++ nbsp ++ nbsp ++ "go();\n" ++
        nbsp ++ nbsp ++ nbsp ++ nbsp ++ "done();\n}";
    try std.testing.expectEqualStrings(indented, paragraphs[0].text);
    const set_apart: book.Look = .{
        .size = book.normal_size - 1,
        .alignment = .left,
        .first_line = 0,
        .space_before = 4,
    };
    try std.testing.expectEqual(set_apart, paragraphs[0].look);
    try std.testing.expectEqualStrings("After it.", paragraphs[1].text);
    try std.testing.expectEqual(book.normal_size, paragraphs[1].look.size);
    try std.testing.expectEqual(set_apart.space_before, paragraphs[1].look.space_before);
}

test "only a block's first line is indented, as its style or the one it's in says" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><head><style>body{text-indent:1.5em}" ++
        " .v{text-indent:-2em;padding-left:2em} .n{text-indent:0}</style></head><body>" ++
        "<p>one<br/>after a break</p><p class='n'>flush</p>" ++
        "<p class='v'>verse<br/>more</p><div class='n'><p>in</p>after</div>" ++
        "<p><br/>second</p><div><p/>after none</div><div><hr/>after a rule</div></body></html>");
    const want = [_]?i16{ 15, 0, 0, -20, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs, 0..) |expected, p, index| {
        try std.testing.expectEqual(expected, p.look.first_line);
        try std.testing.expectEqual(index == 3 or index == 4, p.look.hangs);
    }
}

test "the blocks between two paragraphs leave their space, empty lines and rules before the next" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><head><style>.s{margin:1.2em 0} .in{padding-top:2.4em}" ++
        " hr{margin:0}</style></head><body><p>one<br/>two<br/><br/>three</p><div class='s'>" ++
        "<p class='s'>four</p></div><div class='s'/><p>five</p><div class='in'>" ++
        "<p class='s'>six</p></div><p class='s' hidden=''>gone</p><p>seven</p><hr/>" ++
        "<p>eight</p></body></html>");
    const one_line = 10;
    const want = [_]struct { []const u8, u8, bool }{
        .{ "one", 0, false },          .{ "two", 0, false },
        .{ "three", one_line, false }, .{ "four", one_line, false },
        .{ "five", one_line, false },  .{ "six", 3 * one_line, false },
        .{ "gone", 0, false },         .{ "seven", one_line, false },
        .{ "eight", one_line, true },
    };
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs) |expected, p| {
        try std.testing.expectEqualStrings(expected[0], p.text);
        try std.testing.expectEqual(expected[1], p.look.space_before);
        try std.testing.expectEqual(expected[2], p.look.rule_before);
    }
}

test "a paragraph broken by hidden text has its space once, and a table's row none" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><head><style>.n{display:none} hr{margin:0}" ++
        " .b{margin-bottom:2.4em} tr{margin:6em;padding:6em}</style></head><body><p>zero</p>" ++
        "<hr/><p class='b'>one <span class='n'>a<br/>b</span> more</p><hr/><p class='b'>two " ++
        "<span class='n'>c</p><p>three</p><table><tr><td>four</td></tr></table></body></html>");
    const one_line = 10;
    const want = [_]struct { []const u8, u8, bool }{
        .{ "zero", 0, false },          .{ "one", one_line, true },        .{ "more", 0, false },
        .{ "two", 3 * one_line, true }, .{ "three", 2 * one_line, false }, .{ "four", 0, false },
    };
    var shown: u32 = 0;
    for (paragraphs) |p| {
        if (p.hidden) continue;
        try std.testing.expectEqualStrings(want[shown][0], p.text);
        try std.testing.expectEqual(want[shown][1], p.look.space_before);
        try std.testing.expectEqual(want[shown][2], p.look.rule_before);
        shown += 1;
    }
    try std.testing.expectEqual(want.len, shown);
}

test "a chapter's file and an <h1> start a page; a title's next lines don't" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read(
        "<html><body><p>About the book.</p><h1>THE TITLE</h1><h1>By</h1><h2>Part</h2>" ++
            "<p>It is a truth.</p></body></html>",
    );
    const want = [_]struct { []const u8, bool }{
        .{ "About the book.", true }, .{ "THE TITLE", true },       .{ "By", false },
        .{ "Part", false },           .{ "It is a truth.", false },
    };
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs) |expected, p| {
        try std.testing.expectEqualStrings(expected[0], p.text);
        try std.testing.expectEqual(expected[1], p.page_start);
    }
}

/// Reads `xhtml`, one chapter's file, whose paragraphs start pages as `want` has it.
fn expect_page_starts(xhtml: []const u8, want: []const bool) !void {
    var t: TestChapter = undefined;
    try t.init(&.{test_jpeg_file});
    defer t.deinit();
    assert(want.len > 0);
    assert(xhtml.len > 0);
    const paragraphs = try t.read(xhtml);
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs) |starts, p| try std.testing.expectEqual(starts, p.page_start);
}

test "a chapter's number or label at its file's start opens it, its title with it" {
    try expect_page_starts("<html><body><p>1</p><h1>Loomings</h1><p>Call me.</p>" ++
        "</body></html>", &.{ true, false, false });
    try expect_page_starts("<html><body><p>Chapter 1</p><h1>Loomings</h1>" ++
        "<p>Call me.</p></body></html>", &.{ true, false, false });
}

test "a number and an ornament after running text start the page of the title they lead into" {
    const two_chapters = "<html><body><h1>One</h1><p>It ended.</p><p>2</p>" ++
        "<p><img src=\"x.jpg\"/></p><h1>Two</h1><p>It began.</p></body></html>";
    try expect_page_starts(two_chapters, &.{ true, false, true, false, false, false });
}

test "a title's picture, inside it, starts its page with it" {
    try expect_page_starts("<html><body><p>It ended.</p><h1><img src=\"x.jpg\"/><br/>Two</h1>" ++
        "</body></html>", &.{ true, true, false });
}

test "a title's lines in blocks inside its headings stay one title" {
    try expect_page_starts("<html><body><p>It ended.</p><h1><div>THE ROAD</div></h1>" ++
        "<h1><div>By</div></h1></body></html>", &.{ true, true, false });
}

test "a sentence ended by an ideographic full stop leads into no title" {
    try expect_page_starts("<html><body><h1>第一章</h1><p>吾輩は猫である。</p><h1>第二章</h1>" ++
        "</body></html>", &.{ true, false, true });
}

test "a note reference ending in a space at a paragraph's end stays inside it" {
    const endings = [_][]const u8{
        "<a href=\"#fn1\">\n  1\n</a></p>",
        "<a href=\"#fn1\">1 </a></p>",
        "<a href=\"#fn1\">1 </a><br/>",
    };
    for (endings) |ending| {
        var t: TestChapter = undefined;
        try t.init(&.{});
        defer t.deinit();
        const html = try std.fmt.allocPrint(t.builder.alloc, "<html><body><p>Some text, " ++
            "with a note.{s}<p id=\"fn1\">1 The note.</p></body></html>", .{ending});
        const paragraphs = try t.read(html);
        notes.mark_notes(paragraphs);
        const body = paragraphs[0];
        try std.testing.expectEqual(@as(usize, 1), body.links.len);
        try std.testing.expect(body.links[0].end <= body.text.len);
        const mark = body.text[body.links[0].start..body.links[0].end];
        try std.testing.expectEqualStrings("1", std.mem.trim(u8, mark, " "));
        try std.testing.expect(paragraphs[paragraphs.len - 1].note);
    }
}

test "bold left open ends with what it's in: a paragraph, or the chapter" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    try t.chapter("a.xhtml", "<html><body><p><b>x</p>Its <b>bold to the end</body></html>");
    try t.chapter("b.xhtml", "<html><body>Hello</body></html>");
    const paragraphs = try t.paragraphs();
    try std.testing.expectEqual(@as(usize, 3), paragraphs.len);
    try std.testing.expectEqual(@as(usize, 1), paragraphs[1].runs.len);
    try std.testing.expectEqual(true, paragraphs[1].runs[0].bold.?);
    try std.testing.expectEqual(@as(u32, 4), paragraphs[1].runs[0].start);
    try std.testing.expectEqual(@as(u32, 19), paragraphs[1].runs[0].end);
    try std.testing.expectEqualStrings("Hello", paragraphs[2].text);
    try std.testing.expectEqual(@as(usize, 0), paragraphs[2].runs.len);
}

test "an empty link goes nowhere, and doesn't stop the reader" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><body><p><a href=\"\">here</a></p></body></html>");
    try std.testing.expectEqual(@as(usize, 0), t.builder.links.made.items.len);
    try std.testing.expectEqualStrings("here", paragraphs[0].text);
}

test "an id after a chapter's last paragraph, and an empty chapter, keep their own names" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const chapters = [_][2][]const u8{
        .{ "c1.xhtml", "<html><body><p>One.</p><div id=\"late\"></div></body></html>" },
        .{ "empty.xhtml", "<html><body><div id=\"none\"></div></body></html>" },
        .{ "c2.xhtml", "<html><body><p id=\"late\">Two.</p><p>Three.</p></body></html>" },
    };
    for (chapters) |c| try t.chapter(c[0], c[1]);
    const paragraphs = &t.builder.links.paragraphs;
    const want = [_]struct { u32, []const u8, ?[]const u8 }{
        .{ 0, "c1.xhtml", null }, .{ 1, "c1.xhtml", "late" },    .{ 1, "empty.xhtml", null },
        .{ 1, "c2.xhtml", null }, .{ 1, "empty.xhtml", "none" }, .{ 1, "c2.xhtml", "late" },
    };
    for (want) |landed| {
        const paragraph, const file, const id = landed;
        try std.testing.expectEqual(paragraph, paragraphs.get(links_mod.place(file, id)).?);
    }
}

test "every link lands on the paragraph its target names, the first of an id twice" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const chapters = [_][2][]const u8{
        .{
            "text/c1.xhtml",
            "<html><body><p><a href=\"c2.xhtml#n\">across</a> " ++
                "<a href=\"#own\">here</a> <a href=\"c2.xhtml\">start</a></p>" ++
                "<p id=\"own\">Own.</p></body></html>",
        },
        .{
            "text/c2.xhtml",
            "<html><body><p>Two.</p><p id=\"n\">Note.</p><p id=\"n\">Again.</p></body></html>",
        },
    };
    for (chapters) |c| try t.chapter(c[0], c[1]);
    const paragraphs = try t.paragraphs();
    const links = paragraphs[0].links;
    try std.testing.expectEqual(@as(usize, 3), links.len);
    var targets: [3]u32 = undefined;
    for (links, &targets) |l, *target| target.* = l.target;
    std.mem.sort(u32, &targets, {}, std.sort.asc(u32));
    const own = 1;
    const second_file = 2;
    const first_note = 3;
    try std.testing.expectEqual(first_note + 2, paragraphs.len);
    try std.testing.expectEqualSlices(u32, &.{ own, second_file, first_note }, &targets);
}

test "elements are styled by what they're in, a list's item's text by its list" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html class='k'><head><style>.verse p, ul.plain > li " ++
        "{ font-style: italic } .verse p b { font-weight: normal } html.k h2 { display: none }" ++
        "</style></head><body><p>Plain.</p><div class='verse'><div><p>In <b>it</b>.</p></div>" ++
        "</div><h2>Gone</h2><ul class='plain'><li>One</li></ul><p>Out.</p>" ++
        "<style>.last > p { text-align: right }</style><div class='last'><p>End.</p></div>" ++
        "</body></html>");
    const wanted = [_]struct { []const u8, bool }{
        .{ "Plain.", false }, .{ "In it.", true }, .{ "Gone", false },
        .{ "One", true },     .{ "Out.", false },  .{ "End.", false },
    };
    try std.testing.expectEqual(wanted.len, paragraphs.len);
    for (wanted, paragraphs) |want, *p| {
        try std.testing.expectEqualStrings(want[0], p.text);
        try std.testing.expectEqual(want[1], p.look.italic);
    }
    const bold_undone = paragraphs[1].runs.len == 0;
    try std.testing.expect(bold_undone);
    try std.testing.expect(paragraphs[2].hidden);
    try std.testing.expectEqual(book.Look.Alignment.right, paragraphs[5].look.alignment);
}

test "a link left open ends with its chapter" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    try t.chapter("c1.xhtml", "<html><body><p>One <a href=\"#n\">two</p></body></html>");
    try t.chapter("c2.xhtml", "<html><body><p id=\"n\">Three<a id=\"m\"></a></p></body></html>");
    try t.chapter("c3.xhtml", "<html><body><p>Four <a href=\"c2.xhtml#n\">five");
    const paragraphs = try t.paragraphs();
    try std.testing.expectEqual(@as(usize, 3), paragraphs.len);
    try std.testing.expectEqual(@as(usize, 0), paragraphs[1].links.len);
    const links = paragraphs[2].links;
    try std.testing.expectEqual(@as(usize, 1), links.len);
    try std.testing.expectEqual(@as(u32, 1), links[0].target);
    try std.testing.expectEqualStrings("five", paragraphs[2].text[links[0].start..links[0].end]);
}

test "a '#' written as %23 in a link or a file's name is a name like any other" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const name_decoded = "C#.xhtml";
    try t.chapter(
        name_decoded,
        "<html><body><p><a href=\"C%23.xhtml#n\">one</a> <a href=\"%23n\">two</a> " ++
            "<a href=\"mailto:a@b.c?subject=Issue%231\">three</a></p>" ++
            "<p id=\"n\">Note.</p></body></html>",
    );
    const paragraphs = try t.paragraphs();
    try std.testing.expectEqual(@as(usize, 2), paragraphs.len);
    const links = paragraphs[0].links;
    try std.testing.expect(links.len >= 1);
    const note = 1;
    try std.testing.expectEqual(@as(u32, note), links[0].target);
}

test "a tag that closes itself styles and links nothing; a link a block cuts covers what's after" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const markup = "<html><body><p>An <i class=\"icon\"/>icon and <a href=\"#n\"/>more.</p>" ++
        "<p>Long <a href=\"#n1\">x</p><p>other words</a> here.</p>" ++
        "<p><a href=\"#n2\">*<br/>1</a> A paragraph.</p></body></html>";
    const paragraphs = try t.read(markup);
    try std.testing.expectEqualStrings("An icon and more.", paragraphs[0].text);
    for (paragraphs[0].runs) |r| try std.testing.expect(!(r.italic orelse false));
    try std.testing.expectEqual(@as(usize, 2), t.builder.links.made.items.len);
    for (t.builder.links.made.items) |made| {
        const l = made.link;
        const text = paragraphs[made.paragraph].text[l.start..l.end];
        const after_the_cut =
            std.mem.eql(u8, text, "other words") or std.mem.eql(u8, text, "1");
        try std.testing.expect(after_the_cut);
    }
}

test "broken EPUBs are refused, never crash" {
    var prng = std.Random.DefaultPrng.init(0x65707562);
    const random = prng.random();
    var buf: [4096]u8 = undefined;
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    for (0..1500) |round| {
        const len = @min(sample.len, buf.len);
        @memcpy(buf[0..len], sample[0..len]);
        for (0..1 + round % 8) |_| buf[random.uintLessThan(usize, len)] = random.int(u8);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        _ = parse(arena.allocator(), &scratch, buf[0..len]) catch {};
        try std.testing.expect(scratch.empty());
        _ = package_mod.info(arena.allocator(), buf[0..len], true) catch {};
    }
}

test "a chapter's broken markup, with no archive to refuse it, is read, never crashes" {
    const chapter = "<html><body><h2 id=\"c\">Ch<i>a</i>p</h2>" ++
        "<p>Some <b>bold <a href=\"#n\">1</a></b> text.<br/><img src=\"x.jpg\"/></p>" ++
        "<p id=\"n\">A note &amp; more.</p></body></html>";
    var prng = std.Random.DefaultPrng.init(0x6d61726b);
    const random = prng.random();
    for (0..1000) |round| {
        var broken = chapter.*;
        for (0..1 + round % 6) |_| broken[random.uintLessThan(usize, broken.len)] = random.int(u8);
        var t: TestChapter = undefined;
        try t.init(&.{});
        defer t.deinit();
        _ = try t.read(&broken);
    }
}

test "a book of many paragraphs leaves no outgrown list behind in its memory" {
    var region = try memory.Region.reserve("test", .bump, 64 << 20);
    defer region.release();
    var budget = memory.Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const alloc = budget.allocator();
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(std.testing.allocator);
    try html.appendSlice(std.testing.allocator, "<html><body>");
    const shelves_filled = 8;
    const count = shelves_filled * shelves.Shelves.first_shelf;
    for (0..count) |i| {
        const paragraph = "<p id=\"p{d}\"><span id=\"k.{d}.1\">Some text.</span></p>";
        try html.print(std.testing.allocator, paragraph, .{ i, i });
    }
    try html.appendSlice(std.testing.allocator, "</body></html>");
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b: Builder = .init(alloc, &test_scratch.budget, &.{}, &test_no_package, try .init(alloc));
    try b.begin("c.xhtml", 1, false);
    try b.add_chapter(html.items);
    const paragraphs = try b.made.join(alloc);
    try std.testing.expectEqual(@as(usize, count), paragraphs.len);
    const least_a_grown_list_strands = paragraphs.len * @sizeOf(book.Paragraph);
    try std.testing.expect(budget.stranded < least_a_grown_list_strands);
}

test "a spine item is read by its manifest fallbacks, a picture in the spine a page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opf = "<package><manifest>" ++
        "<item id=\"j\" href=\"moby.json\" media-type=\"application/json\" fallback=\"c\"/>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"p\" href=\"page.jpg\" media-type=\"image/jpeg\" fallback=\"c\"/>" ++
        "<item id=\"l1\" href=\"a.bin\" media-type=\"x/y\" fallback=\"l2\"/>" ++
        "<item id=\"l2\" href=\"b.bin\" media-type=\"x/y\" fallback=\"l1\"/>" ++
        "<item id=\"x\" href=\"x.jpg\" media-type=\"image/jpeg\"/>" ++
        "<item id=\"f\" href=\"star.psd\" media-type=\"image/psd\" fallback=\"x\"/>" ++
        "</manifest><spine><itemref idref=\"j\"/><itemref idref=\"p\"/>" ++
        "<itemref idref=\"l1\"/></spine></package>";
    const chapter = "<html><body><p>Fallen back to.</p><img src=\"x.jpg\"/>" ++
        "<img src=\"star.psd\"/><img src=\"unlisted.jpg\"/></body></html>";
    const jpeg = &picture.test_jpeg;
    const data = try test_epub(alloc, opf, &.{
        .{ "moby.json", "{}" },  .{ "c.xhtml", chapter },   .{ "page.jpg", jpeg },
        .{ "a.bin", "a" },       .{ "b.bin", "b" },         .{ "x.jpg", jpeg },
        .{ "star.psd", "8BPS" }, .{ "unlisted.jpg", jpeg },
    });
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const b = try parse(alloc, &scratch, data);
    try std.testing.expectEqual(@as(usize, 4), b.paragraphs.len);
    const by_fallback, const listed, const picture_by_fallback, const page = b.paragraphs[0..4].*;
    try std.testing.expectEqualStrings("Fallen back to.", by_fallback.text);
    try std.testing.expect(by_fallback.skipped_by_0_2);
    try std.testing.expect(listed.image != null);
    try std.testing.expect(picture_by_fallback.image != null);
    try std.testing.expect(page.image != null);
    try std.testing.expect(page.page_start);
    try std.testing.expectEqual(@as(u32, 2), page.section);
}

test "a data URL's picture is drawn where the manifest lists nothing" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><body><p>See:</p><img src=\"data:image/svg+xml," ++
        "%3Csvg%20width='40'%20height='30'%3E%3C/svg%3E\"/></body></html>");
    try std.testing.expectEqual(@as(usize, 2), paragraphs.len);
    try std.testing.expect(paragraphs[1].skipped_by_0_2);
    try std.testing.expectEqual(@as(u32, 40), paragraphs[1].image.?.width);
}

test "an SVG is a picture: in the spine, named by img, or written into a chapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opf = "<package><manifest>" ++
        "<item id=\"s\" href=\"art/page.svg\" media-type=\"image/svg+xml\"/>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"i\" href=\"art/icon.svg\" media-type=\"image/svg+xml\"/>" ++
        "<item id=\"j\" href=\"art/p.jpg\" media-type=\"image/jpeg\"/>" ++
        "</manifest><spine><itemref idref=\"s\"/><itemref idref=\"c\"/></spine></package>";
    const page = "<svg width='600' height='800'><image xlink:href='p.jpg'/>" ++
        "<image href='p.jpg'/><image href='gone.jpg'/></svg>";
    const chapter = "<html><body><p>Before <img src=\"art/icon.svg\"/> after.</p>" ++
        "<svg viewBox='0 0 40 20'><svg><rect/></svg><image href='art/p.jpg'/></svg>" ++
        "<p>Last.</p></body></html>";
    const jpeg = &picture.test_jpeg;
    const data = try test_epub(alloc, opf, &.{
        .{ "art/page.svg", page },
        .{ "c.xhtml", chapter },
        .{ "art/icon.svg", "<svg width='16' height='16'/>" },
        .{ "art/p.jpg", jpeg },
    });
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const b = try parse(alloc, &scratch, data);
    const p = b.paragraphs;
    try std.testing.expectEqual(@as(usize, 6), p.len);
    const page_image = p[0].image.?;
    try std.testing.expect(page_image.svg);
    try std.testing.expectEqual(@as(u32, 800), page_image.height);
    try std.testing.expectEqual(@as(usize, 1), page_image.parts.len);
    try std.testing.expectEqualStrings("p.jpg", page_image.parts[0].href);
    try std.testing.expectEqual(@as(u32, 80), page_image.parts[0].image.width);
    try std.testing.expectEqualStrings("Before", p[1].text);
    const named_by_img = p[2];
    try std.testing.expect(named_by_img.image.?.svg);
    try std.testing.expect(named_by_img.skipped_by_0_2);
    try std.testing.expectEqualStrings("after.", p[3].text);
    const written = p[4].image.?;
    try std.testing.expect(written.svg);
    try std.testing.expect(std.mem.startsWith(u8, written.data, "<svg viewBox"));
    try std.testing.expect(std.mem.endsWith(u8, written.data, "'art/p.jpg'/></svg>"));
    try std.testing.expectEqual(@as(u32, 40), written.width);
    try std.testing.expectEqual(@as(usize, 1), written.parts.len);
    try std.testing.expectEqualStrings("Last.", p[5].text);
}

test "a chapter's styles reach the SVGs written into it, one copy for all, and no file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opf = "<package><manifest>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"d\" href=\"d.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"i\" href=\"i.svg\" media-type=\"image/svg+xml\"/>" ++
        "</manifest><spine><itemref idref=\"c\"/><itemref idref=\"d\"/></spine></package>";
    const svg = "<svg width='9' height='9'><style>.own{}</style></svg>";
    const chapter = "<html><head><style>.a{fill:red}</style><style/></head><body>" ++ svg ++
        svg ++ "<img src='i.svg'/><style><![CDATA[.b{}]]></style></body></html>";
    const data = try test_epub(alloc, opf, &.{
        .{ "c.xhtml", chapter },
        .{ "d.xhtml", "<html><body>" ++ svg ++ "</body></html>" },
        .{ "i.svg", svg },
    });
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const p = (try parse(alloc, &scratch, data)).paragraphs;
    try std.testing.expectEqual(@as(usize, 4), p.len);
    const first, const second, const file, const next_chapters = p[0..4].*;
    const styles = first.image.?.styles;
    try std.testing.expectEqual(@as(usize, 2), styles.len);
    try std.testing.expectEqualStrings(".a{fill:red}", styles[0]);
    try std.testing.expectEqualStrings(".b{}", styles[1]);
    try std.testing.expectEqual(styles.ptr, second.image.?.styles.ptr);
    try std.testing.expectEqual(@as(usize, 0), file.image.?.styles.len);
    try std.testing.expectEqual(@as(usize, 0), next_chapters.image.?.styles.len);
}

/// An EPUB of `parts`, each a file's path and contents, stored, with a container naming the
/// package `opf` at the archive's root.
fn test_epub(
    alloc: std.mem.Allocator,
    opf: []const u8,
    parts: []const [2][]const u8,
) ![]const u8 {
    const container = "<container><rootfiles><rootfile full-path=\"p.opf\"/>" ++
        "</rootfiles></container>";
    assert(opf.len > 0);
    var archive: zip_write.Archive = .{};
    const head = [_][2][]const u8{ .{ "META-INF/container.xml", container }, .{ "p.opf", opf } };
    assert(head.len + parts.len <= zip.files_max);
    for ([_][]const [2][]const u8{ &head, parts }) |list| for (list) |part| {
        try archive.add(alloc, .{
            .name = part[0],
            .contents = part[1],
            .method = .store,
            .data = part[1],
            .mode = zip_write.mode_file | 0o644,
            .time = 0,
            .sizes_after = false,
        });
    };
    return archive.finish(alloc);
}

/// A package listing each of `files` as an item at its name, for a test's Builder.
fn test_package(alloc: std.mem.Allocator, files: []const zip.Entry) !Package {
    const items = try alloc.alloc(Package.Item, files.len);
    for (files, items) |f, *i| {
        i.* = .{ .id = f.name, .href = f.name, .media = "", .properties = "", .fallback = "" };
    }
    var p = Package{ .dir = "", .items = items, .spine = &.{} };
    try p.list_paths(alloc);
    assert(p.items.len == files.len);
    assert(p.by_path.count() <= files.len);
    return p;
}

/// A package listing nothing, for a test's Builder of a chapter without pictures.
const test_no_package = Package{ .dir = "", .items = &.{}, .spine = &.{} };

/// A chapter's scratch for a test's Builder, as `parse` gives it one.
const TestScratch = struct {
    region: memory.Region,
    budget: memory.Budget,

    const bytes = 1 << 20;

    fn init(t: *TestScratch) !void {
        t.region = try .reserve("test scratch", .bump, bytes);
        t.budget = .{ .name = "test scratch", .region = &t.region, .limit = t.region.bytes.len };
    }

    fn deinit(t: *TestScratch) void {
        assert(t.budget.live == 0);
        t.region.release();
    }
};

/// A builder and what it's made with, for the tests of what chapters make.
const TestChapter = struct {
    arena: std.heap.ArenaAllocator,
    scratch: TestScratch,
    package: Package,
    builder: Builder,

    /// Of a book of `files`, each listed by its manifest.
    fn init(t: *TestChapter, files: []const zip.Entry) !void {
        t.arena = .init(std.testing.allocator);
        try t.scratch.init();
        const alloc = t.arena.allocator();
        t.package = try test_package(alloc, files);
        t.builder = .init(alloc, &t.scratch.budget, files, &t.package, try .init(alloc));
    }

    fn deinit(t: *TestChapter) void {
        t.scratch.deinit();
        t.arena.deinit();
    }

    /// Reads `markup`, the next chapter's, the file at `path`.
    fn chapter(t: *TestChapter, path: []const u8, markup: []const u8) !void {
        assert(path.len > 0);
        const past_chapters = t.scratch.budget.mark();
        defer t.scratch.budget.rewind(past_chapters);
        try t.builder.begin(path, 1, false);
        try t.builder.add_chapter(markup);
    }

    /// The paragraphs the chapters read make, numbered, with their links.
    fn paragraphs(t: *TestChapter) ![]book.Paragraph {
        const made = try t.builder.made.join(t.builder.alloc);
        assert(made.len == t.builder.made.count);
        if (made.len > 0) book.number_positions(made);
        try t.builder.links.resolve(t.builder.alloc, made);
        return made;
    }

    /// The paragraphs `markup`, a book's one chapter's, makes.
    fn read(t: *TestChapter, markup: []const u8) ![]book.Paragraph {
        assert(t.builder.made.count == 0);
        try t.chapter("c.xhtml", markup);
        return t.paragraphs();
    }

    /// `p` as it's shown: its inserts, which must be in order, in its text, raised parts after
    /// "^" and lowered after "_", each run of them.
    fn shown(t: *TestChapter, p: *const book.Paragraph) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const alloc = t.builder.alloc;
        var next: u32 = 0;
        for (0..p.text.len + 1) |at| {
            while (next < p.inserts.len and p.inserts[next].at == at) : (next += 1) {
                try out.appendSlice(alloc, p.inserts[next].text);
            }
            for (p.runs) |run| {
                if (run.start == at and run.level != .base) {
                    try out.append(alloc, if (run.level == .raised) '^' else '_');
                }
            }
            if (at < p.text.len) try out.append(alloc, p.text[at]);
        }
        try std.testing.expectEqual(p.inserts.len, next);
        return out.items;
    }
};

test "a list's items are marked by its kind, its start, and their own numbers" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><body><p>Before</p><ol start=\"9\" type=\"a\">" ++
        "<li><p>i</p><p>still i</p></li><li value=\"27\">aa</li>" ++
        "<li hidden=\"\">not counted</li><li>ab<ul><li>in</li></ul></li></ol>" ++
        "<ol style=\"list-style: inside lower-greek\"><li>alpha</li></ol>" ++
        "<ul style=\"list-style-type:none\"><li>bare</li></ul>" ++
        "<ol reversed=\"\"><li>counted</li></ol>" ++
        "<ol reversed=\"\" start=\"2\"><li>two</li><li>one</li></ol><p>After</p></body></html>");
    const want = [_]struct { []const u8, u8, ?list_marker.Style, i32 }{
        .{ "Before", 0, null, 0 },      .{ "i", 1, .lower_alpha, 9 },
        .{ "still i", 1, null, 0 },     .{ "aa", 1, .lower_alpha, 27 },
        .{ "not counted", 1, null, 0 }, .{ "ab", 1, .lower_alpha, 28 },
        .{ "in", 2, .bullet, 1 },       .{ "alpha", 1, .lower_greek, 1 },
        .{ "bare", 1, null, 0 },        .{ "counted", 1, .decimal, 1 },
        .{ "two", 1, .decimal, 2 },     .{ "one", 1, .decimal, 1 },
        .{ "After", 0, null, 0 },
    };
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs) |expected, p| {
        const text, const depth, const style, const number = expected;
        try std.testing.expectEqualStrings(text, p.text);
        try std.testing.expectEqual(depth, p.list_depth);
        const marker: ?list_marker.Marker =
            if (style) |s| .{ .style = s, .number = number } else null;
        try std.testing.expectEqual(marker, p.marker);
    }
}

test "a reversed list without a start counts down from its own items, however it's written" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "<ol reversed><li>a</li><li>b</li><li>c</li></ol>", "a3 b2 c1 " },
        .{ "<ol reversed><li>a<ol reversed><li>b</li><li>c</li></ol></li><li>d<ul><li>e</li>" ++
            "</ul></li></ol><ol reversed><li>f</li></ol>", "a2 b2 c1 d1 e1 f1 " },
        .{ "<ol reversed><li>a</li><li value='9'>b</li><li>c</li></ol>", "a3 b9 c8 " },
        .{ "<ol reversed><li hidden>a</li><li style='display: none'>b</li><li>c</li><li></li>" ++
            "<li style='list-style: none'>d</li><li>e</li></ol>", "a b c4 d e1 " },
        .{ "<ol reversed></ol><ol reversed><li></li></ol><p>a</p>", "a " },
        .{ "<ol reversed><li>a<li>b<ol reversed><li>c", "a2 b1 c1 " },
        .{ "<ol reversed><li>a</ol></ol><li>b</li><ol><li>c", "a1 b c1 " },
    };
    for (cases) |case| {
        var t: TestChapter = undefined;
        try t.init(&.{});
        defer t.deinit();
        const alloc = t.builder.alloc;
        const body = try std.mem.concat(alloc, u8, &.{ "<html><body>", case[0] });
        var shown: std.ArrayList(u8) = .empty;
        for (try t.read(body)) |p| {
            try shown.appendSlice(alloc, p.text);
            if (p.marker) |marker| try shown.print(alloc, "{d}", .{marker.number});
            try shown.append(alloc, ' ');
        }
        try std.testing.expectEqualStrings(case[1], shown.items);
    }
}

test "quotations are marked beside their text, by the chapter's language, inside each other" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html lang=\"en\"><body><p>They said <q> yes, <q>no</q> " ++
        "</q>, and<q> </q> left.</p></body></html>");
    try std.testing.expectEqualStrings("They said yes, no , and left.", paragraphs[0].text);
    try std.testing.expectEqualStrings(
        "They said \u{201c}yes, \u{2018}no\u{2019}\u{201d} , and left.",
        try t.shown(&paragraphs[0]),
    );
}

test "a formula is a line of text: powers raised, fractions and fences with their signs" {
    const w3c_cnt_mathml_support = "<mrow> <mi>x</mi> <mo>=</mo> <msup> <mfenced> <mrow> " ++
        "<mi>a</mi> <mo>+</mo> <mi>b</mi> </mrow> </mfenced> <mn>2</mn> </msup> </mrow>";
    const x_negated = "<mo>-</mo> <mi>x</mi>";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ w3c_cnt_mathml_support, "x = (a + b)^2" },
        .{ "<msubsup> <mi>x</mi> <mi>i</mi> <mn>2</mn> </msubsup>", "x_i^2" },
        .{ "<mfrac> <mrow><mi>a</mi><mo>+</mo><mi>b</mi></mrow> <mn>2</mn> </mfrac>", "(a+b)/2" },
        .{ "<msqrt> <mi>x</mi> </msqrt> <mo> = </mo> <mn>3</mn>", "\u{221a}(x) = 3" },
        .{ x_negated, "-x" },
        .{ "<mi>sin</mi> <mi>x</mi> <mi>y</mi>", "sin xy" },
        .{ "<msup> <mi>H</mi> <mo>+</mo> </msup>", "H^+" },
        .{ "<mfenced open=\"[\" close=\"&gt;\" separators=\";\"><mi>a</mi><mi>b</mi>" ++
            "<mi>c</mi></mfenced>", "[a;b;c>" },
        .{ "<mfenced></mfenced><mi>x</mi><mtext> if it is </mtext><mi>y</mi>", "x if it is y" },
        .{ "<semantics><mi>x</mi><annotation>\\TeX x</annotation></semantics>", "x" },
        .{ "<mfrac><semantics><mi>a</mi><annotation>a b</annotation></semantics>" ++
            "<mi>b</mi></mfrac>", "(a)/b" },
        .{ "<mi>x</mi> <mtext> if </mtext> <mi>y</mi>", "x if y" },
        .{ "<mtable><mtr><mtd><mn>1</mn></mtd> <mtd><mn>0</mn></mtd></mtr></mtable>", "1 0" },
    };
    for (cases) |case| {
        var t: TestChapter = undefined;
        try t.init(&.{});
        defer t.deinit();
        const markup = try std.mem.concat(t.builder.alloc, u8, &.{
            "<html><body><p>Let <math>\n",                 case[0],
            "\n</math> be.</p><p>After</p></body></html>",
        });
        const paragraphs = try t.read(markup);
        try std.testing.expectEqual(@as(usize, 2), paragraphs.len);
        const want = try std.mem.concat(t.builder.alloc, u8, &.{ "Let ", case[1], " be." });
        try std.testing.expectEqualStrings(want, try t.shown(&paragraphs[0]));
        try std.testing.expectEqualStrings("After", try t.shown(&paragraphs[1]));
    }
}

test "hidden text is out of what's shown, and every place after it where it was" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><body><h1>One</h1><p>Seen <b><i hidden=\"\">not</i> " ++
        "bold</b> H<sub>2</sub>O.</p><nav hidden=\"\"><p>Landmark</p><p>Two</p></nav>" ++
        "<div style=\"color:red; display: none\">Gone<div>too</div>and this</div>" ++
        "<p><span style=\"display:none\">All</span> </p><p>End<br hidden=\"\"/>line</p>" ++
        "</body></html>");
    const written_out = "Seen not bold H2O.";
    try std.testing.expectEqualStrings("Seen bold H2O.", paragraphs[1].text);
    try std.testing.expectEqualStrings("Seen bold H_2O.", try t.shown(&paragraphs[1]));
    const bold_written_at: u32 = @intCast(std.mem.indexOf(u8, written_out, "bold").?);
    const bold_at: u32 = "Seen ".len;
    try std.testing.expectEqual(bold_at, paragraphs[1].byte_at(bold_written_at));
    try std.testing.expectEqual(bold_written_at, paragraphs[1].characters_before(bold_at));
    const bold = paragraphs[1].runs[0];
    try std.testing.expectEqualStrings("bold", paragraphs[1].text[bold.start..bold.end]);
    const want = [_]struct { []const u8, bool }{
        .{ "Landmark", true }, .{ "Two", true }, .{ "Gone", true }, .{ "too", true },
        .{ "and this", true }, .{ "All", true }, .{ "End", false }, .{ "line", false },
    };
    try std.testing.expectEqual(want.len, paragraphs.len - 2);
    var position = 1 + "One".len + 1 + written_out.len + 1;
    for (want, paragraphs[2..]) |expected, p| {
        try std.testing.expectEqualStrings(expected[0], p.text);
        try std.testing.expectEqual(expected[1], !p.flows());
        try std.testing.expectEqual(@as(?u32, @intCast(position)), p.position);
        position += p.text.len + 1;
    }
}

test "what's hidden takes no space, mark or number with it, and no more than its block" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><body><p>one<span hidden=\"\"> gone </span> two</p>" ++
        "<p><q><b hidden=\"\">12</b>Hello</q> <q><i hidden=\"\"><q>x</q></i></q>there</p>" ++
        "<p>A <span hidden=\"\">x</p><p>Next <span>one</span></p>" ++
        "<ol><li><p hidden=\"\"><q>h</q></p><p>shown</p></li><li>two</li>" ++
        "<li><ul hidden=\"\"><li>a<br></br>b</li></ul>three</li></ol></body></html>");
    const want = [_][]const u8{
        "one two",           "\u{201c}Hello\u{201d} there",
        "A",                 "Next one",
        "\u{201c}h\u{201d}", "shown",
        "two",               "a",
        "b",                 "three",
    };
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs) |expected, *p| {
        try std.testing.expectEqualStrings(expected, try t.shown(p));
    }
    try std.testing.expect(paragraphs[4].hidden);
    try std.testing.expectEqual(@as(?list_marker.Marker, null), paragraphs[4].marker);
    try std.testing.expectEqual(@as(i32, 1), paragraphs[5].marker.?.number);
    try std.testing.expectEqual(@as(i32, 2), paragraphs[6].marker.?.number);
    for (paragraphs[7..9]) |*p| try std.testing.expect(p.hidden);
    try std.testing.expectEqual(@as(i32, 3), paragraphs[9].marker.?.number);
}

test "hidden parts of a formula side by side, one starting with a space, leave the rest" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><body><p>q<math><mi hidden=\"\">a</mi>" ++
        "<mi hidden=\"\"> b</mi></math> z</p></body></html>");
    try std.testing.expectEqualStrings("q z", paragraphs[0].text);
}

test "a spine item that names no file is passed over" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opf = "<package><manifest>" ++
        "<item id=\"e\" href=\"\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "</manifest><spine><itemref idref=\"e\"/><itemref idref=\"c\"/></spine></package>";
    const data = try test_epub(alloc, opf, &.{
        .{ "c.xhtml", "<html><body><p>Read.</p></body></html>" },
    });
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const b = try parse(alloc, &scratch, data);
    try std.testing.expectEqual(@as(usize, 1), b.paragraphs.len);
    try std.testing.expectEqualStrings("Read.", b.paragraphs[0].text);
}

test "a chapter missing from the archive is passed over, its fallback not read for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opf = "<package><manifest>" ++
        "<item id=\"m\" href=\"gone.xhtml\" media-type=\"application/xhtml+xml\" " ++
        "fallback=\"f\"/>" ++
        "<item id=\"f\" href=\"f.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "</manifest><spine><itemref idref=\"m\"/><itemref idref=\"c\"/></spine></package>";
    const data = try test_epub(alloc, opf, &.{
        .{ "f.xhtml", "<html><body><p>Fallback.</p></body></html>" },
        .{ "c.xhtml", "<html><body><p>Read.</p></body></html>" },
    });
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const b = try parse(alloc, &scratch, data);
    try std.testing.expectEqual(@as(usize, 1), b.paragraphs.len);
    try std.testing.expectEqualStrings("Read.", b.paragraphs[0].text);
    try std.testing.expectEqual(@as(u32, 2), b.paragraphs[0].section);
}

test "a picture the book hides is kept but not shown, and hides nothing after it" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"9\" height=\"9\"";
    const paragraphs = try t.read("<html><body><p>One" ++ svg ++ " style=\"display:none\">" ++
        "<svg/></svg>two<img hidden=\"\">three</p>" ++ svg ++ "></svg></body></html>");
    try std.testing.expectEqual(@as(usize, 4), paragraphs.len);
    try std.testing.expect(paragraphs[1].image != null);
    try std.testing.expect(!paragraphs[1].flows());
    try std.testing.expectEqualStrings("twothree", paragraphs[2].text);
    try std.testing.expect(paragraphs[2].flows());
    try std.testing.expect(paragraphs[3].flows());
}

test "tags opened and closed in any order make the ranges the layout asserts" {
    const parts = [_][]const u8{
        "<p>",      "</p>",            "<b>",             "</b>",              "<sup>",
        "</sup>",   "<sub>",           "</sub>",          "<q>",               "</q>",
        "<ol>",     "</ol>",           "<li>",            "</li>",             "<ul>",
        "</ul>",    "<math>",          "</math>",         "<msup>",            "</msup>",
        "<mfrac>",  "</mfrac>",        "<mfenced>",       "</mfenced>",        "<mo>",
        "</mo>",    "<mi>",            "</mi>",           "<mrow/>",           "<msqrt>",
        "</msqrt>", "<i hidden=\"\">", "</i>",            "<div hidden=\"\">", "</div>",
        "<br/>",    " ",               "a",               "bc d",              "+",
        "=",        "\u{e9} ",         "<a href=\"#x\">", "</a>",              "<pre>",
        "</pre>",   "\n",              "<h1>",
    };
    var prng = std.Random.DefaultPrng.init(0x7365656e);
    const random = prng.random();
    for (0..3000) |_| {
        var t: TestChapter = undefined;
        try t.init(&.{});
        defer t.deinit();
        const alloc = t.builder.alloc;
        var markup: std.ArrayList(u8) = .empty;
        try markup.appendSlice(alloc, "<html><body>");
        for (0..random.intRangeAtMost(u32, 1, 60)) |_| {
            try markup.appendSlice(alloc, parts[random.uintLessThan(usize, parts.len)]);
        }
        for (try t.read(markup.items)) |*p| {
            try std.testing.expect(p.text.len > 0);
            try std.testing.expect(std.unicode.utf8ValidateSlice(p.text));
            for (p.runs) |run| {
                try std.testing.expect(run.start < run.end);
                try std.testing.expect(run.end <= p.text.len);
            }
            const length: u32 = @intCast(p.text.len);
            for (p.cuts) |cut| {
                try std.testing.expect(cut.at <= length);
                try std.testing.expectEqual(cut.at, p.byte_at(p.characters_before(cut.at)));
            }
            try std.testing.expectEqual(length, p.byte_at(p.characters_before(length)));
            for (p.inserts) |shown| switch (shown.side) {
                .before => try std.testing.expect(p.text[shown.at] != ' '),
                .after => try std.testing.expect(p.text[shown.at - 1] != ' '),
            };
            _ = try t.shown(p);
        }
    }
}

test "a chapter is styled by the sheets it links and holds, each part for as long as it lasts" {
    const sheet = ".i{font-style:italic}.sc{font-variant:small-caps}.gone{display:none}" ++
        ".letter{margin:0 2em;font-size:80%}h2{font-weight:normal}.c{text-align:center}";
    var t: TestChapter = undefined;
    try t.init(&.{.{ .name = "a.css", .method = .store, .data = sheet, .size = sheet.len }});
    defer t.deinit();
    const paragraphs = try t.read("<html><head><link rel=\"stylesheet\" href=\"a.css\"/>" ++
        "<link rel=\"stylesheet\" href=\"none.css\"/><style>.b{font-weight:bold}</style></head>" ++
        "<body class=\"letter\"><h2>Plain <b>bold</b></h2>" ++
        "<p class=\"c b\">A<span class=\"i\">b<i style=\"font-style:normal\">c</i></span></p>" ++
        "<div class=\"letter\"><p>In <span class=\"sc\">caps</span></p><br/>still</div>" ++
        "<p>x<span class=\"gone\">y</span>z</p><p>left open<p class=\"i\">and shut</p>" ++
        "<p><span class=\"letter\">All small</span></p></body></html>");
    try std.testing.expectEqual(@as(u64, 8), paragraphs.len);
    const heading, const styled, const letter, const still, const cut = paragraphs[0..5].*;
    try std.testing.expect(!heading.look.bold);
    try std.testing.expectEqual(true, heading.runs[0].bold.?);
    const page_inset: u16 = 0;
    try std.testing.expectEqual(page_inset, heading.look.left);
    try std.testing.expect(styled.look.bold);
    try std.testing.expectEqual(book.Look.Alignment.center, styled.look.alignment);
    try std.testing.expectEqual(@as(u64, 1), styled.runs.len);
    try std.testing.expectEqual(true, styled.runs[0].italic.?);
    try std.testing.expectEqual(@as(u32, 2), styled.runs[0].end);
    try std.testing.expectEqual(true, letter.runs[0].small_caps.?);
    const two_of_its_ems: u16 = 16;
    for ([_]book.Paragraph{ letter, still }) |p| {
        try std.testing.expectEqual(two_of_its_ems, p.look.left);
        try std.testing.expectEqual(two_of_its_ems, p.look.right);
        try std.testing.expectEqual(book.normal_size - 1, p.look.size);
    }
    try std.testing.expectEqualStrings("xz", cut.text);
    try std.testing.expect(!paragraphs[5].look.italic);
    try std.testing.expect(paragraphs[6].look.italic);
    try std.testing.expectEqual(book.normal_size - 1, paragraphs[7].look.size);
}

test "a page starts where the book has one, once for elements that meet, and not for hidden ones" {
    try expect_page_starts("<html><head><style>.b{page-break-before:always}" ++
        ".a{break-after:page}.n{display:none}</style></head><body><p>One.</p>" ++
        "<div class=\"b\"><p class=\"b\">Two.</p><p>Three.</p></div>" ++
        "<div class=\"a\"><p class=\"a\">Four.</p></div><p>Five.</p><hr class=\"a\"/>" ++
        "<p>Six.</p><p class=\"n b\">Gone.</p><p>Seven.</p></body></html>", &.{
        true, true, false, false, true, true, false, false,
    });
}

test "text is underlined, struck or in capitals by its tag or style, and by what it's in" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><head><style>.u{text-decoration:underline dotted}" ++
        ".none{text-decoration:none}h2,.up{text-transform:uppercase}" ++
        ".own{text-transform:none}</style></head><body><h2>Title <b class=\"own\">as is</b></h2>" ++
        "<p><u>a</u><del>b</del><span class=\"u\">c<s class=\"none\">d</s><s>f</s></span>" ++
        "<i class=\"up\">e</i></p></body></html>");
    const heading, const marked = paragraphs[0..2].*;
    try std.testing.expectEqual(book.Case.upper, heading.look.case);
    try std.testing.expectEqual(book.Case.own, heading.runs[0].case.?);
    try std.testing.expectEqualStrings("Title as is", heading.text);
    const under: book.Lines = .{ .under = true };
    const through: book.Lines = .{ .through = true };
    const want = [_]?book.Lines{ under, through, under, under.with(through), null };
    try std.testing.expectEqual(want.len, marked.runs.len);
    for (want, marked.runs) |lines, run| try std.testing.expectEqual(lines, run.lines);
    try std.testing.expectEqual(book.Case.upper, marked.runs[want.len - 1].case.?);
}

test "what's floated right is kept apart from the words by it, whose places stay" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><head><style>.n{float:right}</style></head><body>" ++
        "<p><span class=\"n\">5</span>Of arms</p><p>I sing<span class=\"n\">10</span></p>" ++
        "</body></html>");
    const first, const last = paragraphs[0..2].*;
    try std.testing.expectEqualStrings("5Of arms", first.text);
    try std.testing.expectEqualStrings("I sing10", last.text);
    try std.testing.expectEqual(@as(u32, 1), first.inserts[0].at);
    try std.testing.expectEqual(@as(u32, 6), last.inserts[0].at);
}

test "what's floated right has room only where words would touch it, and keeps a quotation whole" {
    const room = "\u{00a0}\u{00a0}";
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "wo<span class=\"n\"></span>rd", &.{room} },
        .{ "a<span class=\"n\"><span class=\"n\">5</span></span>b", &.{ room, room } },
        .{ "a <span class=\"n\">5</span> b", &.{} },
        .{ "<span class=\"n\"><img src=\"x.jpg\"/></span>Text", &.{} },
        .{
            "<q>Left<span class=\"n\">30</span></q>she",
            &.{ "\u{201c}", room, "\u{201d}", room },
        },
    };
    for (cases) |case| {
        var t: TestChapter = undefined;
        try t.init(&.{test_jpeg_file});
        defer t.deinit();
        const markup = try std.mem.concat(t.arena.allocator(), u8, &.{
            "<html><head><style>.n{float:right}</style></head><body><p>",
            case[0],
            "</p></body></html>",
        });
        const paragraphs = try t.read(markup);
        const inserts = paragraphs[paragraphs.len - 1].inserts;
        try std.testing.expectEqual(case[1].len, inserts.len);
        for (case[1], inserts) |want, insert| {
            try std.testing.expectEqualStrings(want, insert.text);
        }
    }
}

test "a block left open in text that runs on starts no page, and a title's own break starts one" {
    const style = "<html><head><style>.a{page-break-after:always}.b{page-break-before:always}" ++
        "</style></head><body>";
    try expect_page_starts(style ++ "<center><p class=\"a\">one</center> on<p>two</p>" ++
        "</body></html>", &.{ true, false });
    try expect_page_starts(style ++ "<p>It ended.</p><p>2</p><h1 class=\"b\">Two</h1>" ++
        "<p>x.</p></body></html>", &.{ true, false, true, false });
}

test "an unclosed paragraph's hiding ends at the next one, and a heading at 1em is still one" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><head><style>.g{display:none} h2{font-size:1em}" ++
        "</style></head><body><div><p class=\"g\">gone<p>shown</p></div><h2>Title</h2>" ++
        "</body></html>");
    try std.testing.expectEqual(@as(usize, 3), paragraphs.len);
    try std.testing.expect(paragraphs[0].hidden);
    try std.testing.expect(!paragraphs[1].hidden);
    try std.testing.expect(!paragraphs[1].look.heading);
    try std.testing.expectEqual(book.normal_size, paragraphs[2].look.size);
    try std.testing.expect(paragraphs[2].look.heading);
}

/// The tables a chapter of `body` makes: of each its columns and header rows, then its rows,
/// every cell's first column, how many it's over, and its text, paragraphs parted by "/".
fn test_tables(t: *TestChapter, body: []const u8) ![]const u8 {
    assert(body.len > 0);
    const alloc = t.arena.allocator();
    const markup = try std.fmt.allocPrint(alloc, "<html><body>{s}</body></html>", .{body});
    const paragraphs = try t.read(markup);
    notes.mark_notes(paragraphs);
    var out: std.ArrayList(u8) = .empty;
    for (try t.builder.tables.finish(paragraphs)) |*table| {
        try out.print(alloc, "{d}:{d}", .{ table.columns, table.header_rows });
        for (table.rows) |*row| {
            try out.append(alloc, '|');
            for (row.cells, 0..) |*cell, index| {
                const until = row.cell_end(@intCast(index));
                try out.print(alloc, " {d}+{d}=", .{ cell.column, cell.span });
                for (cell.from.para..until.para + 1) |para| {
                    if (para == until.para and until.byte == 0) break;
                    const text = paragraphs[para].text;
                    const start = if (para == cell.from.para) cell.from.byte else 0;
                    const end = if (para == until.para) until.byte else text.len;
                    if (para > cell.from.para) try out.append(alloc, '/');
                    try out.appendSlice(alloc, std.mem.trim(u8, text[start..end], " \n"));
                }
            }
        }
        try out.append(alloc, ';');
    }
    assert(out.items.len == 0 or out.items[out.items.len - 1] == ';');
    return out.items;
}

test "a table's cells stand in the columns its markup gives them" {
    const cases = [_]struct { body: []const u8, tables: []const u8 }{
        .{
            .body = "<table><thead><tr><td>A</td><td>B</td></tr></thead><tbody><tr><td>1</td>" ++
                "<td>2 <b>two</b></td></tr></tbody></table>",
            .tables = "2:1| 0+1=A 1+1=B| 0+1=1 1+1=2 two;",
        },
        .{
            .body = "<table><tr><th>A<th>B<tr><td>1<td>2<tr><th>C</th><td>3</table>",
            .tables = "2:1| 0+1=A 1+1=B| 0+1=1 1+1=2| 0+1=C 1+1=3;",
        },
        .{
            .body = "<table><tr><td rowspan='2'>a</td><td colspan='2'>b</td></tr>" ++
                "<tr><td>c</td><td>d</td></tr><tr><td colspan='9999'>e</td></tr></table>",
            .tables = "3:0| 0+1=a 1+2=b| 1+1=c 2+1=d| 0+3=e;",
        },
        .{
            .body = "<table><tr><td>a</td><td hidden=''>gone</td><td/><td>b</td></tr>" ++
                "<tr hidden=''><td>x</td><td>y</td></tr></table>",
            .tables = "2:0| 0+1=a 1+1=b;",
        },
        .{
            .body = "<table><tr><td><p>a</p><p>b</p></td><td><table><tr><td>in</td>" ++
                "<td>ner</td></tr></table></td></tr></table>",
            .tables = "2:0| 0+1=a/b 1+1=inner;",
        },
        .{
            .body = "<table><caption>Above</caption>stray<tr>lead<td>a</td> mid <td>b</td>" ++
                "</tr><td>alone</td></table><p>after</p>",
            .tables = "2:0| 0+1=leada mid 1+1=b;",
        },
        .{
            .body = "<table><thead><tr><th rowspan='3'>a</th><th>b</th></tr></thead>" ++
                "<tr><td>1</td><td rowspan='0'>2</td></tr><tr><td>3</td></tr>" ++
                "<tfoot><tr><td>4</td><td>5</td></tr></tfoot></table>",
            .tables = "2:1| 0+1=a 1+1=b| 0+1=1 1+1=2| 0+1=3| 0+1=4 1+1=5;",
        },
        .{
            .body = "<table><tr><td colspan='2abc'>a</td><td>b</td></tr>" ++
                "<tr><td colspan='-2'>c</td><td rowspan='99999999999'>d</td><td>e</td></tr>" ++
                "<tr><td>f</td><td>g</td></tr></table>",
            .tables = "3:0| 0+2=a 2+1=b| 0+1=c 1+1=d 2+1=e| 0+1=f 2+1=g;",
        },
        .{
            .body = "<p>x<a href='#n'>1</a></p><table><tr><td>a</td><td>b</td></tr>" ++
                "<tr id='n'><td>1.</td><td>what a note says</td></tr></table>",
            .tables = "2:0| 0+1=a 1+1=b;",
        },
        .{
            .body = "<p>x<a href='#n'>1</a></p><table>" ++
                "<tr id='n'><td>1.</td><td>what a note says</td></tr></table>",
            .tables = "",
        },
        .{ .body = "<table><tr><td>a</td></tr><tr><td>b</td></tr></table>", .tables = "" },
        .{ .body = "<table><tr><td>a</td><td><svg width='9' height='9'/></td></tr>", .tables = "" },
        .{ .body = "<table hidden=''><tr><td>a</td><td>b</td></tr></table>", .tables = "" },
        .{ .body = "<table><tr><td>a</td><td>b</td>", .tables = "2:0| 0+1=a 1+1=b;" },
    };
    for (cases) |case| {
        var t: TestChapter = undefined;
        try t.init(&.{});
        defer t.deinit();
        try std.testing.expectEqualStrings(case.tables, try test_tables(&t, case.body));
    }
}

test "a cell or row left open ends with its style at the next, in its own table" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read("<html><body><table><tr><th>A<th>B<table><tr><td>in</table>" ++
        "<tr><td>1<td>2</table><p>After</p></body></html>");
    var bold: std.ArrayList(u8) = .empty;
    for (paragraphs) |*p| {
        for (p.runs) |run| {
            if (!(run.bold orelse p.look.bold)) continue;
            const own = std.mem.trim(u8, p.text[run.start..run.end], " ");
            try bold.appendSlice(t.builder.alloc, own);
        }
        if (p.runs.len == 0 and p.look.bold) try bold.appendSlice(t.builder.alloc, p.text);
    }
    try std.testing.expectEqualStrings("ABin", bold.items);
    try std.testing.expectEqualStrings("After", paragraphs[paragraphs.len - 1].text);
}

test "a caption left open ends with its style at whatever part of its table is next" {
    const nexts = [_][]const u8{ "", "<thead>", "<tbody>", "<tfoot>", "<col/>", "<colgroup>" };
    for (nexts) |next| {
        for ([_][]const u8{ "", "</caption>" }) |closing| {
            var t: TestChapter = undefined;
            try t.init(&.{});
            defer t.deinit();
            const markup = try std.fmt.allocPrint(t.arena.allocator(), "<html><body>" ++
                "<table><caption hidden=''>Cap{s}{s}<tr><td>a</td><td>b</td></tr></table>" ++
                "</body></html>", .{ closing, next });
            const paragraphs = try t.read(markup);
            try std.testing.expectEqual(@as(u32, 2), @as(u32, @intCast(paragraphs.len)));
            try std.testing.expectEqualStrings("Cap", paragraphs[0].text);
            try std.testing.expect(paragraphs[0].hidden);
            try std.testing.expect(!paragraphs[1].hidden);
        }
    }
}

test "cells with nothing in them take no memory, however many a table has" {
    const rows_count = 100_000;
    const row = "<tr><td></td><td> </td><td/></tr>";
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    try body.appendSlice(std.testing.allocator, "<table>");
    for (0..rows_count) |_| try body.appendSlice(std.testing.allocator, row);
    try body.appendSlice(std.testing.allocator, "<tr><td>a</td><td>b</td></tr></table>");
    const made = try test_tables(&t, body.items);
    try std.testing.expectEqualStrings("2:0| 0+1=a 1+1=b;", made);
    try std.testing.expect(t.scratch.region.end_peak < memory.unit_bytes);
}

test "a table's tags in any order make tables that hold, and change no text" {
    const parts = [_][]const u8{
        "<table>",            "</table>",    "<tr>",        "</tr>",             "<td>",
        "</td>",              "<th>",        "</th>",       "<td rowspan='3'>",  "<td colspan='2'>",
        "<td/>",              "<thead>",     "<tbody>",     "<tr hidden=''>",    "<td hidden=''>",
        "<p>",                "</p>",        "<br/>",       " ",                 "word",
        "\u{e9} a",           "<li>",        "</li>",       "<td colspan='40'>", "<td rowspan='0'>",
        "<i hidden=''>",      "</i>",        "<q>",         "</q>",              "\u{a0}",
        "\u{200b}",           "\u{ad}",      "</thead>",    "<th rowspan='9'>",  "<tfoot>",
        "<a href='#n'>1</a>", "<tr id='n'>", "<td id='n'>", "<p id='n'>",        "<hr/>",
    };
    var prng = std.Random.DefaultPrng.init(0x7461626c);
    const random = prng.random();
    var made: u32 = 0;
    for (0..3000) |_| {
        var t: TestChapter = undefined;
        try t.init(&.{});
        defer t.deinit();
        const alloc = t.arena.allocator();
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(alloc, "<table><tr><td>a<td>b");
        for (0..random.uintLessThan(u32, 60)) |_| {
            try body.appendSlice(alloc, parts[random.uintLessThan(usize, parts.len)]);
        }
        const tables = try test_tables(&t, body.items);
        made += @intCast(std.mem.countScalar(u8, tables, ';'));
    }
    try std.testing.expect(made > 0);
}
