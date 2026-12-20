import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

const EXTRACTOR = fileURLToPath(new URL('./extract-natives.mjs', import.meta.url));
const INSTALL_SH_TEMPLATE = fileURLToPath(new URL('../templates/install.sh', import.meta.url));
const TRAILER = Buffer.from('\n---- Bun! ----\n');

function runExtractor(binaryPath, outDir) {
  return spawnSync(process.execPath, [EXTRACTOR, binaryPath, outDir], {
    encoding: 'utf8',
    timeout: 15000,
  });
}

// Build a minimal Bun payload with one entry module (optionally empty + BUNAOT01).
function buildBunPayload({ entryName, entryContent, aotVersion = null }) {
  const parts = [];
  let offset = 0;

  if (aotVersion) {
    // Minimal valid BUNAOT01 format 6 image (16 KiB aligned) before module data.
    const aot = Buffer.alloc(16384);
    Buffer.from('BUNAOT01', 'ascii').copy(aot, 0);
    aot.writeBigUInt64LE(16384n, 0x20);
    aot.writeUInt32LE(6, 0x48);
    const strText = Buffer.from(`banner ${aotVersion} (Claude Code)\0`, 'utf8');
    const textOff = 0x400;
    strText.copy(aot, textOff);
    // ImageSection[13] = Text at 0x70 + 13 * 8
    aot.writeUInt32LE(textOff, 0x70 + 13 * 8);
    aot.writeUInt32LE(strText.length, 0x70 + 13 * 8 + 4);
    parts.push(aot);
    offset += aot.length;
  }

  const nameBytes = Buffer.from(entryName + '\0', 'utf8');
  const contentBytes = Buffer.from(entryContent, 'utf8');
  const record = Buffer.alloc(52);
  record.writeUInt32LE(offset, 0);
  record.writeUInt32LE(nameBytes.length, 4);
  record.writeUInt32LE(offset + nameBytes.length, 8);
  record.writeUInt32LE(contentBytes.length, 12);
  record.writeUInt8(1, 49); // js

  parts.push(nameBytes, contentBytes);
  offset += nameBytes.length + contentBytes.length;

  const offsets = Buffer.alloc(32);
  offsets.writeUInt32LE(offset, 8);
  offsets.writeUInt32LE(record.length, 12);
  offsets.writeUInt32LE(0, 16);

  return Buffer.concat([...parts, record, offsets, TRAILER]);
}

function wrapLengthPrefixed(payload) {
  const len = Buffer.alloc(8);
  len.writeBigUInt64LE(BigInt(payload.length), 0);
  return Buffer.concat([len, payload]);
}

// Build a synthetic 64-bit Mach-O binary from [{ seg, sect, data }].
function buildMacho(sections, cputype = 0x0100000c) {
  const cmdSize = 0x48 + 0x50; // LC_SEGMENT_64 with 1 section each
  const headerSize = 0x20;
  const sizeofcmds = sections.length * cmdSize;
  const dataStart = (headerSize + sizeofcmds + 0xff) & ~0xff;

  const bufHeader = Buffer.alloc(dataStart);
  bufHeader.writeUInt32LE(0xfeedfacf, 0x00); // MH_MAGIC_64
  bufHeader.writeUInt32LE(cputype, 0x04);
  bufHeader.writeUInt32LE(sections.length, 0x10);
  bufHeader.writeUInt32LE(sizeofcmds, 0x14);

  let fileOff = dataStart;
  let cmdOff = headerSize;
  const chunks = [bufHeader];
  for (const s of sections) {
    bufHeader.writeUInt32LE(0x19, cmdOff); // LC_SEGMENT_64
    bufHeader.writeUInt32LE(cmdSize, cmdOff + 4);
    bufHeader.write(s.seg, cmdOff + 8, 16, 'ascii');
    bufHeader.writeBigUInt64LE(BigInt(fileOff), cmdOff + 0x28);
    bufHeader.writeBigUInt64LE(BigInt(s.data.length), cmdOff + 0x30);
    bufHeader.writeUInt32LE(1, cmdOff + 0x40); // nsects

    const sectOff = cmdOff + 0x48;
    bufHeader.write(s.sect, sectOff, 16, 'ascii');
    bufHeader.write(s.seg, sectOff + 16, 16, 'ascii');
    bufHeader.writeBigUInt64LE(BigInt(s.data.length), sectOff + 0x28);
    bufHeader.writeUInt32LE(fileOff, sectOff + 0x30);

    chunks.push(s.data);
    fileOff += s.data.length;
    cmdOff += cmdSize;
  }
  return Buffer.concat(chunks);
}

// Build a synthetic 64-bit PE32+ binary from [{ name, data }].
function buildPe(sections, machine = 0x8664) {
  const peOff = 0x40;
  const optHdrSize = 2; // minimal optMagic only
  const sectTable = peOff + 0x18 + optHdrSize;
  const dataStart = (sectTable + sections.length * 0x28 + 0x1ff) & ~0x1ff;

  const header = Buffer.alloc(dataStart);
  header.write('MZ', 0);
  header.writeUInt32LE(peOff, 0x3c);
  header.write('PE\0\0', peOff);
  header.writeUInt16LE(machine, peOff + 0x04);
  header.writeUInt16LE(sections.length, peOff + 0x06);
  header.writeUInt16LE(optHdrSize, peOff + 0x14);
  header.writeUInt16LE(0x20b, peOff + 0x18); // PE32+

  let fileOff = dataStart;
  const chunks = [header];
  sections.forEach((s, idx) => {
    const e = sectTable + idx * 0x28;
    header.write(s.name, e, 8, 'ascii');
    header.writeUInt32LE(s.data.length, e + 0x10);
    header.writeUInt32LE(fileOff, e + 0x14);
    chunks.push(s.data);
    fileOff += s.data.length;
  });
  return Buffer.concat(chunks);
}

// Build a synthetic 64-bit little-endian ELF binary from [{ name, data }].
function buildElf(sections, eMachine = 0x3e) {
  const ehdrSize = 0x40;
  const shEntSize = 0x40;

  const strParts = [Buffer.from('\0')];
  const nameOffsets = [];
  let strOff = 1;
  for (const name of [...sections.map((s) => s.name), '.shstrtab']) {
    nameOffsets.push(strOff);
    const b = Buffer.from(name + '\0', 'ascii');
    strParts.push(b);
    strOff += b.length;
  }
  const shstrtab = Buffer.concat(strParts);
  const allSects = [...sections, { name: '.shstrtab', data: shstrtab }];

  let dataOff = ehdrSize;
  const meta = allSects.map((s, idx) => {
    const start = dataOff;
    dataOff += s.data.length;
    return { nameOff: nameOffsets[idx], offset: start, size: s.data.length };
  });
  const shoff = dataOff;
  const shnum = allSects.length + 1; // include SHT_NULL
  const shstrndx = allSects.length;

  const ehdr = Buffer.alloc(ehdrSize);
  ehdr.writeUInt32LE(0x464c457f, 0x00);
  ehdr[0x04] = 2; // 64-bit
  ehdr[0x05] = 1; // LE
  ehdr.writeUInt16LE(eMachine, 0x12);
  ehdr.writeBigUInt64LE(BigInt(shoff), 0x28);
  ehdr.writeUInt16LE(shEntSize, 0x3a);
  ehdr.writeUInt16LE(shnum, 0x3c);
  ehdr.writeUInt16LE(shstrndx, 0x3e);

  const shTable = Buffer.alloc(shnum * shEntSize);
  meta.forEach((m, idx) => {
    const e = (idx + 1) * shEntSize;
    shTable.writeUInt32LE(m.nameOff, e + 0x00);
    shTable.writeBigUInt64LE(BigInt(m.offset), e + 0x18);
    shTable.writeBigUInt64LE(BigInt(m.size), e + 0x20);
  });

  return Buffer.concat([ehdr, ...allSects.map((s) => s.data), shTable]);
}

const root = mkdtempSync(join(tmpdir(), 'clawgod-extract-test-'));

try {
  // 1. Mach-O legacy __BUN,__bun
  {
    const payload = buildBunPayload({ entryName: '/$bunfs/root/cli', entryContent: 'console.log("legacy-macho");' });
    const bin = join(root, 'macho-legacy');
    const out = join(root, 'out-macho-legacy');
    writeFileSync(bin, buildMacho([{ seg: '__BUN', sect: '__bun', data: wrapLengthPrefixed(payload) }]));
    const res = runExtractor(bin, out);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    assert.equal(readFileSync(join(out, 'cli.original.js'), 'utf8'), 'console.log("legacy-macho");');
  }

  // 2. Mach-O 2.1.347+ split (__BUN,__bun_data + __BUN_CODE,__bun_code + __BUN_DATA,__bun_data) in AOT mode
  {
    const payload = buildBunPayload({ entryName: '/$bunfs/root/cli', entryContent: '', aotVersion: '2.1.353' });
    const blob = wrapLengthPrefixed(payload);
    const p1 = Math.floor(blob.length / 3);
    const p2 = Math.floor((blob.length * 2) / 3);
    const bin = join(root, 'macho-split-aot');
    const out = join(root, 'out-macho-split-aot');
    writeFileSync(bin, buildMacho([
      { seg: '__BUN',      sect: '__bun_data', data: blob.subarray(0, p1) },
      { seg: '__BUN_CODE', sect: '__bun_code', data: blob.subarray(p1, p2) },
      { seg: '__BUN_DATA', sect: '__bun_data', data: blob.subarray(p2) },
    ]));
    const res = runExtractor(bin, out);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const manifest = JSON.parse(readFileSync(join(out, 'aot-manifest.json'), 'utf8'));
    assert.equal(manifest.mode, 'aot');
    assert.equal(manifest.format, 'Mach-O');
    assert.equal(manifest.version, '2.1.353');
    assert.equal(manifest.sectionSize, blob.length);
  }

  // 3. PE legacy .bun
  {
    const payload = buildBunPayload({ entryName: 'B:/~BUN/root/cli', entryContent: 'console.log("legacy-pe");' });
    const bin = join(root, 'pe-legacy.exe');
    const out = join(root, 'out-pe-legacy');
    writeFileSync(bin, buildPe([{ name: '.bun', data: wrapLengthPrefixed(payload) }]));
    const res = runExtractor(bin, out);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    assert.equal(readFileSync(join(out, 'cli.original.js'), 'utf8'), 'console.log("legacy-pe");');
  }

  // 4. PE 2.1.347+ split (.bundata + .buncode + trailing .bundata with 0 u64 + padding + decoy .bunaot/.bunblt)
  {
    const payload = buildBunPayload({ entryName: 'B:/~BUN/root/cli', entryContent: '', aotVersion: '2.1.353' });
    const blob = wrapLengthPrefixed(payload);
    const p1 = Math.floor(blob.length / 3);
    const p2 = Math.floor((blob.length * 2) / 3);
    // Ensure trailing .bundata starts with 8 zero bytes just like real 2.1.347+ binaries,
    // plus file-alignment padding at the end.
    const pad = Buffer.alloc(43, 0);
    const tail = Buffer.concat([blob.subarray(p2), pad]);
    const bin = join(root, 'pe-split-aot.exe');
    const out = join(root, 'out-pe-split-aot');
    writeFileSync(bin, buildPe([
      { name: '.bunaot',  data: Buffer.alloc(512, 0x41) },
      { name: '.bunblt',  data: Buffer.alloc(512, 0x42) },
      { name: '.bundata', data: blob.subarray(0, p1) },
      { name: '.buncode', data: blob.subarray(p1, p2) },
      { name: '.bundata', data: tail },
    ]));
    const res = runExtractor(bin, out);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const manifest = JSON.parse(readFileSync(join(out, 'aot-manifest.json'), 'utf8'));
    assert.equal(manifest.mode, 'aot');
    assert.equal(manifest.format, 'PE');
    assert.equal(manifest.version, '2.1.353');
    assert.equal(manifest.sectionSize, blob.length);
  }

  // 5. ELF legacy .bun and split .bundata
  {
    const payload = buildBunPayload({ entryName: '/$bunfs/root/cli', entryContent: 'console.log("elf-split");' });
    const blob = wrapLengthPrefixed(payload);
    const p1 = Math.floor(blob.length / 2);

    const legacyBin = join(root, 'elf-legacy');
    const legacyOut = join(root, 'out-elf-legacy');
    writeFileSync(legacyBin, buildElf([{ name: '.bun', data: blob }]));
    const resLegacy = runExtractor(legacyBin, legacyOut);
    assert.equal(resLegacy.status, 0, resLegacy.stderr + resLegacy.stdout);
    assert.equal(readFileSync(join(legacyOut, 'cli.original.js'), 'utf8'), 'console.log("elf-split");');

    const splitBin = join(root, 'elf-split');
    const splitOut = join(root, 'out-elf-split');
    writeFileSync(splitBin, buildElf([
      { name: '.bundata', data: blob.subarray(0, p1) },
      { name: '.buncode', data: blob.subarray(p1) },
    ]));
    const resSplit = runExtractor(splitBin, splitOut);
    assert.equal(resSplit.status, 0, resSplit.stderr + resSplit.stdout);
    assert.equal(readFileSync(join(splitOut, 'cli.original.js'), 'utf8'), 'console.log("elf-split");');
  }

  // 6. Reject binaries whose .bundata / __bun_data has no valid Bun trailer
  {
    const badPe = join(root, 'pe-invalid.exe');
    writeFileSync(badPe, buildPe([{ name: '.bundata', data: Buffer.alloc(128, 0) }]));
    const resPe = runExtractor(badPe, join(root, 'out-pe-invalid'));
    assert.notEqual(resPe.status, 0);
    assert.match(resPe.stderr, /PE has no \.bun or valid \.bundata section/);

    const badMacho = join(root, 'macho-invalid');
    writeFileSync(badMacho, buildMacho([{ seg: '__BUN', sect: '__bun_data', data: Buffer.alloc(128, 0) }]));
    const resMacho = runExtractor(badMacho, join(root, 'out-macho-invalid'));
    assert.notEqual(resMacho.status, 0);
    assert.match(resMacho.stderr, /Mach-O has no __BUN,__bun or valid __BUN,__bun_data section/);
  }

  // 7. Regression check: install.sh template must never invoke undefined `err` helper
  {
    const template = readFileSync(INSTALL_SH_TEMPLATE, 'utf8');
    assert.doesNotMatch(template, /(?:^|[;&|]\s*|\{\s*)err\s+"/m, 'install.sh template must use warn, not undefined err');
  }

  console.log('extract-natives.test: all 7 test groups passed');
} finally {
  rmSync(root, { recursive: true, force: true });
}
