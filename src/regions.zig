//! The memory an App reads in, reserved once (setup.zig) and kept for good: how each part
//! of it is used and emptied is in docs/TIGER_STYLE.md, "Memory is reserved at startup".
const memory = @import("base/memory.zig");
const covers = @import("ui/covers.zig");
const library_view = @import("library/view.zig");

pub const Regions = struct {
    /// The library's list, with the covers and the buffers below, in it for good.
    library: memory.Region,
    covers: covers.Pool,
    library_shared: library_view.Shared,
    /// What `covers` and `library_shared` take of the library's budget.
    covers_bytes: u64,
    /// Shared by a library list and the one reloaded after it.
    library_budget: memory.Budget,
    /// What each EPUB is read for while the library is found.
    library_scratch: memory.Region,
    /// Emptied after each use: a library's load, a book's series lists.
    library_scratch_budget: memory.Budget,
    /// What a book's cover is made in, lent to that one cover (screens/books.zig
    /// `CoverJob`), on the worker's thread where it runs beside: emptied after each.
    cover_scratch: memory.Region,
    cover_scratch_budget: memory.Budget,
    /// Where that cover's pictures are decoded, emptied after each: its own, so one made
    /// beside takes nothing of what the screen decodes in (setup.zig `decoders`).
    cover_decoders: memory.Region,
    cover_decoders_budget: memory.Budget,
    /// The open book.
    book: memory.Region,
    /// The open book's pages after a settings change, emptied before each layout.
    pages: memory.Region,
    pages_budget: memory.Budget,
    /// One action's scratch.
    scratch: memory.Region,
};
