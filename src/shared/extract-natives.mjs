#!/usr/bin/env node
/**
 * ClawGod Bun section extractor
 *
 * Parses the .bun / .bundata (PE/ELF) or __BUN,__bun / __BUN,__bun_data
 * (Mach-O) payload embedded in a Bun standalone executable, walks the module
 * graph, and extracts:
 *   - the entry-point module      → <out>/cli.original.js
 *   - every loader=napi module    → <out>/vendor/<name>/<arch>-<os>/<name>.node
 *
 * Everything else is dropped (e.g. auto-generated *.js napi shims aren't
 * needed because cli.js already inlines the require('/$bunfs/root/X.node')
 * calls that post-process.mjs rewrites to the vendor lookup).
 *
 * Adapted from /home/kaiju/code/python/parse-bun/main.js (which itself
 * implements the format documented in docs/bun-section-format.md). Lazy
 * Bun.file reads were replaced with readFileSync so the script runs under
 * the existing `node` invocation in install.sh / install.ps1.
 *
 * Usage:
 *   node extract-natives.mjs <binary-path> <output-dir>
 */

import { readFileSync, writeFileSync, mkdirSync, existsSync, copyFileSync, chmodSync, constants } from 'node:fs';
import { join, basename } from 'node:path';

// ─── Format constants ────────────────────────────────────────────────

const TRAILER               = Buffer.from('\n---- Bun! ----\n');
const BUN_SECTION_NAME      = '.bun';
const BUN_DATA_SECTION_NAME = '.bundata';
const OFFSET_STRUCT_SIZE  = 32;
const MODULE_RECORD_SIZE  = 52;
const BUNAOT_MAGIC        = Buffer.from('BUNAOT01', 'ascii');
const BUNAOT_MIN_HEADER   = 0xe0;
const BUNAOT_TOTAL_SIZE_OFF = 0x20;   // u64 imageSize (multiple of 16384)
const BUNAOT_FORMAT_OFF   = 0x48;     // u32 formatVersion (5 or 6)
const BUNAOT_SECTIONS_OFF = 0x70;     // ImageSection directory
const BUNAOT_SECTION_SIZE = 0x08;     // { u32 offset, u32 size } per entry
const BUNAOT_TEXT_SECTION = 13;       // ImageSection enum order: Text
const BUNAOT_IMAGE_ALIGN  = 16384;
const BUNAOT_SECTION_COUNTS = { 5: 27, 6: 28 };

// loader id → name (also retained for chunk and asset loading semantics)
const LOADERS = {
  0:'jsx', 1:'js', 2:'ts', 3:'tsx', 4:'css', 5:'file', 6:'json', 7:'jsonc',
  8:'toml', 9:'wasm', 10:'napi', 11:'base64', 12:'dataurl', 13:'text',
  14:'bunsh', 15:'sqlite', 16:'sqlite_embedded', 17:'html', 18:'yaml',
  19:'json5', 20:'md',
};

// ELF
const ELF_MAGIC_LE          = 0x464c457f; // "\x7fELF" LE u32
const ELF_EI_CLASS          = 0x04;
const ELF_EI_DATA           = 0x05;
const ELF_CLASS_64          = 0x02;
const ELF_DATA_LE           = 0x01;
const ELF_E_MACHINE         = 0x12;       // u16
const ELF_EHDR_SIZE         = 0x40;
const ELF64_E_SHOFF         = 0x28;
const ELF64_E_SHENTSIZE     = 0x3a;
const ELF64_E_SHNUM         = 0x3c;
const ELF64_E_SHSTRNDX      = 0x3e;
const ELF64_SH_NAME         = 0x00;
const ELF64_SH_OFFSET       = 0x18;
const ELF64_SH_SIZE         = 0x20;
const EM_X86_64             = 0x3e;
const EM_AARCH64            = 0xb7;

// Mach-O (thin LE 64-bit; fat / 32-bit / BE rejected with clear message)
const MH_MAGIC_64           = 0xfeedfacf;
const MH_CIGAM_64           = 0xcffaedfe;
const MH_MAGIC              = 0xfeedface;
const MH_CIGAM              = 0xcefaedfe;
const MACH_CPUTYPE_OFF      = 0x04;        // u32
const MACH_NCMDS_OFF        = 0x10;
const MACH_SIZEOFCMDS_OFF   = 0x14;
const MACH_HDR_SIZE_64      = 0x20;
const LC_SEGMENT_64         = 0x19;
const LC_CMDSIZE_OFF        = 0x04;
const LC_SEGNAME_OFF        = 0x08;
const LC_SEGNAME_LEN        = 0x10;
const SEG64_NSECTS_OFF      = 0x40;
const SEG64_SECTS_OFF       = 0x48;
const SECT64_ENTRY_SIZE     = 0x50;
const SECT64_SIZE_OFF       = 0x28;
const SECT64_OFFSET_OFF     = 0x30;
const CPU_TYPE_X86_64       = 0x01000007;
const CPU_TYPE_ARM64        = 0x0100000c;

// PE
const PE_OFFSET_PTR         = 0x3c;
const PE_MACHINE_OFF        = 0x04;       // relative to PE sig
const PE_NUM_SECTIONS_OFF   = 0x06;
const PE_OPT_HDR_SIZE_OFF   = 0x14;
const PE_COFF_HDR_SIZE      = 0x18;
const PE_OPT_MAGIC_OFF      = 0x18;
const PE_OPT_MAGIC_PE32P    = 0x20b;
const PE_SECTION_ENTRY_SIZE = 0x28;
const PE_SECT_RAW_SIZE_OFF  = 0x10;
const PE_SECT_RAW_OFF_OFF   = 0x14;
const PE_SECT_NAME_LEN      = 0x08;
const IMAGE_MACHINE_AMD64   = 0x8664;
const IMAGE_MACHINE_ARM64   = 0xaa64;

// ─── Helpers ─────────────────────────────────────────────────────────

function die(msg) { throw new Error(`error: ${msg}`); }

function readU64LE(buf, off, what) {
  const v = buf.readBigUInt64LE(off);
  if (v > BigInt(Number.MAX_SAFE_INTEGER)) die(`${what} exceeds JS safe integer: ${v}`);
  return Number(v);
}

function checkedSlice(buf, off, size, what) {
  if (off < 0 || size < 0 || off + size > buf.length) {
    die(`${what} out of bounds: offset=${off} size=${size} buf=${buf.length}`);
  }
  return buf.subarray(off, off + size);
}

function decodeName(buf) {
  return buf.toString('utf8').replace(/\u0000+$/u, '');
}

// ─── Section locators (per format) ───────────────────────────────────

// Validate a split-section Bun payload starting at `rawOffset`, where the
// leading u64 length prefix spans consecutive payload sections (e.g. Mach-O
// __BUN,__bun_data + __BUN_CODE,__bun_code + __BUN_DATA,__bun_data, or PE
// .bundata + .buncode + .bundata). Returns the total span (8 + payloadSize)
// when bounds and the Bun trailer match, or null to skip continuation sections
// such as PE's trailing .bundata whose leading u64 is 0.
function measureSplitPayload(buf, rawOffset) {
  if (rawOffset < 0 || rawOffset + 8 > buf.length) return null;
  const payloadSizeBig = buf.readBigUInt64LE(rawOffset);
  if (payloadSizeBig > BigInt(Number.MAX_SAFE_INTEGER)) return null;
  const payloadSize = Number(payloadSizeBig);
  if (payloadSize < OFFSET_STRUCT_SIZE + TRAILER.length) return null;
  const totalSize = 8 + payloadSize;
  if (rawOffset + totalSize > buf.length) return null;
  const end = rawOffset + totalSize;
  if (!buf.subarray(end - TRAILER.length, end).equals(TRAILER)) return null;
  return totalSize;
}

function resolveBunSection(buf, { format, os, arch, legacy, splitCandidates, missingMsg, duplicateSplitMsg }) {
  if (legacy) return { format, os, arch, rawOffset: legacy.rawOffset, rawSize: legacy.rawSize };
  let match = null;
  for (const cand of splitCandidates) {
    const totalSize = measureSplitPayload(buf, cand.rawOffset);
    if (totalSize === null) continue;
    if (match) die(duplicateSplitMsg);
    match = { format, os, arch, rawOffset: cand.rawOffset, rawSize: totalSize };
  }
  if (!match) die(missingMsg);
  return match;
}

function findSectionElf(buf) {
  if (buf.length < ELF_EHDR_SIZE) die('ELF too small');
  if (buf[ELF_EI_CLASS] !== ELF_CLASS_64) die('ELF: only 64-bit supported');
  if (buf[ELF_EI_DATA]  !== ELF_DATA_LE) die('ELF: only little-endian supported');

  const eMachine = buf.readUInt16LE(ELF_E_MACHINE);
  const arch = eMachine === EM_X86_64  ? 'x64'
             : eMachine === EM_AARCH64 ? 'arm64'
             : die(`ELF: unsupported e_machine 0x${eMachine.toString(16)}`);

  const shoff     = readU64LE(buf, ELF64_E_SHOFF, 'ELF e_shoff');
  const shentsize = buf.readUInt16LE(ELF64_E_SHENTSIZE);
  const shnum     = buf.readUInt16LE(ELF64_E_SHNUM);
  const shstrndx  = buf.readUInt16LE(ELF64_E_SHSTRNDX);
  if (shstrndx >= shnum) die('ELF e_shstrndx out of range');

  const shstrEntry  = buf.subarray(shoff + shstrndx * shentsize, shoff + (shstrndx + 1) * shentsize);
  const shstrOffset = readU64LE(shstrEntry, ELF64_SH_OFFSET, 'shstrtab offset');
  const shstrSize   = readU64LE(shstrEntry, ELF64_SH_SIZE,   'shstrtab size');
  const shstr       = checkedSlice(buf, shstrOffset, shstrSize, 'shstrtab');

  let legacy = null;
  const splitCandidates = [];
  for (let i = 0; i < shnum; i++) {
    const entry   = buf.subarray(shoff + i * shentsize, shoff + (i + 1) * shentsize);
    const nameIdx = entry.readUInt32LE(ELF64_SH_NAME);
    if (nameIdx >= shstr.length) continue;
    let nameEnd = nameIdx;
    while (nameEnd < shstr.length && shstr[nameEnd] !== 0) nameEnd++;
    const name = shstr.toString('ascii', nameIdx, nameEnd);
    if (name !== BUN_SECTION_NAME && name !== BUN_DATA_SECTION_NAME) continue;
    const rawOffset = readU64LE(entry, ELF64_SH_OFFSET, `${name} sh_offset`);
    const rawSize   = readU64LE(entry, ELF64_SH_SIZE,   `${name} sh_size`);
    if (rawOffset + rawSize > buf.length) die(`${name} out of file bounds`);
    if (name === BUN_SECTION_NAME) {
      if (legacy) die('ELF has multiple .bun sections');
      legacy = { rawOffset, rawSize };
    } else {
      splitCandidates.push({ rawOffset, rawSize });
    }
  }
  return resolveBunSection(buf, {
    format: 'ELF',
    os: 'linux',
    arch,
    legacy,
    splitCandidates,
    missingMsg: 'ELF has no .bun or valid .bundata section',
    duplicateSplitMsg: 'ELF has multiple .bundata payload sections',
  });
}

function findSectionMacho(buf) {
  if (buf.length < MACH_HDR_SIZE_64) die('Mach-O too small');
  const cputype = buf.readUInt32LE(MACH_CPUTYPE_OFF);
  const arch = cputype === CPU_TYPE_X86_64 ? 'x64'
             : cputype === CPU_TYPE_ARM64  ? 'arm64'
             : die(`Mach-O: unsupported cputype 0x${cputype.toString(16)}`);

  const ncmds      = buf.readUInt32LE(MACH_NCMDS_OFF);
  const sizeofcmds = buf.readUInt32LE(MACH_SIZEOFCMDS_OFF);
  if (sizeofcmds === 0 || MACH_HDR_SIZE_64 + sizeofcmds > buf.length) die('Mach-O sizeofcmds invalid');
  const cmds = buf.subarray(MACH_HDR_SIZE_64, MACH_HDR_SIZE_64 + sizeofcmds);

  let legacy = null;
  const splitCandidates = [];
  let off = 0;
  for (let i = 0; i < ncmds; i++) {
    if (off + 8 > sizeofcmds) die(`Mach-O LC ${i} truncated`);
    const cmd     = cmds.readUInt32LE(off);
    const cmdsize = cmds.readUInt32LE(off + LC_CMDSIZE_OFF);
    if (cmdsize < 8 || off + cmdsize > sizeofcmds) die(`Mach-O LC ${i} cmdsize invalid: ${cmdsize}`);
    if (cmd === LC_SEGMENT_64) {
      const segname = cmds.toString('ascii', off + LC_SEGNAME_OFF, off + LC_SEGNAME_OFF + LC_SEGNAME_LEN).replace(/\0+$/, '');
      if (segname === '__BUN') {
        const nsects = cmds.readUInt32LE(off + SEG64_NSECTS_OFF);
        if (SEG64_SECTS_OFF + nsects * SECT64_ENTRY_SIZE > cmdsize) die(`Mach-O LC_SEGMENT_64(__BUN) sections exceed cmdsize`);
        for (let j = 0; j < nsects; j++) {
          const s = off + SEG64_SECTS_OFF + j * SECT64_ENTRY_SIZE;
          const sectname = cmds.toString('ascii', s, s + LC_SEGNAME_LEN).replace(/\0+$/, '');
          if (sectname !== '__bun' && sectname !== '__bun_data') continue;
          const rawSize   = readU64LE(cmds, s + SECT64_SIZE_OFF, `${sectname} size`);
          const rawOffset = cmds.readUInt32LE(s + SECT64_OFFSET_OFF);
          if (rawOffset + rawSize > buf.length) die(`${sectname} out of file bounds`);
          if (sectname === '__bun') {
            if (legacy) die('Mach-O has multiple __BUN,__bun sections');
            legacy = { rawOffset, rawSize };
          } else {
            splitCandidates.push({ rawOffset, rawSize });
          }
        }
      }
    }
    off += cmdsize;
  }
  return resolveBunSection(buf, {
    format: 'Mach-O',
    os: 'darwin',
    arch,
    legacy,
    splitCandidates,
    missingMsg: 'Mach-O has no __BUN,__bun or valid __BUN,__bun_data section',
    duplicateSplitMsg: 'Mach-O has multiple __BUN,__bun_data payload sections',
  });
}

function findSectionPe(buf) {
  if (buf.length < 0x40) die('PE too small');
  if (buf.toString('ascii', 0, 2) !== 'MZ') die('PE missing MZ header');
  const peOff = buf.readUInt32LE(PE_OFFSET_PTR);
  if (buf.toString('ascii', peOff, peOff + 4) !== 'PE\0\0') die('PE missing PE signature');

  const machine = buf.readUInt16LE(peOff + PE_MACHINE_OFF);
  const arch = machine === IMAGE_MACHINE_AMD64 ? 'x64'
             : machine === IMAGE_MACHINE_ARM64 ? 'arm64'
             : die(`PE: unsupported machine 0x${machine.toString(16)}`);

  const optMagic = buf.readUInt16LE(peOff + PE_OPT_MAGIC_OFF);
  if (optMagic !== PE_OPT_MAGIC_PE32P) die(`PE: only 64-bit (PE32+) supported, got 0x${optMagic.toString(16)}`);

  const numSect    = buf.readUInt16LE(peOff + PE_NUM_SECTIONS_OFF);
  const optHdrSize = buf.readUInt16LE(peOff + PE_OPT_HDR_SIZE_OFF);
  const sectTable  = peOff + PE_COFF_HDR_SIZE + optHdrSize;

  let legacy = null;
  const splitCandidates = [];
  for (let i = 0; i < numSect; i++) {
    const entry  = sectTable + i * PE_SECTION_ENTRY_SIZE;
    const rawNm  = buf.subarray(entry, entry + PE_SECT_NAME_LEN);
    const nul    = rawNm.indexOf(0);
    const name   = rawNm.subarray(0, nul === -1 ? rawNm.length : nul).toString('ascii');
    if (name !== BUN_SECTION_NAME && name !== BUN_DATA_SECTION_NAME) continue;
    const rawSize   = buf.readUInt32LE(entry + PE_SECT_RAW_SIZE_OFF);
    const rawOffset = buf.readUInt32LE(entry + PE_SECT_RAW_OFF_OFF);
    if (rawOffset + rawSize > buf.length) die(`${name} out of file bounds`);
    if (name === BUN_SECTION_NAME) {
      if (legacy) die('PE has multiple .bun sections');
      legacy = { rawOffset, rawSize };
    } else {
      splitCandidates.push({ rawOffset, rawSize });
    }
  }
  return resolveBunSection(buf, {
    format: 'PE',
    os: 'win32',
    arch,
    legacy,
    splitCandidates,
    missingMsg: 'PE has no .bun or valid .bundata section',
    duplicateSplitMsg: 'PE has multiple .bundata payload sections',
  });
}

function findBunSection(buf) {
  if (buf.length < 4) die('file too small');
  const magic = buf.readUInt32LE(0);
  if (magic === ELF_MAGIC_LE)                       return findSectionElf(buf);
  if (magic === MH_MAGIC_64)                        return findSectionMacho(buf);
  if (magic === MH_CIGAM_64 || magic === MH_CIGAM)  die('Mach-O: only little-endian supported');
  if (magic === MH_MAGIC)                           die('Mach-O: only 64-bit supported');
  return findSectionPe(buf);
}

// ─── Payload + module records ────────────────────────────────────────

function parsePayload(sectionData) {
  if (sectionData.length < 8) die('.bun too small for length prefix');
  const payloadSize = readU64LE(sectionData, 0, '.bun payload length');
  if (payloadSize + 8 > sectionData.length) die('.bun payload exceeds raw section');
  const payload = sectionData.subarray(8, 8 + payloadSize);
  if (payload.length < OFFSET_STRUCT_SIZE + TRAILER.length) die('.bun payload too small');
  if (!payload.subarray(payload.length - TRAILER.length).equals(TRAILER)) die('.bun trailer mismatch');
  return payload;
}

function parseOffsets(payload) {
  const start = payload.length - TRAILER.length - OFFSET_STRUCT_SIZE;
  return {
    modules_offset: payload.readUInt32LE(start + 8),
    modules_size:   payload.readUInt32LE(start + 12),
    entry_point_id: payload.readUInt32LE(start + 16),
  };
}

function parseModules(payload, offsets) {
  if (offsets.modules_size % MODULE_RECORD_SIZE !== 0) {
    die(`modules table size not a multiple of ${MODULE_RECORD_SIZE}: ${offsets.modules_size}`);
  }
  const count = offsets.modules_size / MODULE_RECORD_SIZE;
  if (offsets.entry_point_id >= count) die(`entry_point_id ${offsets.entry_point_id} >= ${count}`);
  const table = checkedSlice(payload, offsets.modules_offset, offsets.modules_size, 'modules table');
  const out = [];
  for (let i = 0; i < count; i++) {
    const rec        = table.subarray(i * MODULE_RECORD_SIZE, (i + 1) * MODULE_RECORD_SIZE);
    const nameOff    = rec.readUInt32LE(0);
    const nameSize   = rec.readUInt32LE(4);
    const contentOff = rec.readUInt32LE(8);
    const contentSize= rec.readUInt32LE(12);
    const loaderId   = rec.readUInt8(49);
    const name = decodeName(checkedSlice(payload, nameOff, nameSize, `module[${i}].name`));
    const content = checkedSlice(payload, contentOff, contentSize, `module[${i}].content`);
    out.push({
      index: i,
      entry: i === offsets.entry_point_id,
      name,
      content,
      loader: LOADERS[loaderId] ?? `unknown(${loaderId})`,
    });
  }
  return out;
}

// Parse the BUNAOT01 header at `aotOffset` inside `payload`. Layout (LE):
//   0x00  magic 'BUNAOT01'
//   0x20  u64 imageSize (multiple of 16384, bounds the whole image)
//   0x48  u32 formatVersion (5 or 6)
//   0x70  ImageSection sections[N], N=27 for v5 / 28 for v6,
//         each { u32 offset, u32 size } relative to the image start
// The section enum order is stable across formats; index 13 is Text, i.e. the
// string table the patcher edits. Returns null on any malformed field.
//
// Self-contained on purpose: install.sh runs this script before
// aot-patches.mjs exists, so importing the shared parser would fail there.
function parseAotImageHeader(payload, aotOffset) {
  if (aotOffset < 0 || aotOffset + BUNAOT_MIN_HEADER > payload.length) return null;
  if (!payload.subarray(aotOffset, aotOffset + BUNAOT_MAGIC.length).equals(BUNAOT_MAGIC)) return null;

  const imageSizeBig = payload.readBigUInt64LE(aotOffset + BUNAOT_TOTAL_SIZE_OFF);
  if (imageSizeBig > BigInt(Number.MAX_SAFE_INTEGER)) return null;
  const aotSize = Number(imageSizeBig);
  if (aotSize < BUNAOT_MIN_HEADER || aotSize % BUNAOT_IMAGE_ALIGN !== 0) return null;
  if (aotOffset + aotSize > payload.length) return null;

  const formatVersion = payload.readUInt32LE(aotOffset + BUNAOT_FORMAT_OFF);
  const sectionCount = BUNAOT_SECTION_COUNTS[formatVersion];
  if (sectionCount === undefined) return null;

  const sectionsEnd = BUNAOT_SECTIONS_OFF + sectionCount * BUNAOT_SECTION_SIZE;
  if (sectionsEnd > aotSize) return null;

  const sections = [];
  for (let i = 0; i < sectionCount; i++) {
    const entry = aotOffset + BUNAOT_SECTIONS_OFF + i * BUNAOT_SECTION_SIZE;
    const offset = payload.readUInt32LE(entry);
    const size = payload.readUInt32LE(entry + 4);
    if (offset > aotSize || size > aotSize || offset + size > aotSize) return null;
    sections.push({ offset, size });
  }

  const text = sections[BUNAOT_TEXT_SECTION];
  if (!text || text.size === 0) return null;
  return { aotSize, formatVersion, strTabOffset: text.offset, strTabLength: text.size };
}

function findAotImage(payload) {
  const searchLimit = Math.min(payload.length, 1024 * 1024);
  const aotOffset = payload.subarray(0, searchLimit).indexOf(BUNAOT_MAGIC);
  if (aotOffset === -1) return null;
  const info = parseAotImageHeader(payload, aotOffset);
  if (!info) return null;
  return { aotOffset, ...info };
}

function copyBinaryCow(src, dst) {
  try {
    copyFileSync(src, dst, constants.COPYFILE_FICLONE);
  } catch {
    copyFileSync(src, dst);
  }
}

// ─── Output dispatch ─────────────────────────────────────────────────

function napiBasename(name) {
  // Bun records may use either '/' (POSIX builds) or '\\' (PE) as separator;
  // always normalize so basename grabs the right tail.
  const flat = name.replaceAll('\\', '/');
  const tail = flat.split('/').pop() ?? '';
  return tail.replace(/\.node$/i, '');
}

// ─── Main ────────────────────────────────────────────────────────────

function main() {
  const [,, binaryPath, outputDir] = process.argv;
  if (!binaryPath || !outputDir) {
    console.error('Usage: extract-natives.mjs <binary-path> <output-dir>');
    process.exit(1);
  }
  if (!existsSync(binaryPath)) {
    console.error(`Binary not found: ${binaryPath}`);
    process.exit(1);
  }

  const buf = readFileSync(binaryPath);
  console.log(`Size:    ${(buf.length / 1024 / 1024).toFixed(1)} MB`);

  const section = findBunSection(buf);
  console.log(`Format:  ${section.format} (${section.arch}-${section.os})`);

  const sectionData = checkedSlice(buf, section.rawOffset, section.rawSize, '.bun section');
  const payload     = parsePayload(sectionData);
  const offsets     = parseOffsets(payload);
  const modules     = parseModules(payload, offsets);
  console.log(`Modules: ${modules.length} (entry id=${offsets.entry_point_id})`);

  mkdirSync(outputDir, { recursive: true });

  const entryMod = modules.find((m) => m.entry);
  const aotInfo = findAotImage(payload);
  if (entryMod && entryMod.content.length === 0) {
    if (!aotInfo) {
      die(`entry-point module '${entryMod.name}' is empty and no BUNAOT01 image was found`);
    }
    const strTab = payload.subarray(
      aotInfo.aotOffset + aotInfo.strTabOffset,
      aotInfo.aotOffset + aotInfo.strTabOffset + aotInfo.strTabLength,
    );
    const versionMatch = strTab.toString('latin1').match(/(\d+\.\d+\.\d+)\s*\(Claude Code\)/);
    const version = versionMatch ? versionMatch[1] : 'unknown';
    const isWin = section.os === 'win32';
    const sourceBinary = isWin ? 'claude.aot.orig.exe' : 'claude.aot.orig';
    const targetBinary = isWin ? 'claude.aot.exe' : 'claude.aot';
    const sourceOut = join(outputDir, sourceBinary);
    copyBinaryCow(binaryPath, sourceOut);
    if (!isWin) chmodSync(sourceOut, 0o755);

    const manifest = {
      mode: 'aot',
      format: section.format,
      os: section.os,
      arch: section.arch,
      version,
      formatVersion: aotInfo.formatVersion,
      binary: targetBinary,
      sourceBinary,
      sectionOffset: section.rawOffset,
      sectionSize: section.rawSize,
      payloadOffset: section.rawOffset + 8,
      aotOffset: aotInfo.aotOffset,
      aotSize: aotInfo.aotSize,
      strTabOffset: aotInfo.strTabOffset,
      strTabLength: aotInfo.strTabLength,
    };
    writeFileSync(join(outputDir, 'aot-manifest.json'), JSON.stringify(manifest, null, 2) + '\n');
    console.log(`Mode:    BUNAOT01 (native AOT binary, v${version})`);
    console.log(`  aot.bin  ${(buf.length / 1024 / 1024).toFixed(1)} MB → ${sourceOut}`);
    console.log('Extracted: 1 AOT binary + aot-manifest.json');
    return;
  }

  const entryText = entryMod ? entryMod.content.toString('utf8') : '';
  // v2.1.245+ splits the app into an ESM chunk graph: the entry is a small
  // ~20KB ESM module static-importing sibling chunk modules + a handful of
  // boot modules, with lazy import() of chunk-*.js. The ~1400 remaining js
  // records and ~170 text/file assets must all be kept on disk as flat
  // siblings, or the entry throws "Cannot find module".
  // Bun mounts the app bundle at "/$bunfs/root" on POSIX builds and at
  // "B:/~BUN/root" on single-drive Windows builds (both are virtual
  // in-bundle roots, differ only by the drive-letter prefix).
  const BUN_MOUNT_RE = /^(?:\/\$bunfs\/root|[A-Za-z]:\/~BUN\/root)\//;
  const bunSub = (name) => {
    const n = name.replaceAll('\\', '/');
    const mm = n.match(BUN_MOUNT_RE);
    return mm ? n.slice(mm[0].length) : null;
  };
  const isChunked = !!entryMod &&
    !entryText.includes('(function(exports, require, module') &&
    (entryText.includes('import{') || BUN_MOUNT_RE.test(entryText));

  // When chunked, also extract every non-napi module to a flat dir so the
  // ESM graph resolves. We flatten <mount>/sub/path → sub__path and keep
  // napi under vendor/. We postpone path rewriting to post-process.mjs
  // (which knows the final install dir).
  const platDir = `${section.arch}-${section.os}`;
  const graphDir = join(outputDir, 'bunfs');

  let cliCount = 0, napiCount = 0, dropped = 0;
  const napiNames = new Set();
  for (const m of modules) {
    if (m.entry) {
      const out = join(outputDir, 'cli.original.js');
      writeFileSync(out, m.content);
      console.log(`  cli.js   ${(m.content.length / 1024 / 1024).toFixed(2)} MB → ${out} (${m.name})`);
      cliCount++;
    } else if (m.loader === 'napi') {
      const base = napiBasename(m.name);
      if (!base) { console.warn(`  skip napi ${m.name}: empty basename`); dropped++; continue; }
      const dir = join(outputDir, 'vendor', base, platDir);
      mkdirSync(dir, { recursive: true });
      const out = join(dir, `${base}.node`);
      writeFileSync(out, m.content);
      console.log(`  napi     ${(m.content.length / 1024).toFixed(0).padStart(5)} KB → ${out}`);
      napiCount++;
      napiNames.add(m.name.replaceAll('\\', '/'));
    } else if (isChunked && bunSub(m.name)) {
      // js chunk / text asset / file asset: write to flat graph dir so Bun
      // can resolve the rewritten /$bunfs/root/ (POSIX) or B:/~BUN/root/
      // (Windows single-drive) specifiers.
      const sub = bunSub(m.name);
      if (!sub) { dropped++; continue; }
      const flat = sub.replace(/\//g, '__');
      mkdirSync(graphDir, { recursive: true });
      writeFileSync(join(graphDir, flat), m.content);
      console.log(`  chunk    ${(m.content.length / 1024).toFixed(0).padStart(6)} KB → bunfs/${flat}`);
      dropped++;  // count as dropped-from-entry (informational)
    } else {
      dropped++;
    }
  }
  console.log(`Extracted: ${cliCount} cli.js + ${napiCount} napi + ${isChunked ? 'chunk-graph' : 'dropped'} (${dropped} other)`);
  console.log(`  bunfs graph: ${isChunked ? 'yes (' + platDir + ')' : 'no (legacy single-bundle)'}`);
  if (cliCount !== 1) {
    console.error(`error: expected exactly 1 entry-point, got ${cliCount}`);
    process.exit(2);
  }
  if (isChunked) {
    // Write a path-map JSON so post-process.mjs can rewrite every
    // /$bunfs/root/X or B:/~BUN/root/X string literal to the on-disk
    // absolute path.
    const pathMap = {};
    for (const m of modules) {
      const normName = m.name.replaceAll('\\', '/');
      if (!BUN_MOUNT_RE.test(normName)) continue;
      const sub = normName.replace(BUN_MOUNT_RE, '');
      if (!sub) continue;
      if (m.entry) {
        pathMap[normName] = { path: 'cli.original.cjs', loader: m.loader };
      } else if (m.loader === 'napi') {
        const base = napiBasename(m.name);
        pathMap[normName] = { path: `vendor/${base}/${platDir}/${base}.node`, loader: m.loader };
      } else {
        pathMap[normName] = { path: `bunfs/${sub.replace(/\//g, '__')}`, loader: m.loader };
      }
    }
    writeFileSync(join(outputDir, 'pathmap.json'), JSON.stringify(pathMap, null, 0) + '\n');
    console.log(`Graph chunks: ${modules.filter((m) => m.loader === 'js').length} js + napi in vendor/`);
  }
}

main();
