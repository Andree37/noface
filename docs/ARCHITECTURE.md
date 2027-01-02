# How noface is built

How the code is laid out, how device families plug in, and how a screen works. How to
build and test it is in [DEVELOPING.md](DEVELOPING.md).

## Folders

Code is split by who owns it. `zig build check` fails if a file imports across these lines.

- `src/kindle/`: everything that knows Amazon: the KFX format, lipc services, the
  store, annotation sync, the catalog export, fonts, and the Kindle's own event
  sources (`events.zig`: powerd's and the USB watchers, the power key). Reached only
  as "Device families" below says.
- `src/epd/`: the e-ink screen on any device: the framebuffer (`fb.zig`) and the
  screen drawn into it (`screen.zig`). Screens ask for a kind of refresh (`.page`,
  `.screen`, `.flash`, `.quick`, `.clock`, `.clean`); the panel driver turns those into
  its waveforms. The screen keeps a print of each row as noface last sent it, so the
  lock screen tells noface's own pixels from the device's screensaver drawn over them,
  never keeps those to put back, and waits for the device's refresh before its own.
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
- `src/pdf/`: PDF documents: their objects, streams and pages, read into our model. A
  page's content is gone through by one walk (`walk.zig`), for drawing it and for its text
  alike, so a highlight saved by its characters' places in one is found in the other. Each
  operator, glyph and byte it reads is paid from the page's work; once that's spent, each
  content being read is left as though it ended there, so a walk with less to spend always
  places the first of the same characters. A locked PDF's file key is derived with AES by
  table lookups (`key_aes.zig`), about ten times as fast as the standard library's
  constant-time one on a processor without AES instructions; so it's only for a password
  typed on the device.
- `src/render/`: a PDF page, or an SVG picture, drawn into pixels, and a book's picture
  made gray whatever its format. What a page may cost is bounded (`page_work.zig`).
- `src/text/`: what a character is, line breaking, and the CSS rules that EPUBs and
  SVGs share (`css.zig`): reading them and matching them. What a property means is each
  reader's own.
- `src/layout/`: setting a book's text into pages (`text.zig`), its lines into a column
  (`lines.zig`) and its tables' rows into theirs (`table_rows.zig`, `columns.zig`), what's
  where on a page (`hits.zig`), and hyphenation. The book owns its tables (`model/table.zig`), made by
  `epub/tables.zig`; a cell is a range of the book's text, which stays in its paragraphs,
  and the layout borrows the list. What a table's columns need is found as the book is
  read, so a page in a long table measures a few words and its own rows, not the table.
- `src/ui/`: drawing screens and mapping taps to controls.
- `src/epub/`: the open EPUB format, read into our model.
- `src/web/`: feeds, catalogs and web pages, read into articles and lists.
- `src/library/`: the library's index on the user drive: built from the catalog, the
  EPUBs found and the series set by hand, mapped, and its books' ids sorted in memory
  (8 bytes a book) by the comparisons `model/catalog.zig` sorts a list with.
- `src/base/`: building blocks every folder may use: memory budgets, checks, XML.
- `src/screens/`: the flow of each screen.
- `src/launcher/`: what runs and watches noface: the supervisor and its watchdog, and the
  guard against a crash at each boot.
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
  plays them, `taps.zig`, their touches by name, and `made_book.zig`, the books they
  make for themselves), `core.zig` (what the
  tools share) and `tests.zig` (every unit test). The scenarios stay at the top
  because a Zig program's main file can only import files below it.
- What a screen keeps between openings sits beside the drawing it serves, in `ui/`
  (`aa.Kept`, `lock.Kept`), and the App holds it.
- Where noface, the reader's things and the books are on a device is its family's
  `storage` part (`src/kindle/paths.zig` on the Kindle), for the app and its launcher
  alike; a test checks that `noface.sh` and the startup file name the launcher
  it does. The names of noface's own files in its data folder are in `sys/paths.zig`.
- `device/<family>/`: what's installed on a device besides the programs, packed from
  its `family_builds` row. `device/kindle/` holds the `noface.sh` shim, the startup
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

Who may import whom, by top-level folder of `src/`, is `fixed_rules` in
`tools/check/boundaries.zig`. What the lists there don't say:

- A folder without a rule fails the check, so a new one is given its place before anything
  in it is let through.
- Every folder may import `base` and `text`, building blocks with no folder's knowledge in
  them. `text/unicode.zig` alone imports uucode, noface's one dependency, so the whole of
  Unicode is reached through it.
- A few files are lent to a folder that may not use the rest of theirs (`lent`), so what
  they do is written once. The readers of a picture's header give an EPUB's pictures their
  sizes, so a picture is laid out exactly when it can be drawn, and check a saved cover's.
  The MQ arithmetic decoder is shared by JPEG 2000's pictures and a PDF's JBIG2 ones. The
  work a page may still do is charged by a PDF page's walk, drawn or its text read. A lent
  file, and everything it reaches, stays in its own folder and the building blocks: lent, it
  lends nothing of the system.
- The folder of a device family, and the panel drivers, are reached file by file, by the
  selectors alone: the files `tools/check/family_reach.zig` lists, exactly, so one that no
  longer reaches a family fails too. Every family's folder has one rule, made from the list of
  them. Only `platform.zig` and `scenarios/family.zig` name a family, as the build does, and
  only `platform.zig` asks what a family's module has (`@hasDecl`, `@hasField`): what differs
  between families is decided there alone.
- A family's fake device is reached by its own scenarios and `scenarios/family.zig`, never by
  the scenarios every family shares.
- The touch panel's state is written by `src/input/` alone; others call its verbs.

The same check fails a file with tests that no list names, as they'd never run: `src/tests.zig`
lists every file's, a family's own folder has a `tests.zig` of its own, and a panel driver's
run with the family whose declaration picks it.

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
  (how the launcher starts noface: its waits, what it stops first and readies, and how
  it says noface can't run), `diagnosis`
  (the family's own lines of `noface doctor`, `src/doctor.zig`), `downloads` (how it
  fetches a file and unpacks a zip, as two shell functions a download's script
  calls), `device_word`,
  `family_tests`, one line per feature (`reading_place`, `notes`, `catalog`, `store`,
  `cloud_sync`, `sync_health`, `sync_services`, `radio`, `bluetooth`, `warmth_schedule`,
  `home`, `start_at_boot`),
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
| cloud_sync | The device's own sync: the quick panel's Sync tile, on waking and as a book closes | `CloudSync` | `src/platform/absent/cloud_sync.zig` | yes | none |
| sync_health | How the device's own downloads and syncs are doing, as its software says | `SyncHealth` | `src/platform/absent/sync_health.zig` | yes | none |
| sync_services | The services a sync is done by, restarted when nothing they ask for gets through | `SyncServices` | `src/platform/absent/sync_services.zig` | yes | none |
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
`src/kindle/store.zig`, Amazon's cloud library: Download, Remove download and the
library's Downloaded filter are offered only with a store (any book is hidden on any
device, `model/hidden.zig`), and a book's read mark is the store's where it
`keeps_mark` (on the Kindle, every book but an EPUB), noface's with the book's place
otherwise. A store needs the catalog, the one way a book in its cloud is listed, and
a catalog that lists books in the cloud (`lists_cloud`) needs a store; a store needs
`home` too, the device's own screens, where a hidden book is deleted from the store
(`ui/book_actions.zig` `hide_note`). All three are checked in `platform.zig`. A tap
on a book in the cloud opens a card asking whether to download it, its subtitle naming
the store's `library_name` (`screens/book_actions.zig` `download_ask`); its Download
does what the sheet's Download does. A tap on a book whose download there's something to
say of opens its sheet instead, which says it, worded in one place
(`ui/book_actions.zig` `transfer_note`), and offers Download again unless the device is
bringing the book already.
`cloud_sync` is `src/kindle/cloud_sync.zig`, the
stock Sync, which the Kindle's places and notes are sent by too; `sync_health` is
`src/kindle/sync_health.zig`, what the Kindle's services say of downloads and syncs in
its system log (below), so a family with it has a store and a sync, checked in
`platform.zig`; `sync_services` is `src/kindle/sync_services.zig`, the upstart jobs tmd,
todo and archive restarted (below), which needs `sync_health`, checked there too; `radio` is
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

What one feature needs of another is checked for every family (`platform.zig`
`features_agree`). Beside a store's, a health's and a restart's above: a reading place
kept by the device, and its notes, are sent by its own sync, so either needs
`cloud_sync`; airplane mode that cuts Bluetooth needs `bluetooth`, to ask whether it's
on; and a start at boot waits longer than a launched one, as the device has more to draw.

The radio is the biggest drain a reader has besides the screen, and an open book needs no
network. So a couple of minutes into a book the device goes into airplane mode, and comes
out of it on leaving the book, so the library can sync and download, and on every wake, so
the device's sync brings down what was sent to it. Where airplane mode cuts Bluetooth too,
it's left alone while Bluetooth is on. The note goes down before the radio does, and an ask
for airplane mode that hasn't shown yet leaves it there: the ask may land late, and is
still noface's to undo.

Wi-Fi off while reading (`src/wifi_saver.zig` `Saver`) is made by `platform.zig` over
the family's `radio` and `bluetooth`, as `platform.wifi_saver`; a family without a radio
has its stand-in, `platform/absent/wifi_saver.zig`, which never pauses. Its note is
`sys/wifi_note.zig` `NotePath`, owned by whoever acts on the radio: the app, and the
launcher, which puts the radio back after the device's own screens, on every exit and
crash. On a family with a `cloud_sync` (`screens/online.zig` `syncs`), every wake
(`screens/lock.zig` `wake`) and every book closed back to the library
(`screens/reader.zig` `Leaving`, which looks at once) wants the sync, which waits for
Wi-Fi to connect (`model/wifi_pause.zig` `WifiWait`, the app's): the screen loop looks
by itself while the device is awake (`screens/screen.zig` `Stack.look`), never as a tick
of the screen in front's, as often as the device answers, putting back a radio noface
turned off, and asks the sync once Wi-Fi is connected (`screens/online.zig`
`look_to_sync`), giving up after `connect_us_max`. A sync asked keeps Wi-Fi on for its
downloads (`download_watch_us`), and past that while one is heard to be coming down
(`look_at_downloads`); a wake puts the pause in a book a couple of minutes off, and a
lock in a book makes a pause still to come at once (`Pause.locked`). One lifted for what
the reader asks for in a book, a sync, a download or a restart, is made again once that
has had its time (`screens/online.zig` `lift_pause`); only the reader's own tap on the
Wi-Fi tile, or airplane mode's, keeps Wi-Fi as they set it for the book
(`Pause.reader_took_charge`). Device tests ask no sync: the launcher switches the
device's records off for a test's books (`sys/dry_run.zig`), and the Kindle's `sync_now`
refuses while it's on.

How the device's downloads and syncs are doing (`model/sync_health.zig` `Health`, the
App's, kept in memory only) is looked at by the screen loop by itself too
(`screens/screen.zig` `Stack.look`), only while downloads asked for are given their time
(`screens/online.zig` `watch_downloads`), which goes on, Wi-Fi with it, while a book is
heard to be coming down (`Health.book_coming`), as often as the family's reader says
(`look_us`), and once at the end. The reader gives what the device said as events, each
with the time it was said, and reads on from where the last look ended
(`sys/log_reader.zig` on the Kindle), a bounded piece a look, sooner again while there's
more (`behind_us`); so what was said between watches counts in the next, unless the
device moved its log aside unread, which loses it. The model keeps each book's transfer
by the device's number for it, so a result is matched to its book long after the line
that named it: till it ends, the device's transfer service is started again, or 128
newer ones need the room. How it's doing is said only while that's fresh. A network
failure counts only for a transfer tried on a network. Downloads are stuck when one
fails with its next try further off than the device leaves one at first, which one line
tells (how many tries it has had tells nothing: a turn given up to others counts), or
when two fail apart enough to be two tries, with none lost between: one moment without
Wi-Fi is neither. A sync that failed before the one noface asked is said only if that
one ends in nothing in its 3 minutes, which are its own: a watch that goes on for a book
coming down doesn't have a later sync, the device's own, taken for it. `Health.problem`
is settled each time all of it is read; noface's log says when it changes.

The services behind them can stop getting anything through once they've run for days,
the network fine: seen on a Kindle on 2026-12-26 and cured by restarting them; why isn't
known. So noface restarts them itself when they fail (`model/sync_repair.zig` `Repairs`,
the App's, in memory only; the restart is the family's `sync_services`). Each time all
the device said is read (`screens/online.zig` `repair`), one of two things calls for it,
heard since noface last asked for a sync or a download: the sync noface asked failed
with no transfer carried meanwhile, or downloads are stuck. The limit is the services'
own age: they're restarted only once the transfer service has been running for a day, by
its process's start, so at most once a day however often noface is started; one whose
age can't be read never is. Nor is any restarted without Wi-Fi, in airplane mode, while
a book is coming down or was just asked for, or in a device test. A restart runs beside
the screen loop, which looks at it (`look_at_restart`) as often as the family says and
never waits for it. Each job is restarted, or started if it had stopped, and all are
seen to run at the end. Each step has a time of its own, and a lock leaves the restart
where it is for the wake to go on with. A sync or a download asked for meanwhile is held
till it's over (`ask_sync`, `ask_download`), as services that are stopping may lose it.
However it ends, the downloads held and a sync are wanted then as on a wake
(`WifiWait`), and Wi-Fi stays on till they have been asked and given their time. Every
download is asked for so (`ask_download`): held till Wi-Fi is connected, noface's own
pause of it lifted, and given up on after `connect_us_max`, the book then said to have
failed for want of it (`look_to_downloads`). They're asked for one a look, before the
sync, and in a book noface's pause is made again after. Only as noface leaves are those
held asked for as things are. noface's log says why the services are restarted, and how
it ended. The model keeps the last one: when, of what, why and how it ended.

The page of syncs and downloads (`screens/sync_page.zig`, drawn by `ui/sync_page.zig`)
is opened over the library or a book by holding the quick panel's Sync tile, where the
family offers `sync_services` (`ui/menu.zig` `held_needs`). The panel's other controls
act as they're touched, so the tile alone waits for the lift (`input/modes.zig`
`Scope.held_zone`). The page keeps nothing of its own: it's read from the App's
`Health`, `Downloads` and `Repairs`, with titles from the library's index, mapped apart
while it's read (`screens/books.zig` `index_apart`), which gives only the books listed,
so a hidden one is never named. It ticks as any of them moves on, or the minute does,
composes the screen and refreshes only the part that looks different, never with a
finger on the glass (`Touch.finger_down`). For as long as it's open it reads on in what
the device says too (`online.look_unasked`), leaving Wi-Fi as it is and restarting
nothing, as it asked for nothing: less often while nothing changes (`model/looks.zig`
`Spaced`), and the device's own lock ends it. The books listed are gone through again
only once what's known of one changed, or its time may have run out. Its Sync now is the
tile's sync (`online.reader_sync`), waiting for Wi-Fi as on a wake, and the tile shows
it under way from the tap, till it's over or can't be asked (`syncing`). Once agreed to,
as either stops what's coming down, Retry restarts the transfer service alone, seeing
that the one that asks for the transfers runs, and Restart them all. Both go through the
restart above (`begin_restart`), as does noface's own, one at a time. The day's limit is
on noface's own alone, but a reader's restart counts as the day's: what fails again
sooner, it hasn't cured. Only the reader's airplane mode keeps a sync or a restart from
being done for want of Wi-Fi: a restart needs none, and a sync, its own too, is given
its time to connect. What can't be done is said on the page (`model/sync_repair.zig`
`Refusal`). A book's row opens the card its cover does (`screens/book_actions.zig`
`Sheet`), the book read back from the index first and checked still to be coming; no
library is lent to it, as only a book here is offered anything of the library's. What it
changed is told to the library as it's back (`Did`), which reads its list again; till
then a book hidden there is told by the hidden books' file. What's wrong as a whole is
said by `Health.problem` alone.

The library says it too, at its foot, by the same rule: `Health.problem` decides what's
wrong, and `model/sync_notice.zig` `Notice` (the App's, in memory only) only when it's said.
A problem is said once it has gone on for 3 minutes, as long as a sync is given, so one that
passes never is; each kind counts its own. While the services are being restarted, or the
sync after that isn't over, nothing is, for 3 and a half minutes from the restart's end at
most. Then the first look that has read all there is says it, never one made before, so it's
never old news. For that the library goes on looking, once a minute, while something is wrong
and the screen loop has stopped (`Browser.look_at_health`), and only reads, as the page above
does (`online.look_unasked`): no sync asked, Wi-Fi left as it is. So a real problem is said
within a minute or so of its time, and goes as soon after it's over; with nothing wrong,
nothing is read. The times count noface awake (the monotonic clock), so a night asleep makes
no hiccup last. Put away by its cross, a problem isn't said again till nothing has been wrong
for 3 minutes, or another one shows: a wake, a transfer that gets through between failures, or
a restart that doesn't help brings nothing back. noface started again knows of no problem and
of nothing put away: it says one once it has heard it again, and it has gone on. It's told
after every look and as a restart is looked at (`screens/online.zig` `heard_notice`),
whichever screen is in front. A download never asked for, as Wi-Fi didn't connect, is no
problem of the services': its card says so, not this.

A page says one thing at a time between the grid and the pager (`ui/library.zig` `Foot`),
chosen in one place (`screens/library.zig` `foot_of`): a line said once, of what the reader
just did, for 10 seconds at least; then a problem waiting for its place, which it keeps; with
none, the line stays till the page is next drawn for something else. It's part of what a page
is drawn from (`Drawn`), so a problem come, gone or put away refreshes its own place once,
without a flash (`show_moved_on`), on no tick more, and never under a finger: a page that has
moved on is drawn once it lifts. The notice is a pill on the pager's band, its taps a
fingertip tall over the foot of the last row's place and taken before a book's; that it's
clear of the titles there is checked for every layout as it's built. It's in black and
white, as is a tile's word for a download (`Coming`): the panel shows those cleanly without
a flash. A tap opens the page of syncs and downloads, so it's there only where the panel
offers that page (`sync_services`).

How one book's download is getting on is worked out as it's shown
(`model/book_downloads.zig` `Downloads.of`), an overlay on the library kept in no store:
the catalog's word for a book that's here; else what the device last said of either of
its transfers, by its key or its GUID (`Health` keeps nothing from before the store was
last asked for it, nor of a book seen here or taken off), that it's all down among it,
shown as coming for as long as the catalog may take to list it, whose flag from before
no longer counts; else the catalog's flag for one coming; else that noface asked for it:
shown as downloading at once, for as long as a download not heard of again is, then, for
a day, only on its card, with when the device next tries those of its downloads that
wait on the network. An ask held while the sync services restart counts from when the
store hears of it. Every moment of a download is kept in seconds since the device
booted, sleep included (`os.boot_s`), which nobody can set: noface's own as they come,
and a line of the device's log turned into it once, as it's read
(`kindle/sync_health.zig` `Reader`), by the log's last line, written as its file last
changed, so the zone it's written in needn't be known. A moment is turned into a time of
day only to be shown (`base/clock.zig` `Now`), by how long ago or how far off it is, so
the wall clock being set, or its zone, moves nothing. A line from before that, read only
after it, is out by as much, but never placed before the look that last read it all, nor
after now. Nobody looks once the watch is over, so what was heard is checked against the
clock each time it's shown: a download is out of date after the time one is given, a
wait that long after its next try; a failure lasts till the book is asked for again. The
tile says it in one word (`ui/library.zig` `Coming`), part of what a page is drawn from
(`Drawn`), so the page is drawn again only as a word changes, and only the part that
then looks different is refreshed (`screens/library.zig` `show_moved_on`). A book's
transfer heard to end (`Health.landed`) has the library look at the catalog then, not at
its next look.

### What the Kindle's own software does

What `src/kindle/` relies on, seen on a Kindle (the database as firmware 5.20 lays it out).

- **Reading places.** The annotation database (`src/kindle/reading_place.zig`) has where
  the stock reader left a book on this Kindle, `kindle.local_most_recent_read`, a row of
  `nonsyncable_annotations`, never sent; and Amazon's two, sent from the `local_edit`
  outbox in a row the same shape as Amazon's own, each with the name of the device that
  made it (`Local` for this one): `kindle.most_recent_read`, which the Kindle apps open
  at, and `kindle.last_read`, the furthest, which only moves forward. A book's dataset id
  and `book_data` are copied from its own rows, so a book the Kindle has never named is
  left alone. The stock reader opens at a place of its own, in the book's `.sdr` sidecar,
  so a place noface keeps reaches it only through Amazon. A program that holds the
  database makes the stock reader's own saves fail, so noface asks it once, read-only.
- **The `archive` service.** A sync asks it for the list of the reader's books, and the
  delivery service that asks doesn't ask again if it isn't there. Upstart starts it at
  boot, once lab126 and dpmd have started, and stops it with dpmd. When dpmd is started
  again on its own, as it was once with the Kindle out of memory, `archive` stays stopped
  until the next boot, and sent books stop arriving, in the stock screens too. So noface
  starts it before every sync if it's stopped, only with dpmd running
  (`src/kindle/archive.zig`).
- **The sync services stuck.** On 2026-12-26, on a Kindle up for 12 days, every transfer
  of tmd, todo and archive timed out while other programs reached the same hosts;
  restarting the three cured it and lost nothing (`src/kindle/sync_services.zig`).
- **The stock screens.** Resumed, they draw only what they think changed, over noface's
  last picture, so the screen shows parts of both: `xrefresh` covers and uncovers it, and
  every window draws again (`src/kindle/home.zig`).
- **The charger.** powerd's `usbState` stays 1 after the cable is pulled, so whether it's
  plugged in is read from the charger's own file (`src/kindle/status.zig`).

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
    `src/testdata/recorded/<model>/` for each model's screens and page breaks
    ([DEVELOPING.md](DEVELOPING.md#tests)).
11. `tools/check/family_reach.zig`: its folder in `device_family_folders`, and its
    `family.zig`, its fake and any other file outside its folders that reaches its
    code in `family_importers`.
12. `build.zig`: its `family_builds` row (what its programs are built for, its helper
    program, its own development tools, the zip's folder for the app, `package_root`,
    which is its storage's `app_dir` on the drive, the files its package carries from
    `device/<family>/`, each at its path on the drive or loose at the zip's top, never
    in a folder already on the drive, and whether it ships), and in `unit_tests` any
    file of its own its unit tests embed, as the Kindle's `noface.sh`.
13. This file: the table under "What each family provides", pasted from what its test
    prints, which then has the family's column.
14. `docs/DEVICES.md`: its section, saying what it needs, how to install and remove
    noface, and what only it offers. A model joins `model/models.zig` `shipped` once
    it has passed on a real one ([DEVELOPING.md](DEVELOPING.md#which-devices)), and
    the supported table with it, pasted from what `tools/zip_table.zig`'s test prints.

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
another screen was in front is dropped, as it was meant for that one. A screen that
draws nothing over the status strip of the one under it says so (`leaves_strip`: the
library's search, its filters' list, its stats, the battery's bubble, the PIN's pad, a
locked book's password); while it's in front, the strip's own screen (the library,
with `strip_setting`, `on_strip_tick` and `on_strip_charger`) gets the ticks its strip
asks for, and the charger coming or going, and reads and draws the strip as it does in
front. Each keeps times of its own: the screen in front is ticked only as it asked,
never because the strip, or a sync waiting for Wi-Fi, had something due. The charger
goes to both, as both may show it.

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

What a screen may declare:

| Declaration | What it's for |
|---|---|
| `Result` | what it gives back when it's done, `void` for nothing |
| `draw(s, Part)` | draws it, all of it or what changes as it's used |
| `on_tap(s, Tap)` | what a tap does |
| `touches` | how it takes touches, usually `input_modes.Modes.sheet`; without it, they stay as they were |
| `tick_us` and `on_tick(s)` | how often it's ticked, and what a tick does; without them, no ticks |
| `setting(s)` | in place of `touches` and `tick_us`, when they change as it's used (the library, a book, the lock screen) |
| `on_action(s, Action)` | holds, swipes and drags |
| `takes` | a lock, or leaving, handled by it and not ending it (the library, a book, the lock screen) |
| `on_open(s)` | called once it's drawn as it opens, to open another at once |
| `on_resume(s)` | the screen it opened has ended; a screen that opens others needs it |
| `host` | it only leads to others (a book's actions, setting a series): `on_open` and `on_resume` each open another or end it, so it's never in front, and has no hook an action or a drawing would reach |
| `leaves_strip` | it draws nothing over the status strip of the screen under it; over a screen with no strip (a hidden book's page under its PIN) that band is cleared to white as it opens, in the same refresh as its own drawing |
| `strip_setting(s)`, `on_strip_tick(s)` and `on_strip_charger(s)` | its status strip, while a screen over it leaves that showing: how soon it wants a tick, a tick, and the charger come or gone |

The build checks each screen: anything else made `pub` on it, a misspelled hook
(`onTik`), or `tick_us` without `on_tick` fails with a message saying what's wrong. The
`Example` at the end of `screens/screen.zig` is the screen to copy from.

So a new screen never writes a wait loop, redraw flags or touch settings: there is
only the one loop.

What a screen redraws as it's used, such as a field as it's typed in, it shows with
`display.show_band` or `show_rect`, which don't wait for the panel, as the library's
status strip does too: drawn while the last refresh still runs, it's kept, joined with
anything else of its kind of refresh drawn meanwhile, and sent once the panel is free,
each kind by its own refresh, in the order asked (`epd/screen.zig` `show_soon`), never
two at once. One wholly inside what's kept of another kind is shown by that one's
refresh, and one covering it whole is kept in its place. Only one that would reach over
part of what's kept of another kind, alone or joined, waits for what's kept to be shown
first. Any other refresh, and a new screen put up, waits for what's kept first.

Page turns made faster than the panel refreshes are summed (`input/input.zig`
`take_turn`): each touch already waiting is judged against the page on screen, the one the
finger saw, and one refresh goes straight to where they lead. The first that isn't a turn
ends the sum. If a finger made it, and the page did change, it's dropped, as it was aimed
at the page before.

When a tick of the front screen and the event loop's own work (`Wakes.loop_at_us`) are both
due, whichever was due first goes first, the loop's work on a tie. So ticks that are always
due can't hold off work set for a time, such as the look at Wi-Fi, nor work that is due again
as soon as it's done, such as a slow look at a restart, hold off the ticks. Work timed anew from each turn, as the strip's step is,
comes due only in a wait, so a screen that leaves the strip showing must not tick all the
time.

## How a book is opened and read

The reader (`src/screens/reader.zig`) opens a book into its session
(`src/screens/reader/session.zig`), which holds its pages, the reader's place in them,
the pace and what's kept with the book.

- **Opening** (`reader/book_open.zig`): the text is parsed, or for a book laid out by its
  file, read as saved. Then its pages: those saved for these settings, or a first few laid
  out from the reader's place, which are shown at once. The rest are laid out a step at a
  time while the reader is idle. Until they all are, there is no page count, no percent,
  and the page before the place ends where the place starts. When only the device's percent
  says where the reader is, every page is needed first, so the book is laid out whole.
- **The place** is a paragraph and a byte, never a page, so it survives a change of
  settings. A later one from the device's own reader on this Kindle is opened at; a later
  one from another device is offered.
- **Pages ahead**: once a page is shown, the ones either side are drawn, one a step, while
  the panel changes and then between touches, so a turn is a copy. A page can't be drawn in
  parts, so a touch waits for one at most. A PDF's page is drawn by the worker, which is
  lent the book's view, the pages budget and the screen's decoders until the page is taken
  back. Anything but a turn takes it back before it starts.
- **Saving**: the place is saved as the reader moves. What takes longer is saved only
  where they stop, as the device locks or the book closes: page breaks, a PDF's text and
  measures, the speed and the day's reading. A PDF's page as shown is saved only as the
  book closes, so the lock screen never waits for it.
- **The reading clock** runs only while the page alone is in front of the reader. A page
  read from its top, for the first time, through to the next, teaches the reading speed,
  unless it has a picture. The time left goes by the speed known as the sitting started,
  so it only falls while they read.

## How the library keeps up

The library (`screens/library.zig`) shows a page of its books (`screens/books.zig`) and does
everything else on its ticks, one chore a tick, so a touch waits for one at most.
`Browser.due` says which comes first, for `setting`, which ticks at once while any is due,
and for `on_tick`, which does it.

- **The list after waking, then the status.** What was on screen is drawn at once, and both
  are read once it's shown. The status is begun on one tick and taken in on a later one, and
  its strip is compared with the one drawn, not with the status last read, which the quick
  panel may have read since.
- **Covers.** A cover is made by the worker, beside the event loop, its record written on the
  tick that takes it back. A record is written only into the build of the index it was asked
  from, as another build may give its number to another book. One that can't be made yet, for
  want of memory or room, is put off till the library is read again.
- **The page drawn again.** Each page kept drawn holds what it was drawn from
  (`library.Drawn`). Once that's no longer what it would be drawn from, it's drawn again and
  only the part that differs refreshed, but not under a finger, and not until every cover on
  it is made: they come in with one refresh, not one each. A download heard to land has the
  catalog looked at first, so the badge and the book's cover change together.
- **The pages either side**, a step a tick, the way the reader last turned first: their
  covers, the page shown's before them, then each page. A turn to one is then a copy.
- **What's looked at by the clock:** the status as a minute begins, the device's syncs and
  downloads while something is wrong with them, the catalog, and the reading lists. The wall
  clock can be set back, so a decision reads it once (`Now`) and passes it on.

The covers' scratch, the reading lists' fetches and an open book have regions of their own,
whose budgets come to more than the device has free (`setup.zig`): they mustn't be full at
once. So `Browser.free_book_region` finishes the cover being made and stops the lists before a book
or a card that reads into it opens. A check of the lists stopped so starts again; a getting
the reader asked for doesn't, and what it had saved is listed once the library is in front.

Hidden books come into sight in one way, `Library.unlock_hidden`, once their PIN is typed.
Another filter, a search or a lock puts them behind it again. No search finds them and none
leads as the book to continue.

## Drawing and pictures

How the parts of `src/gfx/` that aren't told by one file alone work together.

**What work costs.** Drawing is charged in pieces, one a nanosecond on the Paperwhite (12th
generation), so a page can be refused before it takes too long. Each kind of work has its
price beside the code that does it, fitted on the device, in the app's own build with its
safety checks, to pages made of that one kind and to the slowest of pdf.js's. Prices fit
when most pages are charged what they took to half as much again, and none far less. A
change to the code of one kind means measuring its price again.

**Decoders' memory.** The screen's picture decoders share one budget
(`decoder_memory.zig`). It's the event loop's, which lends it whole to a job beside it and
takes it back, so it needs no lock. A decode on any other thread is given a budget of its
own.

**CMYK.** The gray of four inks is what their lights multiplied leave
(`decoded.cmyk_gray`), as pdf.js and CoreGraphics show them, not the sum of ISO 32000-1,
10.3.5: measured against pdf.js, it was 12 grays off on average, and the sum 33.

### Curves

A curve is halved (`flatten.zig`) until each piece is flat: its control points stray no
further than a tolerance from the line between its ends, or from the nearer end for one past
it. A piece strays from its line by at most 3/4 of its control points' distance. That
distance is bounded by the curve's second difference, which each halving quarters at least,
so every curve within `raster.coordinate_most` is flat by `depth_max` halvings. The tolerance is what moves an edge's gray by half a step of the
panel's. The flatness a PDF page asks for is never used, as it's meant for other devices.

### Shapes

A shape's edges are worked out once (`raster.Shape`) and drawn band by band, each edge
carrying on where the band above left it; marks let the parts of a row nothing touches be
skipped. The work is charged by the edge, the row and the pixel. A shape of more edges than
its room holds has them counted by row (`RowCounts`), and is made and drawn a window of rows
at a time (`render/page_work.zig`), a single row too full in batches. Points past
`coordinate_most` are brought to it along their edge. A letter's shapes are charged like any
other but never cut short, so a page's words are whole.

### Glyphs kept

`glyph_cache.zig` has two parts. Its table is set-associative, each set with a CLOCK hand,
as TigerBeetle's cache is. The bitmaps are a log in 64 KB segments, each after the last.
When the log is full its oldest segment is emptied: the glyphs drawn since it was last
looked at move to the spare segment, the rest are given up, and the spare becomes the one
filled. A glyph too large for a segment is drawn each time it's shown.

### JPEG

A file is read twice through one walk of its segments (`jpeg.zig` `Walk`), so both readings
meet the same tables in the same state. The survey finds the frame, the colour markers and
which components each scan holds, wherever they are; that settles what the gray is made of
and when its rows can go (`Plan`). The decoding then keeps only the components the gray is
made of: a YCbCr picture's is its Y alone, and a scan of colour alone is passed over. A
baseline picture whose gray comes in one scan gives its rows as they're read; any other
once every scan is.

At a half, a quarter or an eighth, each block is transformed straight to that size from its
coarsest coefficients, and scans of only finer ones are passed over (`wanted_of`). A
progressive picture's refinements go through a mask of the coefficients that aren't zero. A
file cut off stops at the first MCU its data runs out in, so a small file that claims a huge
frame costs little.

### JPEG 2000

`jpx.zig` decodes a row of tiles at a time (T.800, B.3). A tile's marker segments are
taken over the main header's (`jpx_codestream.zig`), its packets read
(`jpx_packets.zig`), its code-blocks decoded (`jpx_blocks.zig`) and dequantized (E.1),
the wavelet undone (`jpx_wavelet.zig`), then the component transform (G.2, G.3) and the
level shift, and its rows go to the `rows.Sink` every format's do. A smaller scale
leaves out resolution levels, whose packets are read past. After an irreversible
transform the gray is its luminance alone. A tile with no data is the placeholder's
gray, and one cut short shows what came of it. A tile-part's marker segments are read
with its tile, so damage in them costs that tile alone: the next one starts where the
damaged one's SOT says it ends. A tile's work is priced by its coded bytes as well as
its samples: by samples alone, a mostly blank picture would be charged three times its
time.

Not read: components deeper than 16 bits, and colour other than gray, RGB, YCC, CMYK and
palettes of them.

### WebP

An animation shows its first frame alone. A lossy picture is decoded a row of
macroblocks at a time, its luma alone, its chroma read past.

## The library's index

`src/library/index.zig` keeps four files in the data folder's `library` folder, each with
the head of its version and the build it's part of (`base/saved_file.zig`): `records`, a
record of fixed size for each book, those listed and then those hidden, each part in order
by title, so nothing that looks through the books listed meets a hidden one; `text`, each
book's texts; `coming`, the ids of the books coming down; and `header`. The first three
have their build's number in their names, so a build's files never replace another's. The
header names the build in use and is put in place last, in one step, which switches from
the old files to the new. What's in the folder of any other build is then removed
(`index.remove_others`), and again as the library is opened, for one a build was cut short
in. An index is checked whole as it's opened. After that only noface writes it, a record
at a time.

It has no limit of its own on books but its ids, 32 bits each. The files are read through
windows, each a range of the file mapped at a time (`sys/file.zig` `Window`), so a file
longer than its window costs no more address space, and one that fits is mapped once.
Texts read through one are good until the next book's are read: what's kept longer is
copied (`index.Slot`). A window about to move beats the watchdog's heartbeat, as every
pass over a large library moves them. What bounds a library is the drive: a build needs
room for the new index beside the old, and for its run files, each of 1 GiB at most, and
each file must be one the drive's file system can hold. Where that's 4 GiB less a byte, as
on vfat, `records` ends at about 48.8 million books, 88 bytes each, and `text` sooner when
a book's texts take more. A build that can't be written whole fails.

A build (`builder.zig`) sorts twice, each time by keys that compare as bytes
(`model/sort_key.zig`), in memory of fixed size (`sorter.zig`): what doesn't fit is written
beside the index as run files and merged, and a library that fits writes none. The library's
screens sort what they show the same way (`view.zig`), by numbers alone in most orders, as
ids already go by title, and find a page's books by their rank. In a build, first
everything known of a book is brought together by its path: what the last build kept of it,
its series set by hand, its row of the device's list, and its file as the walk found it.
Then each book is sorted by title, and its place in that order is its id.

A build that fails, wherever it does, leaves the last index in use, unless the books hidden
have changed since: then none is shown. The library keeps when it failed (`FailedBuild` in
`screens/books.zig`) and tries again by itself after a minute, then after gaps twice as long
each, up to about half an hour. A download that arrived waits for that too, and a change to
the device's catalog doesn't.

An index is built again when what it was built from has changed (`index.Sources`): the size
and time of the device's list and of the series and hidden books' files, and the paths of
the books found on the drive. Looking at each book's own size and time at every load would
take a second or more for a library of thousands. So a book copied over one of the same name
is read again at the next build, which sees that its file changed and makes its cover again.
A build that couldn't read all there is (`Build.incomplete`) keeps what it has, with sources
that match nothing, so the next load builds again. A folder that can't be listed is no such
case, or every load would build.

What noface keeps of each book (its place, time read) is merged into the records at every
load (`builder.sync_states`), from one listing of the data folder. A place that is there but
can't be read leaves the record as it was, so the book isn't shown unread.

## How a PDF's page is drawn

One walk reads the page's content (`pdf/walk.zig`) and hands what it reads to a drawing
(`render/page.zig`), which paints it through the painter (`render/painter.zig`). A page
drawn for a cover, or small to find its margins (`draw_fitted`), fails when a picture
doesn't fit in memory: without it, a cover would be saved blank and never made again. A
page shown to read (`draw_shown`) has a gray box there and goes on.

What a page may take is in `render/page_work.zig`. Its work is counted against the time
a page may take on the device, and once that's spent the rest is passed over. Each kind
of thing it draws has the most of its memory it may take, and these add up to more than
the whole: none is kept for its kind, as a page seldom has large pictures, tiles and
layers at once. One that doesn't fit is passed over alone: a picture is boxed, a tile is
its pattern's gray, a group is drawn straight. Shapes and paths have rooms apart from the
page's memory, made once by whoever draws pages.

A tiling pattern's cell is drawn once into a tile (`render/tile.zig`), made for what the
operator painting in it reaches. A few shapes in a pattern so take small tiles of their
own; once those take as much memory as a larger one would, the larger one is made, so
shapes scattered over a page share a few tiles. All the tiles held at once take no more than
`tile_bytes_max`. The cell's content is unpacked on top of that of the cells it's
drawn inside, and let go of with its tile, where a form's or a glyph's is kept for the
page, as each is drawn again and again.

A scan's one JBIG2 picture is most of the work of its page, so it's kept from the page
measured to the page shown (`render/picture_kept.zig`). A drawing that finds it kept is
still charged what decoding it took: what a page draws never hangs on what was drawn
before it.

## How a page is painted

A PDF page, or an SVG, is walked in order (`page.zig`, `svg.zig`), and each shape, glyph
and picture puts how much it covers of each pixel through a `Sink` (`painter.zig`) onto a
`Surface`: the page's own grays, or a layer's.

- **Rooms.** The raster and the room for edges and paths are made once and lent to each
  page. A path past its room is drawn as nothing; a shape of more edges than its room
  holds is drawn a window of rows at a time.
- **Text's contrast.** Every gray that comes or goes blinks black as an e-ink page turns,
  and small text is mostly gray edges, so text's ink is stretched: faint edges go to the
  paper and near-solid ones to black. Pictures and shapes keep their grays.
- **Letters.** An upright letter is drawn once at its size and quarter pixel, and its
  coverage kept from page to page (`letters.zig`). It's kept before the contrast is put
  on, so that no byte is rounded twice.
- **Clips.** A clip that isn't a rectangle is a mask. Masks are kept by how deeply the
  graphics state is saved, and one's memory is used again once a `Q` or a narrower clip
  lets go of it, so a page takes no more than its deepest nesting needs.
- **Patterns.** Cells apart have only the part that shows drawn into their tile
  (`tile.zig`); overlapping ones are folded into one step's tile. Tiling types 2 and 3 are
  drawn as 1.
- **Stand-in faces.** Text whose font isn't embedded is drawn in one of twelve faces in the
  program, as wide as Helvetica, Times and Courier (`stand_in.zig`). The CJK and symbols
  faces are files beside the program: without one, its characters are left out, as are the
  few dingbats that no face has.
- **Transparency** (`transparency.zig`). A group is drawn into a layer only when that can
  show: when it's isolated, or painted with an alpha, a soft mask or a blend mode. An
  isolated one begins clear, any other as its backdrop. A layer that doesn't fit the
  page's memory is done without: a group is drawn straight onto its backdrop, a soft mask
  is left out. The hue, saturation and colour blend modes draw as normal, as a page
  drawn in grays has none of these left to mix.
- **Bare paper.** The page is itself an isolated group put on white (ISO 32000-1, 11.4.7).
  It's drawn clear, with alphas, only when it may blend by a mode that tells paper from
  white, and straight on white in every other case, which gives the same pixels.

## How a PDF's pictures, shadings and margins are drawn

A picture's data (`render/picture.zig`) is never held whole as samples. Raw samples are
read a row at a time as their filters undo them, a CCITT picture's rows are decoded one
at a time, and a JBIG2 picture's page, a bit a pixel, is decoded in memory of its own.
Each gray made is the mean of a square of samples, two squares a side for each pixel
the picture is drawn on, so a scan's thin strokes keep their share of a pixel however
small it's drawn. JPEG and JPEG 2000 decoders make the picture smaller themselves. A
JPEG 2000 is lent only the work that leaves the page time to make its grays and place
them, and is decoded smaller where it would take more.

A picture's grays are made once a page for all it's drawn alike (`Made`). A raw or
bilevel picture's squares never depend on what's left of the page's budget, so one drawn
again finds the grays it was first made. One that's damaged, too large or past the
budget is passed over, its mask with it, and the rest of the page is drawn. Memory
running out isn't the picture's fault, so it goes up (`draw`), or is boxed
(`draw_or_box`).

A colour key (`/Mask` as an array) is compared with the samples as the file holds them.
A codec's are decoded straight to grays, so a picture that has both is drawn whole.

A shading (`render/shading.zig`) is worked out at each pixel from where it lies: along a
ramp of grays, each made the first time a pixel needs it, or in a mesh's triangles
(`render/mesh.zig`). A mesh is decoded twice, to count its triangles and then to make
them, so it takes no memory for more than it has; every patch is cut alike, or the
edges two of them share would leave gaps.

A book's pages are cropped by one box, so its text stays one size from page to page
(`render/crop.zig`). The box is the text's column on each side's pages, as left-hand
pages often sit apart from right-hand ones, less a head or page number that at least
half the pages have. It's found from where the text lies, or from a few pages drawn
small when there's none, and widened to the screen's shape. On each page it slides to
take in the ink, and grows only for ink bigger than it, such as a cover or a wide table.

## How an SVG is drawn

A picture's markup is read into a tree once (`svg_tree.zig`), with the style sheets' rules
that may be for its elements (`svg_style.zig`): an SVG written into a chapter is one
document with it, so the chapter's rules come before its own. One walk (`svg_walk.zig`)
goes through the tree, for what draws it (`svg.zig`) and what finds its words
(`svg_words.zig`) alike, and the painter and rasterizer that draw a PDF's page draw it.

- **Drawn:** nested `svg`s, `g`, `a`, `switch`, `use`, `symbol`, `defs`, the shapes and
  paths, `text`, and `image` of a picture noface decodes; each with its transform, its
  fill and stroke (a colour, a gradient as a PDF's shading, a pattern as a PDF's tiles),
  its `clip-path` and its `opacity`.
- **Left out, with all inside it:** scripting, animation, filters, masks, markers,
  `foreignObject`, the document's fonts, and an `image` of another SVG. Of a text: positions
  past an element's first, `textPath`, vertical text, spacing, kerning, its stroke and its
  decorations.
- **Drawn more simply:** a gradient's `reflect` and `repeat` are padded, and a stop's opacity
  is its colour over white, as a shading paints each pixel whole. A pattern is clipped to
  its tile whatever its `overflow`, and its content lies from the tile's corner whatever
  its units, as browsers lay it. An opacity past the groups `transparency.zig` holds inside
  each other isn't applied.
- **A box to clip by:** a `clip-path` in units of an element's box needs the box before the
  element is drawn, so what's in a group is walked once to measure it and once to draw it.
  Groups clipped so inside each other each measure all that's in them, as each box is of its
  own group's space: what's `n` deep is walked `n` times more. Each walk is charged to the
  page's budget, so a great deal drawn dozens of such groups deep may end before its last.
- **What bounds it:** the elements and their depth, `use`s inside `use`s, patterns inside
  patterns (`cells_max`; one deeper, or whose tile doesn't fit, is painted in the pattern
  gray), the memory of a drawing (`work_bytes`) and a page's budget, which every element's
  attributes and rules are charged to. Past the memory or the budget, what's drawn so far
  is the picture.
- **A paint that waits:** a shape or a text painted in a pattern whose tile isn't made yet
  is put off. The walk enters the pattern to draw its cell, then gives the element again,
  from its start. A tile is planned for the whole picture, so one serves every element
  the pattern is placed alike on.
- **Its words:** a book's pictures are read for them on one budget, past which the rest have
  none, and a picture has no more text than its markup has bytes, whatever its `use`s
  repeat. Words past the picture or a nested viewport are left out; those a `clip-path`
  cuts away are found all the same.

## Files on the drive

A file noface keeps is written beside the old one, synced, and only then renamed over it
(`sys/file.zig` `Beside`): renamed first, a power cut could leave the name over contents
never written, and the old gone. The folder is synced after, so the name is the new
file's; if that fails the file is in place all the same, and a power cut loses only the
newest save. A file on the user drive (behind FUSE, vfat on some models) that's renamed
over while mapped faults the program on its next read of the mapping, so a file noface may
replace while it's in use is read into memory. The library's index, which is mapped, is
never renamed over: a new one's files have other names, and the old one's are removed once
it's closed.

## How the screen is refreshed

`epd/screen.zig` owns the framebuffer, the one update in flight and what's kept behind it;
a panel driver (`src/panels/`) sends updates and waits for them.

- **One update at a time.** Two sent over each other can collide in the Kindle's driver
  and wedge it until the device restarts, so each is waited for before the next is sent,
  the device's own among them (`settle_driver`, before noface draws over its lock screen).
  A wait a signal cuts short is made again: taken for the end, it would send the next
  update over one still running.
- **A thread waits.** The driver only has a wait that blocks, so one thread, the
  `Waiter`, makes it, with signals blocked, the ones that stop noface among them; the C
  library keeps its own two open in every thread. It's started before memory is sealed, as
  its stack is asked of the system. It tells of each update's end by a futex, for a caller
  that waits, and by a byte down a pipe (`wake_fd`), for the event loop's poll. Whoever
  sent the update can work meanwhile (`show_ahead`).
- **What's kept is never joined across kinds.** One waveform sent over two kinds' areas
  would show one of them as it wasn't asked for: a strip of grays by the page's would
  blink black. For the same reason no two areas kept overlap.
- **Each row has a print**, taken as the row is sent. The framebuffer is shared with the
  device's own software, and a row whose print differs was drawn by another program, or by
  noface and not sent yet. The prints are taken just after the send, so the panel doesn't
  wait for them: what another program draws in that moment is taken for noface's. That can
  only keep the wrong picture to put back after a lock, never send an update over
  another's, as a lock and a wake wait for the driver whatever the prints say.

What the Kindle's panel does, measured on the device (`panels/kindle_hwtcon.zig`): only
black and white change cleanly, and a gray coming or going blinks black first, by any
waveform. So a highlight is a black line, not a gray band. DU follows a finger and leaves no
ghost. A2 makes about half again as many updates a second, but leaves any gray it meets, so
a slider's strip is made pure black and white by a DU first. GC16 settles grays, with a
flash only when it's sent as a full update.

The driver can't be asked whether it's busy, nor which update it runs. What it has is a
queue of 512 markers, one of each update as it finishes (none for an update that changed
nothing, and none in its night and fast modes), and a collect that takes 64 of them, or
waits up to two seconds for one. (With `FLAG_CHECK` it answers which REAGL features there
are, not whether it would wait.) Two things follow:

- The window manager that reads the queue is paused while noface runs. Unread, the queue
  fills, and past half the driver warns in the kernel's log at every update. So the screen
  collects once as many updates have finished as a collect takes (`collect_done`): one made
  sooner could find none queued and wait out the two seconds. An update is counted once it's
  been waited for, never as it's sent, as the driver queues its marker before it wakes who
  waits, and only if the driver keeps markers then: it queues none in the night and fast
  modes. It goes down only by what a collect takes, or to none when one shows the queue is
  empty, so what's queued as such a mode begins is still counted when it ends. That a change of
  mode leaves the queue as it is hasn't been measured: if it empties it, one collect may wait
  the two seconds. The count can still be more than what's queued, by updates that changed nothing,
  which the driver doesn't tell of. A collect otherwise waits the two seconds only when every
  update since the last, as many as a collect takes, changed nothing.
- To wait for another program's update, `wait_idle` empties the queue, timing each collect.
  In the night and fast modes, which queue none, it only waits as long as the longest full
  refresh.
  One that took time waited for the update running, which has then finished. One that came
  back at once with less than it can take emptied the queue, and says nothing of what's
  running: it's given the time of the longest full refresh, never another collect, which
  with nothing running would take the two seconds.

## Where common changes go

Most changes are one entry in one table; the code around it places, draws and saves
it. The build or a test fails if a second place is needed and missed.

| To add | Change | What follows by itself |
|---|---|---|
| A switch in Aa | a field in `Settings` (`model/settings.zig`), a line in `saved` there, a line in `switches` (`ui/aa.zig`) | its place on the tab, drawing, taps, saving; the page-break key counts it unless it's in `not_layout` |
| A tile in the quick panel | a `Hit`, a line in `every_tile` (`ui/menu.zig`, with the feature it `needs` and, if it's offered over the library or a book alone, `only_over`), its action in `panel_control` (`screens/panel.zig`) | its place, icon, on/off look and label; the compiler wants the action |
| A value from the device in the status bar or panel | a field in `Quick` (`model/quick.zig`), a line in `readings` (`kindle/status.zig`) | reading it with the others, the redraw when it changes, the fake device's answer |
| A value kept per book | a field in `State` (`sys/state.zig`) | saving and reading it by name; older files read it as its default |
| A file noface keeps | `sys/paths.zig` | the app and the launcher both use it |
| A change to what a saved store holds or how it works it out | raise its version, as [DEVELOPING.md](DEVELOPING.md#saved-data) says | every reader's files of that store made again once |
| A place on the device | its family's `storage` (`kindle/paths.zig`) | the app and the launcher both use it |
| A tone, corner or the status strip's height | `ui/style.zig` | every screen using it |
| An item in the reader's ⋮ menu | `screens/reader/more.zig` | |
| A sheet, card or list | a struct opened with `screen.open` (see above) | its waiting, touches and redraws |
| An App-wide font size or page margin | `setup.zig` | the device and the tests alike |
