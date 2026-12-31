# Working on noface

These are the owner's rules for anyone changing this code, people and agents alike.
How to build and test is in [docs/DEVELOPING.md](docs/DEVELOPING.md), how the code is
laid out in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), and the code style (what
`zig build check` enforces) is in [docs/TIGER_STYLE.md](docs/TIGER_STYLE.md). Read
them before changing code.

## Code

- **Maintainability comes first.** It matters more than shipping a feature quickly.
  - Before and after every change, check who owns each buffer, region and piece of
    state, what is borrowed from whom, and what is copied.
  - Never borrow another module's buffer or reach into its internals. Design the
    ownership instead: give the code its own, or change the interface.
- **Fix the cause, not the edge case.** Never add a hidden special case, such as
  `if (some_case) return`, a skipped input or a one-off catch. Find the assumption
  that broke and change it, so one code path handles every input.
- **One implementation of each thing.** Never leave two copies of the same logic.
  - When a folder rule blocks reuse, lend one narrow file (as `gfx/picture_header.zig`
    is lent), never copy.
  - Never bend a function to serve several callers with mode parameters, flags, early
    returns or special catches.
  - Decide what a function does and pin it with asserts on its pre- and
    postconditions.
  - When a caller needs something "like it but not it", write a separate function
    with its own contract. Only then.
- **No unused functions and no pass-through wrappers.** A named step used once is fine
  when it has a clear purpose and its own asserts, for example to keep a function under
  70 lines.
- **No magic numbers.** A number is a fact about the device, or is derived from one
  (points turned into pixels by the screen's density, a share of the width), or is a
  spec's constant, its section cited.
  - Screen code sizes come from the physical point scale in `src/ui/style.zig`
    (`pt()`). Never write a bare pixel number in `ui/` or `screens/`. This is settled;
    don't reopen it.
- **No comments in code.** `zig build check` holds the files listed in
  `tools/check/comments.zig` to this; the list grows, folder by folder, until it's all
  of them.
  - A comment is where something unjustified gets excused. Mend what it makes up for:
    name the value, assert what always holds, show it in a test, split the step out, or
    take the special case away. Never just delete the text, or move it elsewhere to say
    the same.
  - One description above a file (4 lines at most) or a declaration (2 at most) says what
    it is, not why or when it differs.
  - Nothing marks a break of a rule as allowed. In a file not on the list yet, add no
    new comment or marker.
- **Simple structure.** All imports go at the top of the file. No ad-hoc modules. No
  patch that makes the structure more complex to get something working. After several
  people or agents work in parallel, one person does a structure pass.
- **No device-name branches.** Device families are plug-in drivers chosen at build
  time.
  - Kindle models are named only in `src/model/`: the `Model` enum in `models.zig`,
    each model's profile in `device.zig` and its family in `families.zig`. Nothing
    branches on the model.
  - A feature only one family has is declared once in code and once in the docs.
- **Untrusted input.** Every read of a book or file is bounded. A damaged file gives a
  refusal, or less drawn, never a crash or a hang.
- **Memory is bounded, data isn't.** Never cap how many books a library holds. Bound
  memory per screen or operation, and stream from disk.
- **Formats follow their spec,** and the official test suites decide what's right. Code
  cites the spec section it follows, bare (`// CSS 2.1, 5.5`) or in a description.
- **Saved data has versions.** When a change alters what a store holds, raise that
  store's version, and record its print again. What each version changed is noted in
  `docs/SAVED_DATA.md` (above the version itself in a file not yet clear of comments).
  Each store gets one raise per release. The stores:
  - `page_store` `layout_version`;
  - `fixed_store`;
  - the library index;
  - `render/cover.zig` `drawn_by`;
  - `screens/reader/shown_store.zig` `version`.

## Tests and checks

- **Before every commit**, run `zig build gates` and judge it only by its exit status:
  `zig build gates >log 2>&1; echo $?`. Never trust a `tail` or `grep` of the output.
- **Tests take their numbers from the layout,** never from one Kindle's pixels, and run
  on every layout. Invariants go into the code as asserts.
- **Look at every screen a change touches,** in its reference image on every layout,
  before saying it's done. For a README image or video, look at it frame by frame.
- **Renderer changes** must keep every PDF page's pixels unchanged, except on the files
  the change targets. Compare page hashes from the conformance run before and after,
  and check that no conformance test that passed now fails.

## Design

- Every tap target is at least a fingertip, one rounded shape language throughout, and
  no e-ink flash or ghosting on sliders and toggles. Reuse the shared pieces.

## Commits and docs

- A commit message is one line starting `fix:`, `feat:`, `refactor:`, `test:` or
  `docs:`. No `Co-Authored-By` or any other attribution line.
- Markdown in the repository is real documentation only. Findings, assessments, review
  records and plans stay out.
- The README is written in a plain, factual voice: no slogans, and no menu paths,
  setting names or counts that go stale.
- Never put a user's book titles, authors or file paths in the repository.

## Licence and law

- noface is under PolyForm Noncommercial 1.0.0. Every third-party piece is listed in
  `THIRD_PARTY_NOTICES.md`.
- No GPL or AGPL code or data. Never copy from MuPDF, poppler, jbig2dec, k2pdfopt,
  FBInk, or Ghostscript or URW fonts. Implement from the spec.
- Nothing that removes or works around DRM. No Amazon files, fonts or branding in
  releases. "Kindle" is used only to name what noface runs on.

## On the Kindle

- Stop noface before moving new binaries over the old ones on `/mnt/us`, or it crashes
  (SIGBUS).
- Leave noface running after any test. Run long device tests detached, with the
  relaunch watcher.
- Never tap anything whose place isn't known. A blind tap once reset the owner's
  reading place.
- `/tmp` is a 64 MB RAM disk shared with `/var`. Delete captures right away.
- Run heavy jobs under a time limit.
- Never change the Kindle's own settings, airplane mode or Bluetooth.
- Never poll the Kindle's annotation database.
