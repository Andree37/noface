//! The memory an App reads in, reserved once (setup.zig) and kept for good: the
//! library's list and covers, what each EPUB is read for while the library is found,
//! the open book, its pages after a settings change, one action's scratch, and what a
//! cover is made in.
const memory = @import("base/memory.zig");
const covers = @import("ui/covers.zig");
const library_view = @import("library/view.zig");

pub const Regions = struct {
    library: memory.Region,
    covers: covers.Pool, // In the library's region, for good
    covers_bytes: u64, // What the pool and the shared buffers take of the library's budget
    library_shared: library_view.Shared, // In the library's region, for good
    library_budget: memory.Budget, // Shared by a library list and the one reloaded after it
    library_scratch: memory.Region,
    /// Emptied after each use: a library's load, a book's series lists.
    library_scratch_budget: memory.Budget,
    /// What a book's cover is made in (screens/books.zig `CoverJob`), lent to the cover
    /// being made alone, on the worker's thread where it runs beside: emptied after each.
    cover_scratch: memory.Region,
    cover_scratch_budget: memory.Budget,
    /// Where the cover being made decodes its pictures, as the screen's are decoded in
    /// the decoders' region (setup.zig `decoders`): its own, so a cover made beside
    /// takes nothing the screen decodes in. Emptied after each.
    cover_decoders: memory.Region,
    cover_decoders_budget: memory.Budget,
    book: memory.Region,
    pages: memory.Region,
    pages_budget: memory.Budget, // Emptied before each layout after a settings change
    scratch: memory.Region,
};
