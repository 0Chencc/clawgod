#!/usr/bin/env bun
// Re-extract + post-process + patch the user's currently-installed
// native Claude binary. Invoked by cli.cjs when it detects that
// .source-version no longer matches the latest binary in versions/.
import { spawnSync } from 'child_process';
import { writeFileSync, existsSync, mkdirSync, rmSync } from 'fs';
import { dirname, join, basename } from 'path';
import { fileURLToPath } from 'url';

const here = dirname(fileURLToPath(import.meta.url));
const nativeBin = process.argv[2];

if (!nativeBin || !existsSync(nativeBin)) {
  console.error('repatch: native binary path required and must exist');
  process.exit(1);
}

rmSync(join(here, 'vendor'), { recursive: true, force: true });
rmSync(join(here, 'bunfs'), { recursive: true, force: true });
rmSync(join(here, 'pathmap.json'), { force: true });
rmSync(join(here, 'cli.original.js'), { force: true });
rmSync(join(here, 'aot-manifest.json'), { force: true });
rmSync(join(here, 'claude.aot'), { force: true });
rmSync(join(here, 'claude.aot.orig'), { force: true });
rmSync(join(here, 'claude.aot.exe'), { force: true });
rmSync(join(here, 'claude.aot.orig.exe'), { force: true });

const runtime = process.execPath;

function run(label, args) {
  const r = spawnSync(runtime, args, { cwd: here, stdio: 'inherit' });
  if (r.status !== 0) {
    console.error(`repatch: ${label} failed (exit ${r.status})`);
    process.exit(1);
  }
}

const extractor = join(here, 'extract-natives.mjs');
const postProc = join(here, 'post-process.mjs');
const patcher = join(here, 'patch.mjs');

run('extract', [extractor, nativeBin, here]);
run('post-process', [postProc]);
run('clean source backup', [patcher, '--capture-clean-source']);
run('patcher', [patcher]);

writeFileSync(join(here, '.source-version'), basename(nativeBin) + '\n');
console.log(`[clawgod] re-patched to ${basename(nativeBin)}`);
