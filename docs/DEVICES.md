# Supported devices

Each release has one zip per supported device, laid out for that device's screen. A
device is supported once noface's full test run has passed on a real one.

| Device | Download | Tested on a real one |
|---|---|---|
| Kindle Paperwhite (12th generation) | `noface-<version>-paperwhite_12.zip` | Yes |

Other Kindles aren't supported yet; a
[device report](https://github.com/Andree37/noface/issues/new?template=device-report.md)
helps. On a device a zip isn't for, noface checks the device when it's first opened,
says on the screen that it can't run and where its report is, and stays on the device's
own screens.

## Kindle

**What it needs:** the Kindle jailbroken, with KMC and KPM installed (most jailbreak
guides install both). Jailbreaking is your own choice, under your own agreement with
Amazon: it may go against their terms and void your warranty. noface doesn't
jailbreak anything.

**Install:**

1. Download the zip for your Kindle from the
   [latest release](https://github.com/Andree37/noface/releases/latest) and unzip it.
2. Connect the Kindle over USB. Copy the `noface` folder onto its drive, and copy
   `noface.sh` into its `documents` folder.
3. Eject the Kindle and tap noface in its library.

If your jailbreak doesn't list scripts in the library, also copy `noface/kpm/noface`
into the Kindle's `kmc/kpm/packages` folder, and type `;kpm launch noface` in the
search bar instead. Each time noface starts, it keeps that package and
`documents/noface.sh` up to date.

The first time each version opens, noface checks that it can run on this Kindle and
writes what it found to `noface-data/doctor.txt`. If it can't run, it says so on the
screen and leaves the Kindle's own screens as they are.

noface can also be set to open when the Kindle starts. If it keeps failing to start,
it turns that off by itself.

**Update:** copy the new `noface` folder over the old one.

**Where things are:** noface itself is in the `noface` folder, which an update
replaces. Your settings, places, notes, stats, dictionaries and `noface.log` are in
`noface-data`, which updates never touch. Books are read from `documents`, the
Kindle's own books folder, where EPUBs and PDFs copied over USB go too. Articles saved
from the web go in `documents/Articles`, those from a reading list in a folder of its
own there, named after the list when it's first checked and kept when the list is
renamed, and the reading lists followed are in
`noface-data/reading-lists.txt`, one address a line with the list's name after a tab
(added at its first check where it's missing), which can be edited over USB. Typefaces you add go in `fonts`.

**Remove:** turn off opening noface when the Kindle starts, then delete the `noface`
folder, `documents/noface.sh` and `kmc/kpm/packages/noface` (noface puts the last two
back only when it's started). If you had turned it on, also delete
`/etc/upstart/noface-autostart.conf`.

**Offline dictionaries:** noface offers to download a book's dictionary over Wi‑Fi the
first time you look up a word. Without Wi‑Fi, download `dict-en.zip` or `dict-pt.zip`
from the [Dictionaries release](https://github.com/Andree37/noface/releases/tag/dictionaries),
unzip it, and copy the `dict-en` or `dict-pt` file into `noface-data`.

**If something's wrong:** attach `noface-data/doctor.txt`, what noface found on the
Kindle and whether it can run there, and `noface-data/noface.log` to a
[device report](https://github.com/Andree37/noface/issues/new?template=device-report.md).
`doctor.txt` names none of your books; `noface.log` may name a book's file where
something went wrong with it. With SSH, `/mnt/us/noface/noface doctor` writes the same
report again, and `/mnt/us/noface/noface selftest` runs noface's own checks without
touching the screen, your library or the Kindle's settings, naming books only by kind
and number.

**What only a Kindle offers:** these come from the Kindle's own software.

- Your place and your highlights and bookmarks in books from Amazon sync with the
  Kindle apps and your other devices, both ways. On EPUBs copied over USB they stay
  with noface.
- Books in your Amazon library are listed with the rest, and can be downloaded or
  removed from the device; the library can show only those downloaded. A tap on one
  not downloaded asks first whether to download it. Its tile then says it's downloading,
  at once, and once the Kindle says otherwise, that it's waiting for the Kindle to try it
  again, or failed. With nothing heard from the Kindle in 3 minutes, it's shown in the
  cloud again. A tap on it says more: when it was asked for, when the next try is, or why
  it couldn't be downloaded, with a way to ask for it again. Without Wi-Fi, noface waits
  half a minute for it to connect before it says so, and asks the Kindle for nothing.
- The Kindle's own sync, airplane mode and Bluetooth can be switched from noface.
  Wi‑Fi is off while a book is open. Each time the Kindle wakes, noface turns Wi‑Fi
  back on and asks the Kindle to sync, so books sent to it come down; in a book, Wi‑Fi
  goes off again a few minutes later, or as soon as it locks. A sync or a download you
  ask for in a book turns it on for a few minutes too. While the Kindle says a book is
  still coming down, Wi‑Fi stays on for it, till it's here, it fails or nothing has been
  heard of it for 3 minutes. Turned on by its own tile, Wi‑Fi stays on till you close the
  book. Airplane mode you turned on yourself is left on.
- noface reads how the Kindle's own downloads and syncs are doing from the Kindle's
  system log: for the few minutes after it asks for one, for as long as a book is then
  coming down, while the page about them, below, is open, and, while something is wrong,
  once a minute in the library till it's over. After those, a book's tile goes on saying
  what was last read only while it can still be so: a wait till soon after its next try, a
  failure till the book is asked for again. `noface.log` notes when a sync fails or
  downloads are stuck, naming no book.
- If a sync or download noface has just asked for fails, or downloads stay stuck, and the
  Kindle's download service has been running for a day or more, noface restarts the
  Kindle's download and sync services (`tmd`, `todo` and `archive`) and asks for a sync, so
  at most once a day. It doesn't while a book is coming down or without Wi-Fi, and says so
  in `noface.log` when it does.
- Holding Sync in the quick panel opens a page that says how the last sync went, which
  books are coming or couldn't come and why, and when the services were last restarted, as
  far as noface knows since it was started. From there you can ask for a sync, restart the
  Kindle's download service, or, after a question, restart all three services; each restart
  is followed by a sync. None is done in airplane mode. Without Wi-Fi, a sync waits half
  a minute for it to connect, then the page says it wasn't asked for; a restart is done
  all the same, and its sync waits so. A tap on a book there opens the same card as its
  cover, to ask for it again. A tap on Sync still syncs.
- When syncs keep failing or downloads stay stuck for a few minutes, and noface isn't
  restarting the services for it, the library says so in a notice over its page arrows, on
  every page of it and nowhere else. A tap on it opens the page above. Its cross puts it
  away till everything has worked again and then fails, or something else is wrong, or
  noface is started again. It goes by itself once all is well.
- The warm light can follow the Kindle's own schedule.
- The Kindle's own screens are paused while noface runs and come back however it ends.
- Books with DRM open in the Kindle's own reader.

The same, as the code declares it, is the table in
[ARCHITECTURE.md](ARCHITECTURE.md#what-each-family-provides).

## Checking a download

`SHA256SUMS`, published beside the zips, holds each one's checksum, and GitHub signed
where each was built: `gh attestation verify noface-*.zip -R Andree37/noface` says
whether a zip came from this repository's release workflow, unchanged.
