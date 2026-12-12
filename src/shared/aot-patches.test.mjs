#!/usr/bin/env node
/**
 * Regression tests for src/shared/aot-patches.mjs (ClawGod BUNAOT01 autoresolver).
 *
 * The tests build complete, self-contained BUNAOT01 images — real header layout,
 * a 27-entry (format 5) / 28-entry (format 6) section directory, and
 * Text/Strings/StringHeaders/LongStrings/StringConstants sections — and drive the
 * resolver over them. No real ~300 MB binary is required.
 *
 * Sabotage invariant (test 9): an anchor that exists in Text but is not covered by
 * any string record MUST be reported as a failure and MUST NOT be blanked. Remove
 * the record-coverage check and this test turns red: either the uncovered anchor
 * is blanked anyway, or an unrelated nearby decoy record gets blanked instead.
 *
 * Run: node src/shared/aot-patches.test.mjs
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import * as aot from './aot-patches.mjs';

const {
  AOT_PATCHES,
  BUNAOT_MAGIC,
  applyAotPatches,
  buildAotRecords,
  findAotImage,
  locateAotStringTable,
  readDisabledFeatures,
} = aot;
const parseAotImage = aot.parseAotImage;

for (const [name, value] of Object.entries({
  parseAotImage,
  findAotImage,
  locateAotStringTable,
  applyAotPatches,
  buildAotRecords,
  readDisabledFeatures,
})) {
  assert.equal(
    typeof value,
    'function',
    `aot-patches.mjs does not export ${name}(); the new autoresolver has not landed yet`,
  );
}

// ── Synthetic BUNAOT01 image layout ─────────────────────────────────────────
const IMAGE_SIZE = 0x40000; // multiple of 16384
const TEXT_OFFSET = 0x8000;
const TEXT_SIZE = 0x8000;
const STRINGS_OFF = 0x2000;
const STRING_HEADERS_OFF = 0x3000;
const LONG_STRINGS_OFF = 0x4000;
const STRING_CONSTANTS_OFF = 0x5000;

const SECTIONS_OFF = 0x70;
const SECTION_ENTRY_SIZE = 8;
const SECTION_STRINGS = 11;
const SECTION_LONG_STRINGS = 12;
const SECTION_TEXT = 13;
const SECTION_STRING_CONSTANTS = 15;
const SECTION_STRING_HEADERS = 17;

const HEADER_RECORD_SIZE = 24;
const COMPACT_HEADER_RECORD_SIZE = 8;

const IMAGE_SIZE_OFF = 0x20;
const CODE_OFFSET_OFF = 0x28;
const CODE_SIZE_OFF = 0x30;
const ADDRESS_OFF = 0x38;
const FORMAT_OFF = 0x48;
const COUNTS_OFF = 0x148;
const NUMBERS_OFF = 0x224;

// ImageStringWord flag bits (spec §2).
const FLAG_IS_16BIT = 1 << 24;
const FLAG_HAS_NO_HEADER = 1 << 27;
const FLAG_HAS_TEXT = 1 << 28;
const FLAG_HAS_LISTED_HASH = 1 << 29;
const FLAG_CODED = 1 << 31;

const PAD_BETWEEN_STRINGS = 8; // zero bytes so records/anchors never touch

class SyntheticAotImage {
  constructor({
    formatVersion = 5,
    imageSize = IMAGE_SIZE,
    address = 0x10000000,
    headerLayout = HEADER_RECORD_SIZE,
  } = {}) {
    assert.ok(formatVersion === 5 || formatVersion === 6, `unsupported format ${formatVersion}`);
    assert.ok(
      headerLayout === HEADER_RECORD_SIZE || headerLayout === COMPACT_HEADER_RECORD_SIZE,
      `unsupported header layout ${headerLayout}`,
    );
    this.formatVersion = formatVersion;
    this.sectionCount = formatVersion <= 5 ? 27 : 28;
    this.imageSize = imageSize;
    this.headerLayout = headerLayout;
    this.address = BigInt(address);
    this.buf = Buffer.alloc(imageSize);
    this.textCursor = 0x10; // Text-relative byte offset; keep entries off offset 0
    this.stringsWords = [];
    this.longStringWords = [];
    this.stringConstantWords = [];
    this.placedHashWords = 0;
    this.headers = [];
  }

  // Write `text` into Text and return its Text-relative placement.
  _place(text, encoding) {
    const enc = encoding === 'utf16le' ? 'utf16le' : 'latin1';
    if (enc === 'utf16le' && this.textCursor % 2 !== 0) this.textCursor += 1;
    const bytes = Buffer.from(text, enc);
    if (this.textCursor + bytes.length > TEXT_SIZE) throw new Error('synthetic Text overflow');
    const rel = this.textCursor;
    bytes.copy(this.buf, TEXT_OFFSET + rel);
    this.textCursor += bytes.length + PAD_BETWEEN_STRINGS;
    return { rel, byteLength: bytes.length, charLength: text.length, encoding: enc };
  }

  _pushStringsWord(word) {
    if (this.stringsWords.length >= 1 << 24) throw new Error('too many Strings words');
    this.stringsWords.push(word >>> 0);
  }

  // Header record: 24-byte StringImpl layout, characters VA = address + textOffset + rel.
  // In compact mode the record is (Text-relative offset << 8) | length in one word.
  addHeaderString(text, encoding = 'latin1') {
    if (this.headerLayout === COMPACT_HEADER_RECORD_SIZE && text.length > 0xff) {
      throw new Error('compact header string length must fit one byte');
    }
    const placed = this._place(text, encoding);
    if (this.headerLayout === COMPACT_HEADER_RECORD_SIZE && placed.rel > 0xffffff) {
      throw new Error('compact header string offset must fit 24 bits');
    }
    const index = this.headers.length;
    this.headers.push({ length: text.length, rel: placed.rel });
    this._pushStringsWord(
      FLAG_HAS_TEXT | (placed.encoding === 'utf16le' ? FLAG_IS_16BIT : 0) | index,
    );
    return { ...placed, index };
  }

  // Listed string: 1-word LongStrings entry (word = (rel<<8)|len) or 3-word (0, rel, len).
  addListedString(text, { encoding = 'latin1', threeWord = false } = {}) {
    const placed = this._place(text, encoding);
    const index = this.longStringWords.length;
    if (threeWord) {
      this.longStringWords.push(0, placed.rel, text.length);
    } else {
      if (text.length > 0xff) throw new Error('1-word listed entry length must fit a byte');
      if (placed.rel > 0xffffff) throw new Error('1-word listed entry offset must fit 24 bits');
      this.longStringWords.push(((placed.rel << 8) | text.length) >>> 0);
    }
    this._pushStringsWord(
      FLAG_HAS_TEXT |
        FLAG_HAS_NO_HEADER |
        (placed.encoding === 'utf16le' ? FLAG_IS_16BIT : 0) |
        index,
    );
    return { ...placed, index };
  }

  // Placed constant: packed StringConstants word (rel<<7|len); trailing words are hashes.
  addPlacedConstant(text, { encoding = 'latin1', hashWords = 2 } = {}) {
    const placed = this._place(text, encoding);
    if (text.length > 0x7f) throw new Error('placed constant length must fit 7 bits');
    const index = this.stringConstantWords.length;
    this.stringConstantWords.push(((placed.rel << 7) | text.length) >>> 0);
    this.placedHashWords = Math.max(this.placedHashWords, hashWords);
    this._pushStringsWord(
      FLAG_HAS_TEXT |
        FLAG_HAS_NO_HEADER |
        FLAG_HAS_LISTED_HASH |
        FLAG_CODED |
        (placed.encoding === 'utf16le' ? FLAG_IS_16BIT : 0) |
        index,
    );
    return { ...placed, index };
  }

  // Plain text with no record: only a replace patch can reach it.
  placePlainText(text, encoding = 'latin1') {
    return this._place(text, encoding);
  }

  build() {
    const buf = this.buf;

    // The resolver's LongStrings fallback walks the section sequentially from
    // word 0: 1 word when (w0 & 0xff) != 0, 3 words when w0 == 0. Keep the
    // fixture stream contiguous and make any desync fail loudly here.
    let walk = 0;
    while (walk < this.longStringWords.length) {
      const w0 = this.longStringWords[walk] >>> 0;
      walk += (w0 & 0xff) !== 0 ? 1 : 3;
    }
    if (walk !== this.longStringWords.length) {
      throw new Error('LongStrings fixture is not a synchronized sequential stream');
    }

    BUNAOT_MAGIC.copy(buf, 0);
    buf.writeBigUInt64LE(BigInt(this.imageSize), IMAGE_SIZE_OFF);
    buf.writeBigUInt64LE(0n, CODE_OFFSET_OFF);
    buf.writeBigUInt64LE(0n, CODE_SIZE_OFF);
    buf.writeBigUInt64LE(this.address, ADDRESS_OFF);
    buf.writeUInt32LE(this.formatVersion, FORMAT_OFF);

    const sections = Array.from({ length: this.sectionCount }, () => ({ offset: 0, size: 0 }));
    sections[SECTION_STRINGS] = {
      offset: STRINGS_OFF,
      size: this.stringsWords.length * 4,
    };
    sections[SECTION_LONG_STRINGS] = {
      offset: LONG_STRINGS_OFF,
      size: this.longStringWords.length * 4,
    };
    sections[SECTION_TEXT] = { offset: TEXT_OFFSET, size: TEXT_SIZE };
    sections[SECTION_STRING_CONSTANTS] = {
      offset: STRING_CONSTANTS_OFF,
      size: (this.stringConstantWords.length + this.placedHashWords) * 4,
    };
    sections[SECTION_STRING_HEADERS] = {
      offset: STRING_HEADERS_OFF,
      size: this.headers.length * this.headerLayout,
    };

    for (let i = 0; i < this.sectionCount; i += 1) {
      const entry = SECTIONS_OFF + i * SECTION_ENTRY_SIZE;
      buf.writeUInt32LE(sections[i].offset, entry);
      buf.writeUInt32LE(sections[i].size, entry + 4);
    }

    // Counts at 0x148. For format 6 the 28th section entry occupies the same
    // bytes; both are zero in these images, so the layouts coexist.
    buf.writeUInt32LE(0, COUNTS_OFF);
    buf.writeUInt32LE(0, COUNTS_OFF + 4);

    // Seven numbers at 0x224. [3] headers, [4] Strings words, [5] coded,
    // [6] placed-constant hash words (packed prefix = sectionWords - this).
    const numbers = [
      0,
      0,
      0,
      this.headers.length,
      this.stringsWords.length,
      0,
      this.placedHashWords,
    ];
    for (let i = 0; i < numbers.length; i += 1) {
      buf.writeUInt32LE(numbers[i] >>> 0, NUMBERS_OFF + i * 4);
    }

    this.stringsWords.forEach((word, i) => {
      buf.writeUInt32LE(word, STRINGS_OFF + i * 4);
    });
    this.longStringWords.forEach((word, i) => {
      buf.writeUInt32LE(word, LONG_STRINGS_OFF + i * 4);
    });
    this.stringConstantWords.forEach((word, i) => {
      buf.writeUInt32LE(word, STRING_CONSTANTS_OFF + i * 4);
    });
    for (let i = 0; i < this.placedHashWords; i += 1) {
      // Trailing hash words must never be scanned as packed ranges.
      buf.writeUInt32LE(0xdeadbeef, STRING_CONSTANTS_OFF + (this.stringConstantWords.length + i) * 4);
    }
    this.headers.forEach((header, i) => {
      const off = STRING_HEADERS_OFF + i * this.headerLayout;
      if (this.headerLayout === COMPACT_HEADER_RECORD_SIZE) {
        // Relocatable layout: (Text offset << 8) | length, then hashAndFlags.
        buf.writeUInt32LE((header.rel * 256 + header.length) >>> 0, off);
        buf.writeUInt32LE(0x12000000, off + 4); // hashAndFlags
        return;
      }
      buf.writeUInt32LE(1, off); // refCount
      buf.writeUInt32LE(header.length, off + 4); // length in characters
      buf.writeBigUInt64LE(this.address + BigInt(TEXT_OFFSET + header.rel), off + 8); // characters VA
      buf.writeUInt32LE(0, off + 16); // hashAndFlags
      buf.writeUInt32LE(0, off + 20); // unused
    });

    return buf;
  }
}

function locatePayload(payload) {
  const info = findAotImage(payload);
  assert.ok(info, 'findAotImage must detect the synthetic BUNAOT01 header');
  const located = locateAotStringTable(payload, { payloadOffset: 0, ...info });
  return { info, located };
}

function finalize(builder) {
  const payload = builder.build();
  const { info, located } = locatePayload(payload);
  const textStart = located.strTabStart;
  const text = payload.subarray(textStart, textStart + located.strTabLength);
  return { payload, info, located, textStart, text };
}

function countOccurrences(haystack, needle) {
  const n = Buffer.isBuffer(needle) ? needle : Buffer.from(needle, 'latin1');
  let count = 0;
  let pos = -1;
  while ((pos = haystack.indexOf(n, pos + 1)) !== -1) count += 1;
  return count;
}

function runPatches(payload, located, options = {}) {
  const logs = [];
  const result = applyAotPatches(payload, located.strTabStart, located.strTabLength, {
    image: located.image,
    log: (...args) => logs.push(args.join(' ')),
    ...options,
  });
  return { result, logs };
}

let testNumber = 0;
function test(name, fn) {
  fn();
  testNumber += 1;
  console.log(`ok ${testNumber} - ${name}`);
}

// ── 1. Built-in descriptors ─────────────────────────────────────────────────
test('built-in patches are equal byte length in every declared encoding', () => {
  for (const patch of AOT_PATCHES) {
    assert.ok(patch.id, 'every patch needs an id');
    assert.ok(patch.name, `patch ${patch.id} needs a name`);
    if (patch.to === undefined) {
      assert.equal(patch.blankRecord, true, `${patch.id}: descriptor without 'to' must be blankRecord`);
      continue;
    }
    const encodings = patch.encoding === 'auto' ? ['utf8', 'utf16le'] : [patch.encoding || 'utf8'];
    for (const encoding of encodings) {
      assert.equal(
        Buffer.byteLength(patch.from, encoding),
        Buffer.byteLength(patch.to, encoding),
        `${patch.id} is not equal length in ${encoding}`,
      );
    }
  }

  for (const id of [
    'remove-cyber-risk',
    'remove-url-restriction',
    'remove-cautious-actions',
    'remove-not-logged-in',
  ]) {
    const patch = AOT_PATCHES.find((p) => p.id === id);
    assert.ok(patch, `missing prompt patch '${id}'`);
    assert.equal(patch.blankRecord, true, `${id} must be a blankRecord patch`);
    assert.equal(patch.optional, true, `${id} must be optional`);
    assert.equal(patch.encoding, 'auto', `${id} must try both anchor encodings`);
  }
});

// ── 2. Header / section-directory parsing ───────────────────────────────────
test('format 5 and format 6 images parse via the section directory', () => {
  for (const formatVersion of [5, 6]) {
    const builder = new SyntheticAotImage({ formatVersion });
    builder.placePlainText('format probe text');
    const image = builder.build();

    const info = findAotImage(image);
    assert.ok(info, `format ${formatVersion}: findAotImage returned null`);
    assert.equal(info.aotOffset, 0);
    assert.equal(Number(info.aotSize), IMAGE_SIZE);
    assert.equal(info.formatVersion, formatVersion);
    assert.equal(info.strTabOffset, TEXT_OFFSET, 'Text offset must come from sections[13]');
    assert.equal(info.strTabLength, TEXT_SIZE, 'Text size must come from sections[13]');

    const parsed = parseAotImage(image);
    assert.equal(parsed.imageStart, 0);
    assert.equal(Number(parsed.imageSize), IMAGE_SIZE);
    assert.equal(parsed.formatVersion, formatVersion);
    assert.equal(Number(parsed.address), 0x10000000);
    assert.equal(parsed.sections.length, formatVersion <= 5 ? 27 : 28);
    assert.equal(parsed.sections[SECTION_TEXT].offset, TEXT_OFFSET);
    assert.equal(parsed.sections[SECTION_TEXT].size, TEXT_SIZE);
    assert.equal(parsed.textOffset, TEXT_OFFSET);
    assert.equal(parsed.textLength, TEXT_SIZE);
    assert.equal(parsed.textStart, TEXT_OFFSET);
    assert.equal(parsed.stringHeadersOffset, STRING_HEADERS_OFF);
    assert.equal(parsed.longStringsOffset, LONG_STRINGS_OFF);
    assert.equal(parsed.stringConstantsOffset, STRING_CONSTANTS_OFF);
    assert.equal(parsed.endOfStringHeaders, 0);
    assert.equal(parsed.numberOfStringWords, 0);
    assert.equal(parsed.numberOfPlacedConstants, 0);

    // The image may sit inside a larger payload. findAotImage scans the payload
    // alone (aotOffset is payload-relative) and locateAotStringTable adds
    // manifest.payloadOffset to it, so the two offsets must compose correctly.
    const prefixLength = 0x40;
    const prefixed = Buffer.concat([Buffer.alloc(prefixLength, 0xaa), image]);
    const payloadInfo = findAotImage(image);
    assert.ok(payloadInfo);
    assert.equal(payloadInfo.aotOffset, 0);
    const located = locateAotStringTable(prefixed, {
      payloadOffset: prefixLength,
      ...payloadInfo,
    });
    assert.equal(located.strTabStart, prefixLength + TEXT_OFFSET);
    assert.equal(located.strTabLength, TEXT_SIZE);
    assert.equal(located.image.imageStart, prefixLength);
    assert.equal(located.image.formatVersion, formatVersion);
    assert.equal(parseAotImage(prefixed, prefixLength).imageStart, prefixLength);
  }
});

test('corrupt magic, bad imageSize and out-of-bounds sections throw', () => {
  const builder = new SyntheticAotImage();
  builder.placePlainText('corruption probe');
  const good = builder.build();

  const badMagic = Buffer.from(good);
  badMagic[0] = 0x43; // 'CUNAOT01'
  assert.equal(findAotImage(badMagic), null, 'corrupt magic must not be detected');
  assert.throws(() => parseAotImage(badMagic), Error, 'corrupt magic must throw');

  const unaligned = Buffer.from(good);
  unaligned.writeBigUInt64LE(BigInt(IMAGE_SIZE + 1), IMAGE_SIZE_OFF);
  assert.throws(() => parseAotImage(unaligned), Error, 'unaligned imageSize must throw');

  const tooLarge = Buffer.from(good);
  tooLarge.writeBigUInt64LE(BigInt(IMAGE_SIZE * 2), IMAGE_SIZE_OFF);
  assert.throws(() => parseAotImage(tooLarge), Error, 'image larger than buffer must throw');

  const sectionOob = Buffer.from(good);
  sectionOob.writeUInt32LE(
    IMAGE_SIZE - 0x1000,
    SECTIONS_OFF + SECTION_TEXT * SECTION_ENTRY_SIZE,
  );
  assert.throws(() => parseAotImage(sectionOob), Error, 'Text section out of bounds must throw');

  const prefixed = Buffer.concat([Buffer.alloc(0x20), good]);
  prefixed[0x20] = 0x43;
  assert.throws(
    () =>
      locateAotStringTable(prefixed, {
        payloadOffset: 0,
        aotOffset: 0x20,
        aotSize: IMAGE_SIZE,
        strTabOffset: TEXT_OFFSET,
        strTabLength: TEXT_SIZE,
      }),
    Error,
    'locateAotStringTable must throw on magic mismatch',
  );
});

test('LongStrings fixture is a contiguous synchronized walk from word 0', () => {
  const builder = new SyntheticAotImage();
  const first = builder.addListedString('ONE_WORD_LISTED_ENTRY', { threeWord: false });
  const second = builder.addListedString('THREE_WORD_LATIN_ENTRY', { threeWord: true });
  const third = builder.addListedString('THREE_WORD_UTF16_ENTRY', {
    encoding: 'utf16le',
    threeWord: true,
  });
  const fourth = builder.addListedString('ONE_WORD_LISTED_AGAIN', { threeWord: false });

  // Walk exactly like the resolver: 1 word for (w0 & 0xff) != 0, else 3 words.
  const words = builder.longStringWords;
  const walked = [];
  for (let i = 0; i < words.length; i += (words[i] >>> 0) & 0xff ? 1 : 3) {
    const w0 = words[i] >>> 0;
    walked.push(
      (w0 & 0xff) !== 0
        ? { start: i, offset: w0 >>> 8, length: w0 & 0xff }
        : { start: i, offset: words[i + 1] >>> 0, length: words[i + 2] >>> 0 },
    );
  }

  const expected = [
    { start: first.index, offset: first.rel, length: first.charLength },
    { start: second.index, offset: second.rel, length: second.charLength },
    { start: third.index, offset: third.rel, length: third.charLength },
    { start: fourth.index, offset: fourth.rel, length: fourth.charLength },
  ];
  assert.deepEqual(walked, expected, 'sequential walk must find every registered entry at its index');
  assert.deepEqual(
    expected.map((entry) => entry.start),
    [0, 1, 4, 7],
    'entries must be packed contiguously from word 0',
  );
  assert.equal(words.length, 8, 'the walk must consume the section exactly');
});

// ── 3. Replace mode ─────────────────────────────────────────────────────────
test('replace patch hits every occurrence, dry-run is pure, re-run reports already applied', () => {
  const patch = AOT_PATCHES.find((p) => p.id === 'theme-logo-rgb');
  assert.ok(patch, 'theme-logo-rgb patch is missing');

  const lead = 'lead ';
  const builder = new SyntheticAotImage();
  const first = builder.placePlainText(`${lead}${patch.from} tail`);
  builder.placePlainText(`again ${patch.from} end`);
  const { payload, located } = finalize(builder);
  const text = payload.subarray(located.strTabStart, located.strTabStart + located.strTabLength);
  const before = Buffer.from(payload);
  const initialLength = payload.length;

  const dry = runPatches(payload, located, { patches: [patch], dryRun: true });
  assert.equal(dry.result.applied, 1);
  assert.equal(dry.result.failed, 0);
  assert.ok(payload.equals(before), 'dry-run must not mutate the buffer');

  const applied = runPatches(payload, located, { patches: [patch] });
  assert.equal(applied.result.applied, 1);
  assert.equal(applied.result.failed, 0);
  assert.equal(payload.length, initialLength, 'buffer length must not change');
  assert.equal(countOccurrences(text, patch.from), 0, 'no original occurrence may remain');
  assert.equal(countOccurrences(text, patch.to), 2, 'both occurrences must carry the replacement');
  const firstOccurrence = first.rel + lead.length;
  assert.ok(
    text
      .subarray(firstOccurrence, firstOccurrence + patch.to.length)
      .equals(Buffer.from(patch.to, 'latin1')),
    'first occurrence was not replaced in place',
  );

  const rerun = runPatches(payload, located, { patches: [patch] });
  assert.equal(rerun.result.applied, 1);
  assert.equal(rerun.result.failed, 0);
  assert.match(rerun.logs.join('\n'), /already applied/i, 're-run must report already applied');

  // Compatibility path: no options.image => plain substring replacement, as before.
  const legacyBuilder = new SyntheticAotImage();
  legacyBuilder.placePlainText(`legacy ${patch.from} marker`);
  const legacyPayload = legacyBuilder.build();
  const legacyInfo = findAotImage(legacyPayload);
  const legacyLocated = locateAotStringTable(legacyPayload, { payloadOffset: 0, ...legacyInfo });
  const legacy = applyAotPatches(legacyPayload, legacyLocated.strTabStart, legacyLocated.strTabLength, {
    patches: [patch],
    log() {},
  });
  assert.equal(legacy.applied, 1);
  assert.equal(legacy.failed, 0);
  const legacyText = legacyPayload.subarray(
    legacyLocated.strTabStart,
    legacyLocated.strTabStart + legacyLocated.strTabLength,
  );
  assert.equal(countOccurrences(legacyText, patch.to), 1, 'legacy no-image call must still patch');
});

// ── 4. blankRecord: latin1 header record ───────────────────────────────────
test('blankRecord blanks a whole latin1 header record', () => {
  const anchor = 'SECRET_PROMPT_HEADER_ANCHOR';
  const recordText = `HEADER-PREFIX ${anchor} HEADER-SUFFIX`;
  const neighborText = 'NEIGHBOR-LATIN1-KEEP-ME';

  const builder = new SyntheticAotImage();
  const record = builder.addHeaderString(recordText, 'latin1');
  const neighbor = builder.addHeaderString(neighborText, 'latin1');
  const { payload, located, text } = finalize(builder);
  assert.ok(text.includes(Buffer.from(anchor, 'latin1')), 'precondition: anchor is in Text');

  const patch = {
    id: 'blank-latin-header',
    name: 'Blank latin1 header record',
    from: anchor,
    blankRecord: true,
    encoding: 'auto',
  };
  const { result } = runPatches(payload, located, { patches: [patch] });
  assert.equal(result.failed, 0);
  assert.equal(result.applied, 1);

  assert.equal(record.charLength, recordText.length);
  for (let i = 0; i < record.charLength; i += 1) {
    assert.equal(text[record.rel + i], 0x20, `record byte ${i} must be a space`);
  }
  assert.equal(countOccurrences(text, Buffer.from(anchor, 'latin1')), 0, 'anchor must be gone');
  assert.ok(
    text
      .subarray(neighbor.rel, neighbor.rel + neighbor.charLength)
      .equals(Buffer.from(neighborText, 'latin1')),
    'neighboring string must be untouched',
  );
  assert.equal(text[record.rel + record.charLength], 0x00, 'blanking must stop at the record end');
});

// ── 5. blankRecord: utf-16le listed 3-word entry ───────────────────────────
test('blankRecord blanks length*2 bytes of a utf-16le listed 3-word entry', () => {
  const anchor = 'UTF16_LISTED_ANCHOR';
  const recordText = `UTF16-PREFIX ${anchor} UTF16-SUFFIX`;
  const neighborText = 'UTF16-NEIGHBOR-KEEP-ME';

  const builder = new SyntheticAotImage();
  const record = builder.addListedString(recordText, { encoding: 'utf16le', threeWord: true });
  // 1-word entry after the 3-word one: exercises the resolver's synchronized
  // walk (3 words, then 1 word) while resolving the anchor.
  const neighbor = builder.addListedString(neighborText, { encoding: 'latin1', threeWord: false });
  const { payload, located, text } = finalize(builder);

  const patch = {
    id: 'blank-utf16-listed',
    name: 'Blank utf16 listed record',
    from: anchor,
    blankRecord: true,
    encoding: 'auto',
  };
  const { result } = runPatches(payload, located, { patches: [patch] });
  assert.equal(result.failed, 0);
  assert.equal(result.applied, 1);

  for (let i = 0; i < record.charLength; i += 1) {
    assert.equal(text[record.rel + 2 * i], 0x20, `utf16 code unit ${i} high byte must be a space`);
    assert.equal(text[record.rel + 2 * i + 1], 0x00, `utf16 code unit ${i} low byte must be NUL`);
  }
  assert.equal(
    countOccurrences(text, Buffer.from(anchor, 'utf16le')),
    0,
    'utf16le anchor must be gone',
  );
  assert.ok(
    text
      .subarray(neighbor.rel, neighbor.rel + neighbor.charLength)
      .equals(Buffer.from(neighborText, 'latin1')),
    'neighboring listed string must be untouched',
  );
  assert.equal(
    text[record.rel + record.charLength * 2],
    0x00,
    'blanking must stop at length*2 bytes',
  );
});

// ── 6. blankRecord: placed constant ────────────────────────────────────────
test('blankRecord blanks a placed constant from the packed prefix', () => {
  const anchor = 'PLACED_CONSTANT_ANCHOR';
  const neighborText = 'PLACED_NEIGHBOR_KEEP';

  const builder = new SyntheticAotImage();
  const record = builder.addPlacedConstant(anchor, { hashWords: 2 });
  const neighbor = builder.addPlacedConstant(neighborText, { hashWords: 2 });
  const { payload, located, text } = finalize(builder);
  assert.equal(located.image.numberOfPlacedConstants, 2);
  assert.equal(builder.stringConstantWords.length, 2, 'two packed range words');

  const patch = {
    id: 'blank-placed-constant',
    name: 'Blank placed constant',
    from: anchor,
    blankRecord: true,
    encoding: 'auto',
  };
  const { result } = runPatches(payload, located, { patches: [patch] });
  assert.equal(result.failed, 0);
  assert.equal(result.applied, 1);

  for (let i = 0; i < record.charLength; i += 1) {
    assert.equal(text[record.rel + i], 0x20, `placed-constant byte ${i} must be a space`);
  }
  assert.equal(countOccurrences(text, Buffer.from(anchor, 'latin1')), 0, 'anchor must be gone');
  assert.ok(
    text
      .subarray(neighbor.rel, neighbor.rel + neighbor.charLength)
      .equals(Buffer.from(neighborText, 'latin1')),
    'neighboring placed constant must be untouched',
  );

  // The trailing words are hashes, not packed ranges: they must survive intact.
  const imageStart = located.image.imageStart;
  for (let i = 0; i < 2; i += 1) {
    const off = imageStart + STRING_CONSTANTS_OFF + (builder.stringConstantWords.length + i) * 4;
    assert.equal(payload.readUInt32LE(off), 0xdeadbeef, `hash word ${i} must be untouched`);
  }
});

// ── 7. Sabotage invariant: anchor with no covering record ──────────────────
test('blankRecord fails when the anchor has no covering record (must stay red if coverage is removed)', () => {
  const anchor = 'UNCOVERED_ANCHOR_PRESENT_IN_TEXT';
  const decoyText = 'DECOY_RECORD_MUST_NOT_BE_BLANKED';

  const builder = new SyntheticAotImage();
  const decoy = builder.addHeaderString(decoyText, 'latin1');
  const uncovered = builder.placePlainText(anchor, 'latin1');
  const { payload, located, text } = finalize(builder);

  assert.ok(
    text
      .subarray(uncovered.rel, uncovered.rel + anchor.length)
      .equals(Buffer.from(anchor, 'latin1')),
    'precondition: anchor is present in Text',
  );
  // No record covers the anchor: the decoy record ends before it.
  assert.ok(decoy.rel + decoy.charLength <= uncovered.rel, 'decoy must not overlap the anchor');

  const before = Buffer.from(payload);
  const patch = {
    id: 'uncovered-anchor',
    name: 'Uncovered anchor',
    from: anchor,
    blankRecord: true,
    encoding: 'auto',
  };
  const { result, logs } = runPatches(payload, located, { patches: [patch] });

  assert.equal(result.failed, 1, 'anchor without a covering record must be a failure');
  assert.equal(result.applied, 0);
  assert.ok(payload.equals(before), 'a failed blank must not mutate the image');
  assert.equal(
    countOccurrences(text, Buffer.from(anchor, 'latin1')),
    1,
    'the uncovered anchor must remain intact',
  );
  assert.ok(
    text
      .subarray(decoy.rel, decoy.rel + decoy.charLength)
      .equals(Buffer.from(decoyText, 'latin1')),
    'the unrelated decoy record must not be blanked',
  );
  assert.match(
    logs.join('\n'),
    /record|cover/i,
    'failure must report the missing record coverage',
  );
});

// ── 8. Stale / optional semantics ──────────────────────────────────────────
test('required misses fail strictly, tolerateStale tolerates, optional misses skip', () => {
  const requiredFrom = 'REQUIRED_MISSING_STRING';
  const optionalFrom = 'OPTIONAL_ABSENT_STRING';
  const required = {
    id: 'missing-required',
    name: 'Missing required replacement',
    from: requiredFrom,
    to: 'X'.repeat(requiredFrom.length),
  };
  const optional = {
    id: 'missing-optional',
    name: 'Missing optional replacement',
    from: optionalFrom,
    to: 'Y'.repeat(optionalFrom.length),
    optional: true,
  };
  assert.equal(Buffer.byteLength(required.from), Buffer.byteLength(required.to));
  assert.equal(Buffer.byteLength(optional.from), Buffer.byteLength(optional.to));

  const builder = new SyntheticAotImage();
  builder.placePlainText('nothing here matches either descriptor');
  const { payload, located } = finalize(builder);

  const strictLogs = [];
  const strict = applyAotPatches(payload, located.strTabStart, located.strTabLength, {
    patches: [required],
    image: located.image,
    log: (...args) => strictLogs.push(args.join(' ')),
  });
  assert.equal(strict.failed, 1, 'missing required patch must fail strictly');
  assert.equal(strict.applied, 0);

  const tolerantLogs = [];
  const tolerant = applyAotPatches(payload, located.strTabStart, located.strTabLength, {
    patches: [required],
    image: located.image,
    tolerateStale: true,
    log: (...args) => tolerantLogs.push(args.join(' ')),
  });
  assert.equal(tolerant.failed, 0, 'tolerateStale must suppress the failure');
  assert.equal(tolerant.tolerated, 1);
  assert.ok(tolerant.toleratedNames.includes(required.name));

  const optionalLogs = [];
  const skipped = applyAotPatches(payload, located.strTabStart, located.strTabLength, {
    patches: [optional],
    image: located.image,
    log: (...args) => optionalLogs.push(args.join(' ')),
  });
  assert.equal(skipped.failed, 0, 'absent optional patch must not fail');
  assert.equal(skipped.tolerated, 0);
  assert.equal(skipped.skipped, 1);
  assert.match(optionalLogs.join('\n'), /not present/i);
});

// ── 9. Feature toggles ─────────────────────────────────────────────────────
test('readDisabledFeatures from patches.json + CLAWGOD_FEATURE_* gates patches', () => {
  const dir = mkdtempSync(join(tmpdir(), 'clawgod-aot-toggle-'));
  try {
    writeFileSync(
      join(dir, 'patches.json'),
      JSON.stringify({ theme: false, 'wiggly-dove': false, 'cyber-risk': false }),
    );
    const disabled = readDisabledFeatures(dir, {
      CLAWGOD_FEATURE_WIGGLY_DOVE: 'true',
      CLAWGOD_FEATURE_REMOTE_SETTINGS: 'false',
    });
    assert.equal(disabled.has('theme'), true, 'patches.json disables theme');
    assert.equal(disabled.has('wiggly-dove'), false, 'env override re-enables wiggly-dove');
    assert.equal(disabled.has('remote-settings'), true, 'env override disables remote-settings');
    assert.equal(disabled.has('cyber-risk'), true, 'patches.json disables the prompt patch');

    const theme = AOT_PATCHES.find((p) => p.id === 'theme-logo-rgb');
    const wiggly = AOT_PATCHES.find((p) => p.id === 'wiggly-dove');
    const remote = AOT_PATCHES.find((p) => p.id === 'remote-settings-off');
    const cyber = AOT_PATCHES.find((p) => p.id === 'remove-cyber-risk');
    assert.ok(theme && wiggly && remote && cyber, 'expected built-in patch descriptors');

    const builder = new SyntheticAotImage();
    builder.placePlainText(theme.from);
    builder.placePlainText(wiggly.from);
    builder.placePlainText(remote.from);
    builder.addHeaderString(`CYBER-PREFIX ${cyber.from} CYBER-SUFFIX`, 'latin1');

    const { payload, located, text } = finalize(builder);
    const { result } = runPatches(payload, located, { disabledFeatures: disabled });
    assert.equal(result.failed, 0, 'disabled/absent patches must not count as failures');

    assert.ok(text.includes(Buffer.from(theme.from, 'latin1')), 'disabled theme must stay untouched');
    assert.ok(text.includes(Buffer.from(wiggly.to, 'latin1')), 're-enabled wiggly-dove must be patched');
    assert.ok(
      text.includes(Buffer.from(remote.from, 'latin1')),
      'env-disabled remote-settings must stay untouched',
    );
    assert.ok(
      text.includes(Buffer.from(cyber.from, 'latin1')),
      'feature-disabled prompt patch must leave its anchor intact',
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// ── 10. Overlapping spans are refused ──────────────────────────────────────
test('overlapping replace spans are refused, not silently applied', () => {
  const builder = new SyntheticAotImage();
  builder.placePlainText('AAABBBCCC');
  const { payload, located } = finalize(builder);

  // Each patch changes only its non-overlapping edge, so a naive sequential
  // implementation would find a match for both and report applied=2, failed=0.
  const first = {
    id: 'overlap-a',
    name: 'Overlap A',
    from: 'AAABBB',
    to: 'XXXBBB',
  };
  const second = {
    id: 'overlap-b',
    name: 'Overlap B',
    from: 'BBBCCC',
    to: 'BBBYYY',
  };
  assert.equal(first.from.length, first.to.length);
  assert.equal(second.from.length, second.to.length);

  let threw = false;
  let result = null;
  const logs = [];
  try {
    result = applyAotPatches(payload, located.strTabStart, located.strTabLength, {
      patches: [first, second],
      image: located.image,
      log: (...args) => logs.push(args.join(' ')),
    });
  } catch {
    threw = true;
  }

  assert.ok(
    threw || (result && result.failed > 0),
    `overlapping spans must be refused (applied=${result ? result.applied : 'n/a'}, ` +
      `failed=${result ? result.failed : 'n/a'})`,
  );
  if (result && result.failed > 0) {
    const text = logs.join('\n');
    assert.match(text, /Overlap A/, 'conflict must name the patch that already claimed the span');
    assert.doesNotMatch(text, /undefined/, 'conflict name must never print as undefined');
  }
});

// ── 11. blankRecord: no covering record respects optional / tolerate-stale ──
test('blankRecord without a covering record skips when optional and tolerates with --tolerate-stale', () => {
  const anchor = 'UNCOVERED_ANCHOR_FOR_OPTIONAL_TEST';
  const builder = new SyntheticAotImage();
  builder.addHeaderString('UNRELATED_HEADER_DECOY', 'latin1');
  builder.placePlainText(anchor, 'latin1');
  const { payload, located, text } = finalize(builder);

  const base = { blankRecord: true, encoding: 'auto', from: anchor };
  const optional = { ...base, id: 'uncovered-optional', name: 'Uncovered optional', optional: true };
  const optionalRun = runPatches(Buffer.from(payload), located, { patches: [optional] });
  assert.equal(optionalRun.result.failed, 0, 'an optional blank must not fail the install');
  assert.equal(optionalRun.result.skipped, 1, 'an optional unresolvable blank must be skipped');
  assert.equal(optionalRun.result.applied, 0);
  assert.match(optionalRun.logs.join('\n'), /optional, skipped/);

  const required = { ...base, id: 'uncovered-required', name: 'Uncovered required' };
  const tolerantRun = runPatches(Buffer.from(payload), located, {
    patches: [required],
    tolerateStale: true,
  });
  assert.equal(tolerantRun.result.failed, 0, '--tolerate-stale must suppress the failure');
  assert.equal(tolerantRun.result.tolerated, 1);
  assert.deepEqual(tolerantRun.result.toleratedNames, ['Uncovered required']);
  assert.match(tolerantRun.logs.join('\n'), /tolerated/);

  assert.equal(
    countOccurrences(text, Buffer.from(anchor, 'latin1')),
    1,
    'the uncovered anchor must stay intact in both runs',
  );
});

// ── 12. Relocatable 8-byte StringHeaders ───────────────────────────────────
test('compact 8-byte StringHeaders parse only on relocatable images with an exact layout match', () => {
  // (a) compact entry decodes to the exact Text range
  const compact = new SyntheticAotImage({ address: 0, headerLayout: COMPACT_HEADER_RECORD_SIZE });
  const short = compact.addHeaderString('COMPACT_HEADER_SHORT', 'latin1');
  const first = finalize(compact);
  const compactRecords = buildAotRecords(first.payload, first.located.image).filter(
    (record) => record.kind === 'header',
  );
  assert.equal(compactRecords.length, 1, 'one compact header entry must produce one record');
  assert.equal(compactRecords[0].byteStart, short.rel);
  assert.equal(compactRecords[0].charLength, short.charLength);

  // (b) blankRecord can use a compact header record end to end
  const anchor = 'COMPACT_ANCHOR_INSIDE_HEADER';
  const text = `prefix ${anchor} suffix`;
  const blankBuilder = new SyntheticAotImage({ address: 0, headerLayout: COMPACT_HEADER_RECORD_SIZE });
  const placed = blankBuilder.addHeaderString(text, 'latin1');
  const second = finalize(blankBuilder);
  const patch = {
    id: 'compact-blank',
    name: 'Compact blank',
    from: anchor,
    blankRecord: true,
    encoding: 'auto',
  };
  const { result } = runPatches(second.payload, second.located, { patches: [patch] });
  assert.equal(result.applied, 1);
  assert.equal(result.failed, 0);
  const blanked = second.payload.subarray(
    second.textStart + placed.rel,
    second.textStart + placed.rel + placed.byteLength,
  );
  assert.ok(
    blanked.equals(Buffer.alloc(placed.byteLength, 0x20)),
    'the whole compact header record must be blanked',
  );

  // (c) 24-byte records on a relocatable image are refused, not misread
  const wrong24 = new SyntheticAotImage({ address: 0, headerLayout: HEADER_RECORD_SIZE });
  wrong24.addHeaderString('MUST_NOT_PARSE_AS_24', 'latin1');
  const third = finalize(wrong24);
  assert.equal(
    buildAotRecords(third.payload, third.located.image).filter((record) => record.kind === 'header').length,
    0,
    'address === 0 must not enable 24-byte parsing',
  );

  // (d) 8-byte records on a fixed-address image are refused as well
  const wrong8 = new SyntheticAotImage({ address: 0x10000000, headerLayout: COMPACT_HEADER_RECORD_SIZE });
  wrong8.addHeaderString('MUST_NOT_PARSE_AS_8', 'latin1');
  const fourth = finalize(wrong8);
  assert.equal(
    buildAotRecords(fourth.payload, fourth.located.image).filter((record) => record.kind === 'header').length,
    0,
    'address !== 0 must not enable compact parsing',
  );

  // (e) a mismatched section size disables header parsing entirely
  const tampered = new SyntheticAotImage();
  tampered.addHeaderString('VALID_24_BUT_SIZE_TAMPERED', 'latin1');
  const tamperedBytes = tampered.build();
  tamperedBytes.writeUInt32LE(
    HEADER_RECORD_SIZE - 1,
    SECTIONS_OFF + SECTION_STRING_HEADERS * SECTION_ENTRY_SIZE + 4,
  );
  const tamperedInfo = findAotImage(tamperedBytes);
  assert.ok(tamperedInfo);
  const tamperedLocated = locateAotStringTable(tamperedBytes, { payloadOffset: 0, ...tamperedInfo });
  assert.equal(
    buildAotRecords(tamperedBytes, tamperedLocated.image).filter((record) => record.kind === 'header').length,
    0,
    'a non-matching header section size must produce no header records',
  );

  // (f) a compact long-string entry (zero length byte) is skipped, not guessed
  const longEntry = new SyntheticAotImage({ address: 0, headerLayout: COMPACT_HEADER_RECORD_SIZE });
  longEntry.addHeaderString('LONG_ENTRY_LENGTH_NOT_INLINE', 'latin1');
  const longBytes = longEntry.build();
  longBytes.writeUInt32LE(0x00000100, STRING_HEADERS_OFF); // length byte 0
  longBytes.writeUInt32LE(0x12000000, STRING_HEADERS_OFF + 4);
  const longInfo = findAotImage(longBytes);
  assert.ok(longInfo);
  const longLocated = locateAotStringTable(longBytes, { payloadOffset: 0, ...longInfo });
  assert.equal(
    buildAotRecords(longBytes, longLocated.image).filter((record) => record.kind === 'header').length,
    0,
    'compact entries without an inline length must be skipped',
  );
});

console.log(
  `aot-patches.test: ${testNumber} test groups passed against synthetic BUNAOT01 images (format 5 and 6)`,
);
