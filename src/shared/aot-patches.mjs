#!/usr/bin/env node
/**
 * ClawGod Bun AOT (BUNAOT01) binary patcher.
 *
 * Claude Code >= 2.1.339 ships a Bun AOT-compiled image ("BUNAOT01") inside
 * the .bun / __BUN,__bun section with zero-byte JS module entries. This module
 * locates the BUNAOT01 string table, applies verified equal-length in-place
 * patches from the clean native binary backup, and re-signs Mach-O outputs on
 * macOS with an ad-hoc signature.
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
export const BUNAOT_MIN_HEADER = 0xe0;
export const BUNAOT_TOTAL_SIZE_OFF = 0x20;
export const BUNAOT_STRTAB_OFF = 0xd8;
export const BUNAOT_STRTAB_LEN = 0xdc;

// Equal-length replacements inside BUNAOT01's string table. Every entry is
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
];

for (const patch of AOT_PATCHES) {
  if (Buffer.byteLength(patch.from, 'utf8') !== Buffer.byteLength(patch.to, 'utf8')) {
    throw new Error(`AOT patch '${patch.id}' must be equal-length: ${patch.from.length} !== ${patch.to.length}`);
  }
}

export function findAotImage(payload) {
  // BUNAOT01 sits near the start of the .bun payload (page-aligned at 0x3ff8).
  // Bound the scan to the leading 1 MiB so we never match random string data.
  const searchLimit = Math.min(payload.length, 1024 * 1024);
  const aotOffset = payload.subarray(0, searchLimit).indexOf(BUNAOT_MAGIC);
  if (aotOffset === -1) return null;
  if (aotOffset + BUNAOT_MIN_HEADER > payload.length) return null;

  const aotSize = payload.readUInt32LE(aotOffset + BUNAOT_TOTAL_SIZE_OFF);
  const strTabOffset = payload.readUInt32LE(aotOffset + BUNAOT_STRTAB_OFF);
  const strTabLength = payload.readUInt32LE(aotOffset + BUNAOT_STRTAB_LEN);
  if (aotSize < BUNAOT_MIN_HEADER || aotOffset + aotSize > payload.length) return null;
  if (strTabLength === 0 || strTabOffset + strTabLength > aotSize) return null;

  return { aotOffset, aotSize, strTabOffset, strTabLength };
}

export function locateAotStringTable(buf, manifest) {
  const payloadOffset = manifest.payloadOffset;
  const aotStart = payloadOffset + manifest.aotOffset;
  if (aotStart < 0 || aotStart + BUNAOT_MIN_HEADER > buf.length) {
    throw new Error('BUNAOT01 header offset out of bounds');
  }
  if (!buf.subarray(aotStart, aotStart + BUNAOT_MAGIC.length).equals(BUNAOT_MAGIC)) {
    throw new Error('BUNAOT01 magic mismatch in binary');
  }
  const strTabOffset = buf.readUInt32LE(aotStart + BUNAOT_STRTAB_OFF);
  const strTabLength = buf.readUInt32LE(aotStart + BUNAOT_STRTAB_LEN);
  const strTabStart = aotStart + strTabOffset;
  if (strTabLength === 0 || strTabStart + strTabLength > buf.length) {
    throw new Error('BUNAOT01 string table out of bounds');
  }
  return { strTabStart, strTabLength };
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

export function applyAotPatches(buf, strTabStart, strTabLength, options = {}) {
  const {
    patches = AOT_PATCHES,
    disabledFeatures = new Set(),
    dryRun = false,
    verify = false,
    tolerateStale = false,
    log = console.log,
  } = options;
  const strTab = buf.subarray(strTabStart, strTabStart + strTabLength);

  let applied = 0;
  let skipped = 0;
  let failed = 0;
  let tolerated = 0;
  const toleratedNames = [];

  for (const patch of patches) {
    if (patch.feature && disabledFeatures.has(patch.feature)) {
      log(`  ⏭  ${patch.name} (disabled by feature '${patch.feature}')`);
      skipped++;
      continue;
    }

    const fromBuf = Buffer.from(patch.from, 'utf8');
    const toBuf = Buffer.from(patch.to, 'utf8');
    const offsets = [];
    let pos = -1;
    while ((pos = strTab.indexOf(fromBuf, pos + 1)) !== -1) {
      offsets.push(pos);
    }

    if (offsets.length === 0) {
      if (strTab.indexOf(toBuf) !== -1) {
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

    if (verify) {
      log(`  ⬚  ${patch.name} — ${offsets.length} match(es), not yet applied`);
      skipped++;
      continue;
    }

    if (!dryRun) {
      for (const offset of offsets) {
        toBuf.copy(strTab, offset);
      }
    }
    log(`  ✅ ${patch.name} (${offsets.length} replacement${offsets.length > 1 ? 's' : ''})`);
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
  const { strTabStart, strTabLength } = locateAotStringTable(buf, manifest);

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
