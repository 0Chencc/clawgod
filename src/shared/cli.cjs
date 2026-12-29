#!/usr/bin/env bun
const { readFileSync, existsSync, mkdirSync, writeFileSync, readdirSync, statSync, renameSync } = require('fs');
const { join, basename } = require('path');
const { homedir } = require('os');
const { spawnSync } = require('child_process');

const clawgodDir = join(homedir(), '.clawgod');
// Version queries (including installer verification) must not start provider
// servers or background update requests that keep the process alive (#203).
// Match only a standalone flag, never a prompt/subcommand containing it.
const versionOnly = process.argv.length === 3 && ['--version', '-v'].includes(process.argv[2]);

// Note: there used to be a "drift detection" block here that scanned
// ~/.local/share/claude/versions/ for a newer binary and silently re-patched.
// Retained native versions (including on Windows) may be older than the
// version our installer pulled from npm. Scanning them could roll back a
// fresh install and cause a re-patch loop. Upgrades instead go through the
// patched `claude update` redirect; native background updates are disabled
// below so they cannot restore an official launcher over ours.

// One-time migration: earlier wrapper versions set CLAUDE_CONFIG_DIR=~/.clawgod,
// which made Claude Code read/write ~/.clawgod/.claude.json instead of the
// native ~/.claude.json (the file holding MCP config, project history, session
// index). Move it back transparently on first run after upgrade.
const nativeClaudeJson = join(homedir(), '.claude.json');
const strayClaudeJson = join(clawgodDir, '.claude.json');
if (!versionOnly && existsSync(strayClaudeJson) && !existsSync(nativeClaudeJson)) {
  try { renameSync(strayClaudeJson, nativeClaudeJson); } catch {}
}

const providerDir = clawgodDir;
const configFile = join(providerDir, 'provider.json');

const defaultConfig = {
  apiKey: '',
  baseURL: 'https://api.anthropic.com',
  model: '',
  smallModel: '',
  effort: '',
  timeoutMs: 3000000,
};

let config = { ...defaultConfig };
if (!versionOnly && existsSync(configFile)) {
  try {
    const raw = JSON.parse(readFileSync(configFile, 'utf8'));
    config = { ...defaultConfig, ...raw };
  } catch {}
} else if (!versionOnly) {
  mkdirSync(providerDir, { recursive: true });
  writeFileSync(configFile, JSON.stringify(defaultConfig, null, 2) + '\n');
}

// Explicit protocol takes precedence over legacy provider types.
if (config.protocol !== undefined && !['anthropic', 'openai-chat'].includes(config.protocol)) {
  throw new Error('[clawgod] Unsupported provider protocol: ' + config.protocol + '. Use anthropic or openai-chat; auto and Responses are not supported.');
}
const _useProxy = config.protocol === 'openai-chat' ||
  (config.protocol === undefined && ['grok', 'openai-compat'].includes(config.type));
if (_useProxy) {
  let _proxyKey = config.apiKey || '';
  if (!_proxyKey && config.type === 'grok') {
    try {
      const _gs = JSON.parse(readFileSync(join(homedir(), '.grok', 'user-settings.json'), 'utf8'));
      _proxyKey = _gs.apiKey || '';
    } catch {}
    if (!_proxyKey) _proxyKey = process.env.GROK_API_KEY || '';
  }
  // The generic Anthropic default must never become a Chat Completions URL.
  if (config.baseURL === defaultConfig.baseURL || !config.baseURL) {
    if (config.type === 'grok') config.baseURL = 'https://api.x.ai/v1';
    else throw new Error('[clawgod] openai-chat requires an explicit baseURL, for example https://example.com/v1');
  }
  if (_proxyKey) {
    const { startProxy } = require('./openai-proxy.cjs');
    const _proxy = startProxy({
      apiKey: _proxyKey,
      baseURL: config.baseURL || (config.type === 'grok' ? 'https://api.x.ai/v1' : ''),
      model: config.model || '',
      effort: process.env.CLAUDE_CODE_EFFORT_LEVEL ?? config.effort,
      timeoutMs: process.env.API_TIMEOUT_MS ?? config.timeoutMs,
    });
    delete process.env.ANTHROPIC_API_KEY;
    process.env.ANTHROPIC_BASE_URL = 'http://127.0.0.1:' + _proxy.port;
    process.env.ANTHROPIC_AUTH_TOKEN = 'proxy-passthrough';
    if (config.model) process.env.ANTHROPIC_MODEL = config.model;
    if (config.smallModel) process.env.ANTHROPIC_SMALL_FAST_MODEL = config.smallModel;
    process.env.CLAUDE_CODE_ATTRIBUTION_HEADER = '0';
    process.env.CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS ??= '1';
    process.on('exit', function () { try { _proxy.stop(); } catch {} });
    process.stderr.write('[clawgod] OpenAI Chat Completions proxy on port ' + _proxy.port + '\n');
    config = { ...config, apiKey: '', baseURL: '', model: '', smallModel: '' };  // prevent fallthrough to apiKey/baseURL injection below
  } else {
    throw new Error('[clawgod] openai-chat requires an API key (grok also accepts GROK_API_KEY or ~/.grok/user-settings.json)');
  }
}

const hasProviderApiKey = !!config.apiKey;

if (hasProviderApiKey) {
  if (config.baseURL) process.env.ANTHROPIC_BASE_URL = config.baseURL;
  if (config.model) process.env.ANTHROPIC_MODEL = config.model;
  if (config.smallModel) process.env.ANTHROPIC_SMALL_FAST_MODEL = config.smallModel;
  if (config.baseURL && !/anthropic\.com/i.test(config.baseURL)) {
    delete process.env.ANTHROPIC_API_KEY;
    const existingToken = (process.env.ANTHROPIC_AUTH_TOKEN || '').trim();
    process.env.ANTHROPIC_AUTH_TOKEN = existingToken || config.apiKey;
  } else {
    delete process.env.ANTHROPIC_AUTH_TOKEN;
    process.env.ANTHROPIC_API_KEY = config.apiKey;
  }
} else if (config.baseURL && config.baseURL !== defaultConfig.baseURL) {
  process.env.ANTHROPIC_BASE_URL ??= config.baseURL;
}

// Third-party Anthropic-compatible proxies (DeepSeek / OneAPI / Bedrock /
// vLLM / etc.) don't share Anthropic's server-side handling of
// x-anthropic-billing-header. That header carries a per-request `cch` field
// which Anthropic's own server excludes from prompt-cache key calculation
// (via cacheScope:null), but third-party proxies fold into the prefix hash —
// so the cached prefix changes every request and cache hit rate drops to
// zero. Auto-disable the header whenever baseURL points away from Anthropic.
// Users can force re-enable with CLAUDE_CODE_ATTRIBUTION_HEADER=1 if needed.
if (config.baseURL && !/anthropic\.com/i.test(config.baseURL)) {
  process.env.CLAUDE_CODE_ATTRIBUTION_HEADER ??= '0';
}

if (config.effort) {
  process.env.CLAUDE_CODE_EFFORT_LEVEL ??= config.effort;
}

if (config.timeoutMs) {
  process.env.API_TIMEOUT_MS ??= String(config.timeoutMs);
}
// Remote Control needs GrowthBook evaluation. Restrict network traffic by
// default only in max mode; on/off retain upstream eligibility checks.
// Explicit user environment settings still take precedence.
if (existsSync(join(clawgodDir, '.lean-max')) && !existsSync(join(clawgodDir, '.lean-disabled'))) {
  process.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC ??= '1';
}
process.env.DISABLE_INSTALLATION_CHECKS ??= '1';
// Updates belong to clawgod's `claude update` redirect. The native background
// updater can repair a missing Windows claude.exe even at the same version,
// shadowing our claude.cmd. Keep it disabled for every clawgod process (#200).
process.env.DISABLE_AUTOUPDATER = '1';
// Use system ripgrep (extracted vendor rg path was build-time-baked; system
// rg is the most reliable fallback under Bun runtime).
process.env.USE_BUILTIN_RIPGREP ??= '1';

const featuresFile = join(providerDir, 'features.json');
if (!process.env.CLAUDE_INTERNAL_FC_OVERRIDES && existsSync(featuresFile)) {
  try {
    const raw = readFileSync(featuresFile, 'utf8');
    JSON.parse(raw);
    process.env.CLAUDE_INTERNAL_FC_OVERRIDES = raw;
  } catch {}
}

// Monkey-patch process.execPath: Anthropic's CLI uses process.execPath to
// locate the native binary for shell wrappers (find→bfs, grep→ugrep, rg) and
// subprocess spawning. Under Bun, process.execPath returns the Bun runtime
// path, not the Claude native binary. The launcher script sets
// CLAUDE_CODE_EXECPATH to claude.orig (the real native binary) before exec'ing
// Bun, so we use that as the source of truth.  See issue #100.
const _realExecPath = process.env.CLAUDE_CODE_EXECPATH || process.execPath;
if (_realExecPath !== process.execPath) {
  Object.defineProperty(process, 'execPath', {
    value: _realExecPath,
    configurable: true,
  });
}

// Lean mode toggle — --lean-off / --lean-on / --lean-max
if (process.argv.includes('--lean-off') || process.argv.includes('--lean-on') || process.argv.includes('--lean-max')) {
  const _leanOff = join(clawgodDir, '.lean-disabled');
  const _leanMax = join(clawgodDir, '.lean-max');
  const _leanManaged = join(clawgodDir, '.lean-managed.json');
  const _leanSettings = join(homedir(), '.claude', 'settings.json');
  const _baseDeny = ['DesignSync','NotebookEdit','PushNotification','RemoteTrigger','CronCreate','CronDelete','CronList'];
  const _maxDeny = ['EnterPlanMode','ExitPlanMode','SendMessage','ScheduleWakeup','AskUserQuestion','ReportFindings'];
  const _baseFlags = ['disableWorkflows','disableClaudeAiConnectors','disableArtifact'];
  const _maxFlags = ['disableBundledSkills','disableRemoteControl'];
  const _allDeny = [..._baseDeny, ..._maxDeny];
  const _allFlags = [..._baseFlags, ..._maxFlags];
  const _unlink = function(p) { try { require('fs').unlinkSync(p); } catch {} };
  const _readManaged = function() {
    try {
      const m = JSON.parse(readFileSync(_leanManaged, 'utf8'));
      if (m && typeof m === 'object') {
        return {
          exists: true,
          flags: Array.isArray(m.flags) ? m.flags.filter(function(k) { return typeof k === 'string'; }) : [],
          deny: Array.isArray(m.deny) ? m.deny.filter(function(t) { return typeof t === 'string'; }) : [],
        };
      }
    } catch {}
    return { exists: false, flags: [], deny: [] };
  };
  const _parseSettings = function() {
    let raw = null;
    try { raw = readFileSync(_leanSettings, 'utf8'); } catch {}
    if (raw === null) return { exists: false, settings: {} };
    try {
      const s = JSON.parse(raw);
      if (!s || typeof s !== 'object' || Array.isArray(s)) return { invalid: true };
      return { exists: true, settings: s };
    } catch {
      return { invalid: true };
    }
  };
  if (process.argv.includes('--lean-off')) {
    writeFileSync(_leanOff, '');
    _unlink(_leanMax);
    const parsed = _parseSettings();
    if (parsed.invalid) {
      process.stderr.write('[clawgod] Warning: ' + _leanSettings + ' is not valid JSON; settings were not changed.\n');
    } else if (parsed.exists) {
      const s = parsed.settings;
      const managed = _readManaged();
      const removeFlags = managed.exists ? managed.flags : _allFlags;
      const removeDeny = managed.exists ? managed.deny : _allDeny;
      for (const k of removeFlags) delete s[k];
      if (Array.isArray(s.permissions?.deny)) s.permissions.deny = s.permissions.deny.filter(function(t) { return !removeDeny.includes(t); });
      writeFileSync(_leanSettings, JSON.stringify(s, null, 2) + '\n');
      _unlink(_leanManaged);
    } else {
      _unlink(_leanManaged);
    }
    process.stderr.write('[clawgod] Lean mode disabled. All tools restored.\n');
  } else {
    const _isMax = process.argv.includes('--lean-max');
    _unlink(_leanOff);
    if (_isMax) writeFileSync(_leanMax, ''); else _unlink(_leanMax);
    const _deny = _isMax ? _allDeny : _baseDeny;
    const _flags = _isMax ? _allFlags : _baseFlags;
    const parsed = _parseSettings();
    if (parsed.invalid) {
      process.stderr.write('[clawgod] Warning: ' + _leanSettings + ' is not valid JSON; Lean settings were not changed.\n');
      process.stderr.write('[clawgod] Lean mode: ' + (_isMax ? 'max' : 'on') + '. Settings unchanged.\n');
    } else {
      const s = parsed.settings;
      let managed = _readManaged();
      const currentDeny = Array.isArray(s.permissions?.deny) ? s.permissions.deny : [];
      const legacyLean = _baseFlags.some(function(k) { return s[k] === true; }) || currentDeny.some(function(t) { return _baseDeny.includes(t); }) || (s.disableRemoteControl === true && !currentDeny.some(function(t) { return _maxDeny.includes(t); }));
      if (!managed.exists && legacyLean) {
        managed = {
          exists: true,
          flags: _allFlags.filter(function(k) { return s[k] === true; }),
          deny: _allDeny.filter(function(t) { return currentDeny.includes(t); }),
        };
      }
      let _ch = !_readManaged().exists && legacyLean;
      if (!_isMax) {
        const removeFlags = new Set(_maxFlags.filter(function(k) { return managed.flags.includes(k); }));
        for (const _k of removeFlags) {
          if (_k in s) { delete s[_k]; _ch = true; }
          managed.flags = managed.flags.filter(function(x) { return x !== _k; });
        }
        if (Array.isArray(s.permissions?.deny)) {
          const removeDeny = new Set(_maxDeny.filter(function(t) { return managed.deny.includes(t); }));
          const before = s.permissions.deny.length;
          s.permissions.deny = s.permissions.deny.filter(function(t) { return !removeDeny.has(t); });
          if (s.permissions.deny.length !== before) _ch = true;
          managed.deny = managed.deny.filter(function(t) { return !removeDeny.has(t); });
        }
      }
      for (const _k of _flags) { if (!(_k in s)) { s[_k] = true; managed.flags.push(_k); _ch = true; } }
      if (!s.permissions) s.permissions = {};
      if (!Array.isArray(s.permissions.deny)) s.permissions.deny = [];
      const _ex = new Set(s.permissions.deny);
      for (const _t of _deny) { if (!_ex.has(_t)) { s.permissions.deny.push(_t); _ex.add(_t); managed.deny.push(_t); _ch = true; } }
      managed.flags = [...new Set(managed.flags)];
      managed.deny = [...new Set(managed.deny)];
      if (_ch) {
        mkdirSync(clawgodDir, { recursive: true });
        writeFileSync(_leanSettings, JSON.stringify(s, null, 2) + '\n');
        writeFileSync(_leanManaged, JSON.stringify({ flags: managed.flags, deny: managed.deny }, null, 2) + '\n');
      }
      process.stderr.write('[clawgod] Lean mode: ' + (_isMax ? 'max' : 'on') + '. Settings updated.\n');
    }
  }
  process.exit(0);
}

// Update check — cached, non-blocking, 24h interval
try {
  const _ucFile = join(clawgodDir, '.update-check');
  const _verFile = join(clawgodDir, '.clawgod-version');
  if (!versionOnly && existsSync(_verFile)) {
    const _localVer = readFileSync(_verFile, 'utf8').trim();
    let _uc = null;
    try { if (existsSync(_ucFile)) _uc = JSON.parse(readFileSync(_ucFile, 'utf8')); } catch {}
    var _semGt = function(a, b) { var x = a.split('.'), y = b.split('.'); for (var i = 0; i < 3; i++) { var d = (parseInt(x[i]||0)) - (parseInt(y[i]||0)); if (d) return d > 0; } return false; };
    if (_uc && _uc.v && _semGt(_uc.v, _localVer)) {
      process.stderr.write('[clawgod] v' + _uc.v + ' available (installed: v' + _localVer + ") — run 'claude update' to upgrade\n");
    }
    if (!_uc || Date.now() - (_uc.t || 0) > 86400000) {
      fetch('https://api.github.com/repos/0Chencc/clawgod/releases/latest', {
        headers: { 'User-Agent': 'clawgod' },
        signal: AbortSignal.timeout(5000),
      }).then(function(r) { return r.json(); }).then(function(d) {
        var v = (d.tag_name || '').replace(/^v/, '');
        if (v) writeFileSync(_ucFile, JSON.stringify({ t: Date.now(), v: v }));
      }).catch(function() {});
    }
  }
} catch {}

// Patch feature gates (~/.clawgod/patches.json + CLAWGOD_FEATURE_* env) —
// must run before the patched cli loads so gated patches see
// globalThis.__clawgodPatches.
require('./feature-gates.cjs');

// Runtime helpers shared by injected patches (globalThis.__clawgodHelpers,
// see runtime-helpers.cjs). cli.original.cjs is a separate module scope, so
// the patched bundle reaches helpers through globalThis only.
require('./runtime-helpers.cjs');

// Claude Code 2.1.271+ renders through Bun.ant.CellSegmenter, an
// Anthropic-private Bun API that stock Bun does not ship. Without it the
// renderer throws before the first frame and the TUI looks hung, so the shim
// re-implements the API in JS. No-op when the real API exists or when the
// bun-ant-shim feature is off (patches.json / CLAWGOD_FEATURE_BUN_ANT_SHIM).
require('./bun-ant-shim.cjs');

require('./cli.original.cjs');
