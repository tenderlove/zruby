# Vendored Onigmo

CRuby's Onigmo, copied from `ruby/ruby` at the commit in `VENDORED-FROM` and
compiled with `RUBY` undefined. The point of keeping the diff this small is that
re-vendoring is a re-copy plus re-applying this list.

## Files

| Group | Files |
|---|---|
| Engine | `regcomp.c` `regexec.c` `regparse.c` `regsyntax.c` `regerror.c` |
| Encoding core | `regenc.c` |
| Headers | `regint.h` `regparse.h` `regenc.h` `onigmo.h` (from `include/ruby/`) |
| Encodings | every `enc/*.c` CRuby ships except `encdb.c` and `mktable.c` — 43 of them, plus `enc/unicode.c` |
| Encoding headers | all of `enc/*.h`, and `enc/jis/props.h` (only `euc_jp.c` reads it) |
| Generated | `enc/unicode/17.0.0/name2ctype.h` `casefold.h` |

`encdb.c` is CRuby's own registry and the only `enc/*.c` that calls `rb_*`;
`mktable.c` is a generator, not a library. Everything else comes across because
`rb_encoding` *is* `OnigEncodingType`: these files are the character tables for
the whole runtime, not only for the regexp engine, so `String#upcase` and
`String#length` go through them too.

`build.zig`'s `addOnigmoSource` compiles every `.c` directly in `onigmo/` and
`onigmo/enc/` — 49 of them — rather than naming each one, so re-vendoring is a
copy with no build edit. This file is the record of what to copy.

## Added

- `config.h` — the ten defines `configure` would produce. Only `regint.h` reads it.
- `internal/sanitizers.h` — `#define NO_SANITIZE(x, y) y`. `regparse.c:40`
  includes it unconditionally even though `NO_SANITIZE`'s only use is inside the
  `USE_ST_LIBRARY` block we compile out.

## Changed

Five edits, all in `regint.h` except the first and last.

1. `onigmo.h` — added `#include <stdint.h>`. The `uint64_t timelimit` field
   needs it; CRuby gets it via `ruby/ruby.h`.
2. `regint.h` — `#define USE_ST_LIBRARY` is now under `#ifdef RUBY`. CRuby's
   `st.c` is not vendorable (it includes `internal/gc.h`, `internal/hash.h`, and
   calls `rb_raise`), and `regparse.c:1068-1102` carries a complete linear-scan
   name table for exactly this case. The only other `st` user, `regenc.c:942`,
   is inside a `#if 0`.
3. `regint.h` — the strend-hash block is now under `USE_ST_LIBRARY` too. It was
   the one `#include "st.h"` outside the guard; all of its callers were already
   inside one.
4. `regint.h` — re-supplied the pieces CRuby's headers provide: a private
   `typedef OnigRegexType regex_t` when `ONIG_ESCAPE_REGEX_T_COLLISION` is set
   (the escape only needs to keep the name out of the *public* header, but the
   engine's internals still say `regex_t`), `<stdbool.h>`, and fallbacks for
   `RB_GNUC_EXTENSION`, `RB_GNUC_EXTENSION_BLOCK` and `UNREACHABLE_RETURN` from
   `ruby/defines.h`.
5. `enc/cesu_8.c` — added the `#ifndef ENCINDEX_UTF_8 / #define ENCINDEX_UTF_8 0`
   fallback that `enc/utf_8.c:35-37` already carries. `cesu_8.c` uses the
   constant but only gets it from `encindex.h`, which is behind `#ifdef RUBY`.

## Build flags

`build.zig`'s `addOnigmoSource`. `-DONIG_ESCAPE_UCHAR_COLLISION` and
`-DONIG_ESCAPE_REGEX_T_COLLISION` keep `onigmo.h` from defining a bare `UChar`
macro and a `regex_t` typedef, both of which collide once translate-c brings the
header into Zig — so they go to translate-c as well as to the C.

`-DUSE_CAPTURE_HISTORY` goes to translate-c *only*. `regint.h` already defines
it for the C, and it adds a `history_root` pointer to `OnigRegion`. translate-c
reads `onigmo.h` alone, so without it the Zig-side struct is one pointer short:
`onig_region_init` writes past the end of a stack region, and
`onig_region_free` then walks whatever was there.

`-fno-sanitize=undefined` is required, not a convenience. `PLATFORM_GET_INC`
(`regint.h:333`) reads the compiled pattern's operands through unaligned pointer
casts. That is how CRuby builds it wherever `UNALIGNED_WORD_ACCESS` is 1, which
includes arm64 and x86-64, but UBSan traps on it.
