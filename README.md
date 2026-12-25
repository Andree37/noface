<h1 align="center">noface</h1>

<p align="center">
  A home screen and reader for e-readers, written to turn pages fast.
</p>

<p align="center">
  <a href="https://github.com/Andree37/noface/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/Andree37/noface?label=release"></a>
  <a href="https://github.com/Andree37/noface/releases"><img alt="Downloads" src="https://img.shields.io/github/downloads/Andree37/noface/total"></a>
  <a href="docs/DEVICES.md"><img alt="Supported devices" src="https://img.shields.io/badge/devices-supported%20list-informational"></a>
  <a href="LICENSE.md"><img alt="License: PolyForm Noncommercial" src="https://img.shields.io/badge/license-PolyForm%20Noncommercial-blue"></a>
</p>

<p align="center">
  <a href="https://github.com/Andree37/noface/releases/latest"><b>Download</b></a> ·
  <a href="docs/DEVICES.md">Devices</a> ·
  <a href="#faq">FAQ</a> ·
  <a href="docs/DEVELOPING.md">Developing</a>
</p>

<p align="center"><img src="docs/tour.gif" width="360" alt="A tour of noface on a Kindle, recorded from its screen, a caption under each part: the library with its covers, its filters and a series kept together; a book found by its title, its contents, page turns and a line highlighted; the start of each word set in bold; running mode; the reading stats and a calendar of the days read; a PDF cropped to its margins; a web page saved as a book from its address; a blog followed by its feed's address, its new posts waiting under Articles and then got, and one read; and Project Gutenberg's catalog browsed and a book downloaded from it. Each timed step drawn in one go shows its time beside its name, from the finger down until its screen is complete. Typing and the waits on the web are shown faster, as each part's caption says."></p>

noface replaces the home screen and the reader on an e-reader, and leaves the rest of
the device's own software in place. A page turns in about 90 ms with noface and about
300 ms with the stock reader on the same device, from finger down until the new page
is complete ([the two side by side](docs/speed.mp4),
[how it was measured](docs/DEVELOPING.md#how-the-speed-comparison-was-measured)).

## What it does

- Shows your books and nothing else: no store, recommendations or ads.
- Opens EPUBs and PDFs copied over USB, with no conversion. PDF pages are cropped to
  the book's margins, and a PDF with a password asks for it.
- Definitions, highlights, bookmarks, footnotes, contents and search.
- Your own typefaces, with the size, spacing, margins and hyphenation you choose.
- How long a book has left, learned from your own reading speed in it.
- Reading stats: the book being read, how far and how long, and a calendar of the
  days you read, each shaded by how long.
- Books in a series grouped by their file names, with the next one offered.
- Web articles kept as books: type a page's address into the library's search and its
  article, without the page's menus, ads or comments, is saved to read offline.
- Reading lists followed from the web: an RSS or Atom feed, such as a read-later
  service's or a blog's, or a plain list of addresses. Type a site's name or a feed's
  address into the library's search, and noface finds the feed and shows it before you
  follow it; or put the address on a line of `reading-lists.txt` in noface's data
  folder. New links wait in the library until you get them; each is saved
  as an article, or kept as it is when it's an EPUB or PDF. The lists followed have a
  page of their own, where one can be shown alone, checked, or no longer followed. An
  article can be deleted from its actions.
- Book catalogs that publish an OPDS 1.2 feed, browsed on the e-reader: a catalog's
  sections and pages, its search where it offers one or its address is given, and a
  book's author, description and cover. Download saves its EPUB, or else its PDF, in a `Catalogs` folder, when
  the catalog gives it freely. Project Gutenberg is offered from the start; others are
  added by typing their address into the library's search. Catalogs that need a
  sign-in aren't supported yet.
- Any book can be hidden. Hidden books stay out of the library and its search, and
  show only behind a PIN you choose. The stats still count them and the time spent
  reading them, without naming them. The PIN is a privacy curtain, not encryption:
  deleting `hidden-pin` from noface's data folder over USB resets it, and the books
  stay hidden.
- A mode for reading on a treadmill, and one that sets the start of each word in bold.
- Your places, notes and stats kept in a folder of their own, which updates don't
  touch.
- Written to get the most out of the hardware it runs on. On the Kindle Paperwhite
  (12th generation), a MediaTek MT8512 system-on-chip with two ARM Cortex-A53 cores,
  noface is compiled for the Cortex-A53 itself and uses both cores: a PDF's next pages
  are drawn on the second core while you read, and pictures are decoded and scaled with
  the A53's NEON vector instructions. Memory is reserved when noface starts and bounded for
  each screen, so a large library or book never makes it grow.

## Supported devices

noface runs on the Kindle Paperwhite (12th generation). [DEVICES.md](docs/DEVICES.md)
lists each supported device and what only it offers.

## Install

Download the zip for your device from the
[latest release](https://github.com/Andree37/noface/releases/latest), then follow its
steps in [DEVICES.md](docs/DEVICES.md), which also covers updating and removing it.

## FAQ

**Will I lose my books, highlights or places?** No. Your books stay where they are,
and noface keeps its own places, notes and stats in a folder updates don't touch.

**Can I go back to the device's own software?** Yes, from noface's panel, at any time.

**Can it open books I bought?** They're listed with the rest. noface never removes or
works around DRM, so books with DRM open in the device's own reader.

**How do I report a problem?** [DEVICES.md](docs/DEVICES.md) says what to run and what
to send.

## Legal

noface comes as is, with no warranty. It is an independent project, not made,
endorsed or supported by any device maker. "Kindle" is a trademark of Amazon.com, Inc.
or its affiliates, used here only to name the devices noface runs on.

## License

Free for personal, noncommercial use under the
[PolyForm Noncommercial License 1.0.0](LICENSE.md): use it, change it and share it,
but don't sell it or build it into a commercial product. Contributions are welcome and
come under the same terms.

noface builds on [stb](https://github.com/nothings/stb) (its font and picture readers
are Zig ports of stb_truetype and stb_image), the TeX hyphenation patterns
and [Wiktionary](https://www.wiktionary.org) definitions (CC BY-SA 4.0), each under its
own license: see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
