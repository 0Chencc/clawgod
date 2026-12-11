#!/usr/bin/env node
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  AOT_PATCHES,
  BUNAOT_MAGIC,
  BUNAOT_STRTAB_LEN,
  BUNAOT_STRTAB_OFF,
  BUNAOT_TOTAL_SIZE_OFF,
  applyAotPatches,
  findAotImage,
  locateAotStringTable,
  readDisabledFeatures,
} from './aot-patches.mjs';

function makeSyntheticAotPayload(strings) {
  const strData = Buffer.from(strings.join(''), 'utf8');
  const aotOffset = 0x3ff8;
  const strTabOffset = 0x200;
  const aotSize = strTabOffset + strData.length;
  const payload = Buffer.alloc(aotOffset + aotSize + 64);
  BUNAOT_MAGIC.copy(payload, aotOffset);
  payload.writeUInt32LE(aotSize, aotOffset + BUNAOT_TOTAL_SIZE_OFF);
  payload.writeUInt32LE(strTabOffset, aotOffset + BUNAOT_STRTAB_OFF);
  payload.writeUInt32LE(strData.length, aotOffset + BUNAOT_STRTAB_LEN);
  strData.copy(payload, aotOffset + strTabOffset);
  return payload;
}

// 1. All built-in AOT patches are equal byte length
for (const patch of AOT_PATCHES) {
  assert.equal(
    Buffer.byteLength(patch.from, 'utf8'),
    Buffer.byteLength(patch.to, 'utf8'),
    `patch ${patch.id} length mismatch`,
  );
}

// 2. findAotImage + locateAotStringTable parse valid BUNAOT01 payloads
{
  const payload = makeSyntheticAotPayload([
    'prefix',
    'rgb(215,119,87)',
    'rgb(255,153,51)',
    'rgb(235,159,127)',
    'rgb(245,149,117)',
    'rgb(255,183,101)',
    '#da7756',
    '#d77757',
    'tengu_wiggly_dove',
    'remote-settings.json',
    'suffix',
  ]);
  const info = findAotImage(payload);
  assert.ok(info, 'should detect BUNAOT01 header');
  assert.equal(info.aotOffset, 0x3ff8);

  const prefixPad = Buffer.alloc(128);
  const fullBin = Buffer.concat([prefixPad, payload]);
  const manifest = { payloadOffset: prefixPad.length, ...info };
  const loc = locateAotStringTable(fullBin, manifest);

  // Verify dry-run does not mutate buffer
  const before = Buffer.from(fullBin);
  const dry = applyAotPatches(fullBin, loc.strTabStart, loc.strTabLength, { dryRun: true, log() {} });
  assert.equal(dry.applied, AOT_PATCHES.length);
  assert.equal(dry.failed, 0);
  assert.ok(fullBin.equals(before), 'dry-run must not mutate binary');

  // Apply patches in-place and confirm exact replacements without changing length
  const res = applyAotPatches(fullBin, loc.strTabStart, loc.strTabLength, { log() {} });
  assert.equal(res.applied, AOT_PATCHES.length);
  assert.equal(res.failed, 0);
  assert.equal(fullBin.length, before.length);
  const tableText = fullBin.subarray(loc.strTabStart, loc.strTabStart + loc.strTabLength).toString('utf8');
  assert.ok(tableText.includes('rgb(34,197, 94)'));
  assert.ok(!tableText.includes('rgb(215,119,87)'));
  assert.ok(tableText.includes('tengu_wiggly_off_'));
  assert.ok(!tableText.includes('tengu_wiggly_dove'));
  assert.ok(tableText.includes('remote-disabled.json'));
  assert.ok(!tableText.includes('remote-settings.json'));

  // Re-applying to already-patched image reports already applied with 0 failures
  const rerun = applyAotPatches(fullBin, loc.strTabStart, loc.strTabLength, { log() {} });
  assert.equal(rerun.applied, AOT_PATCHES.length);
  assert.equal(rerun.failed, 0);
}

// 3. Missing required strings fail unless --tolerate-stale is set
{
  const payload = makeSyntheticAotPayload(['only-unrelated-text']);
  const info = findAotImage(payload);
  const loc = locateAotStringTable(payload, { payloadOffset: 0, ...info });

  const strict = applyAotPatches(payload, loc.strTabStart, loc.strTabLength, { log() {} });
  assert.ok(strict.failed > 0, 'missing required AOT strings must fail strictly');

  const tolerant = applyAotPatches(payload, loc.strTabStart, loc.strTabLength, {
    tolerateStale: true,
    log() {},
  });
  assert.equal(tolerant.failed, 0);
  assert.ok(tolerant.tolerated > 0);
}

// 4. Feature toggles from patches.json and CLAWGOD_FEATURE_* disable matching AOT patches
{
  const dir = mkdtempSync(join(tmpdir(), 'clawgod-aot-toggle-'));
  try {
    writeFileSync(join(dir, 'patches.json'), JSON.stringify({ theme: false, 'wiggly-dove': false }));
    const disabled = readDisabledFeatures(dir, { CLAWGOD_FEATURE_WIGGLY_DOVE: 'true', CLAWGOD_FEATURE_REMOTE_SETTINGS: 'false' });
    assert.equal(disabled.has('theme'), true);
    assert.equal(disabled.has('wiggly-dove'), false, 'env override re-enables feature');
    assert.equal(disabled.has('remote-settings'), true, 'env override disables feature');

    const payload = makeSyntheticAotPayload(['rgb(215,119,87)', 'tengu_wiggly_dove', 'remote-settings.json']);
    const info = findAotImage(payload);
    const loc = locateAotStringTable(payload, { payloadOffset: 0, ...info });
    const res = applyAotPatches(payload, loc.strTabStart, loc.strTabLength, {
      disabledFeatures: disabled,
      log() {},
    });
    assert.equal(res.failed, 0);
    const tableText = payload.subarray(loc.strTabStart, loc.strTabStart + loc.strTabLength).toString('utf8');
    assert.ok(tableText.includes('rgb(215,119,87)'), 'disabled theme stays untouched');
    assert.ok(tableText.includes('tengu_wiggly_off_'), 're-enabled wiggly-dove is patched');
    assert.ok(tableText.includes('remote-settings.json'), 'disabled remote-settings stays untouched');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

// 5. Non-AOT payload returns null
assert.equal(findAotImage(Buffer.from('plain js payload without aot header')), null);

console.log('aot-patches.test: header detection, equal-length patching, idempotency, stale checks, and feature toggles passed');
