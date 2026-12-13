# Supported devices

Each release has one zip per supported device, laid out for that device's screen. A
device is supported once noface's full test run has passed on a real one.

| Device | Download | Tested on a real one |
|---|---|---|
| Kindle Paperwhite (12th generation) | `noface-<version>-paperwhite_12.zip` | Yes |

Other Kindles aren't supported yet; a
[device report](https://github.com/Andree37/noface/issues/new?template=device-report.md)
helps. On a device a zip isn't for, noface checks the screen, says it can't run and
returns to the device's own home screen.

## Kindle

**What it needs:** the Kindle jailbroken, with KMC and KPM installed (most jailbreak
guides install both). Jailbreaking is your own choice, under your own agreement with
Amazon: it may go against their terms and void your warranty. noface doesn't
jailbreak anything.

**Install:**

1. Download the zip for your Kindle from the
   [latest release](https://github.com/Andree37/noface/releases/latest) and unzip it.
2. Connect the Kindle over USB. Copy the `noface` folder to its drive, and copy
   `noface/kpm/noface` into `kmc/kpm/packages`.
3. Eject the Kindle and type `;kpm launch noface` in its search bar.

noface can also be set to open when the Kindle starts. If it keeps failing to start,
it turns that off by itself.

**Update:** copy the new `noface` folder over the old one.

**Where things are:** noface itself is in the `noface` folder, which an update
replaces. Your settings, places, notes, stats, dictionaries and `noface.log` are in
`noface-data`, which updates never touch. Books are read from `documents`, the
Kindle's own books folder, where EPUBs and PDFs copied over USB go too. Typefaces you
add go in `fonts`.

**Remove:** turn off opening noface when the Kindle starts, then delete the `noface`
folder and `kmc/kpm/packages/noface`. If you had turned it on, also delete
`/etc/upstart/noface-autostart.conf`.

**Offline dictionaries:** noface offers to download a book's dictionary over Wi‑Fi the
first time you look up a word. Without Wi‑Fi, download `dict-en.zip` or `dict-pt.zip`
from the [Dictionaries release](https://github.com/Andree37/noface/releases/tag/dictionaries),
unzip it, and copy the `dict-en` or `dict-pt` file into `noface-data`.

**If something's wrong:** over SSH, run `/mnt/us/noface/noface doctor`, which reports
what noface finds on the Kindle and whether it can run there, and
`/mnt/us/noface/noface selftest`, which runs noface's own checks without touching the
screen, your library or the Kindle's settings, and names books only by kind and number.
Paste both, with `noface-data/noface.log`, into a
[device report](https://github.com/Andree37/noface/issues/new?template=device-report.md).

**What only a Kindle offers:** these come from the Kindle's own software.

- Your place and your highlights and bookmarks in books from Amazon sync with the
  Kindle apps and your other devices, both ways. On EPUBs copied over USB they stay
  with noface.
- Books in your Amazon library are listed with the rest, and can be downloaded,
  removed from the device, or hidden.
- The Kindle's own sync, airplane mode and Bluetooth can be switched from noface.
  Wi‑Fi is off while a book is open.
- The warm light can follow the Kindle's own schedule.
- The Kindle's own screens are paused while noface runs and come back however it ends.
- Books with DRM open in the Kindle's own reader.

The same, as the code declares it, is the table in
[ARCHITECTURE.md](ARCHITECTURE.md#what-each-family-provides).

## Checking a download

`SHA256SUMS`, published beside the zips, holds each one's checksum, and GitHub signed
where each was built: `gh attestation verify noface-*.zip -R Andree37/noface` says
whether a zip came from this repository's release workflow, unchanged.
