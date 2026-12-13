# Developing noface

## Style

noface follows Tiger Style, checked by `zig build check`: see
[TIGER_STYLE.md](TIGER_STYLE.md).

## Building

Needs [Zig](https://ziglang.org) 0.17.

- `zig build`: the app (`zig-out/bin/noface`), its launcher (`noface-launch`) and the
  picture helper (`jxr2pgm`), for the model the build is laid out for (32-bit ARM,
  static).
- `zig build test`: unit tests.
- `zig build check`: the ownership boundaries below, that every file with tests
  is listed in `src/tests.zig` (a file left out would have its tests never run),
  `zig fmt`, and Tiger Style with zero tolerance: any break anywhere fails, listed by
  file and line, short of an exception marked in the code with its reason
  ([TIGER_STYLE.md](TIGER_STYLE.md#how-its-kept)).
- `zig build scenarios`: scripted runs of the real app (see Tests).
- `zig build tools`: development tools, also for the device.
- `zig build layouts`: the whole interface laid out for every other model's screen
  (`device.Model`, a 167 dpi screen among them, and the pretend reader), built, with
  the unit tests and the scenarios run on each: a test takes its numbers from the
  layout, never one model's pixels. Every layout checks as it's built that it fits
  (nothing overlaps or runs off the screen, every control takes a fingertip), so a
  build that passes fits that model. Sizes are
  points turned into pixels by the screen's density (`src/ui/style.zig`), never pixels.
  A build is laid out for one model, `-Dlayout=<model>` (the Paperwhite unless
  asked), and starts only on that one's screen.
- `zig build gates`: all of the above at once, as every change passes before it's
  committed. Its exit status is the answer: read that, not what scrolls past.
- `zig build conformance -- fetch`, then `-- run`: public EPUB, PDF and PNG test
  suites run against noface's code on a Mac, opt-in and not a gate (see
  [Conformance suites](#conformance-suites)); the tool's build and its own unit tests
  are gates.
- `zig build fuzz -- <ccitt|epub|jbig2|jpeg|jpx|pdf|png|svg|webp|zip> [iterations] [seed] [corpus folder] [input ms]`,
  or `-- <format> replay <file>`:
  inputs made to break a format's readers, run until one crashes, hangs, leaks or reads
  a file wrong (see [Fuzzing](#fuzzing)); a short run of each is part of `zig build test`.
- `zig build clean`: empties the build cache (`.zig-cache`). Zig keeps every version
  it has built and never removes one, so it grows by gigabytes as the code changes;
  everything is rebuilt as it's next needed.
- `zig build host-tools`: the tools that run on this computer, in `zig-out/bin`: the
  dictionary builder, the snapshot converter, the packer, the release's table of
  models, the symbol stripper and the CJK tables' maker.
- `zig build package -Dversion=1.2.3`: the release zips, one per shipped model (see
  Packaging).

Before pushing, run them all; CI does the same (`.github/workflows/ci.yml`).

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
launcher did. `zig build tools` makes the
development tools for the Kindle too: copy one over and run it there (for instance
`fbcap` to capture the screen, `touchsim` to tap it). Keep their output out of `/tmp`
when it's large: it's a small RAM disk the Kindle needs for itself.

To try it end to end without touching the reader's own books, places or settings,
`noface-launch e2e <folder>` (a full path) runs noface on the EPUBs in
`<folder>/documents`, keeping everything it writes, its log too, in `<folder>/data`.

`tools/e2e` plays a script of touches against it and checks what noface logs and how
soon it draws: `tools/e2e/reader.e2e` takes every gesture the reader has (turning by
tap and swipe, the toolbar, a bookmark, the quick panel, looking up and highlighting,
locking, Home) with time budgets for each, and `tools/e2e/library.e2e` every control
the library has (paging, the filter, each sort, stats, search typed on its keyboard, a
book's actions, the quick panel), `tools/e2e/running.e2e` running mode (turned on
from Aa's Themes tab: its phrases, its taps, a drip let go, pausing, the card, and
stopping from it), and `tools/e2e/sheets.e2e` what opens over a book and the library
(a book's series list, Go To, the chapter skips, the book's search, the ⋮ menu and its
Go to page, Aa's tabs, themes and switches). Every control is tapped by its name
(`screens/places.zig`); what moves with the text, a footnote's mark, a picture, a
highlight's Delete bubble, is tapped where noface's log says it drew it
(`tap placed note`, `screens/placed.zig`); only words on a page are tapped where they
are. `tools/e2e/goto.e2e` bookmarks one page more than Go To's list holds and pages
the list on and back, and `tools/e2e/notes.e2e` opens a footnote's panel and shows a
picture whole.

`e2e all <folder>` plays every script, built into the tool, each on the test folder it
needs, which it makes in `<folder>` with the test books built in too
(`src/testdata/books.zig`): `books/`, holding `Scenario Book.epub` and numbered
copies from `Scenario Book 02.epub`, one more book than a later library page holds, so
the library has two pages (copies past those, left by an older build, are removed),
and `notes/`, holding `Notes and Pictures.epub`. Copy the tool to `/mnt/us` (a file made executable
in `/tmp` can't be run) and play them all, with the reader's own noface stopped first
and started again after:

```sh
kill -TERM $(pidof noface)                       # the reader's noface, stopped
/mnt/us/noface-e2e/e2e all /mnt/us/noface-e2e
/mnt/us/noface/noface-launch now &              # and started again
```

`e2e <script> <test folder>` plays one script, while one is being written, on a test
folder whose `documents/` already hold its books, such as one `all` made
(`/mnt/us/noface-e2e/books`).

For each script the tool wakes the Kindle and holds it awake, makes the folder's
`data` fresh, starts noface on its books, waits for it to say it's idle on its
library, plays the script, and stops noface, also when a step fails; one script
failing doesn't stop the rest. In a test run noface logs `idle: lifted at <time>` each
time it goes back to waiting with everything it read handled
(`src/input/idle.zig`); `still` and `shot` wait for that line, from after the
last touch's lift, so the next touch is never made before its screen is shown. Each step prints `ok` or `FAIL`; `drawn` steps print what they
measured, and `shot` steps leave PGM screenshots in `out`.

## Which devices

The devices noface supports, and those it's working towards, are listed in
[DEVICES.md](DEVICES.md), the one list of them. A release carries one zip per model
that's been run through `e2e all` on a real one (build.zig `shipped`); `zig build
layouts` only shows a layout fits. A model joins `shipped` and DEVICES.md's
supported table together.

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
Kindle, `zig-out/noface-1.2.3-<model>.zip` (`tools/package.zig`), laid out for that
Kindle's screen, and `zig-out/ZIPS.md`, the table of them (`tools/zip_table.zig`).
build.zig's `shipped` lists the Kindles: one joins only after `e2e all` passed on a
real one. Pushing a tag like `v1.2.3` has GitHub build and publish them
(`.github/workflows/release.yml`), with one `SHA256SUMS` for all, and notes made of
`docs/releases/1.2.3.md`, the table, and `docs/RELEASE_NOTES.md`'s install steps.
The dictionaries are built and published by hand from the Actions tab
(`dictionaries.yml`).

On the Kindle, the app lives in `/mnt/us/noface/` and opens with `;kpm launch noface`
(the launcher entry is `kmc/kpm/packages/noface/launch.sh`, a one-line shim that runs
`noface-launch`). What noface keeps lives in `/mnt/us/noface-data/`, so replacing the
app folder never loses anything.

`noface-launch` (`src/launch.zig`) is a program of its own, apart from the app, so
nothing the app does can take it down. It writes the book list, pauses the device's
own screens, runs noface with its output in `noface.log`, and puts the screens back
however noface ends (it leaves, crashes, is killed, or hangs: a watchdog ends noface
when its heartbeat stops for 2 minutes with the device awake), then the radio noface
turned off. A crash of the launcher itself puts both back too, from its panic
handler. What runs and watches noface, and the boot crash guard, are in
`src/launcher/`, given the family's parts; what differs between devices is the
family's `launch`, `home`, `power`, `catalog` and `storage`.

"Open noface when the Kindle starts" (Aa > More) installs
`/etc/upstart/noface-autostart.conf` itself, after asking; at boot it runs
`noface-launch autostart`. Three failed starts in a row turn it off again by
themselves, and the Kindle button in the drag-down panel always returns to the stock
home screen.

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

Then put `dict-en` (about 95 MB) and `dict-pt` (about 38 MB) in `/mnt/us/noface-data/`.
A book's language is worked out from its text.

## Chinese, Japanese and Korean PDFs

A PDF's Chinese, Japanese or Korean text is read through Adobe's tables, carried in the
program (`src/pdf/cjk/`, about 1.2 MB): each CMap PDF predefines (`90ms-RKSJ-H`,
`UniGB-UCS2-H` and the rest of ISO 32000-1's table 118), which splits a string into
codes and gives each its CID, and each collection's CIDs' characters (`Adobe-Japan1`
and the other three), which a font without a `ToUnicode` map is read by. A CMap is
stored as what it changes of another's (`src/pdf/cjk.zig` `predefined`, its `base`),
so a vertical CMap or a UTF-16 one costs a few kilobytes. They are made from Adobe's
own files by `cjk_tables`, which reads them with noface's own CMap readers:

```
zig build host-tools
curl -L https://codeload.github.com/adobe-type-tools/cmap-resources/tar.gz/refs/heads/master | tar -xz
curl -L https://codeload.github.com/adobe-type-tools/mapping-resources-pdf/tar.gz/refs/heads/master | tar -xz
zig-out/bin/cjk_tables cmap-resources-master mapping-resources-pdf-master src/pdf/cjk
```

Text in such a font that the file doesn't embed is drawn in Noto Sans CJK JP Regular
(`src/render/stand_in/cjk/`), which a release carries beside the app
(`/mnt/us/noface/NotoSansCJKjp-Regular.otf`, 16.5 MB) and the app maps as it starts
(`setup.stand_in_faces`): it is never read whole, only the pages of it that the glyphs
drawn are found in, which the system lets go of as it needs. Each region's forms of
the ideographs come from the face's own `locl` substitutions (`gfx/truetype.zig`
`Localized`). Without the file, those characters are left out, as before it.

A ZapfDingbats font (one of the 14 standard fonts, 9.6.2.2) is read by its own
encoding (annex D.6, `src/pdf/encodings.zig` `zapf_dingbats`) and its own glyph names
(Adobe's ITC Zapf Dingbats Glyph List, `src/pdf/glyph_list.zig` `dingbats_entries`),
and drawn where the file leaves it out in Noto Sans Symbols 2 Regular
(`src/render/stand_in/symbols/`), which a release carries and the app maps the same
way (`/mnt/us/noface/NotoSansSymbols2-Regular.ttf`, 0.7 MB). Its circled digits, three
arrows and the crosses from U+271D on aren't in that face, and are left out.

## Reading places on a device

Where a book was left is kept by the device's own software too, so its reader and
other devices go on from noface's place, and noface from theirs. `src/platform.zig`
picks each device family's code for it at build time (`model/families.zig` `Family`);
every family's module has the same declarations, which the build checks for all of
them. The reader only sees places in its own numbering (`model/place.zig`): one asked
once as a book opens, which is taken when this device's own reader made it later than
noface's save, and offered on a card when another device did; and noface's own, kept
as the book closes or the device locks, stamped with its save's time so it never reads
back as a later one.

On a Kindle (`kindle/reading_place.zig`, found on firmware 5.20) a book's places are
rows of its annotation database:

- `kindle.local_most_recent_read` (dataset 8, in `nonsyncable_annotations`): this
  Kindle's own, never sent.
- `kindle.most_recent_read` (dataset 4) and `kindle.last_read` (dataset 9, the furthest
  read, which only moves forward): Amazon's, from every device, with the device's name
  (`Local` for this Kindle). They're sent from the `local_edit` outbox, a row the same
  shape as Amazon's own, as highlights are.

A book is named as the database already names it: its dataset id (whose last digit is
whether you own it) and its `book_data` are copied from its own rows, so one the Kindle
has never named is left alone. The database is asked once, read-only, with a short wait
for a write: a reader that holds it makes the stock reader's own saves fail. The stock
reader on the same Kindle opens at a place of its own, in each book's `.sdr` sidecar,
not at these, so a place noface keeps reaches it only through Amazon.

The library shows a place made on another device too, without opening the book. The
catalog export (`noface-launch export`, run as noface starts, as the Kindle wakes and
whenever the library sees the Kindle's catalog change) copies the database to RAM, as
it copies the catalog, and
lists each book's latest `kindle.most_recent_read`: its position and time. Each time
noface saves a place it also saves where the book ends in the device's numbering
(`outside_end` in the book's state file), and the library turns a place newer than
both the stock reader's and noface's into a percent by it (`library/builder.zig`
`merged`). A book noface hasn't opened since has no end saved and shows the catalog's
percent.

## Layout

Code is split by who owns it. `zig build check` fails if a file imports across these lines.

- `src/kindle/`: everything that knows Amazon: the KFX format, lipc services, the
  store, annotation sync, the catalog export, fonts, and the Kindle's own event
  sources (`events.zig`: powerd's and the USB watchers, the power key). Reached only
  as "Device families" below says.
- `src/epd/`: the e-ink screen on any device: the framebuffer (`fb.zig`) and the
  screen drawn into it (`screen.zig`). Screens ask for a kind of refresh (`.page`,
  `.screen`, `.flash`, `.quick`, `.clock`, `.clean`); the panel driver turns those into
  its waveforms.
- `src/panels/`: each panel driver: `kindle_hwtcon.zig`, MediaTek's, on every Kindle
  noface knows, and `pretend.zig`, the pretend reader's.
- `src/input/`: touch input on any device: what touches become (`action.zig`), how a
  screen takes them (`modes.zig`), the thumb zones (`touch.zig`), gestures, and the
  wait (`input.zig`), joined to the device's own event sources.
- `src/platform/`: the contracts each family's code keeps (`contracts.zig`) and the
  check of them (`conforms.zig`).
- `src/sys/`: the system: files, processes with timeouts, time. `sys/calls.zig` is the
  system calls under Linux's names: Linux's own on a device, the C library's on a
  Mac (`sys/calls_portable.zig`), so everything but a device's screen and touch
  drivers builds and runs on a computer too.
- `src/model/`: our data, with no I/O: books, settings, the library, highlights,
  bookmarks, search, the dictionary format, the reading journal, reading stats.
- `src/gfx/`: pixels, fonts and pictures.
- `src/layout/`: setting a book's text into pages, and hyphenation.
- `src/ui/`: drawing screens and mapping taps to controls.
- `src/epub/`: the open EPUB format, read into our model.
- `src/library/`: the library's index on the user drive: built from the catalog, the
  EPUBs found and the series set by hand, mapped, and its books' ids sorted in memory
  (8 bytes a book) by the comparisons `model/catalog.zig` sorts a list with.
- `src/base/`: building blocks every folder may use: memory budgets, checks.
- `src/screens/`: the flow of each screen.
- `src/testing/`: the fake devices the scenario tests run against, each family's in
  `src/testing/<family>/`. No other folder may import it.
- Files at the top of `src/`: the App (`app.zig`, what screens share) and what it's
  made of, each owning its part: `display.zig` (the screen, the page cache and the
  overlay sheets are composed in), `user_data.zig` (the reader's settings, speed and
  journal, and their files), `regions.zig` (the memory read into), `languages.zig`
  (hyphenation and dictionaries) and `typefaces.zig` (the reading fonts). These may
  import anything but `screens/` and `testing/`, as screens build on them. The roots
  put a program together and may import anything: `setup.zig` (assembling an App, the
  same way for the device and the tests), `main.zig` (startup), `scenarios.zig` (the
  scenario tests, also run on the device as `noface selftest`; the scenarios
  themselves are in `scenarios/`, by what they're about, with `harness.zig`, which
  plays them, and `taps.zig`, their touches by name), `core.zig` (what the
  tools share) and `tests.zig` (every unit test). The scenarios stay at the top
  because a Zig program's main file can only import files below it.
- What a screen keeps between openings sits beside the drawing it serves, in `ui/`
  (`aa.Kept`, `lock.Kept`), and the App holds it.
- Where noface, the reader's things and the books are on a device is its family's
  `storage` part (`src/kindle/paths.zig` on the Kindle), for the app and its launcher
  alike; a test checks that KPM's `launch.sh` and the startup file name the launcher
  it does. The names of noface's own files in its data folder are in `sys/paths.zig`.
- `device/<family>/`: what's installed on a device besides the programs, packed from
  its `family_builds` row. `device/kindle/` holds KPM's `launch.sh` shim, the startup
  file, and `jxr2pgm`, the picture helper that decodes JPEG XR with the Kindle's own
  library.
- `tools/`: development tools, not part of the app. `tools/check/` holds the boundary
  check, `build_dictionary` builds the dictionaries, `pgm2png` converts snapshots,
  `package` packs a release, `zip_table` writes the release's table of the models it
  carries, and `fbrec` and `touchsim` record the screen and fake taps, for timing and
  demos. `e2e` and `panelshot` run on the device and reach its family's parts through
  `core.zig` (its book list, its touch panel, its power key), which exports
  `platform.zig`'s, never a family's files. A family's own tools are named in its
  `family_builds` row (the Kindle's `xtap`, which taps its stock screens through their
  X server).

The exact rules are at the top of `tools/check/boundaries.zig`.

## Device families

The Kindle is the one device family noface ships for. The code is shaped so another (a
Kobo, or any Linux e-ink reader) is added as new folders plus the edits outside them
listed under "Adding a family" below, never as a test of which device this is.
`-Dlayout=<model>` is the one choice: the model says its family (`model/families.zig`),
and everything else follows from it. A second family, the pretend reader
(`src/pretend/`), exists for the tests alone and never ships: it has every part a
family must have and none of the features a family may have, so every contract is
written for two families and every stand-in is used.

- Each family declares itself once, in `src/<family>/family.zig`: `parts`, a
  `platform/contracts.zig` `Parts` value naming each part as a module (its panel
  driver, its event sources, its book tables, its `storage`, its `system_fonts`, its
  `status`, `power` and `lights`, its `launch`, its `diagnosis` and its
  `downloads`), and
  `parts.features`, each of the
  family's own features as a module or a written `null` for a family without it; and
  `device_word`, the device as the screens name it. Its imports are top-level consts.
- A family is switched on in three places: `src/platform.zig` for the app
  (`declared_of`), `scenarios/family.zig` for the scenarios (its own scenarios and
  its fake device), and `build.zig` for what is built (`family_builds`, one row a
  family: what its programs are built for, its helper program, the files its package
  carries, and whether it ships). Only those three may import `model/families.zig`.
- `platform.zig` exports what was chosen: `Screen` (with the family's panel driver),
  `Input` (with its event sources), `books` (its own book formats, covers and picture
  decoders, as tables `formats.zig` walks), `panel`, `events`, `storage` (where the
  app, its data and the books are), `system_fonts` (the device's typefaces' files, in
  the order its models' profiles name them, and where the reader's own and a
  typeface for missing characters are, if it has them; `font_files.zig` offers
  them), `status` (what the status bar and quick panel show, read at once), `power`
  (whether the device is awake, asked by the app and the launcher's watchdog alike;
  keeping it so; `sleep`, which the lock screen calls once its last drawing is sent,
  nothing where the device's own software suspends it; and `wake`, its power key
  pressed, for the device tests), `lights` (the front light and its warmth), `launch`
  (how the launcher starts noface: its waits, and what it stops first), `diagnosis`
  (the family's own lines of `noface doctor`, `src/doctor.zig`), `downloads` (how it
  fetches a file and unpacks a zip, as two shell functions a download's script
  calls), `device_word`,
  `family_tests`, one line per feature (`reading_place`, `notes`, `catalog`, `store`,
  `cloud_sync`, `radio`, `bluetooth`, `warmth_schedule`, `home`, `start_at_boot`),
  and `wifi_saver`. It is the only place a feature's `null` is looked at:
  `feature_of` holds each feature's stand-in in `platform/absent/` and its line in
  the table below, and a feature is resolved to the family's module or that
  stand-in. The app calls every verb with no condition. A stand-in answers neutrally
  (null, false, nothing done) when a generic flow, saved state or a setting can reach
  the verb, and may panic only for a verb whose every
  caller is a control shown only when the feature is offered, or one taking a book
  as the feature names it, which its stand-in never makes.
- `platform.offers` is what the screens may show: each feature the family declares
  (one a model can't use, as the warmth's schedule on a model without warmth, left
  out by its profile), its `device_word`, its store's name for the reader's books
  there (`store_library`), and its way back to its own screens (`home_name`). It is
  known at compile time, and the screens pass it to the ui tables that filter by it
  (the quick panel's tiles and switches, `ui/menu.zig`, the Aa sheet's switches,
  `ui/aa.zig`, and a book's actions, `ui/book_actions.zig`, each with the feature it
  `needs`; a label names the device as `{device}` or `{home}`, which
  `model/offers.zig` `worded` puts in); nothing else may depend
  on a feature. A scenario says the features it `needs`, and runs only where they are
  all offered. None but
  `platform.zig` asks what a family's module has (`@hasDecl` or `@hasField` of
  `platform` or a name for it, read token by token by `tools/check/boundaries.zig`).
- Each part keeps a contract (`platform/contracts.zig`): every declaration it names,
  of exactly that type, and no `pub var`, checked by `platform/conforms.zig` for every
  family on every build, not only the one built, and every stand-in on its own. A
  feature's contract and invariants are named beside its stand-in in `platform.zig`
  `feature_of`. A part gets a contract only once its
  shape doesn't depend on the one family there is. Add one with its implementers in
  the same commit.
- What a device does differently is data in its profile (`model/device.zig`: memory
  free, input fallbacks, how its touch panel lies against its screen, lights, its own
  typefaces), a member of a family's table, or a feature it declares, never an `if`.
  The input loop beats the launcher's watchdog's heartbeat on every device; a
  family's events only say what its device did (`.lock`, `.unlock`, `.page_key`,
  `.charger`, `.computer`).
- Each family has a folder of its own in each layer: its code in `src/<family>/`, its
  fake device in `src/testing/<family>/`, its scenarios in `src/scenarios/<family>/`,
  and its recorded commands in `src/testdata/recorded/<family>/`. Its code's folder has
  one boundary rule, made from `tools/check/family_reach.zig` `device_family_folders`.
  Its code's unit tests and its panel driver's run through `platform.family_tests`
  (listed in `src/<family>/tests.zig`), its fake's through `scenarios/family.zig`
  `fake_tests` (listed in `src/testing/<family>/tests.zig`), on its layouts alone.
  `src/tests.zig` lists the tests every layout runs, and names no family.
- `tools/check/family_reach.zig` `family_importers` lists, exactly, the files outside
  the families' folders and `src/panels/` that reach them: the selectors
  (`platform.zig`, the fakes, each family's `family.zig` and the Kindle's
  self-test books). `zig build check` fails on a file reaching a family's code that it
  doesn't list, or one it lists that no longer does.
- Every model of every family is built and tested: `zig build layouts`, in `gates`,
  builds the app and its launcher for each and runs the unit tests and the scenarios
  on each, the pretend reader's among them, so a generic flow is played against every
  stand-in. A model is shipped only if its family's `family_builds` row says it
  ships, which the pretend reader's never does.
- Every command a scenario asks of the fake device that changes it (a setting set,
  a job started, a store action, a database written) and every program it would have
  started is recorded and compared with `src/testdata/recorded/<family>/calls.txt`,
  one file for every model of the family. What only reads (properties, the time,
  device files) isn't: a run asks it over and over as it waits. A change to what
  noface does to the device is seen there, and a commit that makes one says why. The
  event loop's own turn, its waits and watchers, is tested on its own
  (`input/input.zig`) with a pretend family's sources.
- `noface selftest` runs the scenarios on the device, then checks its own fonts,
  dictionaries and `storage.checked_files`, and opens a few of its books: EPUBs from
  the documents folder, and the device's own, which `scenarios/family.zig`
  `selftest` lists (the Kindle's in `scenarios/kindle/selftest.zig`, from its book
  list, with their notes as Amazon's database has them).

### What each family provides

Made from the code: a test in `src/platform.zig` fails while this table differs from
what the families declare, and prints the table to paste. `pretend` is the tests'
family, never shipped.

| feature | what | contract | when absent | kindle | pretend |
|---|---|---|---|---|---|
| reading_place | Reading places kept and synced by the device's own software | `ReadingPlace` | `src/platform/absent/reading_place.zig` | yes | none |
| notes | Highlights and bookmarks kept and sent by the device's own software | `Notes` | `src/platform/absent/notes.zig` | yes | none |
| catalog | The device's own list of its books, read beside the EPUBs found | `Catalog` | `src/platform/absent/catalog.zig` | yes | none |
| store | A store's cloud books: download, remove a download, mark read | `Store` | `src/platform/absent/store.zig` | yes | none |
| cloud_sync | The device's own sync, from the quick panel's Sync tile | `CloudSync` | `src/platform/absent/cloud_sync.zig` | yes | none |
| radio | Airplane mode, its tiles, and Wi-Fi off while reading | `Radio` | `src/platform/absent/radio.zig` | yes | none |
| bluetooth | Bluetooth's tile | `Bluetooth` | `src/platform/absent/bluetooth.zig` | yes | none |
| warmth_schedule | The warmth's schedule switch, on a model with warmth | `WarmthSchedule` | `src/platform/absent/warmth_schedule.zig` | yes | none |
| home | The device's own screens, paused while noface runs, and the way back | `Home` | `src/platform/absent/home.zig` | yes | none |
| start_at_boot | Opening noface as the device starts, from the Aa sheet's switch | `StartAtBoot` | `src/platform/absent/start_at_boot.zig` | yes | none |

On the Kindle, `reading_place` is `src/kindle/reading_place.zig`: places kept in the
annotation database, synced with Amazon's Kindle apps. `notes` is
`src/kindle/notes.zig`: the highlights and bookmarks of every book Amazon names, in
the same database, sent by Amazon's sync. A book the family's notes name none of (on
the Kindle, an EPUB copied over the cable; on a family without `notes`, every book)
keeps its notes in noface's own file beside its state
(`screens/reader/note_store.zig`). `catalog` is `src/kindle/catalog.zig`: the book
list the launcher exports from Amazon's catalog into library.tsv, read a line at a
time. The list's file is the one the launcher names and starts noface with
(`src/launch.zig` `device_folders`); a family without a catalog never writes it. The
library (`library/builder.zig`) can't ask the device, so the screens hand it a
`model/catalog.zig` `Source` made from that file and the family's catalog; each book it lists is
marked `origin = .device`, and a file noface's own walk of the documents folder finds
that the list already gave is listed once, as the device's. `store` is
`src/kindle/store.zig`, Amazon's cloud library: Download, Remove download and Hide are
offered only with a store, and a book's read mark is the store's where it
`keeps_mark` (on the Kindle, every book but an EPUB), noface's with the book's place
otherwise. A store needs the catalog, the one way a book in its cloud is listed, and
a catalog that lists books in the cloud (`lists_cloud`) needs a store; a store needs
`home` too, the device's own screens, where a hidden book is deleted from the store
(`ui/book_actions.zig` `hide_note`). All three are checked in `platform.zig`.
`cloud_sync` is `src/kindle/cloud_sync.zig`, the
stock Sync, which the Kindle's places and notes are sent by too; `radio` is
`src/kindle/radio.zig`, airplane mode, which cuts Bluetooth (`cuts_bluetooth`, so the
family must have `bluetooth`, `src/kindle/bluetooth.zig`), with how long its
connection manager takes at boot (`ready_ms`) before the launcher puts back a radio
noface left off; `warmth_schedule` is `src/kindle/warmth_schedule.zig`, powerd's
schedule, offered only on a model whose profile has warmth, which `platform.zig`
`offers` decides once and the quick panel asserts. `home` is `src/kindle/home.zig`, the stock screens (the
screensaver, pillow and awesome) paused while noface runs and put back by the
launcher, named "Kindle" on the quick panel's way out; a family without one has no
way out on its panel. `start_at_boot` is `src/kindle/start_at_boot.zig`, the upstart
job the Aa switch installs after asking, with how long into a boot noface waits for the
stock home to draw (`boot_wait_ms`), longer than a launched start's.

Wi-Fi off while reading (`src/wifi_saver.zig` `Saver`) is made by `platform.zig` over
the family's `radio` and `bluetooth`, as `platform.wifi_saver`; a family without a
radio has its stand-in, `platform/absent/wifi_saver.zig`, which never pauses. Its note
is `sys/wifi_note.zig` `NotePath`, owned by whoever acts on the radio: the app, and the
launcher, which puts the radio back after the device's own screens, on every exit and
crash.

### Adding a family

The family's own code goes in new folders. These edits are made outside them; all but
the last are checked, by the compiler, the tests or `zig build check`:

1. `model/models.zig`: each of its models in `Model`.
2. `model/families.zig`: its member of `Family`, and its models' arm in `family`.
3. `model/device.zig`: each model's arm in every profile switch (its names, screen,
   memory, input fallbacks, how its touch panel lies against its screen, lights and
   typefaces).
4. `src/<family>/family.zig`: every part and feature declared, a feature it lacks as a
   written `null` (the compiler names what's missing), with the folder's modules and
   its `tests.zig`. Among the parts: its storage, with the folders of its own the walk
   for books passes over; its events, which open whatever its device has beside the
   touch panel (keys, its own services) and say what it did, its page keys as
   `.page_key`; its power, whose `sleep` suspends a device whose own software
   doesn't, once the lock screen is drawn, and whose `wake` presses its power key;
   and its downloads, its `fetch` and `unpack`.
5. `src/platform.zig` `declared_of`: its arm.
6. `src/panels/`: its panel driver, unless it uses one already there, with its
   `prepare`, which sets the framebuffer's depth and rotation as noface draws (a byte
   a pixel, upright) before its size is checked; the family's home puts the device's
   own back.
7. `src/testing/<family>/`: its fake device and its `tests.zig`. The fake keeps
   `scenarios/fake_device.zig` `FakeDevice`: it starts as the scenario's
   `World.device` says and tells what it saw in `World.Seen`, both keyed by feature in
   `testing/world.zig`.
8. `src/scenarios/<family>/`: its own scenarios, its self-test books (with which
   errors opening one say it's a book noface doesn't open, `refused`), and its book of
   the device's own for the scenarios that open one (`device_book`). Only these and
   `scenarios/family.zig` reach its fake.
9. `scenarios/family.zig`: its arm in each switch (its scenarios, its fake, its fake's
   tests, its self-test books and its device book).
10. `src/testdata/recorded/<family>/calls.txt`: its recorded commands, and
    `src/testdata/recorded/<model>/` for each model's screens and page breaks, as
    below.
11. `tools/check/family_reach.zig`: its folder in `device_family_folders`, and its
    `family.zig`, its fake and any other file outside its folders that reaches its
    code in `family_importers`.
12. `build.zig`: its `family_builds` row (what its programs are built for, its helper
    program, its own development tools, its package's one folder, `package_root`,
    which is the last part of its storage's `app_dir`, the files its package carries
    from `device/<family>/`, and whether it ships), and in `unit_tests` any file of its
    own its unit tests embed, as the Kindle's `launch.sh`.
13. This file: the table under "What each family provides", pasted from what its test
    prints, which then has the family's column.
14. `docs/DEVICES.md`: its section, saying what it needs, how to install and remove
    noface, and what it offers besides reading. A model joins `shipped` and the
    supported table together, as "Which devices" says.

### Adding a family-only feature

1. Add its tag to `model/offers.zig` `Feature` and its field to
   `platform/contracts.zig` `Features`, in the same place.
2. Write its contract and its invariants in `platform/contracts.zig`.
3. Write its stand-in in `platform/absent/<tag>.zig`, saying whether each verb is
   neutral or panics, and naming the offered control that is a panicking verb's only
   caller.
4. Add its `<tag>_part` to `platform.zig`, naming its contract, its invariants, its
   stand-in and its line for the table, its arm in `feature_of`, and its export.
5. Add any assert on what it depends on.
6. If it has a control, add it to its ui table with the feature it `needs`, shown only
   when offered, and give the scenarios that use it their `needs`.
7. Write it, or `null`, in every family's `family.zig`.
8. Paste the table the test prints.
9. Say what it is on each family's device that has it, in that family's section of
   `docs/DEVICES.md`.

## How a screen works

noface has one event loop, `screen.run_root` (`screens/screen.zig`), and every screen
runs on it. The screens open are a stack of fixed depth: the library
(`screens/library.zig`) at its root, a book (`screens/reader.zig`) over it, and over
either a card, a sheet, a list, the keyboard, the lock screen, the picture viewer or a
finger being followed. Each turn the loop waits once for something to happen and hands
it to exactly one screen: the one in front. A lock or a stop goes instead to the first
screen under it that takes it (`takes`: the library, a book, the lock screen), and every
screen in front of that one ends `interrupted` first. A tap whose finger touched while
another screen was in front is dropped, as it was meant for that one.

A screen is a struct that says only what makes it different:

```zig
const Bubble = struct {
    pub const Result = void; // What it gives back when done
    pub const touches = input_modes.Modes.sheet; // Optional: how it takes touches
    a: *app.App,

    pub fn draw(b: *Bubble, part: screen.Part) !void { ... } // .all, or .changing
    pub fn on_tap(b: *Bubble, t: screen.Tap) !screen.Step(void) {
        return .close; // Or .stay, .{ .redraw = .changing }, .{ .done = result }
    }
};
```

The screen under it keeps it in a field of its own, opens it by returning
`.{ .push = screen.open(&self.bubble, &self.bubble_ending) }`, and reads how it ended
(done with a result, closed, or interrupted) in its `on_resume`. A screen is drawn whole
as it opens and again as each step asks. A screen that changes on its own adds
`tick_us` and `on_tick`; holds, swipes and drags go to `on_action`; one whose touches or
tick change as it's used says so in `setting` (the library, a book). A screen that only
leads to others (a book's actions, setting a series, getting a dictionary) draws
nothing itself and opens its first in `on_open`. Typing on the keyboard is
`screens/typing.zig`, shared by every screen with a field: each keeps a `Typist` (the
keyboard's layer, shift, and a held letter's accents), takes touches as `typing.touches`
says, and hands it taps and holds; the keys and layers are `ui/keyboard.zig`'s. A list
shown a page at a
time is `goto.Pages` (`ui/goto.zig`); a card of rows is `card.over`
(`screens/card.zig`); following a finger is `Drag` (`screens/drag.zig`).

The build checks each screen: anything else made `pub` on it, a misspelled hook
(`onTik`), or `tick_us` without `on_tick` fails with a message saying what's wrong. The
`Example` at the end of `screens/screen.zig` is the screen to copy from.

So a new screen never writes a wait loop, redraw flags or touch settings: there is
only the one loop.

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

## Tests

- `zig build test`: unit tests, on this computer (GitHub runs them on Linux).
- `zig build gates`: everything a change passes before it's committed, as one step.
- Scripts in `tools/e2e/` play touches on the Kindle itself, against noface's own test
  books, tapping controls by name (`screens/places.zig`) and what moves with the text
  where noface logged it (`screens/placed.zig`), so they follow layout.
- `zig build scenarios`: the scenario tests, which play scripted touches through the
  real app on a screen in memory, a clock it moves itself and the family's fake
  device, which starts no programs. GitHub runs them on every push; on the device they're part of
  `noface selftest`.
- The scenarios compare screens with reference images, and where the test book's pages
  break with recorded digests (`breaks.txt`), in `src/testdata/recorded/<model>/`, for
  every model `zig build layouts` lays out, so a change that moves anything on any of
  them is seen. The screens are the `Snapshot` list in `src/scenarios/harness.zig`:
  among them a page, the toolbar, Aa's tabs, running, the library, a note's panel and
  a picture shown whole. The last two are of `src/testdata/notes.epub`, a book with a
  footnote and a picture, which a scenario opens with `.book = .notes`. A book sent to
  the Kindle, in Amazon's format with Amazon's positions, is written by
  `src/testing/kindle/kfx_book.zig` from words of its own (`.book = .sent`); with it the
  fake device answers the device's own places for it (`.device.reading_place`), so
  `src/scenarios/kindle/elsewhere.zig` plays the place kept in step with the Kindle and other
  devices, and the card offering another's. When a screen changes on purpose, write
  new ones for each model (`-Dlayout=<model>`), look at them, and convert them. When
  the page breaks move on purpose, the scenario that compares them prints the new
  digests for `breaks.txt`. A model added to `device.Model` starts from another's
  folder copied as its own, so it builds; its screens are then written over and its
  digests put in as printed. Write them on this computer, not on a device: a large
  screen's images don't fit a device's `/tmp`.

```sh
zig build -Dlayout=<model> scenarios host-tools   # zig-out/bin/noface-scenarios-host
mkdir -p snaps && NOFACE_WRITE_SNAPSHOTS=$PWD/snaps zig-out/bin/noface-scenarios-host
for f in snaps/*.pgm; do
  zig-out/bin/pgm2png "$f" src/testdata/recorded/<model>/$(basename "$f" .pgm).png
done
```

### Conformance suites

`zig build conformance` runs public test suites against noface's own code on a Mac:
the W3C's EPUB 3 reading system tests (github.com/w3c/epub-tests), the pdf.js test
corpus (github.com/mozilla/pdf.js, `test/pdfs`) and PngSuite (schaik.com/pngsuite). It
isn't one of the gates: it downloads the suites and runs for minutes.

```sh
zig build conformance -- fetch   # download into ~/.cache/noface-conformance, build the EPUBs
zig build conformance -- run     # or: run epub, run pdf, run png
```

Each test file is opened in a child process of `tools/conformance.zig`, with a time
limit, through the way the reader opens a book: an EPUB is parsed, laid out at the
default settings on the build's screen (`-Dlayout`) and its pages drawn; a PDF is
opened, every page's text read, and every page measured, drawn and its words found; a
PNG is decoded as a book's picture. A test ends as passed, failed, out of scope (with
the reason), needing an eye, crashed or hung, and the report, `report.txt` in the
cache, sums them by suite and by group: an EPUB test's category, the features a PDF
uses that noface doesn't draw, a PngSuite file's kind.

Pictures are compared with what macOS's CoreGraphics draws and decodes, through a
small Swift program the tool builds into the cache with `swiftc` the first time. A PDF
page that differs much is kept beside its reference as PNGs in `out/pdf/` in the cache,
and an EPUB test left for an eye keeps its first pages in `out/epub/`. A crash's trace
in ReleaseSafe can fold frames; `-Dconformance-optimize=debug` builds the tool with every
frame, to read where one crash happened, by running that file alone:
`zig build conformance -Dconformance-optimize=debug -- one pdf <file.pdf> <out dir>
~/.cache/noface-conformance/bin/coregraphics`.

`--jobs <n>` sets how many files run at once, `--links <n>` how many of the PDFs pdf.js
only links to `fetch` downloads, `--timeout-scale <n>` multiplies the time limits, and
`--cache <dir>` puts it all elsewhere. The test files and the report stay in the
cache, never in the repository. `zig build conformance-test` runs the tool's own unit
tests. The gates build the tool and run those tests (never the suites), so a change to
the code the suites read can't break the tool unseen.

### Fuzzing

`zig build fuzz -- <format> [iterations] [seed] [corpus folder] [input ms]` runs noface's readers
of outside files on inputs made to break them (`tools/fuzz.zig`), built with the app's
own safety checks, and stops at the first that crashes, takes longer than it may,
leaks, or reads a file wrong. The formats are `ccitt` (a PDF's CCITT fax pictures),
`epub`, `jbig2` (a PDF's JBIG2 pictures), `jpeg`, `jpx` (JPEG 2000), `pdf`, `png`, `svg`,
`webp` and `zip`:

```sh
zig build fuzz -- png 300000 7                                   # a format's own files, changed
zig build fuzz -- pdf 200000 7 ~/.cache/noface-conformance/pdfjs # or a corpus folder's
zig build fuzz -- pdf replay fuzz-pdf-crash.bin                  # one saved input again
```

Each format is a module in `tools/fuzz/`, which makes its inputs and runs each through
the real entry points in the device's memory regions (`setup.region_bytes`). An input
starts from one of the format's own files (`src/testdata/fuzz.zig`), or a corpus
folder's when one is named, or is made whole (a PDF of every part noface reads, its
numbers at the edges), then changed in a few places: plain damage any file takes
(`tools/fuzz/mutate.zig`), and damage of the format's own shape, which plain damage
almost never makes: a JPEG's segments dropped, repeated and swapped, as are a JPEG
2000 codestream's marker segments and tile-parts and a WebP's chunks; a PNG's chunks
reordered and their checksums mended so the damage is read; a zip's records with one
field changed; a PDF's numbers, names, nesting and keywords; an SVG's numbers made
extreme and its markup repeated from one tag to another elsewhere, so elements nest
deeper and `use`s name what's around them; CCITT fax data's parameters (its coding,
its width, its EOLs and the damaged rows it stands in for); JBIG2 data's segments
dropped, repeated, swapped and moved between a picture's globals and its own, their
data's lengths and their regions' sizes made anything. Some are written again
whole in a way the format allows that its own files don't: deflated data in a random
mix of stored, fixed and compressed blocks, with flushes and an empty last block as Go
and zlib write them, spread over any number of a PNG's chunks; a zip's sizes after each
file's data. Wrong answers are checked as well as crashes: a PNG decodes as it does with
its data written plainly, a zip's deflated file reads as the standard library inflates
it, a picture deflated as a book keeps it draws as the picture kept as it is, an SVG
the EPUB reader lays out (its root read) is one the drawing draws, CCITT fax data
decoded without its damaged rows stood in for, or to fewer rows, gives the first of
the rows it gives with them, and is drawn as a PDF's picture or stencil, JBIG2 data
decodes to the same page each time, never past the work it's given, and is drawn as a
PDF's picture or stencil, its globals a stream of their own, and every input gives back
all the memory it took, the decoders' too.

Inputs are made from the seed and their number alone, so a seed makes the same run
again. A watchdog ends the run on an input that takes longer than its limit in
processor time; the input that crashed, hung or ran an entry point out of memory is
saved to `fuzz-<format>-<why>.bin` in the folder the run is in. The inputs that once
broke a reader run first, every time (`tools/fuzz/<format>_regressions.zig`). `zig
build test`, and so the gates, runs a short run of each format with a fixed seed, its
regressions with it.

## Where common changes go

Most changes are one entry in one table; the code around it places, draws and saves
it. The build or a test fails if a second place is needed and missed.

| To add | Change | What follows by itself |
|---|---|---|
| A switch in Aa | a field in `Settings` (`model/settings.zig`), a line in `saved` there, a line in `switches` (`ui/aa.zig`) | its place on the tab, drawing, taps, saving; the page-break key counts it unless it's in `not_layout` |
| A tile in the quick panel | a `Hit`, a line in `tiles` (`ui/menu.zig`), its action in `panel_control` (`screens/panel.zig`) | its place, icon, on/off look and label; the compiler wants the action |
| A value from the device in the status bar or panel | a field in `Quick` (`model/quick.zig`), a line in `readings` (`kindle/status.zig`) | reading it with the others, the redraw when it changes, the fake device's answer |
| A value kept per book | a field in `State` (`sys/state.zig`) | saving and reading it by name; older files read it as its default |
| A file noface keeps | `sys/paths.zig` | the app and the launcher both use it |
| A change to what a saved store holds or how it works it out (the library's index, a book's page breaks, a PDF's pages) | raise its version (`file_format` in `library/index.zig`, `layout_version` in `screens/reader/page_store.zig`, `version` in `screens/reader/fixed_store.zig`) and record the print its test then prints | every reader's files of that store made again once, by the head they start with (`base/saved_file.zig`); the store's test fails until it's raised |
| A place on the device | its family's `storage` (`kindle/paths.zig`) | the app and the launcher both use it |
| A tone, corner or the status strip's height | `ui/style.zig` | every screen using it |
| An item in the reader's ⋮ menu | `screens/reader/more.zig` | |
| A sheet, card or list | a struct opened with `screen.open` (see above) | its waiting, touches and redraws |
| An App-wide font size or page margin | `setup.zig` | the device and the tests alike |

