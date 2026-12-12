# Bun AOT patch feasibility (cross-version)

This note classifies every patch id in the ClawGod registry by what a Bun AOT
(`BUNAOT01`) build can support, and records the empirical conclusions about
GrowthBook gates and native code that generalize across releases. Per-version raw
mapping (prompt text, tools, environment, GrowthBook probes, native-code analysis)
is archived at
<https://gist.github.com/HyperRamzey/3e203283f935798a159157ed8dad6f22>.

The per-version measurements quoted below were taken on the clean 2.1.346
linux-x64 binary (305,488,744 bytes, SHA-256
`b76dfbed1b73751a5485bb8d44ea15325854909ac82010a77143b6210c220d06`). Offsets
change every build; the anchors are quoted by content. The class assignment
follows from the AOT compilation model — no JS source, only string constants —
not from one build's offsets. Format details are in
[`bun-aot-internals.md`](bun-aot-internals.md).

## 1. Why AOT changes the patch model

The AOT image has no JavaScript source. Every AST or regex-on-source patch in
`patch.mjs` is a source-build artifact; in AOT mode it is either a native-code
change or irrelevant. The only in-place operation the image supports is a string
constant edit in `Text`:

- **replace** — same byte length in the chosen encoding, on a range no record
  covers (theme colors, flag names, path names).
- **blankRecord** — fill the whole owning string record with spaces (`0x20` per
  Latin-1 byte, `0x20 0x00` per UTF-16LE code unit). Image size and offsets are
  unchanged.

Nothing here relocates records or rewrites code. A gate whose default is compiled
to an immediate cannot be flipped by a string edit.

## 2. Classification summary

| Metric | Count |
|---|---|
| Features in `FEATURES` | 16 |
| Patch objects in `patch.mjs` | 49 (11 core, 38 feature-owned) |
| Unique patch ids (`patch.mjs` + 2 AOT-only ids) | 51 |
| String status: present verbatim | 33 |
| String status: present reworded/partial | 7 |
| String status: absent | 6 |
| String status: code-only (no string target) | 5 |
| **(a)** string-edit feasible | 16 |
| **(b)** native code patch required | 20 |
| **(c)** not applicable / no AOT edit needed | 15 |

Legend for the matrix: **V** = present verbatim, **R** = present
reworded/partial, **A** = absent, **N/A** = no string sentinel (code-shape
patch). Class **(a)** = string edit feasible now, **(b)** = native code patch
required, **(c)** = not applicable / launcher-env / legacy / wrong platform.

## 3. Patch matrix (51 unique ids)

### 3.1 Core patches (11)

| Id | Intent | Mechanism | Target / sentinel | 2.1.346 Text status | Class |
|---|---|---|---|---|---|
| `terminal-reply-fragments` | Extend incomplete-input timer for split terminal replies | regex on renderer callback | `flushIncomplete=()=>{...applyKeysRead...}` | N/A (code) | b — native renderer timer |
| `user-type-ant` | USER_TYPE `external` -> `ant` | AST literal edit | `external` | A as a standalone record; substring only | b — native USER_TYPE constant |
| `bun-standalone-executable` | Force `Bun.isStandaloneExecutable` true | AST | `isStandaloneExecutable` | V `@0x4156c` L1 (1) | c — AOT is already a standalone native image |
| `growthbook-env-overrides` | Read env overrides in lazy getter | regex | `CLAUDE_INTERNAL_FC_OVERRIDES` | R: env name V `@0x199c`; JS function shape absent | c — source-bundle patch; AOT GrowthBook compiled |
| `growthbook-env-overrides-graph` | Fix dead return in `getEnvironmentOverrides` | AST | `environmentOverridesParsed` | R: shape absent | c — source-bundle only |
| `growthbook-config-overrides` | Blank GrowthBook config getter | regex + context validate | `function fn(){return}` near `GrowthBook` | R: name V (49 L1 + 1 U16), shape absent | c — source-bundle only |
| `update-redirect` | Redirect `claude update` to clawgod | regex + launcher shim | `.command("update").alias("upgrade")` | A (no JS); `claude update` 26 L1 + 5 U16, `claude.exe` 4 | c — launcher shim already implemented |
| `macos-cmdv-image-paste` | macOS Cmd+V image fallback | regex | `"input_image_drag","read_failed"` | A as a pair; `input_image_drag` 1, `read_failed` 41 | c — linux-x64 build; JS-only |
| `restore-search-tools` | Un-inline `EMBEDDED_SEARCH_TOOLS` | regex | `ct("true")` + env name | R: env name V `@0xb4df`; `ct("true")` absent | b — native comparison of the inlined literal |
| `shell-integration-orig` | Point shell integration at `claude.orig` | regex | `?"claude.exe":"claude")` | R: exact chain absent; `claude.exe` 4, `claude.orig` 0 | b — native generator path logic |
| `tool-result-pairing-recovery` | Recover orphaned tool results | AST | `[Tool result missing due to internal error]` | V `@0x3047df` L1 placed, 43 chars | b — native pairing/history logic |

### 3.2 Feature-owned patches (40)

| Id | Owner | Intent | Mechanism | Target / sentinel | 2.1.346 Text status | Class |
|---|---|---|---|---|---|---|
| `agent-teams` | agent-teams | Gate always true | regex JS | `tengu_amber_flint`, `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS`, argv | V: flag `@0x3416c9`; env `@0x9bcd`, `@0xaed096` L1 | c — launcher env suffices |
| `agent-teams-graph` | agent-teams | Graph-shape gate true | regex JS | same | V: same as `agent-teams` | c — launcher env suffices |
| `computer-use-sub` | computer-use | Bypass plan max/pro check | regex JS | `plan === "max" \|\| plan === "pro"` shape | N/A (code) | b — native subscription check |
| `computer-use-default` | computer-use | `pixelValidation.enabled` true | AST | `pixelValidation` | V `@0x15927a` L1 (1) | b — native default value |
| `ultraplan` | ultraplan | Command `isEnabled` true | AST object edit | `ultraplan` | V multi: 50 L1 + 7 U16 | b — native command gate |
| `ultrareview-gate` | ultrareview | Gate true | regex JS | `tengu_review_bughunter_config` | V `@0x30842e` L1 (1) | b — native gate; config partial |
| `ultrareview-direct` | ultrareview | Direct-literal gate true (legacy shape) | regex JS | `tengu_review_bughunter_config` | V; old direct form not distinguishable from strings | b — native gate |
| `computer-use-gate` | computer-use | Gate true | regex JS | `fn() && fn().enabled` | N/A (code) | b — native gate |
| `voice-mode` | voice-mode | Bypass GrowthBook kill | AST | `tengu_amber_quartz_disabled` | A; nearest unrelated `tengu_quartz_pipit` `@0x44fd6a`, `tengu_quartz_thimble` `@0xa571fc` | b — native gate; old flag gone |
| `classifier-timeout` | classifier-tuning | Deadline floor env | regex JS | `Math.min(cap, base + ceil((e-50000)/50000)*1e4)` | N/A (code) | b — native deadline formula |
| `classifier-model` | classifier-tuning | Classifier model env | regex JS | `modelByMainModel` resolution chain | R: chain absent; `maxRetries` V | b — native resolution chain |
| `classifier-retries` | classifier-tuning | Retries default env | regex JS | `maxRetries` | V multi (6 L1) | b — native default getter |
| `auto-mode-helper-gate` | auto-mode | Provider helper bypass | regex JS | `firstParty`/`anthropicAws`, env | V: `firstParty` 24 L1 + 1 U16; `anthropicAws` 3; env `@0x168da` | b — native helper; env partial |
| `auto-mode-inline-gate` | auto-mode | Inline provider predicate bypass | AST | `firstParty`, `claude-sonnet-4-6` | V: `firstParty` multi; model ids present | b — native inline predicate |
| `theme-logo-rgb` | theme | RGB dark brand green | regex + AOT | `rgb(215,119,87)` | V `@0x4653b0` header len 15 L1 | a — AOT existing |
| `theme-logo-ansi` | theme | ANSI redBright -> greenBright | regex JS | `ansi:redBright` | V `@0x480191` header len 14 L1 | c — unequal length (14 vs 16) |
| `theme-claude-rgb-dark` | theme | Claude key color dark | regex JS | `rgb(215,119,87)` | V, same record as `theme-logo-rgb` | a — alias only; overlaps |
| `theme-claude-rgb-light` | theme | Claude light green | regex + AOT | `rgb(255,153,51)` | V `@0x480656` header len 15 L1 | a — AOT existing |
| `theme-shimmer-rgb` | theme | Shimmer green | regex + AOT | `rgb(235,159,127)` or `rgb(245,149,117)` | V `@0x465392` len 16; `@0x4801cd` len 16 | a — two AOT descriptors |
| `theme-shimmer-rgb-light` | theme | Shimmer light green | regex + AOT | `rgb(255,183,101)` | V `@0x480499` header len 16 L1 | a — AOT existing |
| `theme-hex` | theme | Hex brand green | regex + AOT | `#da7756` | V `@0x505752` placed len 7 L1 | a — AOT existing |
| `theme-claude-ansi` | theme | Claude ANSI green | regex JS | `ansi:redBright` | V, same record as `theme-logo-ansi` | c — unequal length |
| `theme-shimmer-ansi` | theme | Shimmer ANSI green | regex JS | `ansi:yellowBright` | V `@0x480160` header len 17 L1 | c — unequal length (17 vs 16) |
| `theme-brief-rgb-dark` | theme | Brief dark green | regex JS | `rgb(215,119,87)` | V, same record as `theme-logo-rgb` | a — alias only; overlaps |
| `theme-brief-rgb-light` | theme | Brief light green | regex JS | `rgb(255,153,51)` | V, same record as `theme-claude-rgb-light` | a — alias only; overlaps |
| `theme-brief-ansi` | theme | Brief ANSI green | regex JS | `ansi:redBright` | V, same record | c — unequal length |
| `wiggly-dove` | wiggly-dove | Block Git/environment collection | AST + AOT rename | `tengu_wiggly_dove` | V `@0x28dee6` placed len 17 L1 | a — AOT rename; partial semantics |
| `geo-stego-date` | geo-neutralize | Neutralize date apostrophe/separator | AST | `Today` + `s date is ` template | V: `Today` `@0x3fa376`, `s date is ` `@0x3fa37c` L1 | b — native template builder |
| `geo-detect-probe` | geo-neutralize | Disable 3-axis geo detection | regex JS | `Asia/Shanghai`, `Asia/Urumqi` | A both; nearest generic `timeZone` `@0x84dad`, `DateTimeFormat` `@0x84e25` | c — target gone in 2.1.346 |
| `geo-apostrophe-stego` | geo-neutralize | Force ASCII apostrophe | regex JS | U+2019 / U+02BC / U+02B9 returns | R: chars occur only embedded (13 / 2 / 2); no 1-char records | c — no unique string target |
| `remove-cyber-risk` | cyber-risk | Blank CYBER_RISK_INSTRUCTION | regex + AOT blank | `IMPORTANT: Assist with authorized security testing` | V `@0xb943dc` longstring len 459 L1 | a — baseline |
| `remove-url-restriction` | url-restriction | Blank URL paragraph | regex + AOT blank | `IMPORTANT: You must NEVER generate or guess URLs` | V `@0x40ac66` longstring len 216 L1 | a — baseline |
| `remove-cautious-actions` | cautious-actions | Blank cautious section | regex + AOT blank | `# Executing actions with care` | V `@0xb87ace` longstring len 3583 U16 | a — baseline |
| `remove-not-logged-in` | not-logged-in | Blank notice | regex + AOT blank | `Not logged in. Run claude auth login to authenticate.` | V `@0xa58aea` placed len 53 L1 | a — baseline |
| `attachment-filter-bypass` | message-filter | Bypass non-ant attachment filter | regex JS | `hook_additional_context` guard | V `@0x1afb9` L1 (1); guard shape absent | b — native filter |
| `message-filter-legacy` | message-filter | Legacy ternary bypass | regex JS | `fn()!=="ant"?...` | A (legacy <=2.1.91 shape) | c — version |
| `message-filter-s8` | message-filter | Flip s_8 guard | regex JS | `if(fn()==="ant") return _` | N/A (code); `ant` generic | b — native guard |
| `remote-settings-off` | remote-settings | Ignore enterprise settings | AST + AOT rename | `remote-settings.json` | V `@0x1df328` placed len 20 L1 | a — AOT path rename; partial semantics |
| `theme-shimmer-rgb-alt` | theme (AOT-only) | Shimmer alt green | AOT | `rgb(245,149,117)` | V `@0x4801cd` header len 16 L1 | a — AOT existing |
| `theme-hex-svg` | theme (AOT-only) | SVG hex green | AOT | `#d77757` | V multi: 26 uses in two SVG longstrings | a — AOT existing; non-surgical |

## 4. Class (a) — string-edit feasible now: 16 ids

| Id | Anchor (Text-relative) | Record | Bytes | Operation |
|---|---|---|---|---|
| `theme-logo-rgb` | `rgb(215,119,87)` `@0x4653b0` | header, 15 L1 | 15 | replace with `rgb(34,197, 94)` |
| `theme-claude-rgb-light` | `rgb(255,153,51)` `@0x480656` | header, 15 L1 | 15 | replace with `rgb(22,163, 74)` |
| `theme-shimmer-rgb` | `rgb(235,159,127)` `@0x465392` | header, 16 L1 | 16 | replace with `rgb(74, 222,128)` |
| `theme-shimmer-rgb-alt` | `rgb(245,149,117)` `@0x4801cd` | header, 16 L1 | 16 | replace with `rgb(74, 222,128)` |
| `theme-shimmer-rgb-light` | `rgb(255,183,101)` `@0x480499` | header, 16 L1 | 16 | replace with `rgb(34, 197, 94)` |
| `theme-hex` | `#da7756` `@0x505752` | placed, 7 L1 | 7 | replace with `#22c55e` |
| `theme-hex-svg` | `#d77757` (26 uses in two SVGs) | longstring: `0x2704ba` len 6628; `0x57f7a4` len 3348 | 7 each | replace with `#22c55e` |
| `wiggly-dove` | `tengu_wiggly_dove` `@0x28dee6` | placed, 17 L1 | 17 | rename to `tengu_wiggly_off_` |
| `remote-settings-off` | `remote-settings.json` `@0x1df328` | placed, 20 L1 | 20 | rename to `remote-disabled.json` |
| `remove-cyber-risk` | `IMPORTANT: Assist with authorized security testing` `@0xb943dc` | longstring, 459 L1 | 459 | blank whole record |
| `remove-url-restriction` | `IMPORTANT: You must NEVER generate or guess URLs` `@0x40ac66` | longstring, 216 L1 | 216 | blank whole record (anchor begins at byte +1) |
| `remove-cautious-actions` | `# Executing actions with care` `@0xb87ace` | longstring, 3583 U16 | 7166 | blank whole record |
| `remove-not-logged-in` | `Not logged in. Run claude auth login to authenticate.` `@0xa58aea` | placed, 53 L1 | 53 | blank whole record |

Three aliases reach the same records: `theme-claude-rgb-dark` and
`theme-brief-rgb-dark` -> `rgb(215,119,87)`; `theme-brief-rgb-light` ->
`rgb(255,153,51)`. They must not be implemented as separate descriptors
alongside `theme-logo-rgb` / `theme-claude-rgb-light`: the overlap check would
fail.

## 5. Class (b) — requires native code patching: 20 ids

| Id | Logic that must change |
|---|---|
| `terminal-reply-fragments` | Renderer `flushIncomplete` timer: inject the helper delay before `setTimeout`/`applyKeysRead` |
| `user-type-ant` | Native USER_TYPE constant (`external` -> `ant`) |
| `computer-use-sub` | Subscription predicate `plan === "max" \|\| plan === "pro"` -> true |
| `computer-use-default` | `pixelValidation.enabled` default -> true |
| `ultraplan` | Slash-command `isEnabled()` -> true |
| `ultrareview-gate` | Gate `config?.enabled === true && ...` -> true |
| `ultrareview-direct` | Direct-literal gate form -> true |
| `computer-use-gate` | Gate `fn() && fn().enabled` -> true |
| `voice-mode` | Voice gate (old `tengu_amber_quartz_disabled` is gone) |
| `classifier-timeout` | Deadline formula floor override |
| `classifier-model` | Classifier model resolution chain |
| `classifier-retries` | `maxRetries` default getter |
| `auto-mode-helper-gate` | Provider predicate (`firstParty`/`anthropicAws`/env) -> true |
| `auto-mode-inline-gate` | Inline provider predicate -> true |
| `restore-search-tools` | Inlined `"true"` comparison in the search-tools guard |
| `geo-stego-date` | Date-string builder (apostrophe/separator choice) |
| `attachment-filter-bypass` | `fn()!=="ant"` attachment filter guard |
| `message-filter-s8` | `if(fn()==="ant") return messages` guard |
| `shell-integration-orig` | Shell-integration generator path (`claude.exe`/`claude` -> `claude.orig`) |
| `tool-result-pairing-recovery` | `ensureToolResultPairing` history scan/synthesis |

## 6. Class (c) — not applicable / no AOT edit needed: 15 ids

| Id | Reason |
|---|---|
| `bun-standalone-executable` | AOT execution model has no `Bun.isStandaloneExecutable` JS guard |
| `growthbook-env-overrides` | Source-bundle lazy getter does not exist in AOT |
| `growthbook-env-overrides-graph` | Source-bundle dead-return fix |
| `growthbook-config-overrides` | Source-bundle config getter |
| `agent-teams`, `agent-teams-graph` | Launcher can set `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1`; `tengu_amber_flint` is already true in `features.json` |
| `update-redirect` | Launcher shim in `install.sh` intercepts `update`/`upgrade` |
| `theme-logo-ansi`, `theme-claude-ansi`, `theme-brief-ansi` | `ansi:redBright` is 14 bytes; `ansi:greenBright` is 16. No valid 14-byte green ANSI token exists |
| `theme-shimmer-ansi` | `ansi:yellowBright` is 17 bytes; greenBright is 16 |
| `macos-cmdv-image-paste` | linux-x64 build; macOS-only and JS-only |
| `geo-detect-probe` | `Asia/Shanghai` and `Asia/Urumqi` absent from 2.1.346 |
| `geo-apostrophe-stego` | No unique apostrophe records; values occur only inside prose |
| `message-filter-legacy` | Legacy <=2.1.91 shape absent |

## 7. GrowthBook and gate conclusions (empirical)

1. **Source-bundle override patches do not exist in AOT.**
   `growthbook-env-overrides`, `growthbook-env-overrides-graph`, and
   `growthbook-config-overrides` target lazy getters in the source bundle. The
   compiled image contains neither their function shapes nor the dead-return
   identifier (`environmentOverridesParsed`). They are class (c) in AOT mode.

2. **The env override surface is read but not honored on 2.1.346.** Five crafted
   `CLAUDE_INTERNAL_FC_OVERRIDES` payloads — including a full local
   `features.json` with `USER_TYPE=ant` — left ten captured request bodies
   byte-identical (model, `max_tokens`, tool list, every system-prompt block
   length and SHA-256, `cache_control`, beta header). The env literal is touched
   at runtime (167 hardware-watchpoint hits), but no verified native fix site
   exists. Do not rely on env-supplied GrowthBook overrides for semantics on this
   version; the launcher still supplies the variable, and it is inert.

3. **Gate defaults compile to native immediates.** `!0` / `!1` defaults in gate
   functions are not Text strings and cannot be changed by a string edit.

4. **GrowthBook flag keys are dynamic strings.** A same-length rename in `Text`
   redirects the lookup. The one verified pattern: `tengu_review_bughunter_config`
   (29 bytes) -> `tengu_review_bughunter_confi9`, with `features.json` supplying
   `{"enabled": true}` under the alias. This is a proposal, not a shipped patch,
   and it requires the alias entry in `features.json`. It is the only string-level
   gate trick available because the lookup itself is by string.

5. **Some gates need no patch at all.** `agent-teams` (`tengu_amber_flint`)
   already defaults true in `features.json` and its env switch
   `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS` is launcher-controllable. `voice-mode`'s
   old kill-switch key `tengu_amber_quartz_disabled` is absent in 2.1.346 — the
   nearest keys (`tengu_quartz_pipit`, `tengu_quartz_thimble`) are unrelated — so
   no alias target exists without first discovering the new native gate.

6. **Launcher / env layer vs the binary.**

| Registry patch | Layer that already handles it | Evidence |
|---|---|---|
| `update-redirect` | `install.sh` AOT launcher shim | shim checks `sub === 'update' \|\| 'upgrade'` and `__clawgodPatches['update-redirect']`, then runs `install.sh` |
| Native background updater | `cli.cjs` | `process.env.DISABLE_AUTOUPDATER = '1'` |
| `agent-teams` / `agent-teams-graph` | launcher env | set `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS`; GB flag `tengu_amber_flint` is true in `features.json` |
| `auto-mode-helper-gate` | launcher env (partial) | `CLAUDE_CODE_ENABLE_AUTO_MODE` is read; satisfies the helper branch, but the inline gate can still block third-party providers |
| `growthbook-env-overrides*` | launcher env (inert on 2.1.346) | `cli.cjs` supplies `CLAUDE_INTERNAL_FC_OVERRIDES` from `features.json`; see conclusion 2 |
| `bun-standalone-executable` | execution model | AOT binary is spawned directly; no Bun JS runtime guard |
| `restore-search-tools` | env alone insufficient | the env name survives, but the guard compares an inlined literal; native patch needed |
| telemetry suppression | `cli.cjs` only in lean-max | `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` is set only when `.lean-max` exists and `.lean-disabled` does not |

## 8. Native-code conclusions

- Native code references strings by **SID/CID immediates and property stubs,
  never by pointer**. The 305 MB file contains zero 8-byte or 4-byte VA
  references to the prompt or override literals.
- SID/CID values are bundler-assigned and **not stable across builds**, so a
  native patch keyed on them is version-specific. The stable way to locate a
  site is a textual anchor plus structural validation, not an offset or id.
- The legacy GrowthBook early-return shape has **no branch to flip** in this
  build. No native patch is proposed for the three GrowthBook ids.
- **Short generic literals are not addressable.** `external`, `ant`, and `true`
  have no unique standalone record (or none at all); `true` is byte-identical
  everywhere. `user-type-ant`, `message-filter-s8`, and `restore-search-tools`
  therefore cannot be implemented as string replacements even where their
  surrounding logic is visible.
- Gate predicates are compiled inline; changing them means finding the branch and
  rewriting instructions, which is out of scope for an in-place string patcher.

## 9. Cross-version hazards

1. **Theme channel collapse.** In the JS bundle, distinct patch ids are
   distinguished by their surrounding object key (`clawd_body:`, `claude:`,
   `briefLabelClaude:`). In AOT the key strings are separate records while the
   color value is one shared record: `rgb(215,119,87)` serves `theme-logo-rgb` +
   `theme-claude-rgb-dark` + `theme-brief-rgb-dark`; `rgb(255,153,51)` serves
   `theme-claude-rgb-light` + `theme-brief-rgb-light`; `ansi:redBright` serves
   the three ANSI ids. Implementing more than one descriptor per shared span
   violates the overlap check.
2. **ANSI replacement length mismatch.** `ansi:redBright` is 14 bytes,
   `ansi:yellowBright` 17, `ansi:greenBright` 16. No equal-length green token
   exists; ANSI green theming needs record relocation or native/asset editing.
   The import-time equal-length guard rejects `ansi:greenBright` as a `to` value.
3. **`#d77757` is duplicated across two SVG literals.** 26 occurrences: 13 in the
   6,628-byte `Clawd` SVG and 13 in a second 3,348-byte SVG. A single
   all-occurrences replacement is semantically consistent today but
   non-surgical; it cannot distinguish an unrelated `#d77757` added later.
   `#da7756` is a different, unique token and safe.
4. **Identity variants are three records, not one.** On 2.1.346 linux-x64 they
   are at `0x28e710` (94-byte header), `0x28e7ac` (57-byte header), and
   `0xcce1dc` (inside a 547-character UTF-16 multi-worker coordinator prompt). A
   phrase-anchored patch hits all three; use the full 57/62/94-character
   sentences to select individual variants.
5. **Update notices are duplicated and version-baked.** `Successfully updated`
   occurs in three placed records (21, 45, 32 chars); `Update available` in three
   (the first is a 25-char record containing the version); `Auto-update failed`
   in three, of which the tightest is 25 chars. Decide per record: a bare anchor
   can blank the wrong amount because `blankRecord` chooses the tightest
   covering record.
6. **Offsets are build-specific.** Every offset in this note is a 2.1.346
   example. Patches must anchor on literal content and validate the inferred
   record, not assume a stable offset.

## 10. Further patch candidates

The archived map carries 20 ranked proposals with anchors, equal-length
replacements, and risk. Highest value/risk for a local harness:

- `identity-neutral-*` — equal-length replacements for the three
  self-identification headers (57 / 62 / 94 chars).
- `gate-agent-teams-env` — launcher env, no binary edit.
- `remove-product-ad` — blank the 144-char product ad.
- `gate-alias-ultrareview` — the 29-byte GrowthBook alias rename above.
- `hide-update-*` — blank the update notices.

Two proposals (`The most recent Claude models…`, `Installing update`) are not
covered by any string record on 2.1.346 and need a raw-range descriptor outside
the record model. The archive also lists six candidates that were considered and
deliberately not proposed (including the privacy guard, which conflicts with the
no-exfiltration constraint).

## 11. Open risks

1. `blankRecord` and unreferenced-LongStrings enumeration are resolver
   requirements; the four prompt patches depend on both. The reference
   implementation is the autoresolver PR.
2. LongStrings tuples and header records carry no `is16Bit` flag. The resolver
   must sniff UTF-16 vs Latin-1 before choosing the blank fill; otherwise the
   3,583-character cautious record would be blanked with the wrong byte pattern.
3. `remote-settings-off` and `wiggly-dove` are string renames, not semantic
   gate-offs. They weaken the target behavior but do not reproduce the JS patch's
   logic; treat them as best-effort until verified live.
4. Relocatable builds (macOS ARM64, Windows x64) store `StringHeaders` as 8-byte
   compact entries and skip entries longer than 255 characters. A `blankRecord`
   anchor inside such a string may not resolve through headers there; verify
   per-platform record coverage before shipping a cross-platform patch.
5. Version-baked literals change every release. Prefer stable anchors and let
   `blankRecord` choose the tightest record; never key a patch on an offset.
