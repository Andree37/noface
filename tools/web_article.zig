//! Makes the book noface makes of a web page (src/web/), on this computer: its article
//! read from a saved page and written as an EPUB, its pictures left out, to see what
//! an article becomes without a Kindle.
//!
//! Usage: web_article <page.html> <the page's address> <out.epub>
//! Built for this computer by `zig build host-tools`, into zig-out/bin.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 4 or !core.web_url.fetchable(args[2])) {
        std.debug.print("usage: web_article <page.html> <its http(s) address> <out.epub>\n", .{});
        std.process.exit(2);
    }
    assert(args.len == 4);
    const io = init.io;
    const limit: std.Io.Limit = .limited(core.web_article.page_bytes_max);
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, limit);
    const article = try core.web_article.read(gpa, html, args[2]) orelse {
        std.debug.print("no article in {s}\n", .{args[1]});
        std.process.exit(1);
    };
    const pictures = try gpa.alloc(?[]const u8, article.pictures.len);
    @memset(pictures, null);
    const made = "2026-01-01T00:00:00Z"; // Any date: the book is looked at, not kept
    const book = try core.web_article_book.made(gpa, article, pictures, args[2], made);
    assert(book.len > 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = book });
    std.debug.print("{s}: {d} bytes of article, {d} pictures\n", .{
        article.title, article.body.len, article.pictures.len,
    });
}
