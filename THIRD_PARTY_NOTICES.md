# Third-party notices

noface itself is under the PolyForm Noncommercial License 1.0.0 (see `LICENSE.md`).
It includes the work below, which stays under its own terms. These notices go with
every copy of noface, source or binary.

## stb_truetype and stb_image

noface's font and picture readers are Zig ports of stb_truetype and stb_image, by Sean
Barrett and contributors (<https://github.com/nothings/stb>): `src/gfx/truetype.zig`,
`src/gfx/sfnt.zig`, `src/gfx/cff.zig` and `src/gfx/outline.zig` of stb_truetype, and
`src/gfx/jpeg.zig`, `src/gfx/jpeg_idct.zig`, `src/gfx/png.zig` and `src/gfx/decoded.zig`
of stb_image. stb is public domain, or MIT at your choice; its MIT notice:

> Copyright (c) 2017 Sean Barrett
>
> Permission is hereby granted, free of charge, to any person obtaining a copy of this
> software and associated documentation files (the "Software"), to deal in the Software
> without restriction, including without limitation the rights to use, copy, modify,
> merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
> permit persons to whom the Software is furnished to do so, subject to the following
> conditions:
>
> The above copyright notice and this permission notice shall be included in all copies
> or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
> INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
> PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
> HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
> CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE
> OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## Adobe Glyph List

`src/pdf/glyph_list.zig`, made from `glyphlist.txt` and `zapfdingbats.txt` (the ITC
Zapf Dingbats Glyph List, table version 2.0) in Adobe's agl-aglfn
(<https://github.com/adobe-type-tools/agl-aglfn>): the Unicode character each glyph
name a PDF font may use stands for, and each of the ZapfDingbats font's own names.
Both lists carry this notice:

> Copyright 2002-2019 Adobe (http://www.adobe.com/).
> Redistribution and use in source and binary forms, with or
> without modification, are permitted provided that the
> following conditions are met:
> Redistributions of source code must retain the above
> copyright notice, this list of conditions and the following
> disclaimer.
> Redistributions in binary form must reproduce the above
> copyright notice, this list of conditions and the following
> disclaimer in the documentation and/or other materials
> provided with the distribution.
> Neither the name of Adobe nor the names of its contributors
> may be used to endorse or promote products derived from this
> software without specific prior written permission.
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND
> CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES,
> INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
> MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
> DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR
> CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
> SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT
> NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
> LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
> HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
> CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR
> OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
> SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

## Hyphenation patterns, English (American)

`src/layout/hyphen/hyph-en-us.*`, part of the hyph-utf8 package
(<http://www.hyphenation.org/tex>).

> Copyright (C) 1990, 2004, 2005 Gerard D.C. Kuiken
>
> Copying and distribution of this file, with or without modification, are permitted
> in any medium without royalty provided the copyright notice and this notice are
> preserved.

## Hyphenation patterns, Portuguese

`src/layout/hyphen/hyph-pt.pat.txt`, part of the hyph-utf8 package. BSD 3-clause.

> Copyright (C) 1987, 1994, 1996, 2015 Pedro J. de Rezende, 1996, 2015 J. Joao Dias
> Almeida, 2024 Leonardo Araujo and Aline Benevides
>
> Redistribution and use in source and binary forms, with or without modification,
> are permitted provided that the following conditions are met:
>
> * Redistributions of source code must retain the above copyright notice, this list
>   of conditions and the following disclaimer.
> * Redistributions in binary form must reproduce the above copyright notice, this
>   list of conditions and the following disclaimer in the documentation and/or other
>   materials provided with the distribution.
> * Neither the name of the University of Campinas, of the University of Minho nor
>   the names of its contributors may be used to endorse or promote products derived
>   from this software without specific prior written permission.
>
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY
> EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
> OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT
> SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT,
> INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED
> TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR
> BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
> CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN
> ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH
> DAMAGE.

The full original headers are in `src/layout/hyphen/LICENSE-*.txt`.

## uucode, and the Unicode Character Database

noface's one dependency, uucode by Jacob Sandlund
(<https://github.com/jacobsandlund/uucode>), is built into it: `src/text/unicode.zig`
reads Unicode's tables through it (letters, marks, spaces, case folding,
decompositions). uucode is under the MIT license:

> Copyright (c) 2026 Jacob Sandlund
>
> Permission is hereby granted, free of charge, to any person obtaining a copy of this
> software and associated documentation files (the "Software"), to deal in the Software
> without restriction, including without limitation the rights to use, copy, modify,
> merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
> permit persons to whom the Software is furnished to do so, subject to the following
> conditions:
>
> The above copyright notice and this permission notice shall be included in all copies
> or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
> INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
> PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
> HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
> CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE
> OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

The tables it builds come from the Unicode Character Database
(<https://www.unicode.org/ucd/>), and so does noface's own table of each character's
line breaking class, `src/text/line_break_classes.bin`, made from its `LineBreak.txt`;
both are under the Unicode License v3:

> UNICODE LICENSE V3
>
> COPYRIGHT AND PERMISSION NOTICE
>
> Copyright © 1991-2025 Unicode, Inc.
>
> NOTICE TO USER: Carefully read the following legal agreement. BY DOWNLOADING,
> INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR SOFTWARE, YOU UNEQUIVOCALLY
> ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE TERMS AND CONDITIONS OF THIS AGREEMENT.
> IF YOU DO NOT AGREE, DO NOT DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES
> OR SOFTWARE.
>
> Permission is hereby granted, free of charge, to any person obtaining a copy of data
> files and any associated documentation (the "Data Files") or software and any
> associated documentation (the "Software") to deal in the Data Files or Software
> without restriction, including without limitation the rights to use, copy, modify,
> merge, publish, distribute, and/or sell copies of the Data Files or Software, and to
> permit persons to whom the Data Files or Software are furnished to do so, provided
> that either (a) this copyright and permission notice appear with all copies of the
> Data Files or Software, or (b) this copyright and permission notice appear in
> associated Documentation.
>
> THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
> EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
> FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF THIRD PARTY RIGHTS.
>
> IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE BE LIABLE
> FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES, OR ANY DAMAGES
> WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF
> CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH
> THE USE OR PERFORMANCE OF THE DATA FILES OR SOFTWARE.
>
> Except as contained in this notice, the name of a copyright holder shall not be used
> in advertising or otherwise to promote the sale, use or other dealings in these Data
> Files or Software without prior written authorization of the copyright holder.

## musl libc

noface for the Kindle is a static program with parts of musl, the C library, built in.

```
Copyright © 2005-2020 Rich Felker, et al.

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

## Zig

Built with Zig, whose runtime support code (compiler_rt and parts of its standard
library) is built into the program.

```
The MIT License (Expat)

Copyright (c) Zig contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

## Liberation fonts (the PDF stand-in faces)

noface carries twelve faces inside the program, `src/render/stand_in/*.ttf`: Liberation
Sans, Serif and Mono 2.1.5 (<https://github.com/liberationfonts/liberation-fonts>), each
regular, bold, italic and bold italic. PDF text in a font a file doesn't carry is drawn
in them. Each is cut to the characters PDF text is written in (WGL4, and the Symbol
font's Greek and math), its hinting left out, and renamed "Noface Stand-in", as the
licence asks of a changed font: Liberation is a Reserved Font Name. They stay under the
SIL Open Font License 1.1, whose text is also in `src/render/stand_in/LICENSE.txt`:

```
Digitized data copyright (c) 2010 Google Corporation
    with Reserved Font Arimo, Tinos and Cousine.
Copyright (c) 2012 Red Hat, Inc.
    with Reserved Font Name Liberation.

This Font Software is licensed under the SIL Open Font License,
Version 1.1.

This license is copied below, and is also available with a FAQ at:
http://scripts.sil.org/OFL

SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007

PREAMBLE The goals of the Open Font License (OFL) are to stimulate
worldwide development of collaborative font projects, to support the font
creation efforts of academic and linguistic communities, and to provide
a free and open framework in which fonts may be shared and improved in
partnership with others.

The OFL allows the licensed fonts to be used, studied, modified and
redistributed freely as long as they are not sold by themselves.
The fonts, including any derivative works, can be bundled, embedded,
redistributed and/or sold with any software provided that any reserved
names are not used by derivative works.  The fonts and derivatives,
however, cannot be released under any other type of license.  The
requirement for fonts to remain under this license does not apply to
any document created using the fonts or their derivatives.

 

DEFINITIONS
"Font Software" refers to the set of files released by the Copyright
Holder(s) under this license and clearly marked as such.
This may include source files, build scripts and documentation.

"Reserved Font Name" refers to any names specified as such after the
copyright statement(s).

"Original Version" refers to the collection of Font Software components
as distributed by the Copyright Holder(s).

"Modified Version" refers to any derivative made by adding to, deleting,
or substituting ? in part or in whole ?
any of the components of the Original Version, by changing formats or
by porting the Font Software to a new environment.

"Author" refers to any designer, engineer, programmer, technical writer
or other person who contributed to the Font Software.


PERMISSION & CONDITIONS

Permission is hereby granted, free of charge, to any person obtaining a
copy of the Font Software, to use, study, copy, merge, embed, modify,
redistribute, and sell modified and unmodified copies of the Font
Software, subject to the following conditions:

1) Neither the Font Software nor any of its individual components,in
   Original or Modified Versions, may be sold by itself.

2) Original or Modified Versions of the Font Software may be bundled,
   redistributed and/or sold with any software, provided that each copy
   contains the above copyright notice and this license. These can be
   included either as stand-alone text files, human-readable headers or
   in the appropriate machine-readable metadata fields within text or
   binary files as long as those fields can be easily viewed by the user.

3) No Modified Version of the Font Software may use the Reserved Font
   Name(s) unless explicit written permission is granted by the
   corresponding Copyright Holder. This restriction only applies to the
   primary font name as presented to the users.

4) The name(s) of the Copyright Holder(s) or the Author(s) of the Font
   Software shall not be used to promote, endorse or advertise any
   Modified Version, except to acknowledge the contribution(s) of the
   Copyright Holder(s) and the Author(s) or with their explicit written
   permission.

5) The Font Software, modified or unmodified, in part or in whole, must
   be distributed entirely under this license, and must not be distributed
   under any other license. The requirement for fonts to remain under
   this license does not apply to any document created using the Font
   Software.


 
TERMINATION
This license becomes null and void if any of the above conditions are not met.

 

DISCLAIMER
THE FONT SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO ANY WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT
OF COPYRIGHT, PATENT, TRADEMARK, OR OTHER RIGHT.  IN NO EVENT SHALL THE
COPYRIGHT HOLDER BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
INCLUDING ANY GENERAL, SPECIAL, INDIRECT, INCIDENTAL, OR CONSEQUENTIAL
DAMAGES, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF THE USE OR INABILITY TO USE THE FONT SOFTWARE OR FROM OTHER
DEALINGS IN THE FONT SOFTWARE.
```

## Noto Sans CJK (the PDF stand-in face for Chinese, Japanese and Korean)

noface carries Noto Sans CJK JP Regular 2.004 (<https://github.com/notofonts/noto-cjk>,
`src/render/stand_in/cjk/NotoSansCJKjp-Regular.otf`) unchanged, beside the program as
`noface/NotoSansCJKjp-Regular.otf`. PDF text in Chinese, Japanese or Korean in a font
a file doesn't carry is drawn in it. It is under the SIL Open Font License 1.1, the
same licence whose full text is given above for the Liberation fonts, and is also in
`src/render/stand_in/cjk/LICENSE.txt`:

```
Copyright 2014-2021 Adobe (http://www.adobe.com/).
Noto is a trademark of Google Inc.

This Font Software is licensed under the SIL Open Font License,
Version 1.1.
```

## Noto Sans Symbols 2 (the PDF stand-in face for dingbats)

noface carries Noto Sans Symbols 2 Regular 2.008, unhinted TrueType
(<https://github.com/notofonts/symbols>, release `NotoSansSymbols2-v2.008`,
<https://github.com/notofonts/symbols/releases/download/NotoSansSymbols2-v2.008/NotoSansSymbols2-v2.008.zip>,
`NotoSansSymbols2/unhinted/ttf/NotoSansSymbols2-Regular.ttf`), as
`src/render/stand_in/symbols/NotoSansSymbols2-Regular.ttf`, unchanged, beside the
program as `noface/NotoSansSymbols2-Regular.ttf`. A PDF's text in ZapfDingbats, Webdings or
Wingdings, in a font the file doesn't carry, is drawn in it. It is under the SIL Open Font License 1.1, the
same licence whose full text is given above for the Liberation fonts, and is also in
`src/render/stand_in/symbols/LICENSE.txt`:

```
Copyright 2022 The Noto Project Authors (https://github.com/notofonts/symbols)

This Font Software is licensed under the SIL Open Font License, Version 1.1.
```

## Adobe's Core 14 font metrics

`src/pdf/standard_widths.zig`, the 14 standard fonts' widths, and
`src/pdf/encodings.zig` `zapf_dingbats`, the ZapfDingbats font's own encoding, are made
from Adobe's Core 14 AFM files (modified: only the widths and the codes kept, by
Unicode character), under the notice of their ReadMe:

> This file and the 14 PostScript(R) AFM files it accompanies may be used, copied, and
> distributed for any purpose and without charge, with or without modification,
> provided that all copyright notices are retained; that the AFM files are not
> distributed without this file; that all modifications to this file or any of the AFM
> files are prominently noted in the modified file(s); and that this paragraph is not
> modified. Adobe Systems has no responsibility or obligation to support the use of the
> AFM files.

The AFM files' own notices, by the fonts they hold:

- Courier and Courier-Oblique: Copyright (c) 1989, 1990, 1991, 1992, 1993, 1997 Adobe
  Systems Incorporated. All Rights Reserved.
- Courier-Bold and Courier-BoldOblique: Copyright (c) 1989, 1990, 1991, 1993, 1997 Adobe
  Systems Incorporated. All Rights Reserved.
- Helvetica, Helvetica-Bold, Helvetica-Oblique and Helvetica-BoldOblique: Copyright (c)
  1985, 1987, 1989, 1990, 1997 Adobe Systems Incorporated. All Rights Reserved. Helvetica
  is a trademark of Linotype-Hell AG and/or its subsidiaries.
- Symbol: Copyright (c) 1985, 1987, 1989, 1990, 1997 Adobe Systems Incorporated. All
  rights reserved.
- Times-Roman, Times-Bold, Times-Italic and Times-BoldItalic: Copyright (c) 1985, 1987,
  1989, 1990, 1993, 1997 Adobe Systems Incorporated. All Rights Reserved. Times is a
  trademark of Linotype-Hell AG and/or its subsidiaries.
- ZapfDingbats: Copyright (c) 1985, 1987, 1988, 1989, 1997 Adobe Systems Incorporated.
  All Rights Reserved. ITC Zapf Dingbats is a registered trademark of International
  Typeface Corporation.

## Adobe's CMaps and character collections

`src/pdf/cjk/*.table`, made by `tools/cjk_tables.zig` from Adobe's cmap-resources
(<https://github.com/adobe-type-tools/cmap-resources>) and mapping-resources-pdf
(<https://github.com/adobe-type-tools/mapping-resources-pdf>): the CMaps PDF predefines
for Chinese, Japanese and Korean, and the Unicode character of each CID of the four
collections. Their licence, also in `src/pdf/cjk/LICENSE.txt`:

> Copyright 1990-2023 Adobe. All rights reserved.
>
> Redistribution and use in source and binary forms, with or without modification,
> are permitted provided that the following conditions are met:
>
> Redistributions of source code must retain the above copyright notice, this list of
> conditions and the following disclaimer.
>
> Redistributions in binary form must reproduce the above copyright notice, this list
> of conditions and the following disclaimer in the documentation and/or other
> materials provided with the distribution.
>
> Neither the name of Adobe nor the names of its contributors may be used to endorse
> or promote products derived from this software without specific prior written
> permission.
>
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY
> EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
> OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT
> SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT,
> INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED
> TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR
> BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
> CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN
> ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH
> DAMAGE.

## Go fonts

noface carries the Go Regular and Go Bold fonts inside the program, used only by
`noface selftest` to lay out its test book the same way on every Kindle.

```
These fonts were created by the Bigelow & Holmes foundry specifically for the
Go project. See https://blog.golang.org/go-fonts for details.

They are licensed under the same open source license as the rest of the Go
project's software:

Copyright (c) 2016 Bigelow & Holmes Inc.. All rights reserved.

Distribution of this font is governed by the following license. If you do not
agree to this license, including the disclaimer, do not distribute or modify
this font.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

	* Redistributions of source code must retain the above copyright notice,
	  this list of conditions and the following disclaimer.

	* Redistributions in binary form must reproduce the above copyright notice,
	  this list of conditions and the following disclaimer in the documentation
	  and/or other materials provided with the distribution.

	* Neither the name of Google Inc. nor the names of its contributors may be
	  used to endorse or promote products derived from this software without
	  specific prior written permission.

DISCLAIMER: THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## RFC 6386's VP8 tables

`src/gfx/webp_lossy_tables.zig` holds the constant tables of VP8's key frames as RFC
6386 gives them (its coefficient probabilities and their updates, its subblock modes'
probabilities and its quantizers), for noface's own WebP decoder. Code components of
the RFC are under the revised BSD licence, as the IETF Trust's Legal Provisions say for
code in RFCs:

> Copyright (c) 2011 IETF Trust and the persons identified as authors of the code. All
> rights reserved.
>
> Redistribution and use in source and binary forms, with or without modification, are
> permitted provided that the following conditions are met:
>
> - Redistributions of source code must retain the above copyright notice, this list of
>   conditions and the following disclaimer.
> - Redistributions in binary form must reproduce the above copyright notice, this list
>   of conditions and the following disclaimer in the documentation and/or other
>   materials provided with the distribution.
> - Neither the name of Internet Society, IETF or IETF Trust, nor the names of specific
>   contributors, may be used to endorse or promote products derived from this software
>   without specific prior written permission.
>
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY
> EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
> MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL
> THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
> SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
> PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR
> BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
> CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY
> WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

## WHATWG's HTML and Encoding tables

`src/web/html_entities.zig` is generated from the HTML Standard's table of named
character references (<https://html.spec.whatwg.org/entities.json>, the table of its
section 13.5), and the windows-1252 table in `src/text/encoding.zig` is the Encoding
Standard's `index-windows-1252.txt` (<https://encoding.spec.whatwg.org/>), for noface's
own reading of web pages and feeds. Both standards are by WHATWG (Apple, Google, Mozilla,
Microsoft) and licensed under the Creative Commons Attribution 4.0 International License
(<https://creativecommons.org/licenses/by/4.0/>).

## ITU-T T.88's datastream example (test data)

`src/pdf/testdata/jbig2/t88_h1.jb2` is the 860-byte datastream of Annex H.1 of
Recommendation ITU-T T.88 (02/2000) | ISO/IEC 14492, "Information technology – Lossy/
lossless coding of bi-level images", © ITU, copied from the Recommendation to test
noface's JBIG2 decoder against it. It is used by the unit tests and the fuzzer only, and
is not part of any build that ships.

## Dictionaries (separate downloads)

The dictionary files (`dict-en`, `dict-pt`) are not part of noface and not in this
repository. They are built from Wiktionary (<https://www.wiktionary.org>) by way of
kaikki.org (<https://kaikki.org>), and are licensed CC BY-SA 4.0
(<https://creativecommons.org/licenses/by-sa/4.0/>), not under noface's license. Any
copy of them must keep that license and credit Wiktionary's contributors.

## The README's tour (docs/tour.gif)

The tour GIF in `docs/` is not part of any build that ships. It shows noface on the
Kindle with text from these sources, each in the public domain in the United States:

- Project Gutenberg's editions of books in the public domain there, under the Project
  Gutenberg License their files carry (<https://www.gutenberg.org/policy/license.html>).
  The books themselves are not in this repository.
- NASA's own web pages: its history of Apollo 11 and its space station blog. Source:
  NASA (<https://www.nasa.gov>). As works of the United States government they are in
  the public domain there, and NASA's media usage guidelines
  (<https://www.nasa.gov/nasa-brand-center/images-and-media/>) allow their factual use
  with NASA named as the source, implying no endorsement by NASA.

Its captions are drawn in Liberation Sans Bold, listed above among the PDF stand-in
faces.

## Not included

noface does not include any of Amazon's software, fonts or other files. On the Kindle
it uses what is already there: the system fonts, and the JPEG XR decoder
(`/usr/lib/libjpegXR.so`), which `jxr2pgm` loads at run time.
