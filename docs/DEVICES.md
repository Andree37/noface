# Supported devices

Each supported device has its own zip in every release, named after it
(`noface-<version>-<model>.zip`); download the one for yours. A device is listed as
supported once noface's full test run has passed on a real one.

| Device | Zip | Tested on a real one |
|---|---|---|
| Kindle Paperwhite (12th generation, 2024) | `noface-<version>-paperwhite_12.zip` | Yes |

On a device that isn't listed, noface checks the screen, says it can't run, and returns
to the device's own home screen.

What each kind of device offers besides reading, such as syncing places and notes or
the way back to its own screens, is in its section below. The same is in a table in
[DEVELOPING.md](DEVELOPING.md#what-each-family-provides), made from the code.

## Being worked on

| Device | Status |
|---|---|
| Kindle Paperwhite (11th generation) and Signature Edition, 2021 | Its display driver to check, then a test run on one |
| Kindle (2022, 2024) | No warm light: its profile is to say so, which hides the warmth controls |
| Kindle Colorsoft (2024) | Its colour layer is drawn in grays |
| Kindle Scribe | Its display driver to check first |

Kindles from before about 2021 (Paperwhite 4, Oasis 2 and 3, Kindle 10th generation and
older) use a different display driver, NXP's `mxcfb`, and aren't planned for now.

## Kindle

**What it needs:** the Kindle jailbroken, with KMC and KPM installed (most jailbreak
guides install both).

**Install:**

1. Unzip the zip for your Kindle.
2. Connect the Kindle over USB. Copy the `noface` folder to its drive, and copy
   `noface/kpm/noface` into `kmc/kpm/packages`.
3. Eject the Kindle and type `;kpm launch noface` in its search bar.

To update, copy the new `noface` folder over the old one.

**Where things are:** noface itself is in the `noface` folder on the Kindle's drive,
which an update replaces. Your settings, places, notes, stats, dictionaries and
`noface.log` are in `noface-data`, which updates don't touch. Books are read from
`documents`, the Kindle's own books folder, where EPUBs copied over USB go too.
Typefaces you add go in `fonts`, the folder the Kindle reads added fonts from.

**Remove:** turn off opening noface when the Kindle starts, then delete the `noface`
folder and `kmc/kpm/packages/noface`. If you had turned that on, noface also added a
startup file in `/etc/upstart` (`noface-autostart.conf`), which you can delete.

**Checks:** over SSH, `/mnt/us/noface/noface doctor` and `/mnt/us/noface/noface
selftest`.

**What it offers besides reading:** these come from the Kindle's own software, so
other devices may not have them.

- Your place in books from Amazon and Send to Kindle syncs with Amazon's Kindle apps
  and your other devices, both ways.
- Highlights and bookmarks on those books sync with the Kindle apps both ways. On EPUBs
  copied over USB they stay with noface, as Amazon doesn't know those books.
- Books in your Amazon library are listed with the rest. You can download one, remove
  the download, or hide one and show it again later. Deleting a book from your Amazon
  library is done in the Kindle's own screens. Books bought in the Kindle's own
  screens or on Amazon show up in noface's library.
- The Kindle's own sync can be started from noface.
- Airplane mode can be turned on and off from noface. Wi‑Fi is off while a book is open
  and comes back when you leave it.
- Bluetooth can be turned on and off from noface.
- On a Kindle with warm light, the warmth can follow the Kindle's own schedule.
- The Kindle's own screens are paused while noface runs, and you can go back to them
  at any time. They come back however noface ends, after a crash too.
- noface can open when the Kindle starts. If it keeps failing to start, it turns that
  off by itself.

Books protected by DRM, as most bought from Amazon are, open in the Kindle's own
reader.

"Kindle" is a trademark of Amazon.com, Inc. or its affiliates, used here only to say
which devices noface runs on.
