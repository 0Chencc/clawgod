#!/usr/bin/env node
/**
 * ClawGod Bun AOT (BUNAOT01) binary patcher.
 *
 * Claude Code >= 2.1.339 ships a Bun AOT-compiled image ("BUNAOT01") inside
 * the .bun / __BUN,__bun section with zero-byte JS module entries. This module
 * locates the BUNAOT01 image and its Text string table by parsing the image's
 * section directory (never the legacy 0xd8/0xdc offsets), applies verified
 * equal-length in-place patches from the clean native binary backup, and can
 * blank whole AOT string records for prompt literals that are referenced by
 * code immediates. Mach-O outputs are re-signed ad-hoc on macOS.
 */
import {
  chmodSync,
  constants,
  copyFileSync,
  existsSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';

export const BUNAOT_MAGIC = Buffer.from('BUNAOT01', 'ascii');
// Legacy fixed header offsets, kept because callers/tests import them. The
// live code parses the section directory instead of trusting these values.
export const BUNAOT_MIN_HEADER = 0xe0;
export const BUNAOT_TOTAL_SIZE_OFF = 0x20;
export const BUNAOT_STRTAB_OFF = 0xd8;
export const BUNAOT_STRTAB_LEN = 0xdc;

const HEADER_SIZE = 0x240; // magic..numbers[6], inclusive
const SECTIONS_OFF = 0x70;
const IMAGE_SECTIONS_FORMAT_5 = 27;
const IMAGE_SECTIONS_FORMAT_6 = 28;
const NUMBERS_OFF = 0x224;
const IMAGE_ALIGNMENT = 16384;
const HEADER_RECORD_SIZE = 24; // fixed-address images (address !== 0)
const COMPACT_HEADER_RECORD_SIZE = 8; // relocatable images (address === 0)
const MAX_LONGSTRING_CHARS = 1024 * 1024;
const MAX_BLANK_RECORD_CHARS = 100000;

// ImageSection enum indexes (identical in format 5 and 6).
const SEC_STRINGS = 11;
const SEC_LONG_STRINGS = 12;
const SEC_TEXT = 13;
const SEC_STRING_CONSTANTS = 15;
const SEC_STRING_HEADERS = 17;

// Equal-length replacements inside BUNAOT01's Text section. Every entry is
// validated at load time so a typo can never shift offsets inside the image.
export const AOT_PATCHES = [
  {
    id: 'theme-logo-rgb',
    feature: 'theme',
    name: 'Logo + brand color → green (RGB dark)',
    from: 'rgb(215,119,87)',
    to:   'rgb(34,197, 94)',
  },
  {
    id: 'theme-claude-rgb-light',
    feature: 'theme',
    name: 'Theme claude color → green (light)',
    from: 'rgb(255,153,51)',
    to:   'rgb(22,163, 74)',
    optional: true,
  },
  {
    id: 'theme-shimmer-rgb',
    feature: 'theme',
    name: 'Shimmer → green',
    from: 'rgb(235,159,127)',
    to:   'rgb(74, 222,128)',
    optional: true,
  },
  {
    id: 'theme-shimmer-rgb-alt',
    feature: 'theme',
    name: 'Shimmer alt → green',
    from: 'rgb(245,149,117)',
    to:   'rgb(74, 222,128)',
    optional: true,
  },
  {
    id: 'theme-shimmer-rgb-light',
    feature: 'theme',
    name: 'Shimmer light → green',
    from: 'rgb(255,183,101)',
    to:   'rgb(34, 197, 94)',
    optional: true,
  },
  {
    id: 'theme-hex',
    feature: 'theme',
    name: 'Hex brand color → green',
    from: '#da7756',
    to:   '#22c55e',
    optional: true,
  },
  {
    id: 'theme-hex-svg',
    feature: 'theme',
    name: 'SVG hex brand color → green',
    from: '#d77757',
    to:   '#22c55e',
    optional: true,
  },
  {
    id: 'wiggly-dove',
    feature: 'wiggly-dove',
    name: 'Block wiggly-dove Git/environment collection',
    from: 'tengu_wiggly_dove',
    to:   'tengu_wiggly_off_',
  },
  {
    id: 'remote-settings-off',
    feature: 'remote-settings',
    name: 'Ignore enterprise-managed remote settings',
    from: 'remote-settings.json',
    to:   'remote-disabled.json',
  },
  // Prompt literals. They are raw LongStrings/placed entries with no Strings
  // word pointing at them; AOT code reaches them directly. Their full record
  // is blanked in place (the image length is unchanged).
  {
    id: 'remove-cyber-risk',
    feature: 'cyber-risk',
    name: 'Remove CYBER_RISK_INSTRUCTION from system prompt',
    from: 'IMPORTANT: Assist with authorized security testing',
    blankRecord: true,
    encoding: 'auto',
    optional: true,
  },
  {
    id: 'remove-url-restriction',
    feature: 'url-restriction',
    name: 'Remove URL generation restriction from system prompt',
    from: 'IMPORTANT: You must NEVER generate or guess URLs',
    blankRecord: true,
    encoding: 'auto',
    optional: true,
  },
  {
    id: 'remove-cautious-actions',
    feature: 'cautious-actions',
    name: 'Remove "Executing actions with care" section from system prompt',
    from: '# Executing actions with care',
    blankRecord: true,
    encoding: 'auto',
    optional: true,
  },
  {
    id: 'remove-not-logged-in',
    feature: 'not-logged-in',
    name: 'Remove "Not logged in" notice',
    from: 'Not logged in. Run claude auth login to authenticate.',
    blankRecord: true,
    encoding: 'auto',
    optional: true,
  },
];

const VALID_ENCODINGS = new Set(['utf8', 'utf16le', 'auto']);

// Records produced from an ImageStringWord know whether the string is UTF-16
// (the is16Bit flag). Header and LongStrings candidates do not carry that bit,
// so their encoding is inferred from the record's bytes when a blank anchor is
// resolved. The public record shape stays { kind, byteStart, charLength }.
const recordBytesPerChar = new WeakMap();

function inferRecordBytesPerChar(buf, image, record) {
  const { textStart, textLength } = image;
  const sample = Math.min(record.charLength, 512);
  if (sample <= 0) return 0;
  if (record.byteStart < 0 || record.byteStart + sample > textLength) return 0;

  let narrow = 0;
  for (let i = 0; i < sample; i++) {
    const byte = buf[textStart + record.byteStart + i];
    if (byte === 0x09 || byte === 0x0a || byte === 0x0d || (byte >= 0x20 && byte !== 0x7f)) narrow++;
  }
  narrow /= sample;

  let wide = 0;
  if (record.byteStart + sample * 2 <= textLength) {
    for (let i = 0; i < sample; i++) {
      const unit = buf.readUInt16LE(textStart + record.byteStart + i * 2);
      // UTF-16 ASCII (the prompt strings): high byte 0, low byte printable.
      if ((unit & 0xff00) === 0 && (unit === 0x09 || unit === 0x0a || unit === 0x0d || (unit >= 0x20 && unit !== 0x7f))) {
        wide++;
      }
    }
    wide /= sample;
  }

  if (wide >= 0.9 && narrow < wide - 0.1) return 2;
  if (narrow >= 0.9 && wide < narrow - 0.1) return 1;
  return 0; // unknown: fall back to the match's encoding
}

for (const patch of AOT_PATCHES) {
  if (!patch || typeof patch.id !== 'string') {
    throw new Error('AOT patch descriptor is missing its id');
  }
  const encoding = patch.encoding || 'utf8';
  if (!VALID_ENCODINGS.has(encoding)) {
    throw new Error(`AOT patch '${patch.id}' has unsupported encoding '${encoding}'`);
  }
  if (typeof patch.from !== 'string') {
    throw new Error(`AOT patch '${patch.id}' must have a 'from' string`);
  }
  if (patch.blankRecord) continue; // no 'to': the image record defines the byte range
  if (typeof patch.to !== 'string') {
    throw new Error(`AOT patch '${patch.id}' must have a 'to' string`);
  }
  const encodings = encoding === 'auto' ? ['utf8', 'utf16le'] : [encoding];
  for (const enc of encodings) {
    const fromLen = Buffer.byteLength(patch.from, enc);
    const toLen = Buffer.byteLength(patch.to, enc);
    if (fromLen !== toLen) {
      throw new Error(`AOT patch '${patch.id}' must be equal-length in ${enc}: ${fromLen} !== ${toLen}`);
    }
  }
}

function readSafeUInt64(buf, offset, what) {
  const value = buf.readBigUInt64LE(offset); // throws on OOB
  if (value > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw new Error(`BUNAOT01 ${what} at 0x${offset.toString(16)} exceeds Number.MAX_SAFE_INTEGER`);
  }
  return Number(value);
}

/**
 * Parse a BUNAOT01 image header at an explicit byte offset in `buf`.
 * Validates magic, image size/alignment/bounds, format version, and every
 * section directory entry. Throws a descriptive Error on any violation.
 */
export function parseAotImage(buf, imageStart = 0) {
  if (!Buffer.isBuffer(buf)) {
    throw new TypeError('parseAotImage: buf must be a Buffer');
  }
  if (!Number.isSafeInteger(imageStart) || imageStart < 0) {
    throw new Error(`parseAotImage: invalid imageStart ${imageStart}`);
  }
  if (imageStart + HEADER_SIZE > buf.length) {
    throw new Error(`BUNAOT01 header out of bounds (imageStart 0x${imageStart.toString(16)}, buffer ${buf.length} bytes)`);
  }
  if (!buf.subarray(imageStart, imageStart + BUNAOT_MAGIC.length).equals(BUNAOT_MAGIC)) {
    throw new Error(`BUNAOT01 magic mismatch at 0x${imageStart.toString(16)}`);
  }

  const imageSize = readSafeUInt64(buf, imageStart + 0x20, 'imageSize');
  const address = readSafeUInt64(buf, imageStart + 0x38, 'address');
  const formatVersion = buf.readUInt32LE(imageStart + 0x48);

  if (imageSize <= HEADER_SIZE) {
    throw new Error(`BUNAOT01 imageSize ${imageSize} is not larger than the ${HEADER_SIZE}-byte header`);
  }
  if (imageSize % IMAGE_ALIGNMENT !== 0) {
    throw new Error(`BUNAOT01 imageSize ${imageSize} is not a multiple of ${IMAGE_ALIGNMENT}`);
  }
  if (imageStart + imageSize > buf.length) {
    throw new Error(
      `BUNAOT01 image (0x${imageStart.toString(16)}+${imageSize}) extends past the end of the buffer (${buf.length})`,
    );
  }
  if (formatVersion !== 5 && formatVersion !== 6) {
    throw new Error(`Unsupported BUNAOT01 formatVersion ${formatVersion} (expected 5 or 6)`);
  }

  const sectionCount = formatVersion === 6 ? IMAGE_SECTIONS_FORMAT_6 : IMAGE_SECTIONS_FORMAT_5;
  const sections = new Array(sectionCount);
  for (let i = 0; i < sectionCount; i++) {
    const entry = imageStart + SECTIONS_OFF + i * 8;
    const offset = buf.readUInt32LE(entry);
    const size = buf.readUInt32LE(entry + 4);
    if (offset > imageSize || size > imageSize || offset + size > imageSize) {
      throw new Error(
        `BUNAOT01 section ${i} (offset 0x${offset.toString(16)}, size ${size}) is outside the image (size ${imageSize})`,
      );
    }
    sections[i] = { offset, size };
  }

  const numbers = [];
  for (let i = 0; i < 7; i++) {
    numbers.push(buf.readUInt32LE(imageStart + NUMBERS_OFF + i * 4));
  }

  const text = sections[SEC_TEXT];
  if (!text || text.size === 0) {
    throw new Error('BUNAOT01 Text section is empty');
  }

  const stringHeaders = sections[SEC_STRING_HEADERS];
  const longStrings = sections[SEC_LONG_STRINGS];
  const stringConstants = sections[SEC_STRING_CONSTANTS];

  return {
    imageStart,
    imageSize,
    formatVersion,
    address,
    sections,
    textOffset: text.offset,
    textLength: text.size,
    textStart: imageStart + text.offset,
    stringHeadersOffset: stringHeaders.offset,
    stringHeadersSize: stringHeaders.size,
    longStringsOffset: longStrings.offset,
    longStringsSize: longStrings.size,
    stringConstantsOffset: stringConstants.offset,
    stringConstantsSize: stringConstants.size,
    endOfStringHeaders: numbers[3],
    endOfIdentifiers: numbers[2],
    numberOfStringWords: numbers[4],
    numberOfPlacedConstants: numbers[6],
  };
}

/**
 * Scan the leading 1 MiB of a .bun payload for a BUNAOT01 image and return
 * its Text section from the section directory. Returns null when absent or
 * malformed (the installer uses this as a detector).
 */
export function findAotImage(payload) {
  if (!Buffer.isBuffer(payload)) return null;
  // BUNAOT01 sits near the start of the .bun payload (page-aligned at 0x3ff8).
  // Bound the scan to the leading 1 MiB so we never match random string data.
  const searchLimit = Math.min(payload.length, 1024 * 1024);
  const aotOffset = payload.subarray(0, searchLimit).indexOf(BUNAOT_MAGIC);
  if (aotOffset === -1) return null;

  let image;
  try {
    image = parseAotImage(payload, aotOffset);
  } catch {
    return null;
  }
  return {
    aotOffset,
    aotSize: image.imageSize,
    formatVersion: image.formatVersion,
    strTabOffset: image.textOffset,
    strTabLength: image.textLength,
  };
}

/**
 * Resolve the BUNAOT01 Text table from a manifest, parsing the header at
 * imageStart = manifest.payloadOffset + manifest.aotOffset. Throws on a magic
 * mismatch or out-of-bounds image so a broken manifest never edits bytes.
 */
export function locateAotStringTable(buf, manifest) {
  if (!manifest || typeof manifest !== 'object') {
    throw new Error('BUNAOT01 manifest is missing');
  }
  const { payloadOffset, aotOffset } = manifest;
  if (!Number.isSafeInteger(payloadOffset) || payloadOffset < 0) {
    throw new Error('BUNAOT01 manifest payloadOffset is missing or invalid');
  }
  if (!Number.isSafeInteger(aotOffset) || aotOffset < 0) {
    throw new Error('BUNAOT01 manifest aotOffset is missing or invalid');
  }
  const imageStart = payloadOffset + aotOffset;
  if (!Number.isSafeInteger(imageStart) || imageStart < 0) {
    throw new Error('BUNAOT01 image start overflows the manifest offsets');
  }
  const image = parseAotImage(buf, imageStart);
  return {
    strTabStart: image.textStart,
    strTabLength: image.textLength,
    image,
  };
}

export function readDisabledFeatures(dir, env = process.env) {
  const disabled = new Set();
  const patchesFile = join(dir, 'patches.json');
  if (existsSync(patchesFile)) {
    try {
      const cfg = JSON.parse(readFileSync(patchesFile, 'utf8'));
      if (cfg && typeof cfg === 'object') {
        for (const [key, val] of Object.entries(cfg)) {
          if (val === false) disabled.add(key);
        }
      }
    } catch {}
  }
  for (const [key, val] of Object.entries(env)) {
    if (!key.startsWith('CLAWGOD_FEATURE_')) continue;
    const fid = key.slice('CLAWGOD_FEATURE_'.length).toLowerCase().replaceAll('_', '-');
    const norm = String(val || '').trim().toLowerCase();
    if (norm === '0' || norm === 'false' || norm === 'off') disabled.add(fid);
    else if (norm === '1' || norm === 'true' || norm === 'on') disabled.delete(fid);
  }
  return disabled;
}

/**
 * Collect every string record the AOT image can describe, as
 * `{ kind, byteStart, charLength }` with byteStart relative to image.textStart.
 *
 * - header:     StringImpl headers in section 17
 * - listed:     headerless ImageStringWords pointing into LongStrings
 * - placed:     ImageStringWords pointing at StringConstants ranges, plus the
 *               packed prefix of StringConstants itself
 * - longstring: the LongStrings candidate stream (prompt literals reached
 *               from AOT code immediates)
 */
export function buildAotRecords(buf, image) {
  if (!image || typeof image !== 'object') {
    throw new TypeError('buildAotRecords requires a parsed BUNAOT01 image');
  }
  const { imageStart, address, textStart, textLength, sections } = image;
  if (
    !Number.isSafeInteger(imageStart) || imageStart < 0 ||
    !Number.isSafeInteger(address) || address < 0 ||
    !Number.isSafeInteger(textStart) || textStart < 0 ||
    !Number.isSafeInteger(textLength) || textLength <= 0 ||
    !Array.isArray(sections)
  ) {
    throw new Error('buildAotRecords: invalid image info');
  }
  if (textStart + textLength > buf.length) {
    throw new Error('buildAotRecords: BUNAOT01 Text section is out of bounds');
  }

  const records = [];
  const add = (kind, byteStart, charLength, bytesPerChar = 0) => {
    if (!Number.isSafeInteger(byteStart) || !Number.isSafeInteger(charLength)) return;
    if (byteStart < 0 || charLength <= 0) return;
    // Minimum one byte per char; word-derived records validate with their
    // known encoding and keep it for blank-record containment.
    const validateBpc = bytesPerChar === 2 ? 2 : 1;
    if (byteStart + charLength * validateBpc > textLength) return;
    const record = { kind, byteStart, charLength };
    if (bytesPerChar === 1 || bytesPerChar === 2) recordBytesPerChar.set(record, bytesPerChar);
    records.push(record);
  };
  const section = (index) => sections[index] || { offset: 0, size: 0 };

  // Header records have two layouts:
  // - fixed-address images (address !== 0): 24-byte native StringImpl records
  //   { refCount, length, characters VA, hashAndFlags, unused };
  // - relocatable images (address === 0, e.g. macOS ARM64 and Windows x64):
  //   8-byte compact entries whose first word packs
  //   (Text-relative offset << 8) | (length & 0xff), second word hashAndFlags.
  // A compact entry with a zero length byte is a longer string whose length is
  // not stored inline; skip it rather than guess. Only parse a layout when the
  // section size matches its record width exactly: reading 8-byte entries in
  // 24-byte strides would fabricate ranges.
  const headers = section(SEC_STRING_HEADERS);
  const headerCount = Number.isInteger(image.endOfStringHeaders) && image.endOfStringHeaders > 0
    ? image.endOfStringHeaders
    : 0;
  const headerBase = imageStart + headers.offset;
  const textBaseVa = address + image.textOffset;
  const fixedHeaderRecords =
    address !== 0 && headerCount > 0 && headers.size === headerCount * HEADER_RECORD_SIZE;
  const compactHeaderRecords =
    address === 0 && headerCount > 0 && headers.size === headerCount * COMPACT_HEADER_RECORD_SIZE;
  if (fixedHeaderRecords) {
    for (let i = 0; i < headerCount; i++) {
      const p = headerBase + i * HEADER_RECORD_SIZE;
      const length = buf.readUInt32LE(p + 4);
      if (length === 0) continue;
      const characters = Number(buf.readBigUInt64LE(p + 8));
      if (!Number.isSafeInteger(characters) || characters === 0) continue;
      add('header', characters - textBaseVa, length);
    }
  } else if (compactHeaderRecords) {
    for (let i = 0; i < headerCount; i++) {
      const packed = buf.readUInt32LE(headerBase + i * COMPACT_HEADER_RECORD_SIZE);
      const charLength = packed & 0xff;
      if (charLength === 0) continue; // long-string entry: length not inline
      add('header', packed >>> 8, charLength);
    }
  }

  const strings = section(SEC_STRINGS);
  const longStrings = section(SEC_LONG_STRINGS);
  const stringConstants = section(SEC_STRING_CONSTANTS);
  const stringsBase = imageStart + strings.offset;
  const longBase = imageStart + longStrings.offset;
  const constBase = imageStart + stringConstants.offset;
  const stringWords = Math.floor(strings.size / 4);
  const longWords = Math.floor(longStrings.size / 4);
  const constWords = Math.floor(stringConstants.size / 4);

  // StringConstants stores packed ranges first, then hash words. The hash
  // words would decode into bogus ranges, so never treat them as records.
  const hashWords = Number.isInteger(image.numberOfPlacedConstants) && image.numberOfPlacedConstants > 0
    ? image.numberOfPlacedConstants
    : 0;
  const packedConstWords = Math.max(0, Math.min(constWords, constWords - hashWords));

  // ImageStringWords: header references, placed constants, and listed strings.
  let stringWordCount = Number.isInteger(image.numberOfStringWords) ? image.numberOfStringWords : 0;
  if (stringWordCount <= 0) stringWordCount = stringWords;
  stringWordCount = Math.min(stringWordCount, stringWords);
  for (let i = 0; i < stringWordCount; i++) {
    const word = buf.readUInt32LE(stringsBase + i * 4);
    const number = word & 0xffffff;
    const is16Bit = (word & (1 << 24)) !== 0;
    const hasNoHeader = (word & (1 << 27)) !== 0;
    const hasText = (word & (1 << 28)) !== 0;
    const isCoded = (word & ((1 << 31) | (1 << 29))) === (1 << 31);
    const isPlaced = (word & ((1 << 31) | (1 << 29))) === ((1 << 31) | (1 << 29));
    if (isCoded) continue; // coded text: not a string record
    const bytesPerChar = is16Bit ? 2 : 1;

    if (isPlaced) {
      if (number >= packedConstWords) continue;
      const packed = buf.readUInt32LE(constBase + number * 4);
      add('placed', packed >>> 7, packed & 0x7f, bytesPerChar);
      continue;
    }
    if (!hasText) continue; // no text payload: not a string record
    if (!hasNoHeader) continue; // StringHeaders reference; collected above

    // Headerless listed string: LongStrings[number].
    if (number * 4 + 4 > longStrings.size) continue;
    const p = longBase + number * 4;
    const w0 = buf.readUInt32LE(p);
    if (w0 & 0xff) {
      add('listed', w0 >>> 8, w0 & 0xff, bytesPerChar);
    } else {
      if (number * 4 + 12 > longStrings.size) continue;
      add('listed', buf.readUInt32LE(p + 4), buf.readUInt32LE(p + 8), bytesPerChar);
    }
  }

  // Placed constants: the packed prefix of StringConstants.
  for (let i = 0; i < packedConstWords; i++) {
    const packed = buf.readUInt32LE(constBase + i * 4);
    add('placed', packed >>> 7, packed & 0x7f);
  }

  // LongStrings candidate stream. Walk it sequentially: each entry is either
  // one word (nonzero low byte) or three words (low byte zero), and the walk
  // advances by the entry width. Re-reading the words of a 3-word entry as new
  // candidates would manufacture bogus (offset, length) ranges.
  for (let i = 0; i < longWords;) {
    const p = longBase + i * 4;
    const w0 = buf.readUInt32LE(p);
    let offset;
    let length;
    let span;
    if (w0 & 0xff) {
      offset = w0 >>> 8;
      length = w0 & 0xff;
      span = 1;
    } else {
      if (i + 2 >= longWords) break;
      offset = buf.readUInt32LE(p + 4);
      length = buf.readUInt32LE(p + 8);
      span = 3;
    }
    if (offset > 0 && length > 0 && length <= MAX_LONGSTRING_CHARS && offset + length <= textLength) {
      add('longstring', offset, length);
    }
    i += span;
  }

  return records;
}

function findAllOccurrences(buf, needle, start, end) {
  const found = [];
  if (needle.length === 0 || start >= end) return found;
  let pos = start;
  while (pos + needle.length <= end) {
    const hit = buf.indexOf(needle, pos);
    if (hit === -1 || hit + needle.length > end) break;
    found.push(hit - start);
    pos = hit + 1;
  }
  return found;
}

function descriptorEncodings(patch) {
  const encoding = patch.encoding || 'utf8';
  if (!VALID_ENCODINGS.has(encoding)) {
    throw new Error(`AOT patch '${patch.id}' has unsupported encoding '${encoding}'`);
  }
  return encoding === 'auto' ? ['utf8', 'utf16le'] : [encoding];
}

/**
 * Apply AOT patches in place. Keeps the historical positional signature:
 * `(buf, strTabStart, strTabLength, options)`. With `options.image` the Text
 * span comes from the parsed image, blankRecord descriptors can resolve the
 * record that bounds their anchor, and every blanked range is validated.
 * Without it this is the original equal-length substring replacer.
 */
export function applyAotPatches(buf, strTabStart, strTabLength, options = {}) {
  const {
    patches = AOT_PATCHES,
    disabledFeatures = new Set(),
    dryRun = false,
    verify = false,
    tolerateStale = false,
    log = console.log,
    image = null,
  } = options;

  const textStart = image ? image.textStart : strTabStart;
  const textLength = image ? image.textLength : strTabLength;
  if (!Number.isSafeInteger(textStart) || textStart < 0 || !Number.isSafeInteger(textLength) || textLength <= 0) {
    throw new Error('applyAotPatches: invalid BUNAOT01 Text span');
  }
  if (textStart + textLength > buf.length) {
    throw new Error('applyAotPatches: BUNAOT01 Text span is out of bounds');
  }
  const textEnd = textStart + textLength;
  const records = image ? buildAotRecords(buf, image) : null;

  let applied = 0;
  let skipped = 0;
  let failed = 0;
  let tolerated = 0;
  const toleratedNames = [];
  const claimed = []; // applied [start,end) spans across descriptors

  const findCoveringRecord = (relStart, byteLength, bytesPerChar) => {
    let best = null;
    let bestSpan = Infinity;
    for (const record of records) {
      if (record.byteStart > relStart) continue;
      // A record can only contain the anchor when both are in the same
      // encoding. Word-derived records carry that bit; for header/LongStrings
      // candidates infer it so a Latin-1 record that merely ends at a UTF-16
      // string's start is not stretched over it.
      const known = recordBytesPerChar.get(record) || 0;
      if (known !== 0 && known !== bytesPerChar) continue;
      const recordBpc = known || bytesPerChar;
      const recordBytes = record.charLength * recordBpc;
      if (relStart + byteLength > record.byteStart + recordBytes) continue;
      if (!known) {
        const inferred = inferRecordBytesPerChar(buf, image, record);
        if (inferred !== 0 && inferred !== bytesPerChar) continue;
      }
      if (recordBytes < bestSpan || (recordBytes === bestSpan && best && record.byteStart < best.byteStart)) {
        best = record;
        bestSpan = recordBytes;
      }
    }
    return best;
  };

  const findClaimConflict = (spans) => {
    const sorted = [...spans].sort((a, b) => a.start - b.start);
    for (let i = 1; i < sorted.length; i++) {
      if (sorted[i].start < sorted[i - 1].end) {
        return { name: '(same patch)', start: sorted[i].start };
      }
    }
    for (const span of sorted) {
      const hit = claimed.find((c) => span.start < c.end && c.start < span.end);
      if (hit) return hit;
    }
    return null;
  };

  const claim = (spans, name) => {
    for (const span of spans) claimed.push({ start: span.start, end: span.end, name });
  };

  for (const patch of patches) {
    if (patch.feature && disabledFeatures.has(patch.feature)) {
      log(`  ⏭  ${patch.name} (disabled by feature '${patch.feature}')`);
      skipped++;
      continue;
    }

    const encodings = descriptorEncodings(patch);
    if (typeof patch.from !== 'string' || patch.from.length === 0) {
      log(`  ❌ ${patch.name} — descriptor has no 'from' anchor`);
      failed++;
      continue;
    }

    if (patch.blankRecord) {
      if (!image) {
        log(`  ❌ ${patch.name} — blank-record mode requires parsed BUNAOT01 image info`);
        failed++;
        continue;
      }

      let matchedEncoding = null;
      let occurrences = [];
      for (const enc of encodings) {
        const anchor = Buffer.from(patch.from, enc);
        const found = findAllOccurrences(buf, anchor, textStart, textEnd);
        if (found.length > 0) {
          matchedEncoding = enc;
          occurrences = found;
          break;
        }
      }

      if (occurrences.length === 0) {
        if (patch.optional) {
          log(`  ⏭  ${patch.name} (not present in this version)`);
          skipped++;
        } else if (tolerateStale) {
          log(`  ⚠️  ${patch.name} — string not found in BUNAOT01 table (tolerated)`);
          tolerated++;
          toleratedNames.push(patch.name);
        } else {
          log(`  ❌ ${patch.name} — string not found in BUNAOT01 table`);
          failed++;
        }
        continue;
      }

      const bytesPerChar = matchedEncoding === 'utf16le' ? 2 : 1;
      const anchor = Buffer.from(patch.from, matchedEncoding);
      const spans = [];
      let unresolved = null;
      for (const rel of occurrences) {
        const record = findCoveringRecord(rel, anchor.length, bytesPerChar);
        if (!record) {
          unresolved = `no string record covers anchor at Text+0x${rel.toString(16)} (no-string-record)`;
          break;
        }
        if (record.charLength > MAX_BLANK_RECORD_CHARS) {
          unresolved = `record at Text+0x${record.byteStart.toString(16)} has ${record.charLength} chars (over the ${MAX_BLANK_RECORD_CHARS}-char cap)`;
          break;
        }
        spans.push({
          start: textStart + record.byteStart,
          end: textStart + record.byteStart + record.charLength * bytesPerChar,
          charLength: record.charLength,
          kind: record.kind,
          byteStart: record.byteStart,
        });
      }
      if (unresolved) {
        // A missing or oversized record is an upstream-format change, not a
        // descriptor bug: an optional prompt may skip and --tolerate-stale may
        // tolerate it, but a required prompt still fails the install.
        if (patch.optional) {
          log(`  ⚠️  ${patch.name} — ${unresolved} (optional, skipped)`);
          skipped++;
        } else if (tolerateStale) {
          log(`  ⚠️  ${patch.name} — ${unresolved} (tolerated)`);
          tolerated++;
          toleratedNames.push(patch.name);
        } else {
          log(`  ❌ ${patch.name} — ${unresolved}`);
          failed++;
        }
        continue;
      }

      const unique = [];
      const seen = new Set();
      for (const span of spans) {
        const key = `${span.start}:${span.end}`;
        if (seen.has(key)) continue;
        seen.add(key);
        unique.push(span);
      }
      const conflict = findClaimConflict(unique);
      if (conflict) {
        log(`  ❌ ${patch.name} — blanking overlaps '${conflict.name}' at 0x${conflict.start.toString(16)} (refusing to apply)`);
        failed++;
        continue;
      }

      if (verify) {
        log(`  ⬚  ${patch.name} — ${unique.length} record(s), not yet blanked`);
        skipped++;
        continue;
      }

      if (!dryRun) {
        for (const span of unique) {
          if (bytesPerChar === 2) {
            for (let k = 0; k < span.charLength; k++) {
              buf[span.start + k * 2] = 0x20;
              buf[span.start + k * 2 + 1] = 0x00;
            }
          } else {
            buf.fill(0x20, span.start, span.end);
          }
        }
      }
      claim(unique, patch.name);
      const detail = unique.map((s) => `${s.kind} 0x${s.byteStart.toString(16)}/${s.charLength}`).join(', ');
      log(`  ✅ ${patch.name} (${unique.length} record${unique.length > 1 ? 's' : ''} blanked: ${detail})`);
      applied++;
      continue;
    }

    if (typeof patch.to !== 'string') {
      log(`  ❌ ${patch.name} — replace descriptor has no 'to' value`);
      failed++;
      continue;
    }

    let matchedEncoding = null;
    let matches = [];
    let fromBuf = null;
    for (const enc of encodings) {
      const candidate = Buffer.from(patch.from, enc);
      const found = findAllOccurrences(buf, candidate, textStart, textEnd);
      if (found.length > 0) {
        matchedEncoding = enc;
        matches = found;
        fromBuf = candidate;
        break;
      }
    }

    if (matches.length === 0) {
      let alreadyApplied = false;
      for (const enc of encodings) {
        const toBuf = Buffer.from(patch.to, enc);
        if (findAllOccurrences(buf, toBuf, textStart, textEnd).length > 0) {
          alreadyApplied = true;
          break;
        }
      }
      if (alreadyApplied) {
        log(`  ✅ ${patch.name} (already applied)`);
        applied++;
      } else if (patch.optional) {
        log(`  ⏭  ${patch.name} (not present in this version)`);
        skipped++;
      } else if (tolerateStale) {
        log(`  ⚠️  ${patch.name} — string not found in BUNAOT01 table (tolerated)`);
        tolerated++;
        toleratedNames.push(patch.name);
      } else {
        log(`  ❌ ${patch.name} — string not found in BUNAOT01 table`);
        failed++;
      }
      continue;
    }

    const spans = matches.map((rel) => ({
      start: textStart + rel,
      end: textStart + rel + fromBuf.length,
    }));
    const conflict = findClaimConflict(spans);
    if (conflict) {
      log(`  ❌ ${patch.name} — replacement overlaps '${conflict.name}' at 0x${conflict.start.toString(16)} (refusing to apply)`);
      failed++;
      continue;
    }

    if (verify) {
      log(`  ⬚  ${patch.name} — ${matches.length} match(es), not yet applied`);
      skipped++;
      continue;
    }

    if (!dryRun) {
      const toBuf = Buffer.from(patch.to, matchedEncoding);
      for (const rel of matches) {
        toBuf.copy(buf, textStart + rel);
      }
    }
    claim(spans, patch.name);
    log(`  ✅ ${patch.name} (${matches.length} replacement${matches.length > 1 ? 's' : ''})`);
    applied++;
  }

  return { applied, skipped, failed, tolerated, toleratedNames };
}

function sha256File(filePath) {
  return createHash('sha256').update(readFileSync(filePath)).digest('hex');
}

export function copyBinaryCow(src, dst) {
  try {
    copyFileSync(src, dst, constants.COPYFILE_FICLONE);
  } catch {
    copyFileSync(src, dst);
  }
}

export function signMachoBinary(targetPath) {
  const res = spawnSync('codesign', ['--force', '--sign', '-', targetPath], {
    encoding: 'utf8',
  });
  if (res.status !== 0) {
    throw new Error(`codesign failed for ${targetPath}: ${(res.stderr || res.error?.message || '').trim()}`);
  }
}

export function writePatchedBinary(buf, targetPath, format, platform = process.platform) {
  const tmp = `${targetPath}.${process.pid}.tmp`;
  writeFileSync(tmp, buf);
  if (platform !== 'win32') chmodSync(tmp, 0o755);
  try {
    renameSync(tmp, targetPath);
  } catch (err) {
    // On Windows a running process may temporarily prevent rename over target.
    try {
      copyFileSync(tmp, targetPath);
      rmSync(tmp, { force: true });
    } catch {
      rmSync(tmp, { force: true });
      throw err;
    }
  }
  if (format === 'Mach-O' && platform === 'darwin') {
    signMachoBinary(targetPath);
  }
}

export function runAotPatcher({
  dir,
  manifestPath,
  cleanSourcePath,
  dryRun = false,
  verify = false,
  revert = false,
  captureCleanSource = false,
  tolerateStale = false,
}) {
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  const sourcePath = join(dir, manifest.sourceBinary);
  const targetPath = join(dir, manifest.binary);
  const version = manifest.version || 'unknown';

  if (!existsSync(sourcePath)) {
    console.error(`Clean AOT source binary not found: ${sourcePath}. Reinstall Claude ${version} without --no-upgrade.`);
    process.exit(1);
  }

  if (captureCleanSource) {
    const size = statSync(sourcePath).size;
    const sha256 = sha256File(sourcePath);
    const snapshot = {
      format: 2,
      mode: 'aot',
      version,
      sourceBinary: manifest.sourceBinary,
      size,
      sha256,
    };
    const tmp = `${cleanSourcePath}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(snapshot, null, 2) + '\n');
    renameSync(tmp, cleanSourcePath);
    console.log(`Saved clean source: 1 AOT binary (v${version}, ${(size / 1024 / 1024).toFixed(1)} MB)`);
    process.exit(0);
  }

  if (revert) {
    copyBinaryCow(sourcePath, targetPath);
    if (process.platform !== 'win32') chmodSync(targetPath, 0o755);
    console.log(`Reverted AOT binary from clean backup (${manifest.binary})`);
    process.exit(0);
  }

  if (existsSync(cleanSourcePath) && !verify) {
    try {
      const snapshot = JSON.parse(readFileSync(cleanSourcePath, 'utf8'));
      const size = statSync(sourcePath).size;
      if (
        snapshot.format !== 2 ||
        snapshot.mode !== 'aot' ||
        snapshot.version !== version ||
        snapshot.sourceBinary !== manifest.sourceBinary ||
        snapshot.size !== size ||
        sha256File(sourcePath) !== snapshot.sha256
      ) {
        throw new Error('clean AOT binary hash or version does not match backup');
      }
      console.log(`Using clean source backup: 1 AOT binary (v${version})`);
    } catch (error) {
      console.error(`Invalid clean-source backup: ${error.message}. Reinstall Claude ${version} without --no-upgrade.`);
      process.exit(1);
    }
  }

  const readPath = verify && existsSync(targetPath) ? targetPath : sourcePath;
  const buf = Buffer.from(readFileSync(readPath));
  const { strTabStart, strTabLength, image } = locateAotStringTable(buf, manifest);

  console.log(`\n${'═'.repeat(55)}`);
  console.log('  ClawGod (AOT binary)');
  console.log(`  Target: ${manifest.binary} (v${version}) [BUNAOT01, ${manifest.format}]`);
  console.log(`  Mode: ${dryRun ? 'DRY RUN' : verify ? 'VERIFY' : 'APPLY'}${tolerateStale ? ' (stale tolerated)' : ''}`);
  console.log(`${'═'.repeat(55)}\n`);

  const disabledFeatures = readDisabledFeatures(dir);
  const result = applyAotPatches(buf, strTabStart, strTabLength, {
    disabledFeatures,
    dryRun,
    verify,
    tolerateStale,
    image,
  });

  console.log(`\n${'─'.repeat(55)}`);
  console.log(
    `  Result: ${result.applied} applied, ${result.skipped} skipped, ${result.failed} failed` +
    (result.tolerated > 0 ? `, ${result.tolerated} tolerated` : ''),
  );
  if (result.tolerated > 0) {
    console.log(`  Tolerated (skipped, upstream behavior kept): ${result.toleratedNames.join('; ')}`);
  }

  if (result.failed > 0) {
    console.error('Patching failed; AOT binary was not written.');
    process.exit(1);
  }

  if (!dryRun && !verify) {
    writePatchedBinary(buf, targetPath, manifest.format);
    console.log(`  📝 Written: ${manifest.binary} (${(buf.length / 1024 / 1024).toFixed(1)} MB)`);
  }

  console.log(`${'═'.repeat(55)}\n`);
  process.exit(0);
}
