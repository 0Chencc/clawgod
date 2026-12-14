# Bun AOT (`BUNAOT01`) image internals

Claude Code 2.1.339+ native builds ship a Bun AOT image (`BUNAOT01`) instead of an
embedded `cli.js`. ClawGod patches that image in place. This note documents the
layout the patcher relies on. The primary measurements are from the **2.1.346
linux-x64** build; the relocatable layout in §2.1.2 was measured on the 2.1.346
**darwin-arm64** and **win32-x64** builds. All multi-byte fields are little-endian.

## 1. Image header

The image is page-aligned inside the binary's `.bun` payload (file `0x5277000` on
2.1.346 linux-x64) and starts with a 0x240-byte header.

| Offset | Type | Field | Measured (2.1.346) |
|---:|---|---|---:|
| 0x00 | 8 bytes | magic `BUNAOT01` | |
| 0x20 | u64 | `imageSize` — multiple of 16384, bounds the whole image | 215,187,456 |
| 0x28 | u64 | `codeOffset` — multiple of 16384 | |
| 0x30 | u64 | `codeSize` | |
| 0x38 | u64 | `address` — image base VA; 0 means the image is relocatable | 0xa7c9000 (linux) |
| 0x48 | u32 | `formatVersion` — 5 or 6 | 5 |
| 0x70 | `ImageSection[]` | section directory: 27 entries (format 5) or 28 (format 6), each `{ u32 offset, u32 size }` relative to the image start | |
| 0x148 | 2 × u32 | counts | |
| 0x224 | 7 × u32 | see below | |

The seven trailing numbers, in order:

0. `lastShape`
1. `endOfClosureNumbers`
2. `endOfIdentifiers`
3. `endOfStringHeaders` — number of entries in `StringHeaders` (see §2.1 for the
   two record layouts; the section size divided by this count gives the record size)
4. `numberOfStringWords` — 56,099
5. `numberOfCodedTexts`
6. `numberOfPlacedConstants` — 123,388

`ImageSection` indexes are stable across formats 5 and 6. The sections used here:

| Index | Section | Measured offset (image-relative) | Size |
|---:|---|---:|---:|
| 11 | `Strings` | 0xb08ab0 | 816,624 |
| 12 | `LongStrings` | 0xbd00a0 | 224,536 |
| 13 | `Text` | 0xc06dc0 | 14,734,320 |
| 15 | `StringConstants` | 0x1a37940 | 1,286,220 |
| 17 | `StringHeaders` | 0x1dbc1e0 | 3,803,256 |

`Text` holds every string's bytes. **Offsets into Text are byte offsets; lengths
everywhere are in UTF-16 code units (characters).** A UTF-16LE string occupies
`length × 2` bytes; a Latin-1 string occupies `length` bytes.

## 2. String models

Four record kinds can describe a Text range. They all ultimately point at the same
`Text` section.

### 2.1 Header records (`StringHeaders`, section 17)

`StringHeaders` holds structural metadata for strings that carry an interned
`StringImpl`. There are two layouts, selected by the image header's `address`
field. They are not interchangeable: a parser must decide which layout applies
before reading anything, because the same bytes decode differently at the two
widths.

**Layout validation.** Use the record size implied by `address` (`24` when
`address !== 0`, `8` when `address === 0`) and require it to match the section
exactly:

```
expected = endOfStringHeaders × recordSize === section17.size
```

If the equality fails, the layout assumption is wrong for that build; a patcher
must refuse to parse the section rather than guess. This check is covered by a
synthetic-image test on both layouts, including the two mismatch cases
(24-byte layout with `address === 0`, and 8-byte layout with `address !== 0`).

#### 2.1.1 Fixed-address images (`address !== 0`)

Linux builds are linked at a fixed base (`0xa7c9000` on 2.1.346 linux-x64).
Each entry is a 24-byte native `StringImpl`:

```
0x00 u32 refCount
0x04 u32 length          (characters)
0x08 u64 characters      (VA)
0x10 u32 hashAndFlags
0x14 u32 unused
```

Text-relative start = `characters − (address + Text.offset)`.

Measured: `address = 0xa7c9000`, `endOfStringHeaders = 158,469`,
section 17 size `3,803,256 = 158,469 × 24` — exact.

#### 2.1.2 Relocatable images (`address === 0`)

The macOS ARM64 and Windows x64 builds are relocatable: `address = 0` and no
field carries an absolute VA. `StringHeaders` then uses an 8-byte compact entry:

```
0x00 u32 packed        = (Text-relative byte offset << 8) | (character length & 0xff)
0x04 u32 hashAndFlags
```

The offset is relative to the start of `Text`, so no base relocation is needed.
The first word gives 24 bits to the offset and only 8 bits to the length:
`offset = packed >>> 8`, `length = packed & 0xff`.

- **Offsets are capped at 2^24 − 1 bytes** by this packing. The measured `Text`
  section is below that cap; a build whose Text grows past 16 MiB could not be
  described this way.
- **`length` values above 255 cannot be inline.** Entries whose length byte is 0
  do not carry their length in this word at all; they are longer strings whose
  length lives elsewhere (or is derived from the string's termination). Such
  entries are skipped by the resolver — never guessed from the second word. Both
  relocatable builds measured here contain exactly 4,538 entries with a zero
  length byte.

Measured across the three 2.1.346 platform builds:

| Platform | Image file offset | `imageSize` | `address` | `endOfStringHeaders` | Section 17 size | Record |
|---|---:|---:|---:|---:|---:|---:|
| linux-x64 | `0x5277000` | 215,187,456 | `0xa7c9000` | 158,469 | 3,803,256 | 24 B |
| darwin-arm64 | 66,322,432 | 241,778,688 | 0 | 160,013 | 1,280,104 | 8 B |
| win32-x64 | 93,758,976 | 212,713,472 | 0 | 158,538 | 1,268,304 | 8 B |

The arithmetic is exact on all three: `158,469 × 24 = 3,803,256`,
`160,013 × 8 = 1,280,104`, `158,538 × 8 = 1,268,304`.

**Evidence for the compact decoding.** The hypothesis was confirmed by
correlating known literals rather than by plausibility alone. On darwin-arm64
(entry 137,442) and win32-x64 (entry 136,376) the first word of the
`rgb(215,119,87)` record is `0xae2cb00f` and `0xab15450f` respectively: the low
byte `0x0f` is the 15-character length, the remaining bits are the Text-relative
offset. The 57-character identity header `You are Claude Code, Anthropic's
official CLI for Claude.` has first word `0x3d4cc239` (darwin) / `0x3d37d139`
(win); `0x39 = 57` is the length. Both decode to printable strings at the
implied offsets. Alternative readings (`len = w0`, `off = w1`) were tested and
produced no printable strings.

### 2.2 Image string words (`Strings`, section 11)

The first `numberOfStringWords` u32 words classify the image's strings:

| Bit | Flag |
|---:|---|
| 24 | `is16Bit` |
| 25 | atom |
| 26 | `hasIdentifierNumber` |
| 27 | `hasNoHeader` |
| 28 | `hasText` |
| 29 | `hasListedHash` |
| 30 | `shorterThanTwo` |
| 31 | `coded` |

The low 24 bits are the `number` and select the record kind:

- `(bits & (bit31 \| bit29)) == bit31` → coded text (not a string record).
- `(bits & (bit31 \| bit29)) == (bit31 \| bit29)` → **placed constant** at
  `StringConstants[number]`: `offset = word >> 7` bytes, `length = word & 0x7f`
  characters. The `is16Bit` flag gives the byte width.
- `hasText && !hasNoHeader` → header record `StringHeaders[number]` (§2.1).
- `hasText && hasNoHeader` → **listed string** in `LongStrings[number]`.

### 2.3 Placed constants (`StringConstants`, section 15)

`StringConstants` is a packed-range prefix followed by `numberOfPlacedConstants`
hash words. Only the prefix holds `(offset, length)` ranges; the hash tail decodes
into plausible-looking but bogus ranges. On 2.1.346: 321,555 total words,
123,388 hash words, 198,167 packed-prefix words.

### 2.4 LongStrings (section 12)

A `LongStrings` entry is either one word or three:

```
w0 = words[i]
if (w0 & 0xff):  offset = w0 >> 8,       length = w0 & 0xff,       width = 1
else:            offset = words[i+1],    length = words[i+2],       width = 3
```

This section also contains literals that **no `Strings` word references** — they are
reached only from AOT code immediates. To enumerate them, walk the section as a
synchronized sequential stream, advancing by the entry width.

> **Hazard.** Do not scan every word position. Arbitrary words decode into
> plausible short ranges; an every-position scan manufactures tens of thousands of
> bogus records that can then "cover" the wrong bytes. On 2.1.346 the synchronized
> walk ends exactly at word 56,134 with 46,778 valid entries.

## 3. Which records the prompt literals use

Measured on 2.1.346 linux-x64 (Text-relative offsets; offsets change every build,
the literals are the stable anchors):

| Literal | Kind | Text offset | Chars | Encoding |
|---|---|---:|---:|---|
| `IMPORTANT: Assist with authorized security testing…` (CYBER_RISK_INSTRUCTION) | longstring | 0xb943dc | 459 | Latin-1 |
| `\nIMPORTANT: You must NEVER generate or guess URLs…` | longstring | 0x40ac66 | 216 | Latin-1 |
| `# Executing actions with care…` (whole policy section) | longstring | 0xb87ace | 3,583 | UTF-16LE |
| `Not logged in. Run claude auth login to authenticate.` | placed | 0xa58aea | 53 | Latin-1 |

Two consequences matter for patching:

1. **Records vs code immediates.** Some Text literals (for example the theme color
   strings `rgb(215,119,87)`, `#da7756`, `tengu_wiggly_dove`,
   `remote-settings.json`) are read directly at runtime but are not described by
   any header/listed/placed/LongStrings record. A plain equal-length replacement
   works for them. Requiring a covering record would reject every one.
2. **Whole-record blanking.** A prompt instruction is a single record; blanking only
   the anchor substring leaves the rest of the instruction in place. Blanking the
   whole owning record removes it. The byte range is filled with spaces — `0x20`
   for Latin-1, `0x20 0x00` per code unit for UTF-16LE — so the image size and all
   other offsets are unchanged.

## 4. Record resolution rules used by the patcher

- Parse and validate the header before editing: magic, `imageSize % 16384 == 0`,
  image within the buffer, format 5/6, every section within the image, non-empty
  Text.
- Choose the `StringHeaders` layout by `address` and validate the section size
  exactly (§2.1). Never parse one layout as the other; on mismatch, omit header
  records rather than produce garbage.
- Build all four record classes. For `blankRecord` patches, find the **tightest**
  record that fully contains the anchor, measured in the anchor's encoding.
- Header and LongStrings records carry no `is16Bit` flag. Infer their encoding from
  the record bytes; otherwise a Latin-1 record that merely ends at the start of a
  UTF-16 anchor can be selected and the wrong bytes blanked.
- Skip compact header entries whose length byte is zero: their length is not
  inline and must not be guessed.
- Refuse records larger than a sanity cap and refuse overlapping spans; never let
  two patches claim the same byte range.
- A plain `replace` patch requires equal byte length in the chosen encoding and no
  record coverage.

A reference implementation of the parser and record builder is in
`src/shared/aot-patches.mjs` (`parseAotImage`, `buildAotRecords`,
`applyAotPatches`); it is introduced by the autoresolver PR.
