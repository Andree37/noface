# Saved data

noface keeps what's slow to work out in files, each starting with its kind, its version
and its key (`src/base/saved_file.zig`). A file of another version is never read: what
it held is worked out again, once. The reader's places, notes and stats aren't among
them, and outlive every raise.

The lists and catalogs the reader follows, and what's kept of them, are lines of text with
no such head, and most can't be worked out again. The last four sections say what each
does with a file of another version: a raise must never lose what the reader follows, nor
the folders their books are in.

When a change alters what a store holds or how it's written, raise its version, note
here what changed, and record its print again. A store is raised once a release: a
second change before the release joins the same version.

A file is read whole, or mapped only while it's read back: one renamed over on the user
drive while it's mapped faults the program on its next read of it. The library's index
alone stays mapped, and a new one's files have names of their own. Nothing in a file is
trusted. Anything off, a length, a count or a number no file is written with, reads as
nothing saved. A book opened with a password has none of its text or pages saved, as they
would lie on the drive unlocked.

The breaks, a PDF's text and measures, and the page shown last each have a print of what
the code finds in the test books, recorded beside the version. A test fails when it
changes, so a change that alters what's saved can't leave the version behind, and one
that doesn't leaves every reader's files in place.

noface 0.5.9 and before counted a book as read at 99%, without marking it. Such a book is
marked read once, as its state file is read (`src/sys/state.zig` `read_by_percent`). Where
the device's store keeps the mark, the library sends it there as it loads, the state file
saved first: that says it's done, so the mark is never sent twice, and a later Mark as
unread stays. A file that can't be saved is tried again at the next load. The stats aren't
told, as the book wasn't finished that day.

## Page breaks

`layout_version` in `src/screens/reader/page_store.zig`. Where each book's pages break,
and its words counted. The scenario that checks the recorded page breaks
(`src/testdata/recorded/<model>/breaks.txt`) says when to raise it. A raise has each
book laid out once again as it's next opened.

A book's file keeps the breaks of the last few settings it was read with, so going back to
a size or a typeface finds them, and the words counted once for all of them.

- **4:** a note's mark is told by its letters in any script (model/notes.zig `is_mark`),
  so a book with marks in Cyrillic or Japanese flows otherwise.
- **5:** a word holding a byte that isn't UTF-8 has its width (it had none); a tag that
  closes itself (`<i/>`) styles nothing after it; a note set smaller opens with its mark
  run into its text; and a link a picture or line break cuts still marks its note. Pages
  saved by 0.2.0 would skip lines.
- **6:** each of the book's sections (a title page, a chapter's file) starts a page.
- **7:** and so does its top heading (an <h1>, a KFX heading of level 1), a title.
- **8:** a title only after running text, what leads into it kept with it
  (model/book.zig `PageStarts`); a blank line alone on a page is no page to break after.
- **9:** running text is a sentence's end, in any script; a title's page starts at what
  leads into it; a blank line carried onto a page takes no room, nor keeps a picture off
  it.
- **10:** the words before each paragraph are saved after the breaks, the files before
  holding none.
- **11:** a file keeps several sets of breaks, the book's words once after them, and a
  hash of all of it.
- **12:** kept under the book's print (formats.zig `print`), its content's as well as
  its size, no longer its size alone, so another edition of the same size, read back the
  same, isn't given this one's breaks and words; every book laid out and its words
  counted once again.
- **13:** the file starts with the head every saved file does, the version in it; every
  book laid out and its words counted once again, its breaks where they were.
- **14:** its header and each set's written as structs (`FileHeader`, `SetHeader`), each
  padded with zeros to a whole 8 bytes, where 13 packed them; every book laid out once
  again, its breaks where they were. Raised, not folded into 13, which never shipped
  either (0.5.0 wrote 12): a file 13 wrote reads as another version's, never misread.
- **15:** a picture its own decoder turns down (a PNG whose first chunk isn't its
  header, a JPEG it can't read) leaves the layout, and one with bytes between its
  segments joins it (epub/picture.zig, through gfx/picture_header.zig). Raised, not
  folded into 14, which never shipped either: what a reader at 0.5.0 (12) has is laid
  out once again all the same, and a device that ran 14 has its stale breaks made again.
- **16:** a book's picture is sized in whole pixels by rows.fitted (layout/text.zig
  `image_size`), where float rounding could leave it a pixel short and its page break
  elsewhere. Raised, not folded into 15, which never shipped either: a device that ran
  15 has its breaks made again, and 0.5.0's (12) are still laid out once.
- **17:** an EPUB's spine item or picture noface can't read is read by its manifest
  fallbacks, a picture in the spine is a page, and a picture the manifest doesn't list
  isn't drawn (epub/epub.zig `spine_content`, epub/pictures.zig); and a data URL's JPEG
  or PNG is drawn (epub/data_url.zig). An SVG is a picture laid out at its root's size,
  a file in the spine or named by `img`, or written into a chapter, which is one picture
  where each `image` inside it was one (epub/epub.zig `add_inline_svg`). A WebP is a
  picture laid out at its canvas's size (gfx/webp.zig), not left out.
- **18:** a JPEG 2000 picture is laid out at its size (gfx/picture_header.zig), not left
  out, as it was drawn all along but never sized.
- **19:** a line ends where Unicode's line breaking algorithm allows
  (text/line_break.zig, UAX #14), not only at spaces: after a hyphen or a slash, between
  ideographs, never before closing punctuation, so lines and the pages they make fall
  otherwise. And an EPUB's preformatted text (`<pre>`) keeps its lines and indents, a
  size smaller (epub/draft.zig `add_preformatted`).
- **20:** raised and lowered text (`sup`, `sub`, a formula's powers, a note's mark) is
  measured as it's drawn, a step smaller, and a word styled in part as each part is
  (layout/lines.zig `Pieces`). An EPUB's lists are set in, with their items' markers; its
  quotations have their marks; and text it hides takes no room. The words in its SVGs
  count among the book's (render/svg_words.zig). And it's set as its style sheets say
  (epub/styles.zig): sizes, alignment, margins, small capitals and what's hidden.
- **21:** a style sheet's sizes and margins are read however many digits they're written
  in, a sheet for screens among others is read, and a form feed in one is white space
  (epub/styles.zig), its rules for elements in others, children of them or with an
  attribute and those in a `@media` for screens applied, a `<style>` in a chapter's body
  read, and linked sheets style the SVGs written into a chapter; and the words of an
  SVG's text are placed as its `tspan`s and the text round them say, a link's and the
  last of them no longer lost (render/svg_text.zig), so its lines count their words
  otherwise.
- **22:** more of an EPUB's markup read: a declaration whose `important` stands apart
  from its `!`, and a rule for elements with several attributes (text/css.zig); what's
  `important` put over what isn't (epub/styles.zig); an
  attribute without a value, as `hidden` and `reversed` are written (base/xml.zig); a
  reversed list without a `start` numbered down from how many items it holds
  (epub/lists.zig), where it had no numbers; the text after a `<` that starts no tag
  (base/xml.zig); and a word that ends with a hyphen or dashes, as a compound's first
  part does, hyphenated, and one that's part of an address, which a `/` or a `.` joins,
  not (layout/hyphen.zig), so lines and the pages they make fall otherwise. Places,
  bookmarks and highlights aren't moved: after such a `<` they may stand a little off in
  their book. Also a PNG with a palette is sized with as many pixels as a gray one may
  have (gfx/png.zig), where each was counted as four, so one of more than 268 million is
  laid out, not left out. And the space a book leaves between its paragraphs, by the
  margins and padding of its blocks, its empty lines and its rules, is left before the
  next (epub/gap.zig), past what most of its paragraphs have, which is the reader's own;
  a heading of several lines keeps them together. And a paragraph's first line starts
  where its `text-indent` says, out to the left for verse, unless that's where most of
  the book's do, which is the reader's own. And text is set in the letters its
  `text-transform` asks for, pages start where the book has them, and what's floated to the
  right, a verse's number say, is kept apart from the words by it. And tables of several
  columns are set in columns, a row whole on its page and a header with the row under it
  (epub/tables.zig, layout/table_rows.zig), and the text of a table's `th` is bold. A cell,
  a row or a caption left open ends with its style at the next part of its table
  (epub/tags.zig `left_open_before`), so places move only in a book where one left open
  was hidden or floated.

## A PDF's text and measures

`version` in `src/screens/reader/fixed_store.zig`. What reading a PDF's text and
measuring its pages' ink found. `made_by_print` says when to raise it. A raise has each
PDF read and measured once again.

Pages are measured in the fonts the PDF embeds, and in noface's stand-in faces for those it
can't draw. Most PDFs never need them, so the faces aren't in the key: the file says
whether a page measured may have been set in them, and which they were, and one measured
in other faces than today's is measured again. A page whose measure ran out of memory is
saved as not measured, as that depends on what else the memory held, not on the page.

- **1:** the first.
- **2:** pages measured with text's contrast (render/painter.zig `text_ink`), its faint
  edges no longer ink; the test PDFs' print the same, their text solid.
- **3:** letters drawn once and painted again at the nearest quarter pixel
  (render/letters.zig), their edges an eighth of a pixel off at most; the test PDFs'
  print the same, their letters set on whole pixels.
- **4:** dashed lines drawn with their dashes (render/page.zig `stroke_of`), which
  before were read from memory already let go of, mostly not drawn at all; the test
  PDFs' print the same, as they have none.
- **5:** the header says whether pages were measured in the stand-in face, and which
  face, so a PDF's measures in one book face aren't kept in a wider one; every PDF read
  and measured once again. The test PDFs' print moves with the header alone.
- **6:** light gray text keeps its own gray (render/painter.zig `text_gray`) where the
  contrast took it to white, so pages set in it measure their text; the test PDFs' print
  the same, their text black.
- **7:** the file starts with the head every saved file does, the version in it, its key
  the book's print (formats.zig `print`) and the screen; and a PDF's composite fonts are
  split by their own CMaps, its Flate streams read to their end, its streams undone by
  their own crypt filters and its wrong table entries found where the file has them
  (pdf/), so such a book's text and measures can differ: every PDF read and measured
  once again. The test PDFs' print moves with the header alone.
- **8:** a closed path joined at its start, where it was left unjoined when its last
  point repeated its first (render/path.zig), so a stroked frame's or arrowhead's corner
  can ink a pixel more, and a page's ink measure with it; every PDF measured once again.
  The test PDFs' print moves with the header alone.
- **9:** the header written as a struct (`Header`), the face's print before whether it
  was used, padded with zeros to a whole 8 bytes, where 8 packed it; every PDF read and
  measured once again. Raised, not folded into 8, which never shipped either (0.5.0
  wrote 5): a file 8 wrote reads as another version's, never misread. The test PDFs'
  print moves with the header alone.
- **10:** a PDF's CMYK JPEGs read as stored, not taken as inverted, dashes turning
  corners and following curves, subpaths of no length drawn as the spec says (render/),
  so a page's ink measure can differ; every PDF measured once again. The test PDFs'
  print moves with the header alone, as they have none of these.
- **11:** a PDF's colours made gray by a picture's weights (gfx/decoded.zig
  `luma_weights`, 77, 150 and 29 out of 256) where they were 0.3, 0.59 and 0.11, so a
  coloured page's grays move by a level at most, and its ink measure can with them;
  every PDF measured once again. The test PDFs' print moves with the header alone, as
  they're black on white.
- **12:** a PDF's CMYK made gray by inks that multiply, its colours and its pictures'
  samples as its JPEGs' (gfx/decoded.zig `cmyk_gray`), where they added them; and an RGB
  colour's gray its fraction dropped (`luma`), as a JPEG's was, where it was rounded; so
  a page in colour can measure its ink otherwise. Raised, not folded into 11, which
  never shipped either (0.5.0 wrote 5): a file 11 wrote reads as another version's,
  never misread. The test PDFs' print moves with the header alone, as they're black on
  white.
- **13:** a PDF's pictures drawn under their own soft or image masks, a damaged page
  tree read for every page it reaches, a content stream read on past what it can't read
  (each operator its last operands), a damaged Flate stream's last bytes kept, a page's
  resources put over its ancestors' kind by kind, TIFF predictors at every depth, an
  inline picture after a CR LF, and a wrong table's missing objects found (pdf/,
  render/picture.zig); a PDF font's codes found by its encoding's glyph names (bare CFF
  and TrueType fonts, render/glyphs.zig), a CFF font's em by its matrix and its accented
  glyphs drawn, a composite font naming an identity `ToUnicode` read as UTF-16 text
  (pdf/text_font.zig), and fonts a PDF leaves out drawn in noface's own stand-in faces
  (render/stand_in.zig), not the reader's book face; a Type 3 font's glyphs drawn by
  their descriptions (pdf/walk.zig), its widths read in its glyph space, a code a simple
  font's widths don't cover as wide as its `/MissingWidth`, an unfiltered inline picture
  as long as its dictionary says; shadings and shading patterns drawn, separation,
  DeviceN and Lab colours made gray through their own functions (render/shading.zig,
  render/color.zig), and a form clipped to its box (pdf/walk.zig); text a composite font
  sets down placed and read down (pdf/text_state.zig, pdf/text.zig); optional content
  the document doesn't show neither drawn nor read (pdf/optional.zig); a picture or
  stencil drawn smaller than its samples each pixel their mean (render/picture.zig);
  tiling patterns drawn by their cells, not a flat gray (render/tile.zig); a Type 1
  font's glyphs drawn from its own program (gfx/type1.zig), not a stand-in face; soft
  masks, blend modes and transparency groups drawn as transparency asks
  (render/transparency.zig); JPEG 2000 pictures (JPXDecode) decoded and drawn
  (gfx/jpx.zig), and CCITT fax pictures (CCITTFaxDecode) and JBIG2 pictures
  (JBIG2Decode), a scan's, decoded and drawn (pdf/ccitt.zig, pdf/jbig2.zig), not passed
  over; a composite font's codes split by the predefined CJK CMap it names and its text,
  without a `ToUnicode` map, read through its collection's characters
  (pdf/cjk_tables.zig), and a font of CJK text it leaves out drawn in the CJK face
  (render/stand_in.zig), whose file the face's print (`stand_in_print`) says whether
  pages were measured with: so a book's pages, their text and their ink measures can
  differ; every PDF read and measured once again. The test PDFs' print moves with the
  header alone, as they have none of these.
- **14:** every curve cut into lines within the device's flatness tolerance
  (gfx/flatten.zig), where a page's paths and glyphs were cut by their length; and a
  picture's pixels each the box mean of the samples under it, each sample by the share
  of it covered and rounded to the nearest gray (gfx/box_mean.zig), where whole samples
  were averaged and a picture drawn larger took the one under each centre: so a page's
  curves, letters and pictures ink their pixels otherwise, and its ink measure with
  them; every PDF measured once again. Both changes in one version, as neither shipped.
  The test PDFs' print moves with the header alone. Also in 14, as none of it shipped
  either: a `ToUnicode` map written with `cidrange` and `cidchar` read as codes to
  characters (pdf/text_font.zig `read_cmap`), and a font called fixed-pitch whose widths
  differ drawn in a proportional stand-in face (render/stand_in.zig `choose`): so such a
  book's text, and its ink measures, differ. And a ZapfDingbats font's codes read by its
  own encoding and glyph names (pdf/encodings.zig `zapf_dingbats`), and drawn in the
  symbols face, whose file the faces' print says whether pages were measured with. And
  text in a stroking mode stroked, its outline alone where it isn't filled
  (render/text_draw.zig), where it was filled: so such a page's ink, and its measure,
  differ. And a `W` no painting follows in a form clipping nothing after it
  (pdf/walk.zig), so such a page inks what it hid. And a line stroked through a
  transform that stretches one way more than another as wide as it makes it each way
  (render/path.zig `through`), so such a page's lines ink otherwise. And an object in an
  object stream found where the stream's header numbers it (pdf/document.zig
  `position_of`), so a file whose table wraps its index reads its own objects. And a
  standard font's non-breaking space and soft hyphen as wide as its space and hyphen
  (pdf/text_font.zig `typeset_as`), so such text is set narrower. And a graphics state's
  `/Font` set as `Tf` sets one (pdf/walk.zig), so such text is read and set in its own
  font. And a picture's colour key leaving its samples out (render/picture.zig
  `key_gray`), so such a page inks less. And a font giving no widths, or too few, as
  wide as the standard font of its kind (pdf/text_font.zig `own_widths`), where each
  code was half an em, so such text is read and set otherwise. And a Flate picture
  charged the page's time its own inflater takes (render/picture.zig
  `inflated_byte_work`), less than the standard library's took, so a page that ran out
  of time before its last pictures draws them, and inks more. And, from the review
  before it shipped, a ToUnicode map's CID ranges turned against one budget for the
  whole map (pdf/text_font.zig `put_cid_ranges`), so a map of ranges past any character
  reads fewer codes; and curves cut and filter chains charged to the page's time
  (render/path.zig, pdf/document.zig), so a page of them inks less once its time is
  spent.
- **15:** an encrypted file's object of more side-by-side values than objects nest deep
  decrypted (pdf/document.zig `decrypt_strings`), and an AES string that isn't whole
  blocks losing only its tail (pdf/crypt.zig `aes_cbc`), so such a file's fonts' widths
  and its text read where they were lost. And a damaged file whose trailer is its
  cross-reference stream's dictionary keeping its `/Encrypt` (pdf/xref.zig `recover`),
  so its saved text is its text decrypted, where it was the encrypted bytes. Also in 15,
  as it didn't ship either: a page's content walk charged to the page's time
  (pdf/walk.zig `turn_work`, `byte_work`), its text read within as much (pdf/text.zig
  `text_work_max`) and its measure's drawing within the page's budget, so a page of more
  operators than its time pays for saves the text, and the ink measure, of what's read
  by then. The test PDFs' print moves with the header alone.
- **16:** a code an embedded font has no glyph for drawing the font's own `.notdef`, and
  MacRomanEncoding's currency sign read and drawn as itself, not as a Mac map's euro
  (render/glyphs.zig, pdf/encodings.zig), so such a page's text and ink differ. And each
  kind of drawing and reading charged the time it takes on the device
  (gfx/work_budget.zig), so a page that ran out of time before its last pictures inks
  more, and one that ran on past it inks less. A page of many tiling patterns of a size
  painted in each, not in the pattern gray (render/tile.zig). Text in Wingdings and
  Webdings read as their own signs (pdf/encodings.zig), and drawn as them where the file
  doesn't carry the font; and what blends on bare paper laid as itself
  (render/transparency.zig `paper_told`), so such a page's ink differs. The test PDFs'
  print moves with the header alone.
- **17:** a name with a `#` that two hex digits don't follow read as it's written
  (pdf/object.zig `name`), where what held it was lost, so such a page has its fonts and
  their text; and a colour of 32 components in a pattern no longer ending the page there
  (pdf/content.zig `operands_max`); and a halftone whose bitplanes end without an end of
  block (pdf/jbig2_generic.zig `decode_mmr`), and what follows pictures that fail
  (base/memory.zig `bump_align`), inked otherwise.
  Also a composite glyph's components are scaled once, where they were scaled twice, and
  put by the points they name, where those stayed at the origin (gfx/truetype.zig); a
  CFF font in the Expert or ExpertSubset charset is drawn by its own names, and a
  CID-keyed one that names a predefined charset has all its glyphs (gfx/cff.zig); and a
  JPEG 2000 picture's tiles after a tile-part whose header is damaged are decoded
  (gfx/jpx_codestream.zig): so such a page inks otherwise. The test PDFs' print moves
  with the header alone.

## The library index

`file_format` in `src/library/index.zig`. What the library shows of each book. It's raised
when a record is written otherwise, and when a book's title, author, series, format or
cover is worked out otherwise, as a book whose file hasn't changed isn't read again. The
test "an index is written as its version's recorded print" (`builder.zig`) notices the
first, but builds only three books, so it may not notice the second. A raise has every book
read again once.

- **8:** no book in the cloud without its store key (the device's catalog).
- **9:** each book's own reading speed.
- **10:** a PDF's cover, drawn from its first page.
- **11:** a title written as a shared library names its files, its title alone.
- **12:** an EPUB's cover saved at the library's size, so each EPUB is read again once,
  and its cover, saved whole before, made again over it as the library first shows it.
- **13:** a book's cover in one state (`catalog.CoverState`), a PDF's made as it's first
  shown as an EPUB's is, and what noface's walk found by its bytes (`Record.Found`), its
  flags a packed byte; every book read again once, a cover saved before kept.
- **14:** every file starts with the head every saved file does, its version in it,
  where a magic named it; and a book the walk listed by its name alone is kept so
  (`catalog.Format.by_name`), read again at the next build, where 13 kept it as read. 13
  and 14 never shipped (0.5.0 wrote 12), and the record's layout is the same, so the
  second change is folded into 14, not a version of its own.
- **15:** a PDF's own information found where a damaged file keeps it (pdf/: a wrong
  table's missing objects found, a file without its header read), so a PDF's title,
  author and whether it's read at all can differ; and an EPUB's title and author have
  their whitespace stripped and collapsed (EPUB 3.3 Reading Systems 5.3), so it's listed
  by its tidied name: every book read again, once for both.
- **16:** a PDF the reader now opens where it was refused (pdf/: an object stream's
  objects found where its header numbers them, fonts and pictures read that weren't), so
  a cover found unmakeable (`catalog.CoverState.failed`) is tried again: every book read
  again once. Also in 16, as one raise a release: any book may be hidden, on the device
  as well as in the cloud (model/hidden.zig names a book the store doesn't know by its
  path), so the hidden ids hold books on the device and coming down too, which `local`
  and `downloading` now count with those listed.
- **17:** a PDF the empty password doesn't open kept as locked
  (`catalog.Format.locked_pdf`), without a cover, so opening it asks for its password
  straight away, never first trying none; its flags two bytes, its availability among
  them: every book read again once.
- **18:** a locked PDF kept as an origin of its own (`Record.Found.locked_pdf`), three
  bits where it was a PDF's two and a bit of its own, so the cover's bits moved: every
  book read again once.
- **19:** a book of the device's catalog whose title cleans away to nothing (none in its
  database, or only a file name's leftovers) titled by its file's name, as a walked book
  is, or else its store key, and a row giving none of them not listed; a file's name
  with nothing ahead of its only dot (".epub") titled by the whole of it: every book has
  a title. Also in 19, as one raise a release: a PDF's title and author without a text
  string's language escape (pdf/info.zig), and a damaged PDF whose trailer is its
  cross-reference stream's dictionary read with its `/Info` and `/Encrypt` (pdf/xref.zig
  `recover`), so its title, author and lock are its own. Every book is read again once.
- **20:** a PDF the reader now opens where it was refused: one with a `#` in a name that
  two hex digits don't follow (pdf/object.zig `name`), one with its table lost and its
  catalog's type spelt in escapes (pdf/xref.zig `name_is`), and a locked one whose crypt
  filter's length isn't a number (pdf/crypt.zig `length_given`); an EPUB whose package has
  a `<` that starts no tag, in its title say, read whole (base/xml.zig), where the text
  after it was lost, or the book refused; and a cover whose file's name has a `%` without
  two hex digits after it found (epub/paths.zig). Every book is read again once. Also in
  20, as one raise a release: the books in order by title, and the ids of those coming
  down in a file of their own, no limit on how many books there are, and each build's files
  named by it.

## Drawn covers

`drawn_by` in `src/render/cover.zig`. The covers noface draws or fits. Raise it when a
cover would come out otherwise: how a PDF's page is drawn, or how a picture is decoded
or fitted. A raise has each saved cover made again once.

- **1:** the first saved with it: masks drawn as masks, not black boxes; text drawn by
  the one rasterizer, its outline whole; a bare CFF font's codes found by its encoding's
  glyph names, its em by its matrix and its accented glyphs drawn, and a TrueType font's
  codes found through all its maps (render/glyphs.zig); a Type 3 font's glyphs drawn by
  their descriptions, not the stand-in face (pdf/walk.zig); shadings and shading
  patterns drawn, separation, DeviceN and Lab colours made gray through their own
  functions (render/shading.zig, render/color.zig), and a form clipped to its box; text
  a composite font sets down drawn down (pdf/text_state.zig); optional content the
  document doesn't show left out (pdf/optional.zig); a picture or a stencil drawn
  smaller than its samples each pixel their mean (render/picture.zig); tiling patterns
  drawn by their cells (render/tile.zig); a Type 1 font's glyphs drawn from its own
  program (gfx/type1.zig), not left out; soft masks, blend modes and transparency groups
  drawn as transparency asks (render/transparency.zig); JPEG 2000 pictures, CCITT fax
  pictures and JBIG2 pictures decoded and drawn (gfx/jpx.zig, pdf/ccitt.zig,
  pdf/jbig2.zig), not passed over; an EPUB's SVG cover drawn (render/svg.zig), and its
  WebP cover decoded (gfx/webp.zig), not left without one; a PNG cover's transparent
  parts over white, not the colour they hold (gfx/png.zig); a composite font's codes
  split by the predefined CJK CMap it names (pdf/cjk_tables.zig), not read as the
  identity, so its glyphs are the ones it selects.
- **2:** every curve cut into lines within the device's flatness tolerance
  (gfx/flatten.zig), a glyph's as a path's, so a PDF cover's curves and letters, and an
  SVG cover's curves, come out otherwise; and every picture scaled to a cover, and every
  PDF picture drawn on one, each pixel the box mean of the samples under it, each by the
  share covered, rounded to the nearest (gfx/box_mean.zig), where whole samples were
  averaged and rounded down. Both in one raise, as neither shipped. Also in 2, as it
  didn't ship either: a PDF cover's text in a stroking mode stroked, its outline alone
  where it isn't filled (render/text_draw.zig), where it was filled. And a Flate picture
  charged the page's time its own inflater takes (render/picture.zig
  `inflated_byte_work`), so a first page that ran out of time before its last pictures
  draws them on its cover. Also in 2, from the review before it shipped: each shape
  painted in a tiling pattern given a tile for its own reach (render/page.zig
  `ink_ready`), where those after the first lost the pattern; a shape or text whose
  pattern cell is refused drawn once, not twice (pdf/walk.zig); an outlined glyph's
  contours stroked closed (render/text_draw.zig); a stroke's reach its device reach
  (render/path.zig `Stroke.reach`); an inline picture's /I space read as Indexed, and
  its in-place space read for it alone (render/color.zig); content marked by an optional
  content group the document doesn't hold shown (pdf/optional.zig); and curves cut and
  filter chains charged to the page's time (render/path.zig, pdf/document.zig), so a
  page of them stops.
- **3:** a PDF page's content walk charged to the page's time, each operator and glyph
  it reads and each byte of content (pdf/walk.zig `turn_work`, `byte_work`), and ended
  once it's spent: so a first page of more operators than its time pays for stops there
  on its cover, where it read on to its end.
- **4:** a code an embedded font has no glyph for drawing the font's own `.notdef`, and
  MacRomanEncoding's currency sign told from a Mac map's euro (render/glyphs.zig,
  pdf/encodings.zig), where neither was drawn; and each kind of drawing charged the time
  it takes on the device (gfx/work_budget.zig), so a first page of pictures or of
  clipped fills is drawn whole where it stopped, and one of gradients stops where it ran
  on past its time. A page of more tiling patterns of a size than its memory for tiles
  held, or of one whose box starts inside the page, painted in them, not in the pattern
  gray (render/tile.zig). And Wingdings and Webdings a file doesn't carry drawn as their
  own signs (pdf/encodings.zig), where they were letters; and what blends on bare paper
  laid as itself (render/transparency.zig `paper_told`), where it was blended with
  white. And an SVG's shapes and text painted with a `pattern` drawn in it
  (render/svg_pattern.zig), where they were left bare.
- **5:** an SVG's words in a `tspan` that gives no place stand where the text round it
  says, and a place in per cent or `em` is of the viewport and the font's size
  (render/svg_text.zig), where they stood at the corner; the words of a link in a text,
  and the last of one in many `tspan`s, are drawn; and a style sheet of its own for
  print isn't read, and its rules for elements in others or children of them are.
- **6:** a PDF's halftone whose bitplanes end without an end of block drawn from each
  plane where it begins (pdf/jbig2_generic.zig `decode_mmr`); a name with a `#` that two
  hex digits don't follow read as it's written (pdf/object.zig `name`), so what it names
  is drawn; what follows a colour of 32 components in a pattern drawn (pdf/content.zig
  `operands_max`); and a page's pictures that fail giving back their memory
  (base/memory.zig `bump_align`), so what's drawn after them has it; and an SVG's own
  style sheet read further: a declaration whose `important` stands apart from its `!`, a
  rule for elements with several attributes, and an address in an unquoted `url()` with
  a `!` or a `;` in it (text/css.zig), what's `important` put over what isn't, its own
  attributes without a value read, one of a property given none leaving what's inherited (base/xml.zig, render/svg_style.zig), and
  the text after a `<` that starts no tag drawn (base/xml.zig). Also a PDF's composite
  glyphs, its fonts in CFF's Expert charsets or none of their own and its damaged JPEG
  2000 pictures are drawn as in 17 of a PDF's measures; a PNG with a palette is decoded
  with as many pixels as a gray one may have (gfx/png.zig); and in an SVG, a `transform`
  is read however many functions it lists (render/svg_path.zig), a group or a text is
  clipped by a `clip-path` in units of its box, which one of no width or height isn't
  (render/svg.zig), and the box of a curved shape is what its curves reach, not their
  control points, so a gradient, a pattern or a clip in units of it moves.

## The page shown last

`version` in `src/screens/reader/shown_store.zig`. The page a PDF was left at, shown as
it's opened again. `made_by_print` says when to raise it.

It's the page as the renderer draws it, before the reader's marks, the ribbon and the
footer, so nothing the reader sets changes it. Its key holds the renderer's version and
the program's build too, so a page drawn by another noface is never shown.

- **1:** the first.
- **2:** the matrix the page was placed on the screen by is saved with it, and the page
  is shown only where it's placed so again (`put`): one saved while its measure failed,
  shown whole, and measured on opening again, is drawn, never shown with its words where
  the page is placed now.

## The reading lists and the catalogs followed

`version` in `src/source_lines.zig`, whose `Store` reads and writes both files:
`reading-lists.txt` (`src/reading_lists.zig`) and `catalogs.txt` (`src/opds_catalogs.zig`),
in the data folder, named for a reader who opens them over USB.

A line is a web address, its title after a tab, and after another tab the store's own
fields: a catalog's is the template its search is made from. A reader may write a file too.
A line starting with `#` is a note, kept as it is whenever noface writes the file again, and
a UTF-8 byte order mark, as an editor may write first, is passed over. A store may name
lines it holds before its file is ever written (`defaults`, Project Gutenberg's catalog):
read as the file while there's none, and written with it the first time noface changes it,
so one taken out stays out.

The version is said on a note of its own, `# version N`, written under the file's header,
among the notes the file starts with; a reader's note further on never says one. A file
without one, written before versions were, is of the first. One of a newer version, written
by a later noface, reads as holding nothing and is never written over, so going back to an
older noface loses none of it. So does one whose version line says no version noface has had,
as a hand may leave it.

- **1:** the first.

A line is known by its key, the hash of its address (`key`), never by its title. It's what
the files below name it by, so how it's made never changes.

## The folder a source's books are saved in

`folders`' `version` in `src/reading_lists.zig` and `src/opds_catalogs.zig`: the files
`reading-lists-folders` and `catalogs-folders`, written by noface alone. A line is a source's
key in hex, a tab, and its folder's name. It's written the first time the folder is wanted,
named after the source's title then, and never written again: a source retitled after, by
hand or by noface naming an untitled one, keeps saving its books in the folder they're in,
and one taken out and added again takes its folder back. It's added only once the file was
read through with none for the source, so there's never a second; while the file can't be
read or written, or is a later noface's, the folder is named after the title each time. A
source saved into before folders were kept has its books in the folder its title names, so
the first name kept is the right one.

- **1:** the first. An older version's lines are kept as they are (`Keyed.older`).

## What waits in the reading lists, and what was tried

`src/reading_lists.zig`. Neither file has a version.

`reading-lists-waiting` holds the items found new, waiting for the reader to get them. A
line's fields, tabs apart: how many times its fetch failed in a way that may pass, one digit;
what's fetched for it, its book file or else its link; its title; its list's title as it was
written down, which names the list's folder only where none is kept yet; and its list's key
in hex. An item done with, saved or given up on, has its first byte written over with `#`
where it lies. Those, and the items of lists followed no more, are left out as the file is
written again, before a getting and after it.

`reading-lists-tried` holds a key in hex a line: of each link tried, whatever came of it, so
none is fetched again, and of each list checked once. On a list's first check its newest
items alone are written down as waiting; the older ones are noted as tried before that, with
the list itself, so a write cut short leaves only the newest to be found at the next check,
never an older one in their place.

## The books saved from catalogs

`saved`'s `version` in `src/opds_catalogs.zig`: the file `catalogs-saved`. A line is the
catalog's key, the key of the address of the entry the book was saved from, both in hex, and
where the book's file is in the Catalogs folder, tabs apart. An entry says Saved by its
address, never by a title another may share, and only while its book is there and no other
was saved by that name since. A file of an older version reads as none saved, and is made
again: an entry saved before offers Download again, which saves another book beside the
first, numbered, and nothing worse.

- **1:** the first, which said no version and named no file.
- **2:** the file's name.
- **3:** its catalog's folder before the file's name: two catalogs of one title share a
  folder, and a file of one may be named as another's taken off the device.
- **4:** an entry's key is the address of the entry that offered its file (web/feed.zig
  `Feed.offered`): a Project Gutenberg book got from its page of editions was keyed by its
  row's link to that page, so its edition's row offered it again.
