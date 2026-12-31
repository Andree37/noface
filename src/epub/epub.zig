//! EPUB books, read into the same model.Book as Kindle books: paragraphs with their
//! look, bold and italic runs, pictures, links between them, and the contents.
//! Only what a reader needs from the markup is kept: headings, emphasis, lists,
//! quotations and formulas, by their tags (tags.zig) and the book's style sheets
//! (styles.zig). An SVG is a picture, whether it's a file the markup or the spine names
//! or written into a chapter's markup (inline_svg.zig).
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
const tags = @import("tags.zig");
const zip_write = @import("zip_write.zig");
const memory = @import("../base/memory.zig");

const Package = package_mod.Package;
const Said = styles_mod.Said;

/// A chapter's markup, read in `scratch`. One too large for it is read into the book's
/// own memory instead, as every chapter once was, so no book that opened stops opening.
fn read_chapter(
    alloc: std.mem.Allocator,
    scratch: *memory.Budget,
    files: []const zip.Entry,
    path: []const u8,
) ![]const u8 {
    assert(scratch.region.?.kind == .bump);
    assert(files.len <= std.math.maxInt(u16)); // An archive's count of files is 16 bits
    return zip.read_named(scratch.allocator(), files, path) catch |err| switch (err) {
        error.OutOfMemory => zip.read_named(alloc, files, path),
        else => err,
    };
}

/// A chapter being read, and what's open where its markup has got to: all of it ends with
/// the chapter, whatever its markup leaves open.
const Chapter = struct {
    file: []const u8 = "", // Its path in the archive
    section: u32 = 0,
    /// It's one 0.2.0 couldn't find, so its paragraphs weren't in its numbering
    /// (`Paragraph.skipped_by_0_2`).
    skipped_by_0_2: bool = false,
    language: []const u8 = "", // As its `<html>` or `<body>` says
    in_body: bool = false,
    skipping: ?[]const u8 = null, // Inside <head>, <style> or <script>: no text
    elements: elements_mod.Elements = .{}, // Those open in its body
    raised: u32 = 0, // How many tags raising text, and in a formula, its parts
    lowered: u32 = 0,
    heading_depth: u32 = 0, // Headings (<h1> to <h6>), the blocks inside them theirs
    preformatted: u32 = 0, // `<pre>`s: their text keeps its lines and indents
    quotations: u32 = 0, // `<q>`s
    formula: math.Math = .{},
    /// The element whose contents the book hides: its name, how many of that name are
    /// open from it on, and the blocks open inside it.
    hidden: ?struct { name: []const u8, open: u32, blocks: u32 } = null,
    link_target: ?[]const u8 = null, // What the link open goes to, as it's written
    lists: lists.Lists = .{},
    /// The marker for the first paragraph shown of the item just opened, and how many
    /// lists deep the item is.
    marker: ?struct { marker: list_marker.Marker, depth: u32 } = null,

    /// Its file's folder, which the paths in it are from.
    fn dir(c: *const Chapter) []const u8 {
        return std.fs.path.dirnamePosix(c.file) orelse "";
    }

    /// Where text stands now. A power inside an index, which one step can't show, is
    /// raised, as the power it is.
    fn level(c: *const Chapter) book.Level {
        if (c.raised > 0) return .raised;
        return if (c.lowered > 0) .lowered else .base;
    }

    /// How the text being read is set otherwise than its block.
    fn setting(c: *const Chapter) draft_mod.Setting {
        const now = c.elements.style();
        assert(now.rem > 0);
        const block = &c.elements.block_style;
        if (c.elements.count == 0) assert(now == block);
        return .{
            .bold = if (now.bold != block.bold) now.bold else null,
            .italic = if (now.italic != block.italic) now.italic else null,
            .small_caps = if (now.small_caps != block.small_caps) now.small_caps else null,
            .level = c.level(),
        };
    }

    /// The marker of the list item just opened, for its first paragraph alone.
    fn take_marker(c: *Chapter) ?list_marker.Marker {
        const waiting = c.marker orelse return null;
        assert(waiting.depth > 0);
        assert(waiting.depth <= c.lists.depth); // Its list is open
        c.marker = null;
        return waiting.marker;
    }

    /// Goes into the list `tag` opens, or marks the item it does. A hidden item isn't
    /// counted, having no place in the list (CSS Lists 3, 4.4), and leaves the marker of
    /// the one it's in for what's shown after it.
    fn start_list(c: *Chapter, tag: *const xml.Tag) void {
        assert(!tag.self_closing);
        if (lists.is_list(tag.name)) return c.lists.open(tag);
        if (!std.mem.eql(u8, tag.name, "li")) return;
        if (c.hidden != null) return;
        c.marker = null;
        const marker = c.lists.item(tag, c.elements.style().marks) orelse return;
        c.marker = .{ .marker = marker, .depth = c.lists.depth };
        assert(c.lists.depth > 0);
    }

    /// Comes out of the list `name` closes, or of an item: one with no text marks none.
    fn end_list(c: *Chapter, name: []const u8) void {
        assert(tags.is_block(name));
        const depth = c.lists.depth; // Of the item `name` closes, or of the list's
        const list = lists.is_list(name);
        if (list) c.lists.close();
        if (!list and !std.mem.eql(u8, name, "li")) return;
        const waiting = c.marker orelse return;
        if (waiting.depth >= depth) c.marker = null;
        assert(c.lists.depth <= depth);
    }

    /// Whether `tag` opens an SVG written into the body's text, whose markup is a picture.
    fn opens_svg(c: *const Chapter, tag: *const xml.Tag) bool {
        if (c.skipping != null) assert(c.in_body); // Nothing before it is read
        if (!c.in_body or c.skipping != null) return false;
        // One that closes itself holds nothing to draw
        return !tag.self_closing and std.mem.eql(u8, tag.name, "svg");
    }
};

/// Builds a book's paragraphs, a chapter at a time.
const Builder = struct {
    alloc: std.mem.Allocator, // The book's memory
    /// The chapter's scratch, where its markup was read: a link's path is worked out there
    /// and given back as soon as it's a place, so none pile up.
    scratch: *memory.Budget,
    files: []const zip.Entry,
    pictures: pictures_mod.Pictures,
    styles: styles_mod.Styles,
    draft: draft_mod.Draft, // The paragraph being read
    chapter: Chapter = .{},

    made: shelves.Shelves = .{},
    links: links_mod.Links = .{},
    usual: styles_mod.Usual = .{},
    starts: book.PageStarts = .{}, // Which paragraphs start a page

    /// None yet. What `styles` holds outlives the builder; `package`'s paths are listed.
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
        };
    }

    /// Begins the spine's `section`th file, at `file`, which starts a page and is a place
    /// links go to: the first paragraph after it, the next file's when it has none.
    fn begin(b: *Builder, file: []const u8, section: u32, skipped_by_0_2: bool) !void {
        assert(b.draft.is_empty()); // The chapter before ended its last paragraph
        assert(section > 0);
        b.chapter = .{ .file = file, .section = section, .skipped_by_0_2 = skipped_by_0_2 };
        b.starts.section();
        try b.links.note(b.alloc, links_mod.place(file, null));
    }

    /// A spine item that is a picture, begun: a chapter of its one page, holding it (EPUB
    /// 3.3 Reading Systems, 5.4 Manifest: a core media type used in the spine).
    fn add_picture_chapter(b: *Builder, image: book.Image) !void {
        assert(image.width > 0);
        // 0.2.0 read only XHTML in the spine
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
        // Bounded: each token moves on through the markup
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
        // One left open runs to the chapter's end, as a forgiving reader takes it
        if (svg) |open| try b.add_inline_svg(xhtml, open.start, t.position);
        try b.end_chapter();
    }

    /// The chapter's markup has ended: its last paragraph does, and what's left open in it.
    fn end_chapter(b: *Builder) !void {
        // A run keeps its style to the end, and nothing of it, not even where it began,
        // reaches the next chapter
        try b.draft.set(.{});
        try b.end_link();
        try b.flush();
        if (b.chapter.hidden != null) try b.draft.show();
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
    }

    /// Ends the paragraph being read, made if it has any text.
    fn flush(b: *Builder) !void {
        if (try b.draft.settle()) |*settled| try b.add_paragraph(settled);
        b.draft.clear();
        assert(b.draft.is_empty());
    }

    fn add_paragraph(b: *Builder, settled: *const draft_mod.Settled) !void {
        assert(settled.text.len > 0);
        const c = &b.chapter;
        const in_heading = c.heading_depth > 0;
        // Its size is its block's, or its words' own where all of them share one
        const block = &c.elements.block_style;
        var look = block.look(settled.size orelse block.rem);
        look.heading = in_heading;
        const shown = !settled.hidden;
        if (shown and !in_heading) b.usual.count(&look, @intCast(settled.text.len));
        const index = try b.made.append(b.alloc, .{
            .text = try b.alloc.dupe(u8, settled.text),
            .look = look,
            .runs = try b.alloc.dupe(book.Run, settled.runs),
            .inserts = settled.inserts,
            // An item's marker waits for the first of it that's shown
            .marker = if (shown) c.take_marker() else null,
            .list_depth = @intCast(@min(c.lists.depth, std.math.maxInt(u8))),
            .cuts = settled.cuts,
            .hidden = settled.hidden,
            .section = c.section,
            // Hidden text starts no page: what's shown after it does
            .page_start = shown and b.starts.take(b.made.count, settled.text, in_heading),
            .skipped_by_0_2 = c.skipped_by_0_2,
        });
        try b.links.add(b.alloc, index, settled.links);
        assert(b.made.count == index + 1);
    }

    /// A paragraph holding `image` alone; `skipped_by_0_2` when 0.2.0 didn't draw it.
    fn add_image(b: *Builder, image: book.Image, skipped_by_0_2: bool) !void {
        assert(image.width > 0);
        try b.flush();
        const c = &b.chapter;
        const shown = c.hidden == null;
        const index = try b.made.append(b.alloc, .{
            .text = "",
            .image = image,
            .hidden = !shown,
            .section = c.section,
            .page_start = shown and b.starts.take(b.made.count, "", c.heading_depth > 0),
            .skipped_by_0_2 = skipped_by_0_2,
        });
        try b.links.add(b.alloc, index, &.{});
        assert(b.made.count == index + 1);
    }

    /// An SVG written into the chapter's markup `xhtml`, from `start` to `end`: its markup
    /// copied into the book's memory, its size its root's, its parts from the chapter's
    /// folder, its styles the chapter's. One past `pictures.svg_bytes_max` isn't kept.
    fn add_inline_svg(b: *Builder, xhtml: []const u8, start: u32, end: u32) !void {
        const markup = xhtml[start..end];
        assert(std.mem.startsWith(u8, markup, "<"));
        if (markup.len > pictures_mod.svg_bytes_max) return;
        const found = picture.of_bytes(markup) orelse return; // Its root never ends
        assert(found.svg);
        const at = b.scratch.mark();
        defer b.scratch.rewind(at);
        const c = &b.chapter;
        var image = found;
        image.data = try b.alloc.dupe(u8, markup);
        image.styles = try b.styles.kept_sheets(b.alloc);
        image = try b.pictures.with_parts(image, c.dir());
        // 0.2.0 drew the pictures inside it as its own: one paragraph where it named any
        try b.add_image(image, c.skipped_by_0_2 or image.parts.len == 0);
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
            // It styles no text itself, but rules may ask for what's in it
            const root = std.mem.eql(u8, tag.name, "html") and !tag.self_closing;
            if (root) c.elements.enter(&b.styles.placed(tag, c.elements.path()), &.{});
            return;
        }
        assert(c.section > 0); // It's begun
        if (tags.eql_any(tag.name, &tags.skipped_names) and !tag.self_closing) {
            c.skipping = tag.name;
            return;
        }
        if (xml.attribute(tag.attributes, "id")) |id| try b.note_place(id);
        // As if it were closed: what it hid or marked ends with it too
        if (c.elements.closes_before(tag.name)) try b.close_tag(tag.name);
        const usual = tags.tag_style(tag.name, c.heading_depth > 0);
        if (tags.is_block(tag.name)) try b.start_block(tag.name);
        const placed = b.styles.placed(tag, c.elements.path());
        const said = b.said_of(&placed, &usual);
        b.start_hidden(tag, said.hidden orelse false);
        // A tag that closes itself ("<i/>", "<a id='x'/>") holds no text to style or link
        if (!tag.self_closing) try b.enter(tag, &placed, &said);
        if (c.formula.inside() or std.mem.eql(u8, tag.name, "math")) {
            try b.start_formula_part(tag);
        }
        if (!tag.self_closing) try b.start_text_part(tag);
        if (tags.eql_any(tag.name, &tags.picture_names)) {
            const src = xml.attribute(tag.attributes, "src") orelse
                xml.attribute(tag.attributes, "href");
            if (src) |named| if (try b.pictures.named(c.dir(), named)) |found| {
                try b.add_image(found.image, c.skipped_by_0_2 or !found.by_0_2);
            };
        }
        if (tag.self_closing or tags.eql_any(tag.name, &tags.void_names)) {
            try b.end_hidden(tag.name);
        }
        // A block starts with nothing pending
        if (tags.is_block(tag.name)) assert(b.draft.is_empty());
    }

    /// Goes into the element `tag` opens, said to be styled as `said`: one that can hold
    /// text styles it, and a list or its item marks it.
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
            c.elements.enter(placed, said);
            try b.draft.set(c.setting());
        }
        c.start_list(tag);
        if (std.mem.eql(u8, tag.name, "pre")) c.preformatted += 1;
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
        if (tags.eql_any(name, &tags.void_names)) return; // It closed as it opened
        c.elements.leave(name);
        try b.draft.set(c.setting());
        try b.end_hidden(name);
    }

    /// What's said of the element `placed`, just opened, by its tag alone `usual`. How far
    /// in a list or its item is set is the layout's, by how deep it is, so its markers
    /// have room.
    fn said_of(b: *Builder, placed: *const styles_mod.Placed, usual: *const Said) Said {
        assert(b.chapter.in_body);
        const name = placed.element.name;
        var said = b.styles.of(placed, b.chapter.elements.ancestors(), usual);
        if (lists.is_list(name) or std.mem.eql(u8, name, "li")) {
            said.margin_left = null;
            said.padding_left = null;
            assert(tags.is_block(name));
        }
        return said;
    }

    /// Hides what `tag` holds when the book does, by its style, `unshown`, or `hides`, up
    /// to where it closes, or the block it's in does when it's left open.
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

    /// Shows the text again once the element that hid it closes, as `name` does, or the
    /// block it's in. A block's paragraphs have ended first, so nothing of the next is
    /// left out.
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
        if (way == .in) assert(c.in_body); // A stray tag may close anywhere
        const depth = switch (to) {
            .base => return,
            .raised => &c.raised,
            .lowered => &c.lowered,
        };
        if (way == .out and depth.* == 0) return; // A stray closing tag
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

    /// A block begins a paragraph, a heading noted if it is one. A line break stays in
    /// its block's look: "<h2><img/><br/>Chapter I.</h2>" is still a heading
    /// after the picture.
    fn start_block(b: *Builder, name: []const u8) !void {
        assert(tags.is_block(name));
        try b.flush();
        assert(b.draft.is_empty());
        if (std.mem.eql(u8, name, "br")) return;
        if (tags.heading_style(name) == null) return;
        // The book's top heading, a title, outside any other: it may start a page, from
        // what leads into it, its picture (made first) with it
        if (std.mem.eql(u8, name, "h1") and b.chapter.heading_depth == 0) {
            if (b.starts.top_heading()) |lead| b.made.at(lead).page_start = true;
        }
        b.chapter.heading_depth += 1;
    }

    /// A link within the book (not to the web) starts here.
    fn start_link(b: *Builder, tag: *const xml.Tag) void {
        assert(std.mem.eql(u8, tag.name, "a"));
        const href = xml.attribute(tag.attributes, "href") orelse return;
        if (href.len == 0) return; // Nowhere to go, and `end_link` reads its first byte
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
        assert(c.section > 0); // In one begun
        try b.draft.add_link(start, links_mod.place(file, paths.fragment_of(href)));
    }
};

/// What a spine item is read as: the first item of its manifest fallback chain noface
/// reads (EPUB 3.3 Reading Systems, 5.4 Manifest), an XHTML chapter, or a picture
/// standing as a page; its path in the archive.
const Content = struct {
    item: Package.Item,
    path: []const u8,
    /// Null for a chapter's markup, to read.
    picture: ?book.Image,
};

/// The content of the spine's `item`, its path made in `alloc`, a picture's header read
/// in `scratch`; null when noface reads nothing of its chain. XHTML is taken by its
/// media type, its file read later, so a chapter missing in the archive is passed as
/// it always was.
fn spine_content(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    files: []const zip.Entry,
    p: *const Package,
    item: Package.Item,
) !?Content {
    assert(p.items.len > 0);
    assert(p.spine.len > 0); // A spine's item
    var chain = p.chain(item);
    for (0..p.items.len) |_| {
        const candidate = chain.next() orelse break;
        const path = try paths.resolve(alloc, p.dir, candidate.href);
        if (std.mem.indexOf(u8, candidate.media, "html") != null) {
            return .{ .item = candidate, .path = path, .picture = null };
        }
        const image = try pictures_mod.drawable(scratch, files, path) orelse continue;
        assert(image.width > 0);
        return .{ .item = candidate, .path = path, .picture = image };
    }
    return null;
}

/// Reads a whole EPUB. What the book keeps is allocated from `alloc`, an arena that
/// lives as long as the book is open; the paragraphs point into it, and its pictures
/// into `data`, which must stay mapped as long. Each chapter's markup is read in
/// `scratch`, a bump region, and goes before the next is read: `scratch` is left as
/// it was found.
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
    // Into the book's own memory when scratch hasn't the room, as a chapter is
    const styles = styles_mod.Styles.init(markup.allocator()) catch
        try styles_mod.Styles.init(alloc);
    var b: Builder = .init(alloc, &markup, files, &p, styles);
    const each_chapter = markup.mark(); // Past the styles' own
    for (p.spine, 1..) |id, section| {
        const item = p.item(id) orelse continue;
        markup.rewind(each_chapter);
        const content = try spine_content(alloc, markup.allocator(), files, &p, item) orelse
            continue;
        if (content.picture) |image| {
            try b.begin(content.path, @intCast(section), true);
            try b.add_picture_chapter(image);
            continue;
        }
        const xhtml = read_chapter(alloc, &markup, files, content.path) catch |err| {
            // Out of memory this time: the book doesn't open, rather than open without a
            // chapter and every paragraph after it numbered differently from before
            if (err == error.OutOfMemory) return err;
            // A chapter missing or damaged in the archive is passed, the same on every
            // open, so the numbering holds
            continue;
        };
        // A chapter 0.2.0 couldn't find, or a fallback, as it read only the spine's own
        // XHTML: none of its paragraphs were in its numbering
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
    return .{
        .paragraphs = paragraphs,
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

test "running out of memory anywhere fails the open, never drops a chapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    // No room in scratch either: every chapter's markup is read into the book's memory
    scratch.end = @intCast(scratch.bytes.len - 16);
    defer scratch.end = 0;
    const whole = try parse(arena.allocator(), &scratch, sample);
    // Counted once: the allocations a whole open makes, each made to fail in turn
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
    try std.testing.expect(scratch.empty()); // Each chapter's markup gone
    try std.testing.expect(scratch.end_peak > 0); // Read there
    // With no room in `scratch`, the markup is read into the book's memory instead
    scratch.end = @intCast(scratch.bytes.len - 16);
    const again = try parse(alloc, &scratch, sample);
    try std.testing.expectEqual(scratch.bytes.len - 16, scratch.end);
    try std.testing.expectEqual(b.paragraphs.len, again.paragraphs.len);
    try std.testing.expectEqualStrings(b.paragraphs[1].text, again.paragraphs[1].text);
    scratch.end = 0;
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

test "a chapter with many deflated pictures opens in the chapter scratch" {
    const gpa = std.testing.allocator;
    // Pictures larger than the whole scratch, kept deflated: each one's head, inflated
    // for its size, takes what its header needs, not a share of the picture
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
    // At most a picture's path and the least a size is read from, at once
    try std.testing.expect(t.scratch.region.end_peak < 1024);
}

test "a heading's text after a picture and a line break stays a heading" {
    // The picture there, stored, so it's added between the heading's tag and its text
    var t: TestChapter = undefined;
    try t.init(&.{test_jpeg_file});
    defer t.deinit();
    const paragraphs = try t.read(
        "<html><body><h2><img src=\"x.jpg\"/><br/><br/>Chapter I.</h2>" ++
            "<p>It is a truth.</p></body></html>",
    );
    try std.testing.expect(paragraphs[0].image != null); // The picture, first
    try std.testing.expectEqualStrings("Chapter I.", paragraphs[1].text);
    try std.testing.expect(paragraphs[1].look.size != book.normal_size); // Still a heading
    try std.testing.expectEqual(book.normal_size, paragraphs[2].look.size);
}

test "preformatted text keeps its lines and indents, set apart, and the text after it doesn't" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    // Once its lines ran together into one justified paragraph, its indents lost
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
        .space_before = 4,
        .space_after = 4,
    };
    try std.testing.expectEqual(set_apart, paragraphs[0].look);
    try std.testing.expectEqualStrings("After it.", paragraphs[1].text);
    try std.testing.expectEqual(book.normal_size, paragraphs[1].look.size);
}

test "a chapter's file and an <h1> start a page; a title's next lines don't" {
    var t: TestChapter = undefined;
    try t.init(&.{});
    defer t.deinit();
    const paragraphs = try t.read(
        "<html><body><p>About the book.</p><h1>THE TITLE</h1><h1>By</h1><h2>Part</h2>" ++
            "<p>It is a truth.</p></body></html>",
    );
    try std.testing.expectEqual(@as(usize, 5), paragraphs.len);
    try std.testing.expect(paragraphs[0].page_start); // The file's first
    try std.testing.expectEqualStrings("THE TITLE", paragraphs[1].text);
    try std.testing.expect(paragraphs[1].page_start); // The top heading
    try std.testing.expect(!paragraphs[2].page_start); // The same title, its next line
    try std.testing.expect(!paragraphs[3].page_start); // A lesser heading doesn't
    try std.testing.expect(!paragraphs[4].page_start);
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

test "a title starts a page from what leads into it, after running text, in any script" {
    const T = true;
    const F = false;
    // A chapter's number at the file's start opens it, its title with it
    try expect_page_starts("<html><body><p>1</p><h1>Loomings</h1><p>Call me.</p>" ++
        "</body></html>", &.{ T, F, F });
    // A label of more than one word leads in all the same
    try expect_page_starts("<html><body><p>Chapter 1</p><h1>Loomings</h1>" ++
        "<p>Call me.</p></body></html>", &.{ T, F, F });
    // Chapters sharing a file: the next chapter's number and ornament go with its title
    const shared = "<html><body><h1>One</h1><p>It ended.</p><p>2</p>" ++
        "<p><img src=\"x.jpg\"/></p><h1>Two</h1><p>It began.</p></body></html>";
    try expect_page_starts(shared, &.{ T, F, T, F, F, F });
    // A title's picture, inside it, starts its page with it
    try expect_page_starts("<html><body><p>It ended.</p><h1><img src=\"x.jpg\"/><br/>Two</h1>" ++
        "</body></html>", &.{ T, T, F });
    // A title's lines in blocks inside its headings stay one title
    try expect_page_starts("<html><body><p>It ended.</p><h1><div>THE ROAD</div></h1>" ++
        "<h1><div>By</div></h1></body></html>", &.{ T, T, F });
    // Chinese and Japanese end their sentences with their own marks
    try expect_page_starts("<html><body><h1>第一章</h1><p>吾輩は猫である。</p><h1>第二章</h1>" ++
        "</body></html>", &.{ T, F, T });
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
    // Each lands on the paragraph after it, in its own chapter's name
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
    // Paragraphs: 0 the links, 1 "Own.", 2 "Two.", 3 the first "n", 4 the second
    const links = paragraphs[0].links;
    try std.testing.expectEqual(@as(usize, 3), links.len);
    var targets: [3]u32 = undefined;
    for (links, &targets) |l, *target| target.* = l.target;
    std.mem.sort(u32, &targets, {}, std.sort.asc(u32));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, &targets);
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
    try std.testing.expectEqual(@as(usize, 0), paragraphs[1].runs.len); // Not bold in it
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
    // Named as `parse` names it: decoded, a '#' in its name
    try t.chapter(
        "C#.xhtml",
        "<html><body><p><a href=\"C%23.xhtml#n\">one</a> <a href=\"%23n\">two</a> " ++
            "<a href=\"mailto:a@b.c?subject=Issue%231\">three</a></p>" ++
            "<p id=\"n\">Note.</p></body></html>",
    );
    const paragraphs = try t.paragraphs();
    try std.testing.expectEqual(@as(usize, 2), paragraphs.len);
    // "one" names the '#' file and its note: it lands there
    const links = paragraphs[0].links;
    try std.testing.expect(links.len >= 1);
    try std.testing.expectEqual(@as(u32, 1), links[0].target);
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
    // Of the links cut by a new paragraph, what's in the paragraph after the cut
    try std.testing.expectEqual(@as(usize, 2), t.builder.links.made.items.len);
    for (t.builder.links.made.items) |made| {
        const l = made.link;
        const text = paragraphs[made.paragraph].text[l.start..l.end];
        try std.testing.expect(std.mem.eql(u8, text, "other words") or std.mem.eql(u8, text, "1"));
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

test "a chapter's broken markup is read, never crashes" {
    // Straight to the reader, past the archive: a byte changed in a deflated file almost
    // always fails to inflate, so it would seldom see markup broken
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
    // Several shelves' worth, each paragraph with ids as Kobo's books have them
    const count = 8 * shelves.Shelves.first_shelf;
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
    // A list grown in place of shelves strands two or three times itself; the shelves
    // strand nothing, and what's left over is the maps' and small lists' growth
    const list_bytes = paragraphs.len * @sizeOf(book.Paragraph);
    try std.testing.expect(budget.stranded < list_bytes);
}

test "a spine item read by its manifest fallbacks, a picture in the spine a page" {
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
    // The JSON's fallback, its two pictures (the PSD by its own fallback), not the
    // one the manifest doesn't list; the spine's picture its page; the loop passed
    try std.testing.expectEqual(@as(usize, 4), b.paragraphs.len);
    try std.testing.expectEqualStrings("Fallen back to.", b.paragraphs[0].text);
    try std.testing.expect(b.paragraphs[0].skipped_by_0_2); // 0.2.0 read no JSON's
    try std.testing.expect(b.paragraphs[1].image != null);
    try std.testing.expect(b.paragraphs[2].image != null);
    const page = b.paragraphs[3];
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
    // Its picture named from its own folder, twice, and one the book hasn't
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
    // The spine's SVG a page, its parts each named once as written, found from its folder
    const spine = p[0].image.?;
    try std.testing.expect(spine.svg);
    try std.testing.expectEqual(@as(u32, 800), spine.height);
    try std.testing.expectEqual(@as(usize, 1), spine.parts.len);
    try std.testing.expectEqualStrings("p.jpg", spine.parts[0].href);
    try std.testing.expectEqual(@as(u32, 80), spine.parts[0].image.width);
    try std.testing.expectEqualStrings("Before", p[1].text);
    try std.testing.expect(p[2].image.?.svg); // The img's
    try std.testing.expect(p[2].skipped_by_0_2); // 0.2.0 drew no SVG
    try std.testing.expectEqualStrings("after.", p[3].text);
    // Written into the chapter: its markup whole, a copy, the nested svg inside it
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
    const styles = p[0].image.?.styles;
    try std.testing.expectEqual(@as(usize, 2), styles.len); // Not the SVGs' own
    try std.testing.expectEqualStrings(".a{fill:red}", styles[0]);
    try std.testing.expectEqualStrings(".b{}", styles[1]);
    try std.testing.expectEqual(styles.ptr, p[1].image.?.styles.ptr); // Kept once
    try std.testing.expectEqual(@as(usize, 0), p[2].image.?.styles.len); // A file of its own
    try std.testing.expectEqual(@as(usize, 0), p[3].image.?.styles.len); // Another chapter's
}

/// An EPUB of `parts`, each a file's path and contents, stored, with a container
/// naming the package `opf` at the archive's root.
fn test_epub(
    alloc: std.mem.Allocator,
    opf: []const u8,
    parts: []const [2][]const u8,
) ![]const u8 {
    const container = "<container><rootfiles><rootfile full-path=\"p.opf\"/>" ++
        "</rootfiles></container>";
    assert(opf.len > 0);
    assert(parts.len < std.math.maxInt(u16) - 2); // An archive's count of files is 16 bits
    var archive: zip_write.Archive = .{};
    const head = [_][2][]const u8{ .{ "META-INF/container.xml", container }, .{ "p.opf", opf } };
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
        assert(t.budget.live == 0); // Every path given back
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

    /// `p` as it's shown: its inserts in its text, raised parts after "^" and lowered
    /// after "_", each run of them.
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
        try std.testing.expectEqual(p.inserts.len, next); // In order, each beside text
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
        "<ol reversed=\"\"><li>uncounted</li></ol>" ++
        "<ol reversed=\"\" start=\"2\"><li>two</li><li>one</li></ol><p>After</p></body></html>");
    const want = [_]struct { []const u8, u8, ?list_marker.Style, i32 }{
        .{ "Before", 0, null, 0 },      .{ "i", 1, .lower_alpha, 9 },
        .{ "still i", 1, null, 0 },     .{ "aa", 1, .lower_alpha, 27 },
        .{ "not counted", 1, null, 0 }, .{ "ab", 1, .lower_alpha, 28 },
        .{ "in", 2, .bullet, 1 },       .{ "alpha", 1, .lower_greek, 1 },
        .{ "bare", 1, null, 0 },        .{ "uncounted", 1, null, 0 },
        .{ "two", 1, .decimal, 2 },     .{ "one", 1, .decimal, 1 },
        .{ "After", 0, null, 0 },
    };
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs) |expected, p| {
        const text, const depth, const style, const number = expected;
        try std.testing.expectEqualStrings(text, p.text); // The marker is no part of it
        try std.testing.expectEqual(depth, p.list_depth);
        const marker: ?list_marker.Marker =
            if (style) |s| .{ .style = s, .number = number } else null;
        try std.testing.expectEqual(marker, p.marker);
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
    const cases = [_]struct { []const u8, []const u8 }{
        // The W3C's cnt-mathml-support
        .{ "<mrow> <mi>x</mi> <mo>=</mo> <msup> <mfenced> <mrow> <mi>a</mi> <mo>+</mo> " ++
            "<mi>b</mi> </mrow> </mfenced> <mn>2</mn> </msup> </mrow>", "x = (a + b)^2" },
        .{ "<msubsup> <mi>x</mi> <mi>i</mi> <mn>2</mn> </msubsup>", "x_i^2" },
        .{ "<mfrac> <mrow><mi>a</mi><mo>+</mo><mi>b</mi></mrow> <mn>2</mn> </mfrac>", "(a+b)/2" },
        .{ "<msqrt> <mi>x</mi> </msqrt> <mo> = </mo> <mn>3</mn>", "\u{221a}(x) = 3" },
        .{ "<mo>-</mo> <mi>x</mi>", "-x" }, // A sign, not a difference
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
    // "Seen not bold H2O." once, its places counted so still
    try std.testing.expectEqualStrings("Seen bold H2O.", paragraphs[1].text);
    try std.testing.expectEqualStrings("Seen bold H_2O.", try t.shown(&paragraphs[1]));
    // "bold" is found where a book that showed it all had it
    const bold_at: u32 = "Seen not ".len;
    try std.testing.expectEqual(@as(u32, "Seen ".len), paragraphs[1].byte_at(bold_at));
    try std.testing.expectEqual(bold_at, paragraphs[1].characters_before("Seen ".len));
    const bold = paragraphs[1].runs[0];
    try std.testing.expectEqualStrings("bold", paragraphs[1].text[bold.start..bold.end]);
    const want = [_]struct { []const u8, bool }{
        .{ "Landmark", true }, .{ "Two", true }, .{ "Gone", true }, .{ "too", true },
        .{ "and this", true }, .{ "All", true }, .{ "End", false }, .{ "line", false },
    };
    try std.testing.expectEqual(want.len, paragraphs.len - 2);
    var position = 1 + "One".len + 1 + "Seen not bold H2O.".len + 1;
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

test "markup of any shape keeps its marks beside its text and its places in it" {
    // Every tag that styles, lists, quotes, hides or makes a formula, opened and closed
    // in any order: what's made holds the ranges the layout asserts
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
            _ = try t.shown(p); // In order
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
    try std.testing.expectEqual(@as(u16, 0), heading.look.left); // The body's are the page's
    try std.testing.expect(styled.look.bold);
    try std.testing.expectEqual(book.Look.Alignment.center, styled.look.alignment);
    try std.testing.expectEqual(@as(u64, 1), styled.runs.len); // "b" alone
    try std.testing.expectEqual(true, styled.runs[0].italic.?);
    try std.testing.expectEqual(@as(u32, 2), styled.runs[0].end);
    try std.testing.expectEqual(true, letter.runs[0].small_caps.?);
    for ([_]book.Paragraph{ letter, still }) |p| {
        try std.testing.expectEqual(@as(u16, 16), p.look.left); // Two of its own ems
        try std.testing.expectEqual(@as(u16, 16), p.look.right);
        try std.testing.expectEqual(book.normal_size - 1, p.look.size);
    }
    try std.testing.expectEqualStrings("xz", cut.text);
    try std.testing.expect(!paragraphs[5].look.italic);
    try std.testing.expect(paragraphs[6].look.italic);
    try std.testing.expectEqual(book.normal_size - 1, paragraphs[7].look.size);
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
