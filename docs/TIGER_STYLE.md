# Tiger Style in noface

noface follows [TigerBeetle's Tiger Style](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md).
Read it first; this page is how its rules apply here, which a program checks, and the
few places noface can't follow it, each with the reason.

The goals are TigerBeetle's, in the same order: **safety, performance, developer
experience**. On a Kindle, safety means the reader never loses their place, their notes
or their Kindle: noface takes over the screen and the touch panel, and if it goes wrong
the reader is left with a device that doesn't answer.

## How it's kept

`zig build check` (run by CI on every push, and before every release) runs
`tools/check/style.zig` over every Zig file in `src/`, `tools/` and `build.zig`, and
`zig fmt --check`. The rules it checks are marked **[checked]** below.

**Zero tolerance.** There is no baseline and no debt: any break of any checked rule,
in any file, fails the check, which lists each one by file and line. Code follows every
rule from its first line.

Files listed in `tools/check/comments.zig` have no exceptions: nothing in them may mark a
break as allowed ([Comments](#comments-and-commits)). The others still hold markers from
before that rule, which go as each folder is cleared, and no new one is added. Until then
the check accepts these six and nothing else, and a marker with nothing to excuse is
itself a break. A reviewer finds them all with
`grep -rn "// usize:\|// Assertions:\|// Unbounded:\|// Ignored:\|// Not a size:\|// System memory:" src tools build.zig`.

| Marker | Where | Allowed only for |
|---|---|---|
| `// Unbounded: <why>` | just above the loop | a loop that by design never ends: an event loop |
| `// Ignored: <why>` | on the line | an error whose only effect is something missing, nothing worse |
| `// usize: <why>` | on the line, or just above it | a `usize` the language, C or the kernel's ABI requires: a syscall's signature, C's `size_t`, the panic handler's or `std.mem.Allocator`'s interface |
| `// Assertions: <why>` | just above the function (with its doc comment) | a function that can't honestly make two assertions, when its file's average needs it: it only reads outside data, or is a one-line call to C or lipc, or reads or sets fields every value of which is valid |
| `// Not a size: <why>` | on the line, or just above it | a number in the screens' code that the size check takes for a length on the screen but isn't one: a step of a setting, a row's place, a test page's own size |
| `// System memory: <why>` | on the line, or just above it | memory taken outside the budgets of `src/base/memory.zig` |

An `// Assertions:` function is left out of its file's average, its assertions with
it. Never pad a function with assertions that check nothing to avoid one; never assert
on outside data to avoid one either.

Test blocks are checked for their imports, line length and comments only: a test
states what must hold with `expect`, builds odd inputs on purpose and may drop what it
doesn't look at, so the rules for the code it tests (assertions, ignored errors,
`usize`, loops) don't apply inside one.

## Safety

- **Simple, explicit control flow. No recursion [checked: a function calling itself
  by name].** Every execution that should be bounded is bounded. A tree (an EPUB's table of contents, a KFX structure)
  is walked with an explicit stack of fixed depth, and a depth past it is an error.

- **A limit on everything.** Every loop and every queue has a fixed upper bound.
  `while (true)` is counted **[checked]**: write the bound in the loop
  (`for (0..attempts_max)`, asserting what running out means). A loop that by design
  never ends (the reader's event loop) names the condition it ends on, as noface leaving.

- **Explicitly sized types** (`u32`, `u64`, `i32`). `usize` is a break **[checked]**:
  slice indexes and lengths are usize without being written, so convert at that edge.
  A signature Linux, C or Zig sets (a syscall, the panic handler, `std.mem.Allocator`'s
  interface) stands in one of the files `system_signatures` lists (`tools/check/style.zig`).
  A position in a book, a count of pages, a size on disk: `u32` or `u64`,
  chosen by the largest value it can hold, which the code asserts.

- **Assertions.** At least **two per function on average [checked]**, counted per
  file, as Tiger Style has it. A file short of that fails with each of its functions
  below two listed, as the places to add them. In a file clear of comments, only functions
  that change something count: one that's given nothing to write to, gives back an answer
  and uses the result of every call it makes is shown right by tests, and may assert too.
  A function of at most five lines of body is left out of the average, as a marked one is:
  it does one thing, and an assertion there mostly repeats its line. Never pad a function to meet the average; an
  assertion states something that would be a bug if false. Counted as assertions: `assert`, `check.that`,
  `check.thatf`, `@compileError`, and a call to `invariants()`, a struct's method that
  asserts what holds of it between calls. In `src/scenarios.zig` and `src/scenarios/`, `expect` too: the
  scenarios are tests that also ship as `noface selftest`, so a failed check reports
  and goes on to the next scenario instead of stopping, and `expect` is their
  assertion. `std.debug.assert` for invariants; `check.that` / `check.thatf` (`src/base/check.zig`)
  when a message helps whoever reads the crash log. noface builds in ReleaseSafe, so
  both are checked on the Kindle. They state *our* invariants. Data from outside
  (a book, the catalog, settings files, lipc answers) is never asserted: it's handled
  as an error, because a broken book must not take the reader down.
  - Assert every function's arguments and return value, its pre- and postconditions,
    and invariants.
  - Pair assertions: check a property where it's produced and where it's used (a page
    break when saved and when loaded).
  - Assert the positive space and the negative space: what must be true, and what
    must not.
  - Split compound assertions **[checked]**: `assert(a); assert(b);`, not
    `assert(a and b)`.
  - Never assert what the line above just made true **[checked]**: `x = v;` then
    `assert(x == v);`, or `if (c) return;` then `assert(!c);`. It can't fail.
  - `if (a) assert(b)` for an implication.
  - Assert relationships between constants at compile time
    (`comptime { assert(rows * row_height <= screen_height); }`), which checks the
    design before it runs.

- **Memory is reserved at startup.** Each budget (`base/memory.zig`) hands out memory
  from a fixed region of address space taken from the system once, at startup, with
  sizes set in `setup.zig`: the app (64 MB) in `main.zig`, the picture decoders
  (128 MB) by `setup.decoders`, the glyphs fonts draw (a fixed cache of ~17 MB that
  gives up the least recently drawn, and 1 MB each glyph is drawn in) by
  `setup.use_glyph_cache`; the library (44 MB: 8 bytes for each book it can hold, sorted
  there, the buffers its index on the user drive is built through, a page of books
  read back, and a pool of 68 covers), what each EPUB is read for while the library is
  found and a PDF's first page drawn as its cover (~49 MB), an open book (128 MB), its
  pages after a settings change (32 MB) and one action's scratch (8 MB) by
  `setup.assemble`; ~450 MB of address space in all, of which only what's touched is
  memory. Then `memory.seal()`, and nothing more is asked of the
  system: a region that runs out is an error the caller handles (a book too big shows
  a notice), never a crash. The app's, the decoders' and the library's regions free
  and reuse blocks in any order; the others hand out one block after another, as
  arenas, emptied whole at a named point: the book's when it closes, the pages' before
  each layout, the scratch after each action, the library scratch after each EPUB and
  each cover, the glyphs' scratch before each glyph.
  Something that lives inside one of those lifetimes goes on top of its arena and is
  rewound when it ends: the picture viewer on the book's. Pages come in as they're
  first touched, and an emptied region hands its pages back (`madvise`), still
  reserved, so an idle noface holds no more than before. What grows with the reader's
  data is never capped in memory: a book's notes, however many, are rewritten through
  a fixed buffer on the stack. A budget without a region asking the system for memory
  after `seal` is a bug: a crash in a debug build and in the tests, a failed scenario
  (they run sealed, as the Kindle does), else counted and logged. The picture
  decoders have no memory until they're given a budget (`decoder_memory.use`). A
  glyph the cache can't keep is drawn again when next needed, so text never depends
  on what fits. A font file is mapped, never read into a region: the reading fonts and
  the faces PDFs fall back to (the 16.5 MB CJK face, the symbols face) come in a page
  at a time as their glyphs are read, and the system can let those pages go; the
  outlines drawn from them are kept in the PDF fonts' own fixed memory
  (render/text_draw.zig `kept_bytes`).

- **Each region's size has a reason** (`setup.zig` `region_bytes`), measured on the
  Paperwhite where it's measured. The app's is worked out from the screens it keeps, never
  less than the 64 MB measured there (16 to 24 MB used): beside them about 1 MB was used
  before a dictionary was opened, and the rest is room for one's index, the fonts' tables and
  the open book's lists. The decoders have the 128 MB the stb C libraries had, so every
  picture they decoded still decodes: a large cover takes 15 MB, and an 8000x6000 baseline JPEG
  300 KB drawn a row at a time, where stb took 120 MB. A progressive one keeps two bytes a
  pixel, and one past `workspace.bytes_max` is decoded smaller. The library's peaked at 40 MB of its 44. An open book took 12 to 78 MB over eight
  books of 1 to 70 MB, and its region is kept at 128 MB, so every book that opened still
  does. The pages' holds a layout's two lists of where pages start, joined, and the copy
  saved, for a book region full of text cut into the smallest pages. A Go To list took 27 KB
  of the 8 MB of one action's scratch, and a search gives 500 results at most. In the
  library's scratch, one EPUB's directory, package document and cover are read on top of
  what the whole build keeps there, the keys of the hidden books and of the device's listed
  paths, 8 bytes each, so tens of thousands of either leave a book most of the room; a cover
  too large for what's left is drawn as type.
  Not every region is full at once: the library's scratch and its covers' only between
  books, a book's, its pages' and an action's only while it's open, each group emptied
  before the other is used, asserted as the library loads and as a book opens. What can be
  in use at once is asserted to fit what the device has free (`model/device.zig`).

- **Functions of at most 70 lines [checked].** Keep control flow (every `if` and
  `switch`) in the parent, and push work into helpers that don't branch; keep state in
  the parent and let helpers compute, not change it.

- **Don't act directly on outside events.** noface runs at its own pace: touches, power
  events and lipc answers are read into its loop and handled there, never in a
  callback. (A signal only sets a flag the loop reads.)

- **Split compound conditions** into nested `if`/`else`; state invariants positively
  (`if (index < count)`); give an `if` its `else` when the other case matters too.

- **Every error is handled [checked: `catch {}`, `catch unreachable` and
  `else |_| {}`].** An error
  that can't happen is asserted. One whose only effect is something missing (a cover that
  won't decode means no picture, nothing worse) is answered with what's missing, or logged.

- **What the app says goes through `std.log.scoped`** (`src/logging.zig`), mostly at
  `.info`, which the unit tests' runner keeps quiet. It takes an `.err` for a failed test,
  so nothing a test makes happen on purpose is logged as one. `std.debug.print` is for what isn't the app's log: a tool's or the
  scenario runner's report, a test's message as it fails, and a crash's report.

- **Always say why.** In names, assertions and tests, in commit messages, in this file:
  not in comments.

## Performance

- Sketch first: the screen (a full refresh is ~450 ms, a partial one ~120 ms), the user
  drive (a FUSE file system, slow for small reads; map files instead), memory (~480 MB
  free, shared with Amazon's services), the CPU (two Cortex-A53 cores, 32-bit). Optimise
  the slowest first, by how often it's used.
- Batch: lay out a chapter at a time, read every status value in one go
  (`status.read`), draw a page whole and show it with one refresh.
- Hot loops in standalone functions with plain arguments, not `self`, so the compiler
  keeps values in registers and the reader sees what's recomputed.

## Developer experience

### Imports

- **All of a file's imports at its top [checked]**, where a reader sees at once what it
  depends on: never inside a function, a test or an expression, and never below the
  file's first function, test, type or comptime block. `_ = @import(…)`, which only
  lists a file's tests, is the exception.
- **No import a file doesn't use [checked]**: one named only on its own line, as
  `const failed = @import("os.zig").failed;` with nothing else using `failed`, is unused.

### Names

- **snake_case** for functions, variables and files **[checked for functions]**. A
  function returning a type keeps Zig's TitleCase (`fn Step(comptime T: type) type`),
  and one the standard library looks up in the program's root by name keeps the name
  it asks for (`debug.handleSegfault` in `src/main.zig`).

### Comments and commits

- **No comments in or beside code [checked: `tools/check/comments.zig`, in the files it
  lists].** Tiger Style asks for comments that say why; here they had become the place
  where a special case is excused rather than mended. What a comment would say goes where
  it can be checked:

  | The comment says | Instead |
  |---|---|
  | what a value or a step is | its name: a constant, a field, a function |
  | what always holds, or why a loop ends | an assertion, a type, a bound in the loop |
  | what happens to some input | a test whose name says it |
  | why one case differs | find the assumption it breaks, so one path takes every input |
  | why an error may be let go | return it, log it, or answer with what is then missing |
  | how parts work together | `docs/ARCHITECTURE.md` |

  Two things are left. **The bare citation of a spec**, `// CSS 2.1, 5.5`: its name and
  sections and no other word. **A description** above a file, 4 lines at most, or a
  declaration, 2 at most, which says what it is; words that tell of a case apart or give
  a reason (`except`, `unless`, `because`, `otherwise`, …) are breaks, outside backticks.
- In files not listed yet, comments are sentences: a capital letter, a full stop
  **[checked: the space after `//` and the capital]**.
- Commit messages say what changed and why, in a line a reader can scan in `git log`.

### By the numbers

- `zig fmt` **[checked]**, 4 spaces.
- **At most 100 columns per line [checked]**, no exceptions. Add a trailing comma and
  let `zig fmt` wrap.
- Braces on an `if` unless it fits on one line **[checked]**.
- **No bare sizes in the screens' code [checked]** (`src/ui/`, `src/screens/`,
  `src/layout/`, `src/gfx/` and the files of `src/` itself): every
  width, gap, inset and band comes from `src/ui/style.zig`, where sizes are written in
  points and turned into the screen's pixels by its density (`style.space`,
  `style.text`, `style.fingertip`, `style.button_width`), or is worked out from the
  parts it sits by or the screen's size (a share of the width, rows that fit the
  height). So a layout is the same physical size on any Kindle and fills a bigger
  screen with more, not with bigger gaps. The check flags a number of 3 or more in a
  declaration named like a size or given to a drawing call; a divisor, an array's
  length, a number in an assertion and a number times a dotted name, taken for a
  count of a size named elsewhere (`3 * style.fingertip`, `2 * line.height`), are left
  alone. The icons draw in their own grid, and the file formats' readers (JPEG, PNG,
  TrueType, CFF, Type 1, an SVG's header and its numbers: tools/check/style.zig
  `layout_exempt`) keep the formats' own numbers. `src/layout/` may not import the
  scale, so the page's sizes reach it in its `Layout`, set from the scale by whoever
  lays out. The touch zones (`src/input/touch.zig`), below the interface, are written
  in points too, turned into pixels by the same density (`model/device.zig`) with a
  `pt(` of their own, and checked the same way: a number given to that `pt(` is on
  the scale, any other is bare.

## Dependencies and tooling

- **One dependency besides the Zig toolchain**, where Tiger Style asks for none:
  uucode (<https://github.com/jacobsandlund/uucode>, MIT, pure Zig, used by Ghostty),
  for Unicode's tables. What a character is (a letter, a mark, a space) and its plain
  form are Unicode's to say, and its tables change with each Unicode version; copied
  by hand they were partial (Latin only) and went stale. It is pinned by commit and
  hash in `build.zig.zon`, only the fields noface reads are built in (build.zig
  `unicode_fields`), and only `src/text/unicode.zig` imports it **[checked]**, so it
  is one file to read when it's bumped. No other code comes from outside: fonts and
  pictures are read by noface's own Zig in `src/gfx/`, ports of stb_truetype and
  stb_image among it. What ships beside the code (the stand-in fonts, Adobe's CMaps
  and character collections, the hyphenation patterns) and the ports and tables the
  code follows are listed with their terms in `THIRD_PARTY_NOTICES.md`.
- **Tooling is Zig.** Scripts that aren't Zig are counted **[checked]**, and there are
  none: the tools that run on a computer (`tools/build_dictionary.zig`,
  `tools/pgm2png.zig`, `tools/package.zig`) and everything that runs on the Kindle
  besides the app (`src/launch.zig`, built as `noface-launch`) are Zig.

  *The one exception:* the Kindle's library, which lists a shell file among the books
  and runs it when tapped, and KPM, which runs a package's `launch.sh`, run nothing but
  shell, so `device/kindle/noface.sh`, which both run, stays shell. It is a shim: its
  header (the name and icon the library lists it by) and comments, then one line that
  execs `noface-launch`. The check accepts that file by its path, and only while it
  has one line of code; a second line counts it again. The startup file, `device/kindle/noface-autostart.conf`, is an upstart job
  rather than a script: its one line runs `noface-launch autostart`.

  *The other exception:* the conformance tool (`tools/conformance/`), which runs
  public test suites on a Mac and never ships, is Zig but leans on programs only the
  Mac has. Its reference pictures come from macOS's own CoreGraphics, which only Swift
  reaches: a small Swift program kept as a string in `tools/conformance/reference.zig`,
  built with `swiftc` the first time it's needed. Fetching the suites runs `curl`,
  `tar` and `zip` (`tools/conformance/fetch.zig`) rather than noface's own download
  and archive code, which is written for the Kindle's needs, not for building test
  books. Both are opt-in (`zig build conformance -- fetch`, `-- run`), never part of
  the gates or of a build that ships, and no file in the repository is a script: the
  check has nothing of theirs to count. The README tour's demo books are downloaded
  the same way, by `curl` from `tour seed` (`tools/tour/seed.zig`), run by hand before
  the tour is recorded.
