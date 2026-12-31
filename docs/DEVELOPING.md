# Developing noface

noface follows Tiger Style, checked by `zig build check`: see
[TIGER_STYLE.md](TIGER_STYLE.md). How the code is laid out, how device families plug
in and how a screen works are in [ARCHITECTURE.md](ARCHITECTURE.md).

## Building

Needs [Zig](https://ziglang.org) 0.17.

- `zig build`: the app (`zig-out/bin/noface`), its launcher (`noface-launch`) and the
  picture helper (`jxr2pgm`), for the model the build is laid out for (32-bit ARM,
  static).
- `zig build test`: unit tests, on this computer, the tools' own among them.
- `zig build check`: the ownership boundaries ([ARCHITECTURE.md](ARCHITECTURE.md#folders)),
  that every file with tests is listed in `src/tests.zig` (a file left out would have
  its tests never run), `zig fmt`, and Tiger Style with zero tolerance: any break
  anywhere fails, listed by file and line, with how to mend its cause
  ([TIGER_STYLE.md](TIGER_STYLE.md#how-its-kept)).
- `zig build scenarios`: scripted runs of the real app ([Tests](#tests)).
- `zig build tools`: development tools, also for the device.
- `zig build layouts`: the whole interface laid out for every other model's screen
  (`device.Model`, a 167 dpi screen among them, and the pretend reader), built, with
  the unit tests and the scenarios run on each: a test takes its numbers from the
  layout, never one model's pixels. Every layout checks as it's built that it fits
  (nothing overlaps or runs off the screen, every control takes a fingertip), so a
  build that passes fits that model. Sizes are points turned into pixels by the
  screen's density (`src/ui/style.zig`), never pixels. A build is laid out for one
  model, `-Dlayout=<model>` (the Paperwhite unless asked), and starts only on that
  one's screen.
- `zig build layout-<model>`: the same for one model, each of the steps `layouts` runs;
  CI runs them side by side, reading their names from `zig build --help`.
- `zig build gates`: all of the above at once, as every change passes before it's
  committed. Its exit status is the answer: read that, not what scrolls past.
- `zig build conformance -- fetch`, then `-- run`: public test suites, opt-in and not a
  gate ([Conformance suites](#conformance-suites)).
- `zig build fuzz -- <format> ...`: inputs made to break a format's readers
  ([Fuzzing](#fuzzing)); a short run of each is part of `zig build test`.
- `zig build clean`: empties the build cache (`.zig-cache`). Zig keeps every version
  it has built and never removes one, so it grows by gigabytes as the code changes;
  everything is rebuilt as it's next needed.
- `zig build host-tools`: the tools that run on this computer, in `zig-out/bin`: the
  dictionary builder, the snapshot converter, the packer, the release's table of
  models, the symbol stripper, the CJK tables' maker and the README tour's maker
  ([How the tour was recorded](#how-the-tour-was-recorded)).
- `zig build package -Dversion=1.2.3`: the release zips, one per shipped model
  ([Packaging and releases](#packaging-and-releases)).

Before pushing, run the gates; CI does the same (`.github/workflows/ci.yml`).

What's built for what, in `build.zig`:

- The app is built for its model's processor (`src/model/processor.zig`), static, with
  Zig's bounds and overflow checks on: they cost page turns nothing measurable.
  `-Dfast=true` builds without them. A release's always have them: `zig build package`
  takes no notice of `-Dfast`.
- The launcher is built for the oldest processor of the model's family, so a zip copied onto
  another of the family's devices still starts it, runs the doctor and says that the app
  can't run.
- The Kindle's picture helper is linked against the Kindle's own glibc, as it loads the
  Kindle's JPEG XR decoder as it runs, which a static program can't.
- The scenarios run natively on a Mac, whose system calls go through the C library. On a
  64-bit Linux they run as 32-bit x86, which it runs as it is and whose system calls match
  the 32-bit ARM ones noface is written for; they're built for its own 64 bits too, not run,
  as code that compiles only where a `usize` is 32 bits would break on a Mac.
- `zig build check` compiles the unit tests for CI's Linux and for the device, so code only
  Linux builds is checked before a push.
- The gates build the tools whole, those that run on this computer among them: a test
  compiles only what it reaches, so a broken `main` would first show at a release.
- The conformance tool and the fuzzer have the app's own safety checks, so a file that breaks
  noface shows as a crash with its place, not as wrong output.
  `-Dconformance-optimize=debug` keeps every frame of a crash's trace, which the inlining
  otherwise folds.

## Trying a build on your Kindle

With SSH to the Kindle (a jailbroken one, over Wi-Fi or USB networking), replace the
app and start it again. noface is stopped first, and its launcher puts the Kindle's
own screens back as it goes, so nothing is left half-switched:

```sh
zig build
cat zig-out/bin/noface | ssh root@kindle 'cat > /mnt/us/noface/noface.new && chmod +x /mnt/us/noface/noface.new;
  killall noface; sleep 3; mv /mnt/us/noface/noface.new /mnt/us/noface/noface;
  /mnt/us/noface/noface-launch now'
```

`noface-launch now` returns at once and opens noface in the background; a changed
launcher is copied over the same way (`noface-launch`, while noface isn't running).
`/mnt/us/noface-data/noface.log` is what noface printed, and `launch.log` what the
launcher did. `zig build tools` makes the development tools for the Kindle too: copy
one over and run it there: for instance `fbcap` to capture the screen, `touchsim` to
tap it, `panelshot` to render one of noface's screens without opening the app, or the
[benches](#benches). Four rules keep the reader's Kindle as it was:

- Never tap a place that isn't known: `touchsim` and `xtap` tap wherever they're told,
  and a tap on a page or a list can lose the reader's place. `tools/e2e` taps controls
  by name, on test books of its own.
- Leave noface running. `tools/e2e` starts a noface of its own and stops it after,
  one that never got ready too, so none is left on the test folder for the reader's to
  start beside; whoever stopped the reader's starts it again.
- Keep large output out of `/tmp`, a small RAM disk the Kindle needs for itself, and
  delete a capture once it's copied.
- Never poll the Kindle's annotation database: reading it over and over has kept the
  Kindle's own reader from saving into it.

## Tests

- `zig build test`: unit tests, on this computer (GitHub runs them on Linux).
- `zig build scenarios`: the scenario tests, which play scripted touches through the
  real app on a screen in memory, a clock it moves itself and the family's fake
  device, which starts no programs. GitHub runs them on every push; on the device
  they're part of `noface selftest`.
- `tools/e2e`: scripts of touches played on a Kindle itself ([On a Kindle](#on-a-kindle)).

The scenarios compare screens with reference images, and where the test book's pages
break with recorded digests (`breaks.txt`), in `src/testdata/recorded/<model>/`, for
every model `zig build layouts` lays out, so a change that moves anything on any of
them is seen. The screens are the `Snapshot` list in `src/scenarios/harness.zig`:
among them a page, the toolbar, Aa's tabs, running, the library, a note's panel and a
picture shown whole. The last two are of `src/testdata/notes.epub`, a book with a
footnote and a picture, which a scenario opens with `.book = .notes`. An odd book a
scenario needs (one paragraph, only pictures, chapters sharing a file) it makes itself
with `src/scenarios/made_book.zig` and opens with `.custom_epub`. A book sent to
the Kindle, in Amazon's format with Amazon's positions, is written by
`src/testing/kindle/kfx_book.zig` from words of its own (`.book = .sent`); with it the
fake device answers the device's own places for it (`.device.reading_place`), so
`src/scenarios/kindle/elsewhere.zig` plays the place kept in step with the Kindle and
other devices, and the card offering another's.

When a screen changes on purpose, write new ones for each model
(`-Dlayout=<model>`), look at them, and convert them. When the page breaks move on
purpose, the scenario that compares them prints the new digests for `breaks.txt`. A
model added to `device.Model` starts from another's folder copied as its own, so it
builds; its screens are then written over and its digests put in as printed. Write
them on this computer, not on a device: a large screen's images don't fit a device's
`/tmp`.

```sh
zig build -Dlayout=<model> scenarios host-tools   # zig-out/bin/noface-scenarios-host
mkdir -p snaps && NOFACE_WRITE_SNAPSHOTS=$PWD/snaps zig-out/bin/noface-scenarios-host
for f in snaps/*.pgm; do
  zig-out/bin/pgm2png "$f" src/testdata/recorded/<model>/$(basename "$f" .pgm).png
done
```

### On a Kindle

`noface-launch e2e <folder>` (a full path) runs noface on the EPUBs in
`<folder>/documents`, keeping everything it writes, its log too, in `<folder>/data`, so
a test never touches the reader's own books, places or settings. It also switches the
device's own records off for the run (`sys/dry_run.zig`): no note or place written into
them, and no sync asked of Amazon, a wake's included. The next start on the reader's
own books switches them back on.

`tools/e2e` plays a script of touches against it and checks what noface logs and how
soon it draws. Each script in `tools/e2e/` covers one part of noface, with time budgets
for each step: `reader.e2e` every gesture the reader has, `library.e2e` every control
the library has, `running.e2e` running mode, `sheets.e2e` what opens over a book and the
library, `goto.e2e` paging Go To's list, `notes.e2e` a footnote's panel and a picture
shown whole, and `web.e2e` the web: a blog followed from its site's name, its posts
waiting under Articles till they're got, one deleted, the lists checked again, the list
on the Sources page, checked, shown alone and no longer followed, and an article saved
from its address; and `catalog.e2e` a book catalog: Project Gutenberg opened from
Sources, searched, a section, a book's page of its editions and an edition saved from
its row's Download, another's editions, its card and Download, saved in Catalogs and
shown in the library once the catalog is closed. Both need Wi-Fi and the sites up.
`web.e2e` needs Wi-Fi and the blog it follows up: its `online` step waits as long as
noface gives Wi-Fi to connect (a script before may have had it off for reading), then
passes over the rest of the script, the script passing, when the Kindle still isn't
connected, and its `log_within` steps wait longer than `log` does, as long as a fetch
may take. Every control is tapped by its name (`screens/places.zig`); what moves with
the text, a footnote's mark, a picture, a highlight's Delete bubble, is tapped where
noface's log says it drew it (`tap placed note`, `screens/placed.zig`); only words on a
page are tapped where they are. So the scripts follow the layout. `tour.e2e` plays the
README's tour, on a test folder of its own, outside `e2e all` ([How the tour was
recorded](#how-the-tour-was-recorded)). What a script may say is in [Scripts of
touches](#scripts-of-touches).

`e2e all <folder>` plays every script, built into the tool, each on the test folder it
needs, which it makes in `<folder>` with the test books built in too
(`src/testdata/books.zig`): `books/`, holding `Scenario Book.epub` and numbered copies
from `Scenario Book 02.epub`, one more book than a later library page holds, so the
library has two pages, and
`notes/`, holding `Notes and Pictures.epub`. Copy the tool to `/mnt/us` (a file made
executable in `/tmp` can't be run) and play them all, with the reader's own noface
stopped first and started again after:

```sh
kill -TERM $(pidof noface)                       # the reader's noface, stopped
/mnt/us/noface-e2e/e2e all /mnt/us/noface-e2e
/mnt/us/noface/noface-launch now &              # and started again
```

`e2e <script> <test folder>` plays one script, while one is being written, on a test
folder named after the shelf whose books it needs, such as one `all` made
(`/mnt/us/noface-e2e/books`), or `tour/`, whose `documents` and `data` are copied from
its `seed/` as they are: books and a reading history too large to build in.

For each script the tool wakes the Kindle and holds it awake, makes the folder's
`documents` and `data` fresh, its books written again, so nothing a run before saved
from the web or a catalog is left, starts noface on its books, waits for it to say it's idle on its
library, plays the script, and stops noface, also when a step fails; one script
failing doesn't stop the rest; a failed one's noface log is kept as
`<name>-failed.log` in the folder given, as the next script on its shelf starts its data
anew. In a test run noface logs `idle: lifted at <time>` each time it goes back to
waiting with everything it read handled, and after a tick that drew on its own, a
fetch's card showing what it found (`src/input/idle.zig`);
`still` and `shot` wait for that line, from after the last touch's lift, so the next
touch is never made before its screen is shown; after the power button they also give
the Kindle's own refresh as it wakes or sleeps its longest, which noface can't see. Each step prints `ok` or `FAIL`;
`drawn` steps print what they measured, and `shot` steps leave PGM screenshots in
`out`.

### Scripts of touches

Each line of an `.e2e` script is a step; `#` starts a comment. Every name in the script
is checked before its first touch, and the first step that fails stops the run, which
exits 1.

| Step | What it does |
|---|---|
| `tap <target>` | A finger down and up. |
| `hold <target> <ms>` | A finger down for `<ms>`. |
| `drag <target> <target> <ms> [<hold ms>]` | A finger moved from one to the other over `<ms>`, held still first for `<hold ms>` if given. |
| `power` | The power button, which locks or unlocks. |
| `log <text>` | A line with `<text>` logged since the last touch, within 10 s. |
| `log_within <ms> <text>` | The same, within `<ms>`. |
| `online` | Waits for Wi-Fi as long as noface gives it to connect; without it the rest of the script is passed over, and the script passes. |
| `drawn <ms> [<label>]` | The screen changed within `<ms>` of the last touch's lift: a speed check, right after its touch. It times the framebuffer, not the panel's own refresh after it. |
| `still` | Waits for noface to have done all the last touch asked, as its log says, and the screen to settle: noface drops a touch that lands before its screen is shown. |
| `shot <name>` | The screen once still, saved as `out/<name>.pgm`. |
| `wait <ms>` | A pause. |
| `mark <caption>` | The time now and `<caption>`, a line of `out/marks.txt` ([What fbrec and e2e write](#what-fbrec-and-e2e-write)). |

A target is `placed <what>`, where noface's log says it last drew what moves with the
text (`src/screens/placed.zig`), read as the step is played; or a control by the name
`src/screens/places.zig` lists it under (`toolbar.bookmark`, `key.s`, `card.3.0`); or
`<x> <y>`, for what isn't a control, like a word on the page.

### What fbrec and e2e write

`fbrec <seconds> <frames-per-second> <scale> <out-file>` keeps every `scale`-th pixel of
every `scale`-th row of the screen, reading only those rows, as the screen's memory is
slow. It writes `FBREC <width> <height>` and a newline, then
frames: each an 8-byte little-endian time in microseconds, on the monotonic clock
`touchsim` prints, and `width * height` bytes of gray. A frame the same as the one written
before it isn't written again, so a frame's time is when the screen first showed it, and
an e-ink screen, still most of the time, takes little room. The last frame taken is
written whatever it holds, so the recording says when it ended; one cut short at the
file's end is no frame. Fingers on the panel go to `<out-file>.touches`, a
line `<down|up> <time>` each, on the same clock.

`e2e` writes `marks.txt` on that clock too, a line for each:

- `<time> <caption>`: a part of the recording starts, shown under that caption till the
  next. A caption `-` leaves its part out, and one starting `x<n> ` shows it n times
  faster.
- `<time> ^`: a touch, its finger down at that time.
- `<time> =<ms> <label>`: the tap whose finger went down then, timed by `drawn`: from the
  finger down until the screen changed.

### Conformance suites

```sh
zig build conformance -- fetch   # download into ~/.cache/noface-conformance, build the EPUBs
zig build conformance -- run     # or: run epub, run pdf, run png, run unicode
zig build conformance -Dconformance-optimize=debug -- one pdf <file.pdf> <out dir> \
  ~/.cache/noface-conformance/bin/coregraphics   # one file, every frame of a crash kept
```

The W3C's EPUB 3 reading system tests, the pdf.js test corpus and PngSuite, run on a
Mac against noface's own code, each file in a child process with a time limit, its
pictures compared with what CoreGraphics draws; and Unicode's own tests of where lines
may break (LineBreakTest.txt), run in the tool itself. The report is `report.txt` in the
cache. The gates build the tool and run its own tests (`zig build conformance-test`),
never the suites.

`fetch` and `run` take options before them: `--cache <dir>` for another folder than
`~/.cache/noface-conformance`, `--jobs <n>` files at once, `--timeout-scale <n>` for a
slow build, and `--links <n>` for how many of the PDFs pdf.js only links to are
downloaded. The test files' licences are their own, so they stay in the cache.

- An EPUB test says what it's about itself (its `dc:coverage`, and
  `belongs-to-collection` for MUST, SHOULD, MAY or deprecated): scripting, media overlays,
  audio, video and deprecated tests are out of scope by that. One whose words a program
  can check passes or fails; every other is left for an eye, its first pages kept.
- A PDF is opened, read and shown page by page through the reader's own view, and its
  first pages drawn again at a fixed width and compared, block by block, with
  CoreGraphics' drawing: one that differs much looks wrong.
- A picture of PngSuite's must decode to CoreGraphics' grays within a step or two, over
  white where it's transparent; one whose name starts with `x` must be refused. The
  reference takes the samples as the file holds them, before any colour management, 16 bits
  by their high byte, as noface does: a picture CoreGraphics draws is colour managed.

Some rules in the code rest on pdf.js files rather than on a spec. A change to one is
checked against its files:

- **Families in the Macintosh glyph order** (`render/glyphs.zig` `mac_ordered_families`),
  each file's CIDs drawing its reference's letters read that way. Arial: issue15441,
  issue15977_reduced; Arial Black: issue5801; Times New Roman: issue11578_reduced,
  issue12418_reduced; Courier New: issue11915; Verdana: issue11242_reduced; Century Gothic:
  issue4722. Calibri keeps another order (its A is its fifth glyph), so no family is taken
  to keep this one unknown.
- **A code none of a font's maps knows** (`SfntMaps.glyph_of_code`): read in the Unicode map
  for issue5501, whose only map is a (0 0) one of its codes; taken as the glyph itself for
  issue5701, whose (3 1) map gives each code itself, and issue13107.
- **A page's own resources put over its ancestors' kind by kind** (`pdf/document.zig`
  `resources_over`), where 7.7.3.4 has a page's own stand for them whole: issue5954. A name a
  page's own resources give is never read above it, so a page that gives all it uses draws the
  same.
- **A reference to a generation later than the one in use** (`pdf/document.zig` `locate`) read
  as the one in use, where 7.3.10 has it undefined: issue7496. One to an earlier generation is
  to nothing.
- **The document's own memory beside a cover** (`render/cover.zig` `document_bytes`): the
  covers of 1,150 of the files each left more than that unused, so it's ample.

### Fuzzing

```sh
zig build fuzz -- png 300000 7                                   # a format's own files, changed
zig build fuzz -- pdf 200000 7 ~/.cache/noface-conformance/pdfjs # or a corpus folder's
zig build fuzz -- pdf replay fuzz-pdf-crash.bin                  # one saved input again
```

The formats are `ccitt`, `epub`, `jbig2`, `jpeg`, `jpx`, `pdf`, `png`, `svg`, `webp`
and `zip`. A run stops at the first input that crashes, hangs, leaks or reads a file
wrong, and saves it as `fuzz-<format>-<why>.bin`. A seed makes the same run again, and
inputs that once broke a reader run first, every time. After the seed and the corpus
folder comes the longest an input may take, in milliseconds of processor time. A short
run of each format is one of the unit tests.

Each format is a module of its own in `tools/fuzz/`, which makes its inputs from the
seed and their number alone and runs them through noface's real entry points with the
device's memory: any error those return is the input's, and a crash, a hang, a leak or a
wrong answer is noface's. `common.zig` holds what they share, and `mutate.zig` the plain
damage every format takes; damage of a format's own shape is its module's:

- Pictures (`pictures.zig`): each decoded straight, at a scale and size its own bytes
  choose, then through the picture layer, as it is and deflated as a book may keep it,
  which must agree. JPEG, JPEG 2000 and WebP files also have their segments, tile-parts or
  chunks dropped, repeated and swapped; a PNG's data is deflated again and split over
  other chunks.
- `svg`: a number made one at a float's edges, or markup repeated elsewhere. One the
  reader gives a size must be drawn, and drawn as a cover.
- `ccitt` and `jbig2`: decoded straight, in ways that must agree with each other, then
  drawn as a PDF's picture.
- `zip`: a record's field changed, or the archive written again; each deflated file must
  read exactly as the standard library inflates it.
- `epub`: a book damaged as an archive, or one file inside it, then read as the library
  reads it, opened, and its pictures drawn.
- `pdf`: whole PDFs of every part noface reads, with numbers and names at their edges, or
  a corpus's files, changed in a few places: their title and objects read, then opened and
  their first pages shown. The first input to run out of its memory is saved, as
  `fuzz-pdf-memory-<entry>.bin`, and the run goes on.

An input's time is the processor's, so a busy computer doesn't count, and the limit is
the device's time for a page, or for the few pages of a `pdf` input that are drawn, on a
computer faster than any device: it finds hangs and gross slowness, never an input slow only
on the device.

A format's own files (`src/testdata/fuzz.zig`) are small, and each damaged from there. The
pictures in `src/testdata/pictures/fuzz/` were made for this, of shapes and noise, and are
named for their size and how they're kept:

- JPEG: `b` (baseline) or `p` (progressive) with the chroma sampling, `gray`, `rgb`,
  `cmyk`, Adobe's marker late (`late_app14`), restarts at every MCU (`rst1`) or in a
  progressive file (`prst`), optimized tables (`optrst`), several scans (`seq3`) and a
  custom progression (`pcustom`).
- PNG: gray (`L`), palette (`P`), colour, and colour with alpha (`RGBA`).
- JPEG 2000, codestreams (`.j2k`) and files (`.jp2`): gray, RGB and RGB with alpha,
  reversible or `lossy` (with a region of interest), in `tiles` and precincts, every
  code-block style at once (`modes`), packets with SOP and EPH, components `subsampled`,
  and progression changes over tile-parts (`poc`).
- WebP: `lossy` with the normal and the simple filter (`simple`), `segments`, alpha raw
  and coded, 4 token `partitions` (libvpx's), `lossless` with and without alpha, a colour
  table (`palette`), and an `animation` whose first frame lies inside its canvas.

### Benches

Each bench is built for this computer (`_host`) and for the device, and prints a table.

`zig build pdf-bench` makes `pdf_bench <file.pdf> [pages] [CJK face] [page broken down]`.
It times each stage of opening and reading a PDF in milliseconds, through the reader's own
view: the file read, its document opened, every page's text read, the book's box found
(from the text's ink, or from sample pages drawn), each page measured, drawn and its words
found, the library's cover, and what the reader saves of the book, saved and read back. A
page asked to be broken down, counted from 1, is drawn again with its letters made afresh,
with them all kept, and with only its fonts and pictures kept, so the difference says
where its time goes. The CJK face is read from the file given, or else from where the
reader finds it. It writes only the saved files, in the folder it's run in, and removes
them after.

`zig build picture-bench` makes `picture_bench <picture>...`: each picture made into a
library cover, decoded whole, and its file read alone, in milliseconds. Each is the least
of a few runs, as the device's other work only ever adds to one.

`zig build tools` makes `walk_bench_host`, and `walk_bench_safe` for the device, with the
app's own safety checks. It walks pages each of one kind of operator that draws nothing,
and prints the turns and bytes of each, the nanoseconds a turn takes past an empty page's,
and what a piece of a page's work is on the device. `turn_work` and `byte_work` in
`src/pdf/walk.zig` are those turned into pieces.

## Which devices

The devices noface supports are listed in [DEVICES.md](DEVICES.md), the one list of
them. A release carries one zip per model that's been run through `e2e all` on a real
one (`src/model/models.zig` `shipped`); `zig build layouts` only shows a layout fits.
DEVICES.md's supported table is checked against `shipped` by a test in
`tools/zip_table.zig`, which writes the release's table the same way and prints the
table to paste when they differ.

## Saved data

What noface saves on the device carries a version in each store's head. When a change
alters what a store holds or how it works it out, raise that store's version with a
note saying why, and record its print again where it has one (its test prints the new
one and fails until it's recorded). Each store gets one raise per release. A reader's
files of an older version are made again once, unless the store says its older lines
still read as they are (`source_lines.zig` `Keyed.older`), as the folders' files do,
whose loss would move a source's books out of its folder.

| Store | Version |
|---|---|
| A book's page breaks | `layout_version` in `src/screens/reader/page_store.zig` |
| A PDF's pages | `version` in `src/screens/reader/fixed_store.zig` |
| The library's index | `file_format` in `src/library/index.zig` |
| A book's cover, and how a page is drawn | `drawn_by` in `src/render/cover.zig` |
| The PDF page a book was left on, as shown | `version` in `src/screens/reader/shown_store.zig` |
| The reading lists followed and the catalogs browsed | `version` in `src/source_lines.zig` |
| The folder a reading list's or a catalog's books are saved in | `folders`' `version` in `src/reading_lists.zig` and `src/opds_catalogs.zig` |
| The books saved from catalogs | `saved`'s `version` in `src/opds_catalogs.zig` |

## The one dependency

uucode, Unicode's tables in Zig, is pinned in `build.zig.zon` by commit and hash, and
fetched by `zig build` into Zig's cache the first time (its tables are generated
then, in a few seconds, and cached). Only `src/text/unicode.zig` imports it, and only
the fields in build.zig `unicode_fields` are built in; a field used without being
listed is a compile error naming it. To move to a newer uucode, read what changed
upstream since the pinned commit, then
`zig fetch --save=uucode git+https://github.com/jacobsandlund/uucode#<commit>`, and
run the gates and `e2e all` on a Kindle: a new Unicode version can fold a few more
letters, so a dictionary built before it is rebuilt with `build_dictionary` to match.
uucode doesn't carry the line breaking classes, so `src/text/line_break_classes.bin`
is made from the same version's `LineBreak.txt` by `line_break_table` (one u32 a run of
code points of one class, the file's `@missing` class where it names none), and the
conformance suite's test file (`tools/conformance/unicode_suite.zig`) moved to that
version too:

```
zig build host-tools
curl -LO https://www.unicode.org/Public/<version>/ucd/LineBreak.txt
zig-out/bin/line_break_table LineBreak.txt src/text/line_break_classes.bin
```

## Reading a crash

The app on the Kindle carries no symbols, so a crash logs where it came from as
addresses, in `noface.log`: why (`panic: <why>`, or `Segmentation fault`, `Bus error`,
`Illegal instruction` with the address read), then `crash in build <id> at: 0x… 0x…`,
the innermost first (`src/sys/crash.zig` walks the frame pointers the app is built
with). The app is built once with its symbols and lines, and the Kindle's copy is
that file stripped (`tools/strip.zig`), so the code is the same, byte for byte, and
both carry the same build ID. `zig build` writes it as `zig-out/bin/noface-symbols`
beside `zig-out/bin/noface`, and each release carries it as
`noface-<version>-<model>-symbols`. Read the addresses in the one whose build ID is
the crash's (LLVM's tools: `brew install llvm` on a Mac, which leaves them out of the
`PATH`):

```sh
llvm=$(brew --prefix llvm)/bin
$llvm/llvm-readelf -n noface-symbols | grep "Build ID"   # the same as the crash's
$llvm/llvm-symbolizer --obj=noface-symbols --inlining 0x2a1f3 0x3b0c7
```

## Packaging and releases

`zig build package -Dversion=1.2.3` builds everything and packs one zip per shipped
model, `zig-out/noface-1.2.3-<model>.zip` (`tools/package.zig`), laid out for that
model's screen, and `zig-out/ZIPS.md`, the table of them (`tools/zip_table.zig`).
Pushing a tag like `v1.2.3` has GitHub build and publish them
(`.github/workflows/release.yml`), with one `SHA256SUMS` for all, and notes made of
`docs/releases/1.2.3.md`, the table, and `docs/RELEASE_NOTES.md`. The dictionaries are
built and published by hand from the Actions tab (`dictionaries.yml`).

A zip's paths are those on the device's drive, the folder a computer sees over USB:
build.zig's `family_builds` row places each file by its path on the device
(`on_drive`), so it lands where the family's `storage` says. Nothing in a zip shares a
name with a folder already on the drive, as Finder replaces such a folder rather than
adding to it, which for `documents` would delete the books. On the Kindle the zip holds `noface/`, the app, and `noface.sh` loose,
which the reader copies into `documents`. That file, `device/kindle/noface.sh`, a
one-line shim that runs `noface-launch`, ships in the app's folder too: each start, the
Kindle's `launch.before_start` copies it to `documents/noface.sh`, which the library
lists as noface (by the `# Name:` and `# Icon:` lines of its header) and runs when
tapped, and, where KPM is installed, to `kmc/kpm/packages/noface/launch.sh`, for
`;kpm launch noface`, wherever either is missing or an older version's
(`src/kindle/kept_copy.zig`, which also keeps the startup file). KPM's package also
ships in the app's folder, as `noface/kpm/noface/launch.sh`, for a first start where the
library doesn't list scripts: copied into `kmc/kpm/packages`, `;kpm launch noface`
starts noface before it has ever run.

`noface-launch` (`src/launch.zig`) is a
program of its own, apart from the app, so nothing the app does can take it down. It
writes the book list, pauses the device's own screens, runs noface with its output in
`noface.log`, and puts the screens back however noface ends (it leaves, crashes, is
killed, or hangs: a watchdog ends noface when its heartbeat stops for 2 minutes with
the device awake), then the radio noface turned off. A crash of the launcher itself
puts both back too, from its panic handler. The first launch of each version from
the device's own launcher runs `noface doctor` first (`src/launcher/first_run.zig`),
its report written to `noface-data/doctor.txt` whether it passes or not, so a device
report can attach it; noface starts only if the doctor passes, and the version is
noted in `noface-data/doctor-passed` so its later launches start at once. If the
doctor fails, the family's `launch.notice` says on the device's own screen that noface
can't run and where the report is (the Kindle prints it with `eips`), and nothing is
paused or started. `noface-launch now` and `autostart` don't check. What runs and
watches noface, the first launch's check and the boot crash guard are in
`src/launcher/`, given the family's parts; what differs
between devices is the family's `launch`, `home`, `power`, `catalog` and `storage`.

What it does goes by its first argument:

- `launched`, any other argument, or none: from the device's own launcher (the family's, as
  its starter in `device/<family>/` calls it). It returns at once, and opens noface once
  that launcher has drawn its screen (`start_wait_ms`).
- `now`: the same without the wait or the doctor, over SSH or after an update.
- `autostart`: from the device's startup file, at boot (`src/launcher/boot_guard.zig`).
  First it puts back a radio a hard restart mid-book left off. If the reader asked for
  noface at boot, it opens it once the device's own home has had its time to draw
  (`boot_wait_ms`), beside the boot, unless it failed to start three boots in a row.
- `export`: writes the device's book list (its family's catalog).
- `e2e <dir>`: noface on the test books in `<dir>/documents`, keeping what it writes in
  `<dir>/data`, for end-to-end tests on the device (`tools/e2e.zig` plays them). The
  reader's books, places and settings are never touched: it starts as any start does, so it
  still writes the device's book list, but nothing goes into the device's own records, and
  no sync is asked (`src/sys/dry_run.zig`).

What it prints goes to `noface-data/launch.log`; noface's own output to `noface.log`.

Opening noface as the Kindle starts installs `/etc/upstart/noface-autostart.conf`,
after asking; at boot it runs `noface-launch autostart`. Three failed starts in a row
turn it off again by themselves.

## Dictionaries

The Kindle's own dictionaries are DRM protected, so noface uses Wiktionary instead.
Build the files from the extracts at [kaikki.org](https://kaikki.org):

```
zig build host-tools
curl -LO https://kaikki.org/dictionary/English/kaikki.org-dictionary-English.jsonl.gz
curl -LO https://kaikki.org/dictionary/Portuguese/kaikki.org-dictionary-Portuguese.jsonl.gz
zig-out/bin/build_dictionary kaikki.org-dictionary-English.jsonl.gz dict-en
zig-out/bin/build_dictionary kaikki.org-dictionary-Portuguese.jsonl.gz dict-pt
```

A word keeps at most three parts of speech with three senses each, every sense cut to
about 200 characters, its obsolete, archaic and rare senses last. Definitions are in
English in every extract. An inflected form keeps its own short gloss ("simple past of
run") and a line `=run`, so noface shows the base word's meaning too; a form Wiktionary
lists only inside its base word's entry, as most Portuguese plurals and verb forms, is
added the same way. Words are folded into keys as noface's search folds them. The text is
Wiktionary's, under CC BY-SA 4.0 and the GFDL.

Then put `dict-en` and `dict-pt` in `/mnt/us/noface-data/`. A book's language is
worked out from its text.

## Chinese, Japanese and Korean PDF tables

The CMaps and character collections a PDF's CJK text is read by (`src/pdf/cjk/`) are
made from Adobe's own files by `cjk_tables`, which reads them with noface's own readers of
a PDF's CMaps. A CMap's table is stored as the codes it changes of its `base`'s
(`src/pdf/cjk.zig`): one set down (`-V`) changes a few dozen of the one set across, and a
UTF-16 one a few of the UCS-2 one's, where whole tables would be the most of noface's
program. Each collection's table is the first character of each of its CIDs, a
little-endian u32, 0 for none. The faces such text is drawn in are described at the top of
`src/render/stand_in.zig`.

```
zig build host-tools
curl -L https://codeload.github.com/adobe-type-tools/cmap-resources/tar.gz/refs/heads/master | tar -xz
curl -L https://codeload.github.com/adobe-type-tools/mapping-resources-pdf/tar.gz/refs/heads/master | tar -xz
zig-out/bin/cjk_tables cmap-resources-master mapping-resources-pdf-master src/pdf/cjk
```

## How the speed comparison was measured

`docs/speed.gif`, and the video it's made from, `docs/speed.mp4`, were recorded on a
Kindle Paperwhite 12th gen with `tools/fbrec`, the screen's memory 30 frames a second,
each frame with its time. Both readers do the same steps in Project Gutenberg's edition
of *Pride and Prejudice*, with Hugh Thomson's 1894 illustrations, starting from its
cover: four page turns, the toolbar, the contents, Chapter V, and two more page turns.
`tools/xtap` tapped the stock reader, logging each finger down on the recorder's clock;
`tools/e2e` played the same steps on noface, its `drawn` check timing each from the
finger's lift, to which the tap's 80 ms down is added. A step's time runs from the
finger down until its screen is last drawn before the next tap: the stock reader draws
some steps in stages (its chapter jump first closes the contents, then shows the
chapter), and the time is to the last of them. The e‑ink panel's own refresh follows
and takes the same time in both, so it's left out.

## How the tour was recorded

`docs/tour.gif`, the tour at the top of the README, is the real noface on a Kindle
Paperwhite 12th gen, recorded from the screen's memory by `tools/fbrec` while
`tools/e2e` played `tools/e2e/tour.e2e`: the library and a series, a book found and
opened, its contents, page turns, a line highlighted, the start of each word in bold,
running mode, the reading stats, a PDF, a web page saved from its address, a blog
followed by its feed's address and its new posts got, and a book downloaded from
Project Gutenberg's catalog.

It plays on a test folder of its own, `tour/`, never the reader's books. `tour seed`
(`tools/tour.zig`) makes it on this computer with `curl`: Project Gutenberg's EPUBs of
books in the public domain in the United States, a series among them named as a shared
library names its files, and Silvanus P. Thompson's *Calculus Made Easy* as Gutenberg's
PDF, each under the Project Gutenberg License its file carries and none committed; a
reading journal of the weeks before today, so the stats have days to shade; and the
script. `tools/e2e` copies the folder's `seed/` in as the run starts, the files' dates
kept, which order the library.

Every word the tour shows is free to show. The web page it saves is NASA's history of
Apollo 11 (`nasa.gov/history/apollo-11-mission-overview`), and the blog it follows is
NASA's space station blog, by its feed (`nasa.gov/blogs/spacestation/feed`): NASA's
own writing, a work of the United States government and so in the public domain there,
which NASA's media usage guidelines let anyone use in a factual way that doesn't imply
its endorsement, naming NASA as the source, as this does. The NASA insignia isn't
public domain, and neither is the occasional picture NASA shows by a third party's
leave, marked with its owner's name: before a tour GIF is committed, look at the post
it opens for either. The steps on the web need Wi-Fi and the sites up, as `web.e2e`
and `catalog.e2e` do.

On this computer, the tools for the Kindle and for here, and the test folder (about
50 MB), sent with tar so the books keep their dates. Build them for the model that
records, `-Dlayout=<model>` if it isn't the Paperwhite 12th gen: `tour gif` reads the
status strip's height from the layout it was built for, and refuses a recording of
another screen.

```sh
zig build tools host-tools
zig-out/bin/tour seed zig-out/tour
for tool in e2e fbrec; do
  cat zig-out/bin/$tool | ssh root@kindle "cat > /mnt/us/noface-e2e/$tool.new &&
    chmod +x /mnt/us/noface-e2e/$tool.new && mv /mnt/us/noface-e2e/$tool.new /mnt/us/noface-e2e/$tool"
done
tar -C zig-out -cf - tour | ssh root@kindle 'tar -xf - -C /mnt/us/noface-e2e'
```

On the Kindle, on Wi-Fi, with the reader's noface stopped first and started again
after, detached, so a dropped connection doesn't stop it halfway. `fbrec` keeps every
second pixel of every second row, 25 frames a second, writing a frame only when the
screen changed, for at most 20 minutes; the frames go to the user drive, as `/tmp` is a
small RAM disk the Kindle needs. The tour takes about ten minutes, most of it the fetches
from the web, and its recording a few hundred megabytes, so leave a gigabyte free:

```sh
df -h /mnt/us
kill -TERM $(pidof noface)
cd /mnt/us/noface-e2e && nohup sh -c '
  ./fbrec 1200 25 2 /mnt/us/noface-e2e/tour.fbrec & recorder=$!
  ./e2e /mnt/us/noface-e2e/tour/tour.e2e /mnt/us/noface-e2e/tour
  kill $recorder
  /mnt/us/noface/noface-launch now' > /mnt/us/noface-e2e/tour.log 2>&1 &
```

`tour.log` says how each step went; every step must pass. The recording is
`/mnt/us/noface-e2e/tour.fbrec`, and the marks of where each part starts, each with its
caption, `/mnt/us/noface-e2e/tour/out/marks.txt`, with each touch and each timed tap.
fbrec's own `tour.fbrec.touches` stays empty: it reads the touch panel's events, and
`tools/e2e`'s touches, sent through touchsim, aren't among them, so the marks are where
the touches are known. Copy the recording and the marks here, then delete the
recording from the Kindle:

```sh
ssh root@kindle 'cat /mnt/us/noface-e2e/tour.fbrec' > zig-out/tour.fbrec
ssh root@kindle 'cat /mnt/us/noface-e2e/tour/out/marks.txt' > zig-out/tour.marks
ssh root@kindle 'rm /mnt/us/noface-e2e/tour.fbrec /mnt/us/noface-e2e/tour.fbrec.touches'
zig-out/bin/tour gif zig-out/tour.fbrec zig-out/tour.marks docs/tour.gif
```

`tour gif` (`tools/tour/film.zig`) writes the GIF itself, the same from the same
recording. Each part is shown under a band with its caption, in Liberation Sans Bold,
the face noface carries for PDFs. Its pixels are the panel's 16 grays, each of the
screen's grays put to the nearest of them, as the panel shows it, so no dithering is
needed. Each frame lasts as long as the screen showed it, with these exceptions. A still
screen is held 1 s at most, the screen a part ends on 1.8 s: the pauses between the
script's taps are cut short, and each part's result stays long enough to read. A part
with a still screen of over 4 s, longer than the script ever waits, so a wait for the
web, says "waits cut" in its band. A part the script marks `x<n>`, typing or waiting on
the web, plays n times faster and says "n× speed" in its band. And a part marked `-` is
left out: the steps between the parts shown, and the quick panel, which shows the Wi-Fi
network's name. Page turns, the reader's screens and everything else that moves in a
part without a speed play at their recorded speed.

Each tap the script times with `drawn` shows its time on the band's right, beside the
step's name, "Page turn · 94 ms", from the first screen it drew until the next touch.
It's measured as the README's page turn is ([How the speed comparison was
measured](#how-the-speed-comparison-was-measured)): from the finger down until the
step's screen is complete. `drawn` times the first change, from the lift, and the tap's
80 ms down is added (`touchsim.tap_ms`); that's when the screen is complete only for a
step drawn once, so `tour gif` shows the time only where the recording confirms it: the
screen drew once before the next touch, and its last change came within the time shown
and one frame of the recording. Changes in frames one after another are one draw, the
recorder reading it as it was drawn, and changes confined to the status strip, its
clock, are none (`style.status_height`, scaled as the recorder scaled the screen). A step
drawn in stages, such as Bold word starts switching on before the page is laid out
again, or one that fills in over frames after its first, has no time shown; `tour gif`
lists those it leaves out. From the tour's first mark, `tools/e2e` writes each touch's
finger-down time, taken just as the finger goes down, and each timed tap's time to the
marks file, on the recorder's clock, each written once the touch's timing is done. A hold's or a drag's finger
stays down by design, so neither is timed. A part shown faster shows no time, as its
screens' times there aren't the real ones.
