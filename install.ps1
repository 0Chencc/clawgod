#Requires -Version 5.1
<#
.SYNOPSIS
    ClawGod Installer for Windows
.DESCRIPTION
    Downloads Claude Code from npm, applies feature unlock patches,
    and replaces the 'claude' command with the patched version.
.EXAMPLE
    irm clawgod.0chen.cc/install.ps1 | iex
    # or
    .\install.ps1
    .\install.ps1 -Version 2.1.89
    .\install.ps1 -NoUpgrade
    .\install.ps1 -TolerateStale
    .\install.ps1 -Uninstall
#>
param(
    [string]$Version = "latest",
    [switch]$NoUpgrade,
    [switch]$TolerateStale,
    [switch]$Uninstall,
    [switch]$LeanOff,
    [switch]$LeanOn,
    [switch]$LeanMax
)

$ErrorActionPreference = "Stop"

if ($env:CLAWGOD_VERSION -and $Version -eq "latest") { $Version = $env:CLAWGOD_VERSION }
if ($env:CLAWGOD_NO_UPGRADE -eq "1") { $NoUpgrade = [switch]$true }
if ($env:CLAWGOD_TOLERATE_STALE -eq "1") { $TolerateStale = [switch]$true }
if ($env:CLAWGOD_LEAN_OFF -eq "1") { $LeanOff = [switch]$true }
if ($env:CLAWGOD_LEAN_ON -eq "1") { $LeanOn = [switch]$true }
if ($env:CLAWGOD_LEAN_MAX -eq "1") { $LeanMax = [switch]$true }

$ClawDir = Join-Path $env:USERPROFILE ".clawgod"
$BinDir  = Join-Path $env:USERPROFILE ".local\bin"
$ClawSelfVersion = "0.0.0-dev"  # injected by release workflow from git tag

# --- Colors -----------------------------------------------------------

function Write-OK($msg)   { Write-Host "  $([char]0x2713) $msg" -ForegroundColor Green }
function Write-Err($msg)  { Write-Host "  $([char]0x2717) $msg" -ForegroundColor Red }
function Write-Warn($msg) { Write-Host "  ! $msg" -ForegroundColor Yellow }
function Write-Dim($msg)  { Write-Host "  $msg" -ForegroundColor DarkGray }

Write-Host ""
Write-Host "  ClawGod Installer" -ForegroundColor White -NoNewline
Write-Host " (Windows)" -ForegroundColor DarkGray
Write-Host ""

# --- Uninstall --------------------------------------------------------

if ($Uninstall) {
    # Restore original claude
    $claudeOrig = Join-Path $BinDir "claude.orig.cmd"
    $claudeCmd  = Join-Path $BinDir "claude.cmd"
    if (Test-Path $claudeOrig) {
        Move-Item -Force $claudeOrig $claudeCmd
        Write-OK "Original claude restored"
    } elseif ((Test-Path $claudeCmd) -and (Select-String -Path $claudeCmd -Pattern "clawgod" -Quiet -ErrorAction SilentlyContinue)) {
        Remove-Item -Force $claudeCmd
        Write-OK "Removed ClawGod launcher ($claudeCmd)"
    }
    # Also check for .exe backup
    $claudeExeOrig = Join-Path $BinDir "claude.orig.exe"
    $claudeExe     = Join-Path $BinDir "claude.exe"
    if (Test-Path $claudeExeOrig) {
        Move-Item -Force $claudeExeOrig $claudeExe
        Write-OK "Original claude.exe restored"
    }
    # Remove explicit clawgod alias
    $clawgodCmd = Join-Path $BinDir "clawgod.cmd"
    if (Test-Path $clawgodCmd) {
        Remove-Item -Force $clawgodCmd
        Write-OK "Removed clawgod alias"
    }

    foreach ($f in @("cli.js","cli.cjs","cli.original.js","cli.original.cjs","cli.original.js.bak","cli.original.cjs.bak","source-backup.json","aot-manifest.json","claude.aot.exe","claude.aot.orig.exe","patch.js","patch.mjs","ast-patches.mjs","aot-patches.mjs","acorn.mjs","acorn.LICENSE","extract-natives.mjs","post-process.mjs","repatch.mjs","startup-check.cjs","startup-check.log","openai-proxy.cjs","feature-gates.cjs","runtime-helpers.cjs","bun-ant-shim.cjs","clawgod-import.exe","claude.staged.exe",".source-version","node_modules","bun-runtime","vendor","bunfs","pathmap.json")) {
        $p = Join-Path $ClawDir $f
        if (Test-Path $p) { Remove-Item -Recurse -Force $p }
    }
    Write-OK "ClawGod uninstalled"
    Write-Host ""
    Write-Dim "Restart your terminal for changes to take effect."
    Write-Host ""
    exit 0
}

# --- Prerequisites ----------------------------------------------------

try { $null = Get-Command node -ErrorAction Stop }
catch {
    Write-Err "Node.js is required (>= 18) for the patcher. Install from https://nodejs.org"
    exit 1
}

$nodeVer = [int](node -e "console.log(process.versions.node.split('.')[0])")
if ($nodeVer -lt 18) {
    Write-Err "Node.js >= 18 required (found v$nodeVer)"
    exit 1
}

# --- Ensure Bun (runtime that executes the patched cli.js) ------------

$BunBin = $null
try { $BunBin = (Get-Command bun -ErrorAction Stop).Source } catch {}
if (-not $BunBin) {
    $homeBun = Join-Path $env:USERPROFILE ".bun\bin\bun.exe"
    if (Test-Path $homeBun) { $BunBin = $homeBun }
}
if (-not $BunBin) {
    Write-Dim "Installing Bun (required runtime for v2.1.113+ cli.js) ..."
    try {
        Invoke-Expression "$(Invoke-RestMethod https://bun.sh/install.ps1)" 2>$null | Out-Null
    } catch {}
    $BunBin = Join-Path $env:USERPROFILE ".bun\bin\bun.exe"
    if (-not (Test-Path $BunBin)) {
        Write-Err "Bun installation failed. Install manually: https://bun.sh/install"
        exit 1
    }
}

# Resolve bun.ps1 -> bun.exe. When Bun is installed via `npm install -g bun`,
# Get-Command returns a .ps1 wrapper script. A .cmd launcher cannot invoke .ps1
# directly -- Windows opens the file association dialog instead of executing it.
# Probe known install paths instead of parsing wrapper scripts.
if ($BunBin -and $BunBin -match '\.ps1$') {
    $resolved = $null
    $bunDir = Split-Path $BunBin
    # 1. npm global: bun.ps1 sits next to node_modules/bun/bin/bun.exe
    $cand = Join-Path $bunDir "node_modules\bun\bin\bun.exe"
    if (Test-Path $cand) { $resolved = $cand }
    # 2. bun.sh official install
    if (-not $resolved) {
        $cand = Join-Path $env:USERPROFILE ".bun\bin\bun.exe"
        if (Test-Path $cand) { $resolved = $cand }
    }
    # 3. Scoop: shim exe lives in ~/scoop/shims/
    if (-not $resolved) {
        $cand = Join-Path $env:USERPROFILE "scoop\shims\bun.exe"
        if (Test-Path $cand) { $resolved = $cand }
    }
    # 4. Chocolatey: typically in C:\ProgramData\chocolatey\bin\
    if (-not $resolved) {
        $chocoBin = Join-Path $env:ProgramData "chocolatey\bin\bun.exe"
        if (Test-Path $chocoBin) { $resolved = $chocoBin }
    }
    if ($resolved) {
        Write-Dim "Resolved bun.ps1 -> $resolved"
        $BunBin = $resolved
    } else {
        Write-Warn "Bun resolved to .ps1 wrapper ($BunBin). The launcher may not work."
        Write-Warn "Consider installing Bun via bun.sh/install.ps1 for a native bun.exe."
    }
}
Write-OK "Bun: $(& $BunBin --version)"

# --- Bun version pre-flight -------------------------------------------
# Anthropic builds the native binary with Bun's canary channel; stable
# bun.sh trails by one version. Bun < 1.3.14 panics on cli.original.cjs
# with "Expected CommonJS module to have a function wrapper". Refuse
# early -- no npm download / no patch / no late sanity surprise where
# PowerShell's NativeCommandError display buries the friendly message.
# Bump $MinBunVersion when Anthropic moves the embedded Bun forward
# again.

$MinBunVersion = '1.3.14'
$BunVersionRaw = ''
try {
    $bunOut = & $BunBin --version 2>$null | Select-Object -First 1
    if ($bunOut) { $BunVersionRaw = "$bunOut".Trim() }
} catch {}
$BunVersionNum = ($BunVersionRaw -split '-')[0]
$BunVersionOk = $false
try {
    if ($BunVersionNum) {
        $BunVersionOk = ([version]$BunVersionNum) -ge ([version]$MinBunVersion)
    }
} catch {}
if (-not $BunVersionOk) {
    Write-Host ""
    Write-Err "Bun $BunVersionRaw is below the required minimum ($MinBunVersion)."
    Write-Err ""
    Write-Err "  Anthropic builds claude-code with Bun's canary channel. Older Bun"
    Write-Err "  panics on cli.original.cjs with 'Expected CommonJS module to have"
    Write-Err "  a function wrapper'. This is a hard requirement, not a warning."
    Write-Err ""
    Write-Err "  Upgrade with one of:"
    Write-Err "    bun upgrade --canary"
    Write-Err "    powershell -c ""iex & {`$(irm https://bun.sh/install.ps1)} -Version canary"""
    Write-Err ""
    Write-Err "  If your bun is from scoop (the binary is behind a shim and refuses"
    Write-Err "  to self-replace, so 'bun upgrade' silently hangs):"
    Write-Err "    scoop uninstall bun"
    Write-Err "    irm https://bun.sh/install.ps1 | iex"
    Write-Err "    bun upgrade --canary"
    Write-Err ""
    Write-Err "  Then re-run this installer."
    exit 1
}

# --- ripgrep prerequisite (search/grep tool) --------------------------
# Hard prerequisite -- without rg the Grep tool inside Claude Code fails.

try {
    $rgPath = (Get-Command rg -ErrorAction Stop).Source
    Write-OK "ripgrep: $rgPath"
}
catch {
    Write-Err "ripgrep (rg) is required but not found in PATH."
    Write-Err "  Claude Code's Grep tool will not function without it."
    Write-Err ""
    Write-Err "  Install: winget install BurntSushi.ripgrep.MSVC"
    Write-Err "       or: scoop install ripgrep"
    Write-Err "       or: choco install ripgrep"
    Write-Err ""
    Write-Err "  Re-run this script after installing rg."
    exit 1
}

New-Item -ItemType Directory -Force -Path $ClawDir | Out-Null
@'
// This file was generated. Do not modify manually!
var astralIdentifierCodes = [509, 0, 227, 0, 150, 4, 294, 9, 1368, 2, 2, 1, 6, 3, 41, 2, 5, 0, 166, 1, 574, 3, 9, 9, 7, 9, 32, 4, 318, 1, 78, 5, 71, 10, 50, 3, 123, 2, 54, 14, 32, 10, 3, 1, 11, 3, 46, 10, 8, 0, 46, 9, 7, 2, 37, 13, 2, 9, 6, 1, 45, 0, 13, 2, 49, 13, 9, 3, 2, 11, 83, 11, 7, 0, 3, 0, 158, 11, 6, 9, 7, 3, 56, 1, 2, 6, 3, 1, 3, 2, 10, 0, 11, 1, 3, 6, 4, 4, 68, 8, 2, 0, 3, 0, 2, 3, 2, 4, 2, 0, 15, 1, 83, 17, 10, 9, 5, 0, 82, 19, 13, 9, 214, 6, 3, 8, 28, 1, 83, 16, 16, 9, 82, 12, 9, 9, 7, 19, 58, 14, 5, 9, 243, 14, 166, 9, 71, 5, 2, 1, 3, 3, 2, 0, 2, 1, 13, 9, 120, 6, 3, 6, 4, 0, 29, 9, 41, 6, 2, 3, 9, 0, 10, 10, 47, 15, 199, 7, 137, 9, 54, 7, 2, 7, 17, 9, 57, 21, 2, 13, 123, 5, 4, 0, 2, 1, 2, 6, 2, 0, 9, 9, 49, 4, 2, 1, 2, 4, 9, 9, 55, 9, 266, 3, 10, 1, 2, 0, 49, 6, 4, 4, 14, 10, 5350, 0, 7, 14, 11465, 27, 2343, 9, 87, 9, 39, 4, 60, 6, 26, 9, 535, 9, 470, 0, 2, 54, 8, 3, 82, 0, 12, 1, 19628, 1, 4178, 9, 519, 45, 3, 22, 543, 4, 4, 5, 9, 7, 3, 6, 31, 3, 149, 2, 1418, 49, 513, 54, 5, 49, 9, 0, 15, 0, 23, 4, 2, 14, 1361, 6, 2, 16, 3, 6, 2, 1, 2, 4, 101, 0, 161, 6, 10, 9, 357, 0, 62, 13, 499, 13, 245, 1, 2, 9, 233, 0, 3, 0, 8, 1, 6, 0, 475, 6, 110, 6, 6, 9, 4759, 9, 787719, 239];

// This file was generated. Do not modify manually!
var astralIdentifierStartCodes = [0, 11, 2, 25, 2, 18, 2, 1, 2, 14, 3, 13, 35, 122, 70, 52, 268, 28, 4, 48, 48, 31, 14, 29, 6, 37, 11, 29, 3, 35, 5, 7, 2, 4, 43, 157, 19, 35, 5, 35, 5, 39, 9, 51, 13, 10, 2, 14, 2, 6, 2, 1, 2, 10, 2, 14, 2, 6, 2, 1, 4, 51, 13, 310, 10, 21, 11, 7, 25, 5, 2, 41, 2, 8, 70, 5, 3, 0, 2, 43, 2, 1, 4, 0, 3, 22, 11, 22, 10, 30, 66, 18, 2, 1, 11, 21, 11, 25, 7, 25, 39, 55, 7, 1, 65, 0, 16, 3, 2, 2, 2, 28, 43, 28, 4, 28, 36, 7, 2, 27, 28, 53, 11, 21, 11, 18, 14, 17, 111, 72, 56, 50, 14, 50, 14, 35, 39, 27, 10, 22, 251, 41, 7, 1, 17, 5, 57, 28, 11, 0, 9, 21, 43, 17, 47, 20, 28, 22, 13, 52, 58, 1, 3, 0, 14, 44, 33, 24, 27, 35, 30, 0, 3, 0, 9, 34, 4, 0, 13, 47, 15, 3, 22, 0, 2, 0, 36, 17, 2, 24, 20, 1, 64, 6, 2, 0, 2, 3, 2, 14, 2, 9, 8, 46, 39, 7, 3, 1, 3, 21, 2, 6, 2, 1, 2, 4, 4, 0, 19, 0, 13, 4, 31, 9, 2, 0, 3, 0, 2, 37, 2, 0, 26, 0, 2, 0, 45, 52, 19, 3, 21, 2, 31, 47, 21, 1, 2, 0, 185, 46, 42, 3, 37, 47, 21, 0, 60, 42, 14, 0, 72, 26, 38, 6, 186, 43, 117, 63, 32, 7, 3, 0, 3, 7, 2, 1, 2, 23, 16, 0, 2, 0, 95, 7, 3, 38, 17, 0, 2, 0, 29, 0, 11, 39, 8, 0, 22, 0, 12, 45, 20, 0, 19, 72, 200, 32, 32, 8, 2, 36, 18, 0, 50, 29, 113, 6, 2, 1, 2, 37, 22, 0, 26, 5, 2, 1, 2, 31, 15, 0, 24, 43, 261, 18, 16, 0, 2, 12, 2, 33, 125, 0, 80, 921, 103, 110, 18, 195, 2637, 96, 16, 1071, 18, 5, 26, 3994, 6, 582, 6842, 29, 1763, 568, 8, 30, 18, 78, 18, 29, 19, 47, 17, 3, 32, 20, 6, 18, 433, 44, 212, 63, 33, 24, 3, 24, 45, 74, 6, 0, 67, 12, 65, 1, 2, 0, 15, 4, 10, 7381, 42, 31, 98, 114, 8702, 3, 2, 6, 2, 1, 2, 290, 16, 0, 30, 2, 3, 0, 15, 3, 9, 395, 2309, 106, 6, 12, 4, 8, 8, 9, 5991, 84, 2, 70, 2, 1, 3, 0, 3, 1, 3, 3, 2, 11, 2, 0, 2, 6, 2, 64, 2, 3, 3, 7, 2, 6, 2, 27, 2, 3, 2, 4, 2, 0, 4, 6, 2, 339, 3, 24, 2, 24, 2, 30, 2, 24, 2, 30, 2, 24, 2, 30, 2, 24, 2, 30, 2, 24, 2, 7, 1845, 30, 7, 5, 262, 61, 147, 44, 11, 6, 17, 0, 322, 29, 19, 43, 485, 27, 229, 29, 3, 0, 208, 30, 2, 2, 2, 1, 2, 6, 3, 4, 10, 1, 225, 6, 2, 3, 2, 1, 2, 14, 2, 196, 60, 67, 8, 0, 1205, 3, 2, 26, 2, 1, 2, 0, 3, 0, 2, 9, 2, 3, 2, 0, 2, 0, 7, 0, 5, 0, 2, 0, 2, 0, 2, 2, 2, 1, 2, 0, 3, 0, 2, 0, 2, 0, 2, 0, 2, 0, 2, 1, 2, 0, 3, 3, 2, 6, 2, 3, 2, 3, 2, 0, 2, 9, 2, 16, 6, 2, 2, 4, 2, 16, 4421, 42719, 33, 4381, 3, 5773, 3, 7472, 16, 621, 2467, 541, 1507, 4938, 6, 8489];

// This file was generated. Do not modify manually!
var nonASCIIidentifierChars = "\u200c\u200d\xb7\u0300-\u036f\u0387\u0483-\u0487\u0591-\u05bd\u05bf\u05c1\u05c2\u05c4\u05c5\u05c7\u0610-\u061a\u064b-\u0669\u0670\u06d6-\u06dc\u06df-\u06e4\u06e7\u06e8\u06ea-\u06ed\u06f0-\u06f9\u0711\u0730-\u074a\u07a6-\u07b0\u07c0-\u07c9\u07eb-\u07f3\u07fd\u0816-\u0819\u081b-\u0823\u0825-\u0827\u0829-\u082d\u0859-\u085b\u0897-\u089f\u08ca-\u08e1\u08e3-\u0903\u093a-\u093c\u093e-\u094f\u0951-\u0957\u0962\u0963\u0966-\u096f\u0981-\u0983\u09bc\u09be-\u09c4\u09c7\u09c8\u09cb-\u09cd\u09d7\u09e2\u09e3\u09e6-\u09ef\u09fe\u0a01-\u0a03\u0a3c\u0a3e-\u0a42\u0a47\u0a48\u0a4b-\u0a4d\u0a51\u0a66-\u0a71\u0a75\u0a81-\u0a83\u0abc\u0abe-\u0ac5\u0ac7-\u0ac9\u0acb-\u0acd\u0ae2\u0ae3\u0ae6-\u0aef\u0afa-\u0aff\u0b01-\u0b03\u0b3c\u0b3e-\u0b44\u0b47\u0b48\u0b4b-\u0b4d\u0b55-\u0b57\u0b62\u0b63\u0b66-\u0b6f\u0b82\u0bbe-\u0bc2\u0bc6-\u0bc8\u0bca-\u0bcd\u0bd7\u0be6-\u0bef\u0c00-\u0c04\u0c3c\u0c3e-\u0c44\u0c46-\u0c48\u0c4a-\u0c4d\u0c55\u0c56\u0c62\u0c63\u0c66-\u0c6f\u0c81-\u0c83\u0cbc\u0cbe-\u0cc4\u0cc6-\u0cc8\u0cca-\u0ccd\u0cd5\u0cd6\u0ce2\u0ce3\u0ce6-\u0cef\u0cf3\u0d00-\u0d03\u0d3b\u0d3c\u0d3e-\u0d44\u0d46-\u0d48\u0d4a-\u0d4d\u0d57\u0d62\u0d63\u0d66-\u0d6f\u0d81-\u0d83\u0dca\u0dcf-\u0dd4\u0dd6\u0dd8-\u0ddf\u0de6-\u0def\u0df2\u0df3\u0e31\u0e34-\u0e3a\u0e47-\u0e4e\u0e50-\u0e59\u0eb1\u0eb4-\u0ebc\u0ec8-\u0ece\u0ed0-\u0ed9\u0f18\u0f19\u0f20-\u0f29\u0f35\u0f37\u0f39\u0f3e\u0f3f\u0f71-\u0f84\u0f86\u0f87\u0f8d-\u0f97\u0f99-\u0fbc\u0fc6\u102b-\u103e\u1040-\u1049\u1056-\u1059\u105e-\u1060\u1062-\u1064\u1067-\u106d\u1071-\u1074\u1082-\u108d\u108f-\u109d\u135d-\u135f\u1369-\u1371\u1712-\u1715\u1732-\u1734\u1752\u1753\u1772\u1773\u17b4-\u17d3\u17dd\u17e0-\u17e9\u180b-\u180d\u180f-\u1819\u18a9\u1920-\u192b\u1930-\u193b\u1946-\u194f\u19d0-\u19da\u1a17-\u1a1b\u1a55-\u1a5e\u1a60-\u1a7c\u1a7f-\u1a89\u1a90-\u1a99\u1ab0-\u1abd\u1abf-\u1add\u1ae0-\u1aeb\u1b00-\u1b04\u1b34-\u1b44\u1b50-\u1b59\u1b6b-\u1b73\u1b80-\u1b82\u1ba1-\u1bad\u1bb0-\u1bb9\u1be6-\u1bf3\u1c24-\u1c37\u1c40-\u1c49\u1c50-\u1c59\u1cd0-\u1cd2\u1cd4-\u1ce8\u1ced\u1cf4\u1cf7-\u1cf9\u1dc0-\u1dff\u200c\u200d\u203f\u2040\u2054\u20d0-\u20dc\u20e1\u20e5-\u20f0\u2cef-\u2cf1\u2d7f\u2de0-\u2dff\u302a-\u302f\u3099\u309a\u30fb\ua620-\ua629\ua66f\ua674-\ua67d\ua69e\ua69f\ua6f0\ua6f1\ua802\ua806\ua80b\ua823-\ua827\ua82c\ua880\ua881\ua8b4-\ua8c5\ua8d0-\ua8d9\ua8e0-\ua8f1\ua8ff-\ua909\ua926-\ua92d\ua947-\ua953\ua980-\ua983\ua9b3-\ua9c0\ua9d0-\ua9d9\ua9e5\ua9f0-\ua9f9\uaa29-\uaa36\uaa43\uaa4c\uaa4d\uaa50-\uaa59\uaa7b-\uaa7d\uaab0\uaab2-\uaab4\uaab7\uaab8\uaabe\uaabf\uaac1\uaaeb-\uaaef\uaaf5\uaaf6\uabe3-\uabea\uabec\uabed\uabf0-\uabf9\ufb1e\ufe00-\ufe0f\ufe20-\ufe2f\ufe33\ufe34\ufe4d-\ufe4f\uff10-\uff19\uff3f\uff65";

// This file was generated. Do not modify manually!
var nonASCIIidentifierStartChars = "\xaa\xb5\xba\xc0-\xd6\xd8-\xf6\xf8-\u02c1\u02c6-\u02d1\u02e0-\u02e4\u02ec\u02ee\u0370-\u0374\u0376\u0377\u037a-\u037d\u037f\u0386\u0388-\u038a\u038c\u038e-\u03a1\u03a3-\u03f5\u03f7-\u0481\u048a-\u052f\u0531-\u0556\u0559\u0560-\u0588\u05d0-\u05ea\u05ef-\u05f2\u0620-\u064a\u066e\u066f\u0671-\u06d3\u06d5\u06e5\u06e6\u06ee\u06ef\u06fa-\u06fc\u06ff\u0710\u0712-\u072f\u074d-\u07a5\u07b1\u07ca-\u07ea\u07f4\u07f5\u07fa\u0800-\u0815\u081a\u0824\u0828\u0840-\u0858\u0860-\u086a\u0870-\u0887\u0889-\u088f\u08a0-\u08c9\u0904-\u0939\u093d\u0950\u0958-\u0961\u0971-\u0980\u0985-\u098c\u098f\u0990\u0993-\u09a8\u09aa-\u09b0\u09b2\u09b6-\u09b9\u09bd\u09ce\u09dc\u09dd\u09df-\u09e1\u09f0\u09f1\u09fc\u0a05-\u0a0a\u0a0f\u0a10\u0a13-\u0a28\u0a2a-\u0a30\u0a32\u0a33\u0a35\u0a36\u0a38\u0a39\u0a59-\u0a5c\u0a5e\u0a72-\u0a74\u0a85-\u0a8d\u0a8f-\u0a91\u0a93-\u0aa8\u0aaa-\u0ab0\u0ab2\u0ab3\u0ab5-\u0ab9\u0abd\u0ad0\u0ae0\u0ae1\u0af9\u0b05-\u0b0c\u0b0f\u0b10\u0b13-\u0b28\u0b2a-\u0b30\u0b32\u0b33\u0b35-\u0b39\u0b3d\u0b5c\u0b5d\u0b5f-\u0b61\u0b71\u0b83\u0b85-\u0b8a\u0b8e-\u0b90\u0b92-\u0b95\u0b99\u0b9a\u0b9c\u0b9e\u0b9f\u0ba3\u0ba4\u0ba8-\u0baa\u0bae-\u0bb9\u0bd0\u0c05-\u0c0c\u0c0e-\u0c10\u0c12-\u0c28\u0c2a-\u0c39\u0c3d\u0c58-\u0c5a\u0c5c\u0c5d\u0c60\u0c61\u0c80\u0c85-\u0c8c\u0c8e-\u0c90\u0c92-\u0ca8\u0caa-\u0cb3\u0cb5-\u0cb9\u0cbd\u0cdc-\u0cde\u0ce0\u0ce1\u0cf1\u0cf2\u0d04-\u0d0c\u0d0e-\u0d10\u0d12-\u0d3a\u0d3d\u0d4e\u0d54-\u0d56\u0d5f-\u0d61\u0d7a-\u0d7f\u0d85-\u0d96\u0d9a-\u0db1\u0db3-\u0dbb\u0dbd\u0dc0-\u0dc6\u0e01-\u0e30\u0e32\u0e33\u0e40-\u0e46\u0e81\u0e82\u0e84\u0e86-\u0e8a\u0e8c-\u0ea3\u0ea5\u0ea7-\u0eb0\u0eb2\u0eb3\u0ebd\u0ec0-\u0ec4\u0ec6\u0edc-\u0edf\u0f00\u0f40-\u0f47\u0f49-\u0f6c\u0f88-\u0f8c\u1000-\u102a\u103f\u1050-\u1055\u105a-\u105d\u1061\u1065\u1066\u106e-\u1070\u1075-\u1081\u108e\u10a0-\u10c5\u10c7\u10cd\u10d0-\u10fa\u10fc-\u1248\u124a-\u124d\u1250-\u1256\u1258\u125a-\u125d\u1260-\u1288\u128a-\u128d\u1290-\u12b0\u12b2-\u12b5\u12b8-\u12be\u12c0\u12c2-\u12c5\u12c8-\u12d6\u12d8-\u1310\u1312-\u1315\u1318-\u135a\u1380-\u138f\u13a0-\u13f5\u13f8-\u13fd\u1401-\u166c\u166f-\u167f\u1681-\u169a\u16a0-\u16ea\u16ee-\u16f8\u1700-\u1711\u171f-\u1731\u1740-\u1751\u1760-\u176c\u176e-\u1770\u1780-\u17b3\u17d7\u17dc\u1820-\u1878\u1880-\u18a8\u18aa\u18b0-\u18f5\u1900-\u191e\u1950-\u196d\u1970-\u1974\u1980-\u19ab\u19b0-\u19c9\u1a00-\u1a16\u1a20-\u1a54\u1aa7\u1b05-\u1b33\u1b45-\u1b4c\u1b83-\u1ba0\u1bae\u1baf\u1bba-\u1be5\u1c00-\u1c23\u1c4d-\u1c4f\u1c5a-\u1c7d\u1c80-\u1c8a\u1c90-\u1cba\u1cbd-\u1cbf\u1ce9-\u1cec\u1cee-\u1cf3\u1cf5\u1cf6\u1cfa\u1d00-\u1dbf\u1e00-\u1f15\u1f18-\u1f1d\u1f20-\u1f45\u1f48-\u1f4d\u1f50-\u1f57\u1f59\u1f5b\u1f5d\u1f5f-\u1f7d\u1f80-\u1fb4\u1fb6-\u1fbc\u1fbe\u1fc2-\u1fc4\u1fc6-\u1fcc\u1fd0-\u1fd3\u1fd6-\u1fdb\u1fe0-\u1fec\u1ff2-\u1ff4\u1ff6-\u1ffc\u2071\u207f\u2090-\u209c\u2102\u2107\u210a-\u2113\u2115\u2118-\u211d\u2124\u2126\u2128\u212a-\u2139\u213c-\u213f\u2145-\u2149\u214e\u2160-\u2188\u2c00-\u2ce4\u2ceb-\u2cee\u2cf2\u2cf3\u2d00-\u2d25\u2d27\u2d2d\u2d30-\u2d67\u2d6f\u2d80-\u2d96\u2da0-\u2da6\u2da8-\u2dae\u2db0-\u2db6\u2db8-\u2dbe\u2dc0-\u2dc6\u2dc8-\u2dce\u2dd0-\u2dd6\u2dd8-\u2dde\u3005-\u3007\u3021-\u3029\u3031-\u3035\u3038-\u303c\u3041-\u3096\u309b-\u309f\u30a1-\u30fa\u30fc-\u30ff\u3105-\u312f\u3131-\u318e\u31a0-\u31bf\u31f0-\u31ff\u3400-\u4dbf\u4e00-\ua48c\ua4d0-\ua4fd\ua500-\ua60c\ua610-\ua61f\ua62a\ua62b\ua640-\ua66e\ua67f-\ua69d\ua6a0-\ua6ef\ua717-\ua71f\ua722-\ua788\ua78b-\ua7dc\ua7f1-\ua801\ua803-\ua805\ua807-\ua80a\ua80c-\ua822\ua840-\ua873\ua882-\ua8b3\ua8f2-\ua8f7\ua8fb\ua8fd\ua8fe\ua90a-\ua925\ua930-\ua946\ua960-\ua97c\ua984-\ua9b2\ua9cf\ua9e0-\ua9e4\ua9e6-\ua9ef\ua9fa-\ua9fe\uaa00-\uaa28\uaa40-\uaa42\uaa44-\uaa4b\uaa60-\uaa76\uaa7a\uaa7e-\uaaaf\uaab1\uaab5\uaab6\uaab9-\uaabd\uaac0\uaac2\uaadb-\uaadd\uaae0-\uaaea\uaaf2-\uaaf4\uab01-\uab06\uab09-\uab0e\uab11-\uab16\uab20-\uab26\uab28-\uab2e\uab30-\uab5a\uab5c-\uab69\uab70-\uabe2\uac00-\ud7a3\ud7b0-\ud7c6\ud7cb-\ud7fb\uf900-\ufa6d\ufa70-\ufad9\ufb00-\ufb06\ufb13-\ufb17\ufb1d\ufb1f-\ufb28\ufb2a-\ufb36\ufb38-\ufb3c\ufb3e\ufb40\ufb41\ufb43\ufb44\ufb46-\ufbb1\ufbd3-\ufd3d\ufd50-\ufd8f\ufd92-\ufdc7\ufdf0-\ufdfb\ufe70-\ufe74\ufe76-\ufefc\uff21-\uff3a\uff41-\uff5a\uff66-\uffbe\uffc2-\uffc7\uffca-\uffcf\uffd2-\uffd7\uffda-\uffdc";

// These are a run-length and offset encoded representation of the
// >0xffff code points that are a valid part of identifiers. The
// offset starts at 0x10000, and each pair of numbers represents an
// offset to the next range, and then a size of the range.

// Reserved word lists for various dialects of the language

var reservedWords = {
  3: "abstract boolean byte char class double enum export extends final float goto implements import int interface long native package private protected public short static super synchronized throws transient volatile",
  5: "class enum extends super const export import",
  6: "enum",
  strict: "implements interface let package private protected public static yield",
  strictBind: "eval arguments"
};

// And the keywords

var ecma5AndLessKeywords = "break case catch continue debugger default do else finally for function if return switch throw try var while with null true false instanceof typeof void delete new in this";

var keywords$1 = {
  5: ecma5AndLessKeywords,
  "5module": ecma5AndLessKeywords + " export import",
  6: ecma5AndLessKeywords + " const class extends export import super"
};

var keywordRelationalOperator = /^in(stanceof)?$/;

// ## Character categories

var nonASCIIidentifierStart = new RegExp("[" + nonASCIIidentifierStartChars + "]");
var nonASCIIidentifier = new RegExp("[" + nonASCIIidentifierStartChars + nonASCIIidentifierChars + "]");

// This has a complexity linear to the value of the code. The
// assumption is that looking up astral identifier characters is
// rare.
function isInAstralSet(code, set) {
  var pos = 0x10000;
  for (var i = 0; i < set.length; i += 2) {
    pos += set[i];
    if (pos > code) { return false }
    pos += set[i + 1];
    if (pos >= code) { return true }
  }
  return false
}

// Test whether a given character code starts an identifier.

function isIdentifierStart(code, astral) {
  if (code < 65) { return code === 36 }
  if (code < 91) { return true }
  if (code < 97) { return code === 95 }
  if (code < 123) { return true }
  if (code <= 0xffff) { return code >= 0xaa && nonASCIIidentifierStart.test(String.fromCharCode(code)) }
  if (astral === false) { return false }
  return isInAstralSet(code, astralIdentifierStartCodes)
}

// Test whether a given character is part of an identifier.

function isIdentifierChar(code, astral) {
  if (code < 48) { return code === 36 }
  if (code < 58) { return true }
  if (code < 65) { return false }
  if (code < 91) { return true }
  if (code < 97) { return code === 95 }
  if (code < 123) { return true }
  if (code <= 0xffff) { return code >= 0xaa && nonASCIIidentifier.test(String.fromCharCode(code)) }
  if (astral === false) { return false }
  return isInAstralSet(code, astralIdentifierStartCodes) || isInAstralSet(code, astralIdentifierCodes)
}

// ## Token types

// The assignment of fine-grained, information-carrying type objects
// allows the tokenizer to store the information it has about a
// token in a way that is very cheap for the parser to look up.

// All token type variables start with an underscore, to make them
// easy to recognize.

// The `beforeExpr` property is used to disambiguate between regular
// expressions and divisions. It is set on all token types that can
// be followed by an expression (thus, a slash after them would be a
// regular expression).
//
// The `startsExpr` property is used to check if the token ends a
// `yield` expression. It is set on all token types that either can
// directly start an expression (like a quotation mark) or can
// continue an expression (like the body of a string).
//
// `isLoop` marks a keyword as starting a loop, which is important
// to know when parsing a label, in order to allow or disallow
// continue jumps to that label.

var TokenType = function TokenType(label, conf) {
  if ( conf === void 0 ) conf = {};

  this.label = label;
  this.keyword = conf.keyword;
  this.beforeExpr = !!conf.beforeExpr;
  this.startsExpr = !!conf.startsExpr;
  this.isLoop = !!conf.isLoop;
  this.isAssign = !!conf.isAssign;
  this.prefix = !!conf.prefix;
  this.postfix = !!conf.postfix;
  this.binop = conf.binop || null;
  this.updateContext = null;
};

function binop(name, prec) {
  return new TokenType(name, {beforeExpr: true, binop: prec})
}
var beforeExpr = {beforeExpr: true}, startsExpr = {startsExpr: true};

// Map keyword names to token types.

var keywords = {};

// Succinct definitions of keyword token types
function kw(name, options) {
  if ( options === void 0 ) options = {};

  options.keyword = name;
  return keywords[name] = new TokenType(name, options)
}

var types$1 = {
  num: new TokenType("num", startsExpr),
  regexp: new TokenType("regexp", startsExpr),
  string: new TokenType("string", startsExpr),
  name: new TokenType("name", startsExpr),
  privateId: new TokenType("privateId", startsExpr),
  eof: new TokenType("eof"),

  // Punctuation token types.
  bracketL: new TokenType("[", {beforeExpr: true, startsExpr: true}),
  bracketR: new TokenType("]"),
  braceL: new TokenType("{", {beforeExpr: true, startsExpr: true}),
  braceR: new TokenType("}"),
  parenL: new TokenType("(", {beforeExpr: true, startsExpr: true}),
  parenR: new TokenType(")"),
  comma: new TokenType(",", beforeExpr),
  semi: new TokenType(";", beforeExpr),
  colon: new TokenType(":", beforeExpr),
  dot: new TokenType("."),
  question: new TokenType("?", beforeExpr),
  questionDot: new TokenType("?."),
  arrow: new TokenType("=>", beforeExpr),
  template: new TokenType("template"),
  invalidTemplate: new TokenType("invalidTemplate"),
  ellipsis: new TokenType("...", beforeExpr),
  backQuote: new TokenType("`", startsExpr),
  dollarBraceL: new TokenType("${", {beforeExpr: true, startsExpr: true}),

  // Operators. These carry several kinds of properties to help the
  // parser use them properly (the presence of these properties is
  // what categorizes them as operators).
  //
  // `binop`, when present, specifies that this operator is a binary
  // operator, and will refer to its precedence.
  //
  // `prefix` and `postfix` mark the operator as a prefix or postfix
  // unary operator.
  //
  // `isAssign` marks all of `=`, `+=`, `-=` etcetera, which act as
  // binary operators with a very low precedence, that should result
  // in AssignmentExpression nodes.

  eq: new TokenType("=", {beforeExpr: true, isAssign: true}),
  assign: new TokenType("_=", {beforeExpr: true, isAssign: true}),
  incDec: new TokenType("++/--", {prefix: true, postfix: true, startsExpr: true}),
  prefix: new TokenType("!/~", {beforeExpr: true, prefix: true, startsExpr: true}),
  logicalOR: binop("||", 1),
  logicalAND: binop("&&", 2),
  bitwiseOR: binop("|", 3),
  bitwiseXOR: binop("^", 4),
  bitwiseAND: binop("&", 5),
  equality: binop("==/!=/===/!==", 6),
  relational: binop("</>/<=/>=", 7),
  bitShift: binop("<</>>/>>>", 8),
  plusMin: new TokenType("+/-", {beforeExpr: true, binop: 9, prefix: true, startsExpr: true}),
  modulo: binop("%", 10),
  star: binop("*", 10),
  slash: binop("/", 10),
  starstar: new TokenType("**", {beforeExpr: true}),
  coalesce: binop("??", 1),

  // Keyword token types.
  _break: kw("break"),
  _case: kw("case", beforeExpr),
  _catch: kw("catch"),
  _continue: kw("continue"),
  _debugger: kw("debugger"),
  _default: kw("default", beforeExpr),
  _do: kw("do", {isLoop: true, beforeExpr: true}),
  _else: kw("else", beforeExpr),
  _finally: kw("finally"),
  _for: kw("for", {isLoop: true}),
  _function: kw("function", startsExpr),
  _if: kw("if"),
  _return: kw("return", beforeExpr),
  _switch: kw("switch"),
  _throw: kw("throw", beforeExpr),
  _try: kw("try"),
  _var: kw("var"),
  _const: kw("const"),
  _while: kw("while", {isLoop: true}),
  _with: kw("with"),
  _new: kw("new", {beforeExpr: true, startsExpr: true}),
  _this: kw("this", startsExpr),
  _super: kw("super", startsExpr),
  _class: kw("class", startsExpr),
  _extends: kw("extends", beforeExpr),
  _export: kw("export"),
  _import: kw("import", startsExpr),
  _null: kw("null", startsExpr),
  _true: kw("true", startsExpr),
  _false: kw("false", startsExpr),
  _in: kw("in", {beforeExpr: true, binop: 7}),
  _instanceof: kw("instanceof", {beforeExpr: true, binop: 7}),
  _typeof: kw("typeof", {beforeExpr: true, prefix: true, startsExpr: true}),
  _void: kw("void", {beforeExpr: true, prefix: true, startsExpr: true}),
  _delete: kw("delete", {beforeExpr: true, prefix: true, startsExpr: true})
};

// Matches a whole line break (where CRLF is considered a single
// line break). Used to count lines.

var lineBreak = /\r\n?|\n|\u2028|\u2029/;
var lineBreakG = new RegExp(lineBreak.source, "g");

function isNewLine(code) {
  return code === 10 || code === 13 || code === 0x2028 || code === 0x2029
}

function nextLineBreak(code, from, end) {
  if ( end === void 0 ) end = code.length;

  for (var i = from; i < end; i++) {
    var next = code.charCodeAt(i);
    if (isNewLine(next))
      { return i < end - 1 && next === 13 && code.charCodeAt(i + 1) === 10 ? i + 2 : i + 1 }
  }
  return -1
}

var nonASCIIwhitespace = /[\u1680\u2000-\u200a\u202f\u205f\u3000\ufeff]/;

var skipWhiteSpace = /(?:\s|\/\/.*|\/\*[^]*?\*\/)*/g;

var ref = Object.prototype;
var hasOwnProperty = ref.hasOwnProperty;
var toString = ref.toString;

var hasOwn = Object.hasOwn || (function (obj, propName) { return (
  hasOwnProperty.call(obj, propName)
); });

var isArray = Array.isArray || (function (obj) { return (
  toString.call(obj) === "[object Array]"
); });

var regexpCache = Object.create(null);

function wordsRegexp(words) {
  return regexpCache[words] || (regexpCache[words] = new RegExp("^(?:" + words.replace(/ /g, "|") + ")$"))
}

function codePointToString(code) {
  // UTF-16 Decoding
  if (code <= 0xFFFF) { return String.fromCharCode(code) }
  code -= 0x10000;
  return String.fromCharCode((code >> 10) + 0xD800, (code & 1023) + 0xDC00)
}

var loneSurrogate = /(?:[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?:[^\uD800-\uDBFF]|^)[\uDC00-\uDFFF])/;

// These are used when `options.locations` is on, for the
// `startLoc` and `endLoc` properties.

var Position = function Position(line, col) {
  this.line = line;
  this.column = col;
};

Position.prototype.offset = function offset (n) {
  return new Position(this.line, this.column + n)
};

var SourceLocation = function SourceLocation(p, start, end) {
  this.start = start;
  this.end = end;
  if (p.sourceFile !== null) { this.source = p.sourceFile; }
};

// The `getLineInfo` function is mostly useful when the
// `locations` option is off (for performance reasons) and you
// want to find the line/column position for a given character
// offset. `input` should be the code string that the offset refers
// into.

function getLineInfo(input, offset) {
  for (var line = 1, cur = 0;;) {
    var nextBreak = nextLineBreak(input, cur, offset);
    if (nextBreak < 0) { return new Position(line, offset - cur) }
    ++line;
    cur = nextBreak;
  }
}

// A second argument must be given to configure the parser process.
// These options are recognized (only `ecmaVersion` is required):

var defaultOptions = {
  // `ecmaVersion` indicates the ECMAScript version to parse. Must be
  // either 3, 5, 6 (or 2015), 7 (2016), 8 (2017), 9 (2018), 10
  // (2019), 11 (2020), 12 (2021), 13 (2022), 14 (2023), or `"latest"`
  // (the latest version the library supports). This influences
  // support for strict mode, the set of reserved words, and support
  // for new syntax features.
  ecmaVersion: null,
  // `sourceType` indicates the mode the code should be parsed in.
  // Can be either `"script"`, `"module"` or `"commonjs"`. This influences global
  // strict mode and parsing of `import` and `export` declarations.
  sourceType: "script",
  // When set to true, enable strict parsing mode even if `sourceType`
  // is `"script"`.
  strict: false,
  // `onInsertedSemicolon` can be a callback that will be called when
  // a semicolon is automatically inserted. It will be passed the
  // position of the inserted semicolon as an offset, and if
  // `locations` is enabled, it is given the location as a `{line,
  // column}` object as second argument.
  onInsertedSemicolon: null,
  // `onTrailingComma` is similar to `onInsertedSemicolon`, but for
  // trailing commas.
  onTrailingComma: null,
  // By default, reserved words are only enforced if ecmaVersion >= 5.
  // Set `allowReserved` to a boolean value to explicitly turn this on
  // an off. When this option has the value "never", reserved words
  // and keywords can also not be used as property names.
  allowReserved: null,
  // When enabled, a return at the top level is not considered an
  // error.
  allowReturnOutsideFunction: false,
  // When enabled, import/export statements are not constrained to
  // appearing at the top of the program, and an import.meta expression
  // in a script isn't considered an error.
  allowImportExportEverywhere: false,
  // By default, await identifiers are allowed to appear at the top-level scope only if ecmaVersion >= 2022.
  // When enabled, await identifiers are allowed to appear at the top-level scope,
  // but they are still not allowed in non-async functions.
  allowAwaitOutsideFunction: null,
  // When enabled, super identifiers are not constrained to
  // appearing in methods and do not raise an error when they appear elsewhere.
  allowSuperOutsideMethod: null,
  // When enabled, hashbang directive in the beginning of file is
  // allowed and treated as a line comment. Enabled by default when
  // `ecmaVersion` >= 2023.
  allowHashBang: false,
  // By default, the parser will verify that private properties are
  // only used in places where they are valid and have been declared.
  // Set this to false to turn such checks off.
  checkPrivateFields: true,
  // When `locations` is on, `loc` properties holding objects with
  // `start` and `end` properties in `{line, column}` form (with
  // line being 1-based and column 0-based) will be attached to the
  // nodes.
  locations: false,
  // Pass an optional `{line, column}` object to use for the start of
  // the parse. This is mostly useful when using `parseExpressionAt`
  // with `locations: true`, to prevent the parser from having to
  // determine the line position at the start position.
  startLocation: null,
  // A function can be passed as `onToken` option, which will
  // cause Acorn to call that function with object in the same
  // format as tokens returned from `tokenizer().getToken()`. Note
  // that you are not allowed to call the parser from the
  // callback\u2014that will corrupt its internal state.
  onToken: null,
  // A function can be passed as `onComment` option, which will
  // cause Acorn to call that function with `(block, text, start,
  // end)` parameters whenever a comment is skipped. `block` is a
  // boolean indicating whether this is a block (`/* */`) comment,
  // `text` is the content of the comment, and `start` and `end` are
  // character offsets that denote the start and end of the comment.
  // When the `locations` option is on, two more parameters are
  // passed, the full `{line, column}` locations of the start and
  // end of the comments. Note that you are not allowed to call the
  // parser from the callback\u2014that will corrupt its internal state.
  // When this option has an array as value, objects representing the
  // comments are pushed to it.
  onComment: null,
  // Nodes have their start and end characters offsets recorded in
  // `start` and `end` properties (directly on the node, rather than
  // the `loc` object, which holds line/column data. To also add a
  // [semi-standardized][range] `range` property holding a `[start,
  // end]` array with the same numbers, set the `ranges` option to
  // `true`.
  //
  // [range]: https://bugzilla.mozilla.org/show_bug.cgi?id=745678
  ranges: false,
  // It is possible to parse multiple files into a single AST by
  // passing the tree produced by parsing the first file as
  // `program` option in subsequent parses. This will add the
  // toplevel forms of the parsed file to the `Program` (top) node
  // of an existing parse tree.
  program: null,
  // When `locations` is on, you can pass this to record the source
  // file in every node's `loc` object.
  sourceFile: null,
  // This value, if given, is stored in every node, whether
  // `locations` is on or off.
  directSourceFile: null,
  // When enabled, parenthesized expressions are represented by
  // (non-standard) ParenthesizedExpression nodes
  preserveParens: false
};

// Interpret and default an options object

var warnedAboutEcmaVersion = false;

function getOptions(opts) {
  var options = {};

  for (var opt in defaultOptions)
    { options[opt] = opts && hasOwn(opts, opt) ? opts[opt] : defaultOptions[opt]; }

  if (options.ecmaVersion === "latest") {
    options.ecmaVersion = 1e8;
  } else if (options.ecmaVersion == null) {
    if (!warnedAboutEcmaVersion && typeof console === "object" && console.warn) {
      warnedAboutEcmaVersion = true;
      console.warn("Since Acorn 8.0.0, options.ecmaVersion is required.\nDefaulting to 2020, but this will stop working in the future.");
    }
    options.ecmaVersion = 11;
  } else if (options.ecmaVersion >= 2015) {
    options.ecmaVersion -= 2009;
  }

  if (options.allowReserved == null)
    { options.allowReserved = options.ecmaVersion < 5; }

  if (!opts || opts.allowHashBang == null)
    { options.allowHashBang = options.ecmaVersion >= 14; }

  if (isArray(options.onToken)) {
    var tokens = options.onToken;
    options.onToken = function (token) { return tokens.push(token); };
  }
  if (isArray(options.onComment))
    { options.onComment = pushComment(options, options.onComment); }

  if (options.sourceType === "commonjs" && options.allowAwaitOutsideFunction)
    { throw new Error("Cannot use allowAwaitOutsideFunction with sourceType: commonjs") }

  return options
}

function pushComment(options, array) {
  return function(block, text, start, end, startLoc, endLoc) {
    var comment = {
      type: block ? "Block" : "Line",
      value: text,
      start: start,
      end: end
    };
    if (options.locations)
      { comment.loc = new SourceLocation(this, startLoc, endLoc); }
    if (options.ranges)
      { comment.range = [start, end]; }
    array.push(comment);
  }
}

// Each scope gets a bitset that may contain these flags
var
    SCOPE_TOP = 1,
    SCOPE_FUNCTION = 2,
    SCOPE_ASYNC = 4,
    SCOPE_GENERATOR = 8,
    SCOPE_ARROW = 16,
    SCOPE_SIMPLE_CATCH = 32,
    SCOPE_SUPER = 64,
    SCOPE_DIRECT_SUPER = 128,
    SCOPE_CLASS_STATIC_BLOCK = 256,
    SCOPE_CLASS_FIELD_INIT = 512,
    SCOPE_SWITCH = 1024,
    SCOPE_VAR = SCOPE_TOP | SCOPE_FUNCTION | SCOPE_CLASS_STATIC_BLOCK;

function functionFlags(async, generator) {
  return SCOPE_FUNCTION | (async ? SCOPE_ASYNC : 0) | (generator ? SCOPE_GENERATOR : 0)
}

// Used in checkLVal* and declareName to determine the type of a binding
var
    BIND_NONE = 0, // Not a binding
    BIND_VAR = 1, // Var-style binding
    BIND_LEXICAL = 2, // Let- or const-style binding
    BIND_FUNCTION = 3, // Function declaration
    BIND_SIMPLE_CATCH = 4, // Simple (identifier pattern) catch binding
    BIND_OUTSIDE = 5; // Special case for function names as bound inside the function

var Parser = function Parser(options, input, startPos) {
  this.options = options = getOptions(options);
  this.sourceFile = options.sourceFile;
  this.keywords = wordsRegexp(keywords$1[options.ecmaVersion >= 6 ? 6 : options.sourceType === "module" ? "5module" : 5]);
  var reserved = "";
  if (options.allowReserved !== true) {
    reserved = reservedWords[options.ecmaVersion >= 6 ? 6 : options.ecmaVersion === 5 ? 5 : 3];
    if (options.sourceType === "module") { reserved += " await"; }
  }
  this.reservedWords = wordsRegexp(reserved);
  var reservedStrict = (reserved ? reserved + " " : "") + reservedWords.strict;
  this.reservedWordsStrict = wordsRegexp(reservedStrict);
  this.reservedWordsStrictBind = wordsRegexp(reservedStrict + " " + reservedWords.strictBind);
  this.input = String(input);

  // Used to signal to callers of `readWord1` whether the word
  // contained any escape sequences. This is needed because words with
  // escape sequences must not be interpreted as keywords.
  this.containsEsc = false;

  // Set up token state

  // The current position of the tokenizer in the input.
  this.pos = startPos || 0;
  this.curLine = 1;
  if (options.startLocation) {
    this.lineStart = this.pos - options.startLocation.column;
    this.curLine = options.startLocation.line;
  } else if (startPos) {
    this.lineStart = this.input.lastIndexOf("\n", startPos - 1) + 1;
    if (this.options.locations)
      { this.curLine = this.input.slice(0, this.lineStart).split(lineBreak).length; }
  } else {
    this.lineStart = 0;
  }

  // Properties of the current token:
  // Its type
  this.type = types$1.eof;
  // For tokens that include more information than their type, the value
  this.value = null;
  // Its start and end offset
  this.start = this.end = this.pos;
  // And, if locations are used, the {line, column} object
  // corresponding to those offsets
  this.startLoc = this.endLoc = this.curPosition();

  // Position information for the previous token
  this.lastTokEndLoc = this.lastTokStartLoc = null;
  this.lastTokStart = this.lastTokEnd = this.pos;

  // The context stack is used to superficially track syntactic
  // context to predict whether a regular expression is allowed in a
  // given position.
  this.context = this.initialContext();
  this.exprAllowed = true;

  // Figure out if it's a module code.
  this.inModule = options.sourceType === "module";
  this.strict = this.inModule || options.strict === true || this.strictDirective(this.pos);

  // Used to signify the start of a potential arrow function
  this.potentialArrowAt = -1;
  this.potentialArrowInForAwait = false;

  // Positions to delayed-check that yield/await does not exist in default parameters.
  this.yieldPos = this.awaitPos = this.awaitIdentPos = 0;
  // Labels in scope.
  this.labels = [];
  // Thus-far undefined exports.
  this.undefinedExports = Object.create(null);

  // If enabled, skip leading hashbang line.
  if (this.pos === 0 && options.allowHashBang && this.input.slice(0, 2) === "#!")
    { this.skipLineComment(2); }

  // Scope tracking for duplicate variable names (see scope.js)
  this.scopeStack = [];
  this.enterScope(
    this.options.sourceType === "commonjs"
      // In commonjs, the top-level scope behaves like a function scope
      ? SCOPE_FUNCTION
      : SCOPE_TOP
  );

  // For RegExp validation
  this.regexpState = null;

  // The stack of private names.
  // Each element has two properties: 'declared' and 'used'.
  // When it exited from the outermost class definition, all used private names must be declared.
  this.privateNameStack = [];
};

var prototypeAccessors = { inFunction: { configurable: true },inGenerator: { configurable: true },inAsync: { configurable: true },canAwait: { configurable: true },allowReturn: { configurable: true },allowSuper: { configurable: true },allowDirectSuper: { configurable: true },treatFunctionsAsVar: { configurable: true },allowNewDotTarget: { configurable: true },allowUsing: { configurable: true },inClassStaticBlock: { configurable: true } };

Parser.prototype.parse = function parse () {
    var this$1$1 = this;

  var node = this.options.program || this.startNode();
  this.nextToken();
  return this.catchStackOverflow(function () { return this$1$1.parseTopLevel(node); })
};

prototypeAccessors.inFunction.get = function () { return (this.currentVarScope().flags & SCOPE_FUNCTION) > 0 };

prototypeAccessors.inGenerator.get = function () { return (this.currentVarScope().flags & SCOPE_GENERATOR) > 0 };

prototypeAccessors.inAsync.get = function () { return (this.currentVarScope().flags & SCOPE_ASYNC) > 0 };

prototypeAccessors.canAwait.get = function () {
  for (var i = this.scopeStack.length - 1; i >= 0; i--) {
    var ref = this.scopeStack[i];
      var flags = ref.flags;
    if (flags & (SCOPE_CLASS_STATIC_BLOCK | SCOPE_CLASS_FIELD_INIT)) { return false }
    if (flags & SCOPE_FUNCTION) { return (flags & SCOPE_ASYNC) > 0 }
  }
  return (this.inModule && this.options.ecmaVersion >= 13) || this.options.allowAwaitOutsideFunction
};

prototypeAccessors.allowReturn.get = function () {
  if (this.inFunction) { return true }
  if (this.options.allowReturnOutsideFunction && this.currentVarScope().flags & SCOPE_TOP) { return true }
  return false
};

prototypeAccessors.allowSuper.get = function () {
  var ref = this.currentThisScope();
    var flags = ref.flags;
  return (flags & SCOPE_SUPER) > 0 || this.options.allowSuperOutsideMethod
};

prototypeAccessors.allowDirectSuper.get = function () { return (this.currentThisScope().flags & SCOPE_DIRECT_SUPER) > 0 };

prototypeAccessors.treatFunctionsAsVar.get = function () { return this.treatFunctionsAsVarInScope(this.currentScope()) };

prototypeAccessors.allowNewDotTarget.get = function () {
  for (var i = this.scopeStack.length - 1; i >= 0; i--) {
    var ref = this.scopeStack[i];
      var flags = ref.flags;
    if (flags & (SCOPE_CLASS_STATIC_BLOCK | SCOPE_CLASS_FIELD_INIT) ||
        ((flags & SCOPE_FUNCTION) && !(flags & SCOPE_ARROW))) { return true }
  }
  return false
};

prototypeAccessors.allowUsing.get = function () {
  var ref = this.currentScope();
    var flags = ref.flags;
  if (flags & SCOPE_SWITCH) { return false }
  if (!this.inModule && flags & SCOPE_TOP) { return false }
  return true
};

prototypeAccessors.inClassStaticBlock.get = function () {
  return (this.currentVarScope().flags & SCOPE_CLASS_STATIC_BLOCK) > 0
};

Parser.extend = function extend () {
    var plugins = [], len = arguments.length;
    while ( len-- ) plugins[ len ] = arguments[ len ];

  var cls = this;
  for (var i = 0; i < plugins.length; i++) { cls = plugins[i](cls); }
  return cls
};

Parser.parse = function parse (input, options) {
  return new this(options, input).parse()
};

Parser.parseExpressionAt = function parseExpressionAt (input, pos, options) {
  var parser = new this(options, input, pos);
  parser.nextToken();
  return parser.parseExpression()
};

Parser.tokenizer = function tokenizer (input, options) {
  return new this(options, input)
};

Object.defineProperties( Parser.prototype, prototypeAccessors );

var pp$9 = Parser.prototype;

// ## Parser utilities

var literal = /^(?:'((?:\\[^]|[^'\\])*?)'|"((?:\\[^]|[^"\\])*?)")/;
pp$9.strictDirective = function(start) {
  if (this.options.ecmaVersion < 5) { return false }
  for (;;) {
    // Try to find string literal.
    skipWhiteSpace.lastIndex = start;
    start += skipWhiteSpace.exec(this.input)[0].length;
    var match = literal.exec(this.input.slice(start));
    if (!match) { return false }
    if ((match[1] || match[2]) === "use strict") {
      skipWhiteSpace.lastIndex = start + match[0].length;
      var spaceAfter = skipWhiteSpace.exec(this.input), end = spaceAfter.index + spaceAfter[0].length;
      var next = this.input.charAt(end);
      return next === ";" || next === "}" ||
        (lineBreak.test(spaceAfter[0]) &&
         !(/[(`.[+\-/*%<>=,?^&]/.test(next) || next === "!" && this.input.charAt(end + 1) === "="))
    }
    start += match[0].length;

    // Skip semicolon, if any.
    skipWhiteSpace.lastIndex = start;
    start += skipWhiteSpace.exec(this.input)[0].length;
    if (this.input[start] === ";")
      { start++; }
  }
};

// Predicate that tests whether the next token is of the given
// type, and if yes, consumes it as a side effect.

pp$9.eat = function(type) {
  if (this.type === type) {
    this.next();
    return true
  } else {
    return false
  }
};

// Tests whether parsed token is a contextual keyword.

pp$9.isContextual = function(name) {
  return this.type === types$1.name && this.value === name && !this.containsEsc
};

// Consumes contextual keyword if possible.

pp$9.eatContextual = function(name) {
  if (!this.isContextual(name)) { return false }
  this.next();
  return true
};

pp$9.catchStackOverflow = function(f) {
  try {
    return f()
  } catch (e) {
    if (e instanceof Error && (/\bstack\b.*\b(exceeded|overflow)\b/i.test(e.message) || /\btoo much recursion\b/i.test(e.message)))
      { this.raise(this.start, "Not enough stack space to parse input"); }
    else
      { throw e }
  }
};

// Asserts that following token is given contextual keyword.

pp$9.expectContextual = function(name) {
  if (!this.eatContextual(name)) { this.unexpected(); }
};

// Test whether a semicolon can be inserted at the current position.

pp$9.canInsertSemicolon = function() {
  return this.type === types$1.eof ||
    this.type === types$1.braceR ||
    lineBreak.test(this.input.slice(this.lastTokEnd, this.start))
};

pp$9.insertSemicolon = function() {
  if (this.canInsertSemicolon()) {
    if (this.options.onInsertedSemicolon)
      { this.options.onInsertedSemicolon(this.lastTokEnd, this.lastTokEndLoc); }
    return true
  }
};

// Consume a semicolon, or, failing that, see if we are allowed to
// pretend that there is a semicolon at this position.

pp$9.semicolon = function() {
  if (!this.eat(types$1.semi) && !this.insertSemicolon()) { this.unexpected(); }
};

pp$9.afterTrailingComma = function(tokType, notNext) {
  if (this.type === tokType) {
    if (this.options.onTrailingComma)
      { this.options.onTrailingComma(this.lastTokStart, this.lastTokStartLoc); }
    if (!notNext)
      { this.next(); }
    return true
  }
};

// Expect a token of a given type. If found, consume it, otherwise,
// raise an unexpected token error.

pp$9.expect = function(type) {
  this.eat(type) || this.unexpected();
};

// Raise an unexpected token error.

pp$9.unexpected = function(pos) {
  this.raise(pos != null ? pos : this.start, "Unexpected token");
};

var DestructuringErrors = function DestructuringErrors() {
  this.shorthandAssign =
  this.trailingComma =
  this.parenthesizedAssign =
  this.parenthesizedBind =
  this.doubleProto =
    -1;
};

pp$9.checkPatternErrors = function(refDestructuringErrors, isAssign) {
  if (!refDestructuringErrors) { return }
  if (refDestructuringErrors.trailingComma > -1)
    { this.raiseRecoverable(refDestructuringErrors.trailingComma, "Comma is not permitted after the rest element"); }
  var parens = isAssign ? refDestructuringErrors.parenthesizedAssign : refDestructuringErrors.parenthesizedBind;
  if (parens > -1) { this.raiseRecoverable(parens, isAssign ? "Assigning to rvalue" : "Parenthesized pattern"); }
};

pp$9.checkExpressionErrors = function(refDestructuringErrors, andThrow) {
  if (!refDestructuringErrors) { return false }
  var shorthandAssign = refDestructuringErrors.shorthandAssign;
  var doubleProto = refDestructuringErrors.doubleProto;
  if (!andThrow) { return shorthandAssign >= 0 || doubleProto >= 0 }
  if (shorthandAssign >= 0)
    { this.raise(shorthandAssign, "Shorthand property assignments are valid only in destructuring patterns"); }
  if (doubleProto >= 0)
    { this.raiseRecoverable(doubleProto, "Redefinition of __proto__ property"); }
};

pp$9.checkYieldAwaitInDefaultParams = function() {
  if (this.yieldPos && (!this.awaitPos || this.yieldPos < this.awaitPos))
    { this.raise(this.yieldPos, "Yield expression cannot be a default value"); }
  if (this.awaitPos)
    { this.raise(this.awaitPos, "Await expression cannot be a default value"); }
};

pp$9.isSimpleAssignTarget = function(expr) {
  if (expr.type === "ParenthesizedExpression")
    { return this.isSimpleAssignTarget(expr.expression) }
  return expr.type === "Identifier" || expr.type === "MemberExpression"
};

var pp$8 = Parser.prototype;

// ### Statement parsing

// Parse a program. Initializes the parser, reads any number of
// statements, and wraps them in a Program node.  Optionally takes a
// `program` argument.  If present, the statements will be appended
// to its body instead of creating a new node.

pp$8.parseTopLevel = function(node) {
  var exports$1 = Object.create(null);
  if (!node.body) { node.body = []; }
  while (this.type !== types$1.eof) {
    var stmt = this.parseStatement(null, true, exports$1);
    node.body.push(stmt);
  }
  if (this.inModule)
    { for (var i = 0, list = Object.keys(this.undefinedExports); i < list.length; i += 1)
      {
        var name = list[i];

        this.raiseRecoverable(this.undefinedExports[name].start, ("Export '" + name + "' is not defined"));
      } }
  this.adaptDirectivePrologue(node.body);
  this.next();
  node.sourceType = this.options.sourceType === "commonjs" ? "script" : this.options.sourceType;
  return this.finishNode(node, "Program")
};

var loopLabel = {kind: "loop"}, switchLabel = {kind: "switch"};

pp$8.isLet = function(context) {
  if (this.options.ecmaVersion < 6 || !this.isContextual("let")) { return false }
  skipWhiteSpace.lastIndex = this.pos;
  var skip = skipWhiteSpace.exec(this.input);
  var next = this.pos + skip[0].length, nextCh = this.fullCharCodeAt(next);
  // For ambiguous cases, determine if a LexicalDeclaration (or only a
  // Statement) is allowed here. If context is not empty then only a Statement
  // is allowed. However, `let [` is an explicit negative lookahead for
  // ExpressionStatement, so special-case it first.
  if (nextCh === 91 || nextCh === 92) { return true } // '[', '\'
  if (context) { return false }

  if (nextCh === 123) { return true } // '{'
  if (isIdentifierStart(nextCh)) {
    var start = next;
    do { next += nextCh <= 0xffff ? 1 : 2; }
    while (isIdentifierChar(nextCh = this.fullCharCodeAt(next)))
    if (nextCh === 92) { return true }
    var ident = this.input.slice(start, next);
    if (!keywordRelationalOperator.test(ident)) { return true }
  }
  return false
};

// check 'async [no LineTerminator here] function'
// - 'async /*foo*/ function' is OK.
// - 'async /*\n*/ function' is invalid.
pp$8.isAsyncFunction = function() {
  if (this.options.ecmaVersion < 8 || !this.isContextual("async"))
    { return false }

  skipWhiteSpace.lastIndex = this.pos;
  var skip = skipWhiteSpace.exec(this.input);
  var next = this.pos + skip[0].length, after;
  return !lineBreak.test(this.input.slice(this.pos, next)) &&
    this.input.slice(next, next + 8) === "function" &&
    (next + 8 === this.input.length ||
     !(isIdentifierChar(after = this.fullCharCodeAt(next + 8)) || after === 92 /* '\' */))
};

pp$8.isUsingKeyword = function(isAwaitUsing, isFor) {
  if (this.options.ecmaVersion < 17 || !this.isContextual(isAwaitUsing ? "await" : "using"))
    { return false }

  skipWhiteSpace.lastIndex = this.pos;
  var skip = skipWhiteSpace.exec(this.input);
  var next = this.pos + skip[0].length;

  if (lineBreak.test(this.input.slice(this.pos, next))) { return false }

  if (isAwaitUsing) {
    var usingEndPos = next + 5 /* using */, after;
    if (this.input.slice(next, usingEndPos) !== "using" ||
      usingEndPos === this.input.length ||
      isIdentifierChar(after = this.fullCharCodeAt(usingEndPos)) ||
      after === 92 /* '\' */
    ) { return false }

    skipWhiteSpace.lastIndex = usingEndPos;
    var skipAfterUsing = skipWhiteSpace.exec(this.input);
    next = usingEndPos + skipAfterUsing[0].length;
    if (skipAfterUsing && lineBreak.test(this.input.slice(usingEndPos, next))) { return false }
  }

  var ch = this.fullCharCodeAt(next);
  if (!isIdentifierStart(ch) && ch !== 92 /* '\' */) { return false }
  var idStart = next;
  do { next += ch <= 0xffff ? 1 : 2; }
  while (isIdentifierChar(ch = this.fullCharCodeAt(next)))
  if (ch === 92) { return true }
  var id = this.input.slice(idStart, next);
  if (keywordRelationalOperator.test(id)) { return false }
  if (isFor && !isAwaitUsing && id === "of") {
    // Look ahead for using declaration with initializer, i.e., `for (using of = ...)`
    skipWhiteSpace.lastIndex = next;
    var skipAfterOf = skipWhiteSpace.exec(this.input);
    next = next + skipAfterOf[0].length;
    if (this.input.charCodeAt(next) !== 61 /* '=' */ ||
      // Check for ==, === and => operators
      (ch = this.input.charCodeAt(next + 1)) === 61 /* '=' */ || ch === 62 /* '>' */) {
      return false
    }
  }
  return true
};

pp$8.isAwaitUsing = function(isFor) {
  return this.isUsingKeyword(true, isFor)
};

pp$8.isUsing = function(isFor) {
  return this.isUsingKeyword(false, isFor)
};

// Parse a single statement.
//
// If expecting a statement and finding a slash operator, parse a
// regular expression literal. This is to handle cases like
// `if (foo) /blah/.exec(foo)`, where looking at the previous token
// does not help.

pp$8.parseStatement = function(context, topLevel, exports$1) {
  var starttype = this.type, node = this.startNode(), kind;

  if (this.isLet(context)) {
    starttype = types$1._var;
    kind = "let";
  }

  // Most types of statements are recognized by the keyword they
  // start with. Many are trivial to parse, some require a bit of
  // complexity.

  switch (starttype) {
  case types$1._break: case types$1._continue: return this.parseBreakContinueStatement(node, starttype.keyword)
  case types$1._debugger: return this.parseDebuggerStatement(node)
  case types$1._do: return this.parseDoStatement(node)
  case types$1._for: return this.parseForStatement(node)
  case types$1._function:
    // Function as sole body of either an if statement or a labeled statement
    // works, but not when it is part of a labeled statement that is the sole
    // body of an if statement.
    if ((context && (this.strict || context !== "if" && context !== "label")) && this.options.ecmaVersion >= 6) { this.unexpected(); }
    return this.parseFunctionStatement(node, false, !context)
  case types$1._class:
    if (context) { this.unexpected(); }
    return this.parseClass(node, true)
  case types$1._if: return this.parseIfStatement(node)
  case types$1._return: return this.parseReturnStatement(node)
  case types$1._switch: return this.parseSwitchStatement(node)
  case types$1._throw: return this.parseThrowStatement(node)
  case types$1._try: return this.parseTryStatement(node)
  case types$1._const: case types$1._var:
    kind = kind || this.value;
    if (context && kind !== "var") { this.unexpected(); }
    return this.parseVarStatement(node, kind)
  case types$1._while: return this.parseWhileStatement(node)
  case types$1._with: return this.parseWithStatement(node)
  case types$1.braceL: return this.parseBlock(true, node)
  case types$1.semi: return this.parseEmptyStatement(node)
  case types$1._export:
  case types$1._import:
    if (this.options.ecmaVersion > 10 && starttype === types$1._import) {
      skipWhiteSpace.lastIndex = this.pos;
      var skip = skipWhiteSpace.exec(this.input);
      var next = this.pos + skip[0].length, nextCh = this.input.charCodeAt(next);
      if (nextCh === 40 || nextCh === 46) // '(' or '.'
        { return this.parseExpressionStatement(node, this.parseExpression()) }
    }

    if (!this.options.allowImportExportEverywhere) {
      if (!topLevel)
        { this.raise(this.start, "'import' and 'export' may only appear at the top level"); }
      if (!this.inModule)
        { this.raise(this.start, "'import' and 'export' may appear only with 'sourceType: module'"); }
    }
    return starttype === types$1._import ? this.parseImport(node) : this.parseExport(node, exports$1)

    // If the statement does not start with a statement keyword or a
    // brace, it's an ExpressionStatement or LabeledStatement. We
    // simply start parsing an expression, and afterwards, if the
    // next token is a colon and the expression was a simple
    // Identifier node, we switch to interpreting it as a label.
  default:
    if (this.isAsyncFunction()) {
      if (context) { this.unexpected(); }
      this.next();
      return this.parseFunctionStatement(node, true, !context)
    }

    var usingKind = this.isAwaitUsing(false) ? "await using" : this.isUsing(false) ? "using" : null;
    if (usingKind) {
      if (!this.allowUsing) {
        this.raise(this.start, "Using declaration cannot appear in the top level when source type is `script` or in the bare case statement");
      }
      if (context) {
        // Cases like `for (;;) using x = ...;`, `if (true) await using x = ...;`, etc. are not allowed.
        this.raise(this.start, "Using declaration is not allowed in single-statement positions");
      }
      if (usingKind === "await using") {
        if (!this.canAwait) {
          this.raise(this.start, "Await using cannot appear outside of async function");
        }
        this.next();
      }
      this.next();
      this.parseVar(node, false, usingKind);
      this.semicolon();
      return this.finishNode(node, "VariableDeclaration")
    }

    var maybeName = this.value, expr = this.parseExpression();
    if (starttype === types$1.name && expr.type === "Identifier" && this.eat(types$1.colon))
      { return this.parseLabeledStatement(node, maybeName, expr, context) }
    else { return this.parseExpressionStatement(node, expr) }
  }
};

pp$8.parseBreakContinueStatement = function(node, keyword) {
  var isBreak = keyword === "break";
  this.next();
  if (this.eat(types$1.semi) || this.insertSemicolon()) { node.label = null; }
  else if (this.type !== types$1.name) { this.unexpected(); }
  else {
    node.label = this.parseIdent();
    this.semicolon();
  }

  // Verify that there is an actual destination to break or
  // continue to.
  var i = 0;
  for (; i < this.labels.length; ++i) {
    var lab = this.labels[i];
    if (node.label == null || lab.name === node.label.name) {
      if (lab.kind != null && (isBreak || lab.kind === "loop")) { break }
      if (node.label && isBreak) { break }
    }
  }
  if (i === this.labels.length) { this.raise(node.start, "Unsyntactic " + keyword); }
  return this.finishNode(node, isBreak ? "BreakStatement" : "ContinueStatement")
};

pp$8.parseDebuggerStatement = function(node) {
  this.next();
  this.semicolon();
  return this.finishNode(node, "DebuggerStatement")
};

pp$8.parseDoStatement = function(node) {
  this.next();
  this.labels.push(loopLabel);
  node.body = this.parseStatement("do");
  this.labels.pop();
  this.expect(types$1._while);
  node.test = this.parseParenExpression();
  if (this.options.ecmaVersion >= 6)
    { this.eat(types$1.semi); }
  else
    { this.semicolon(); }
  return this.finishNode(node, "DoWhileStatement")
};

// Disambiguating between a `for` and a `for`/`in` or `for`/`of`
// loop is non-trivial. Basically, we have to parse the init `var`
// statement or expression, disallowing the `in` operator (see
// the second parameter to `parseExpression`), and then check
// whether the next token is `in` or `of`. When there is no init
// part (semicolon immediately after the opening parenthesis), it
// is a regular `for` loop.

pp$8.parseForStatement = function(node) {
  this.next();
  var awaitAt = (this.options.ecmaVersion >= 9 && this.canAwait && this.eatContextual("await")) ? this.lastTokStart : -1;
  this.labels.push(loopLabel);
  this.enterScope(0);
  this.expect(types$1.parenL);
  if (this.type === types$1.semi) {
    if (awaitAt > -1) { this.unexpected(awaitAt); }
    return this.parseFor(node, null)
  }
  var isLet = this.isLet();
  if (this.type === types$1._var || this.type === types$1._const || isLet) {
    var init$1 = this.startNode(), kind = isLet ? "let" : this.value;
    this.next();
    this.parseVar(init$1, true, kind);
    this.finishNode(init$1, "VariableDeclaration");
    return this.parseForAfterInit(node, init$1, awaitAt)
  }
  var startsWithLet = this.isContextual("let"), isForOf = false;

  var usingKind = this.isUsing(true) ? "using" : this.isAwaitUsing(true) ? "await using" : null;
  if (usingKind) {
    var init$2 = this.startNode();
    this.next();
    if (usingKind === "await using") {
      if (!this.canAwait) {
        this.raise(this.start, "Await using cannot appear outside of async function");
      }
      this.next();
    }
    this.parseVar(init$2, true, usingKind);
    this.finishNode(init$2, "VariableDeclaration");
    return this.parseForAfterInit(node, init$2, awaitAt)
  }
  var containsEsc = this.containsEsc;
  var refDestructuringErrors = new DestructuringErrors;
  var initPos = this.start;
  var init = awaitAt > -1
    ? this.parseExprSubscripts(refDestructuringErrors, "await")
    : this.parseExpression(true, refDestructuringErrors);
  if (this.type === types$1._in || (isForOf = this.options.ecmaVersion >= 6 && this.isContextual("of"))) {
    if (awaitAt > -1) { // implies `ecmaVersion >= 9` (see declaration of awaitAt)
      if (this.type === types$1._in) { this.unexpected(awaitAt); }
      node.await = true;
    } else if (isForOf && this.options.ecmaVersion >= 8) {
      if (init.start === initPos && !containsEsc && init.type === "Identifier" && init.name === "async") { this.unexpected(); }
      else if (this.options.ecmaVersion >= 9) { node.await = false; }
    }
    if (startsWithLet && isForOf) { this.raise(init.start, "The left-hand side of a for-of loop may not start with 'let'."); }
    this.toAssignable(init, false, refDestructuringErrors);
    this.checkLValPattern(init);
    return this.parseForIn(node, init)
  } else {
    this.checkExpressionErrors(refDestructuringErrors, true);
  }
  if (awaitAt > -1) { this.unexpected(awaitAt); }
  return this.parseFor(node, init)
};

// Helper method to parse for loop after variable initialization
pp$8.parseForAfterInit = function(node, init, awaitAt) {
  if ((this.type === types$1._in || (this.options.ecmaVersion >= 6 && this.isContextual("of"))) && init.declarations.length === 1) {
    if (this.type === types$1._in) {
      if ((init.kind === "using" || init.kind === "await using") && !init.declarations[0].init) {
        this.raise(this.start, "Using declaration is not allowed in for-in loops");
      }
      if (this.options.ecmaVersion >= 9 && awaitAt > -1) { this.unexpected(awaitAt); }
    } else if (this.options.ecmaVersion >= 9) { node.await = awaitAt > -1; }
    return this.parseForIn(node, init)
  }
  if (awaitAt > -1) { this.unexpected(awaitAt); }
  return this.parseFor(node, init)
};

pp$8.parseFunctionStatement = function(node, isAsync, declarationPosition) {
  this.next();
  return this.parseFunction(node, FUNC_STATEMENT | (declarationPosition ? 0 : FUNC_HANGING_STATEMENT), false, isAsync)
};

pp$8.parseIfStatement = function(node) {
  this.next();
  node.test = this.parseParenExpression();
  // allow function declarations in branches, but only in non-strict mode
  node.consequent = this.parseStatement("if");
  node.alternate = this.eat(types$1._else) ? this.parseStatement("if") : null;
  return this.finishNode(node, "IfStatement")
};

pp$8.parseReturnStatement = function(node) {
  if (!this.allowReturn)
    { this.raise(this.start, "'return' outside of function"); }
  this.next();

  // In `return` (and `break`/`continue`), the keywords with
  // optional arguments, we eagerly look for a semicolon or the
  // possibility to insert one.

  if (this.eat(types$1.semi) || this.insertSemicolon()) { node.argument = null; }
  else { node.argument = this.parseExpression(); this.semicolon(); }
  return this.finishNode(node, "ReturnStatement")
};

pp$8.parseSwitchStatement = function(node) {
  this.next();
  node.discriminant = this.parseParenExpression();
  node.cases = [];
  this.expect(types$1.braceL);
  this.labels.push(switchLabel);
  this.enterScope(SCOPE_SWITCH);

  // Statements under must be grouped (by label) in SwitchCase
  // nodes. `cur` is used to keep the node that we are currently
  // adding statements to.

  var cur;
  for (var sawDefault = false; this.type !== types$1.braceR;) {
    if (this.type === types$1._case || this.type === types$1._default) {
      var isCase = this.type === types$1._case;
      if (cur) { this.finishNode(cur, "SwitchCase"); }
      node.cases.push(cur = this.startNode());
      cur.consequent = [];
      this.next();
      if (isCase) {
        cur.test = this.parseExpression();
      } else {
        if (sawDefault) { this.raiseRecoverable(this.lastTokStart, "Multiple default clauses"); }
        sawDefault = true;
        cur.test = null;
      }
      this.expect(types$1.colon);
    } else {
      if (!cur) { this.unexpected(); }
      cur.consequent.push(this.parseStatement(null));
    }
  }
  this.exitScope();
  if (cur) { this.finishNode(cur, "SwitchCase"); }
  this.next(); // Closing brace
  this.labels.pop();
  return this.finishNode(node, "SwitchStatement")
};

pp$8.parseThrowStatement = function(node) {
  this.next();
  if (lineBreak.test(this.input.slice(this.lastTokEnd, this.start)))
    { this.raise(this.lastTokEnd, "Illegal newline after throw"); }
  node.argument = this.parseExpression();
  this.semicolon();
  return this.finishNode(node, "ThrowStatement")
};

// Reused empty array added for node fields that are always empty.

var empty$1 = [];

pp$8.parseCatchClauseParam = function() {
  var param = this.parseBindingAtom();
  var simple = param.type === "Identifier";
  this.enterScope(simple ? SCOPE_SIMPLE_CATCH : 0);
  this.checkLValPattern(param, simple ? BIND_SIMPLE_CATCH : BIND_LEXICAL);
  this.expect(types$1.parenR);

  return param
};

pp$8.parseTryStatement = function(node) {
  this.next();
  node.block = this.parseBlock();
  node.handler = null;
  if (this.type === types$1._catch) {
    var clause = this.startNode();
    this.next();
    if (this.eat(types$1.parenL)) {
      clause.param = this.parseCatchClauseParam();
    } else {
      if (this.options.ecmaVersion < 10) { this.unexpected(); }
      clause.param = null;
      this.enterScope(0);
    }
    clause.body = this.parseBlock(false);
    this.exitScope();
    node.handler = this.finishNode(clause, "CatchClause");
  }
  node.finalizer = this.eat(types$1._finally) ? this.parseBlock() : null;
  if (!node.handler && !node.finalizer)
    { this.raise(node.start, "Missing catch or finally clause"); }
  return this.finishNode(node, "TryStatement")
};

pp$8.parseVarStatement = function(node, kind, allowMissingInitializer) {
  this.next();
  this.parseVar(node, false, kind, allowMissingInitializer);
  this.semicolon();
  return this.finishNode(node, "VariableDeclaration")
};

pp$8.parseWhileStatement = function(node) {
  this.next();
  node.test = this.parseParenExpression();
  this.labels.push(loopLabel);
  node.body = this.parseStatement("while");
  this.labels.pop();
  return this.finishNode(node, "WhileStatement")
};

pp$8.parseWithStatement = function(node) {
  if (this.strict) { this.raise(this.start, "'with' in strict mode"); }
  this.next();
  node.object = this.parseParenExpression();
  node.body = this.parseStatement("with");
  return this.finishNode(node, "WithStatement")
};

pp$8.parseEmptyStatement = function(node) {
  this.next();
  return this.finishNode(node, "EmptyStatement")
};

pp$8.parseLabeledStatement = function(node, maybeName, expr, context) {
  for (var i$1 = 0, list = this.labels; i$1 < list.length; i$1 += 1)
    {
    var label = list[i$1];

    if (label.name === maybeName)
      { this.raise(expr.start, "Label '" + maybeName + "' is already declared");
  } }
  var kind = this.type.isLoop ? "loop" : this.type === types$1._switch ? "switch" : null;
  for (var i = this.labels.length - 1; i >= 0; i--) {
    var label$1 = this.labels[i];
    if (label$1.statementStart === node.start) {
      // Update information about previous labels on this node
      label$1.statementStart = this.start;
      label$1.kind = kind;
    } else { break }
  }
  this.labels.push({name: maybeName, kind: kind, statementStart: this.start});
  node.body = this.parseStatement(context ? context.indexOf("label") === -1 ? context + "label" : context : "label");
  this.labels.pop();
  node.label = expr;
  return this.finishNode(node, "LabeledStatement")
};

pp$8.parseExpressionStatement = function(node, expr) {
  node.expression = expr;
  this.semicolon();
  return this.finishNode(node, "ExpressionStatement")
};

// Parse a semicolon-enclosed block of statements, handling `"use
// strict"` declarations when `allowStrict` is true (used for
// function bodies).

pp$8.parseBlock = function(createNewLexicalScope, node, exitStrict) {
  if ( createNewLexicalScope === void 0 ) createNewLexicalScope = true;
  if ( node === void 0 ) node = this.startNode();

  node.body = [];
  this.expect(types$1.braceL);
  if (createNewLexicalScope) { this.enterScope(0); }
  while (this.type !== types$1.braceR) {
    var stmt = this.parseStatement(null);
    node.body.push(stmt);
  }
  if (exitStrict) { this.strict = false; }
  this.next();
  if (createNewLexicalScope) { this.exitScope(); }
  return this.finishNode(node, "BlockStatement")
};

// Parse a regular `for` loop. The disambiguation code in
// `parseStatement` will already have parsed the init statement or
// expression.

pp$8.parseFor = function(node, init) {
  node.init = init;
  this.expect(types$1.semi);
  node.test = this.type === types$1.semi ? null : this.parseExpression();
  this.expect(types$1.semi);
  node.update = this.type === types$1.parenR ? null : this.parseExpression();
  this.expect(types$1.parenR);
  node.body = this.parseStatement("for");
  this.exitScope();
  this.labels.pop();
  return this.finishNode(node, "ForStatement")
};

// Parse a `for`/`in` and `for`/`of` loop, which are almost
// same from parser's perspective.

pp$8.parseForIn = function(node, init) {
  var isForIn = this.type === types$1._in;
  this.next();

  if (
    init.type === "VariableDeclaration" &&
    init.declarations[0].init != null &&
    (
      !isForIn ||
      this.options.ecmaVersion < 8 ||
      this.strict ||
      init.kind !== "var" ||
      init.declarations[0].id.type !== "Identifier"
    )
  ) {
    this.raise(
      init.start,
      ((isForIn ? "for-in" : "for-of") + " loop variable declaration may not have an initializer")
    );
  }
  node.left = init;
  node.right = isForIn ? this.parseExpression() : this.parseMaybeAssign();
  this.expect(types$1.parenR);
  node.body = this.parseStatement("for");
  this.exitScope();
  this.labels.pop();
  return this.finishNode(node, isForIn ? "ForInStatement" : "ForOfStatement")
};

// Parse a list of variable declarations.

pp$8.parseVar = function(node, isFor, kind, allowMissingInitializer) {
  node.declarations = [];
  node.kind = kind;
  for (;;) {
    var decl = this.startNode();
    this.parseVarId(decl, kind);
    if (this.eat(types$1.eq)) {
      decl.init = this.parseMaybeAssign(isFor);
    } else if (!allowMissingInitializer && kind === "const" && !(this.type === types$1._in || (this.options.ecmaVersion >= 6 && this.isContextual("of")))) {
      this.unexpected();
    } else if (!allowMissingInitializer && (kind === "using" || kind === "await using") && this.options.ecmaVersion >= 17 && this.type !== types$1._in && !this.isContextual("of")) {
      this.raise(this.lastTokEnd, ("Missing initializer in " + kind + " declaration"));
    } else if (!allowMissingInitializer && decl.id.type !== "Identifier" && !(isFor && (this.type === types$1._in || this.isContextual("of")))) {
      this.raise(this.lastTokEnd, "Complex binding patterns require an initialization value");
    } else {
      decl.init = null;
    }
    node.declarations.push(this.finishNode(decl, "VariableDeclarator"));
    if (!this.eat(types$1.comma)) { break }
  }
  return node
};

pp$8.parseVarId = function(decl, kind) {
  decl.id = kind === "using" || kind === "await using"
    ? this.parseIdent()
    : this.parseBindingAtom();

  this.checkLValPattern(decl.id, kind === "var" ? BIND_VAR : BIND_LEXICAL, false);
};

var FUNC_STATEMENT = 1, FUNC_HANGING_STATEMENT = 2, FUNC_NULLABLE_ID = 4;

// Parse a function declaration or literal (depending on the
// `statement & FUNC_STATEMENT`).

// Remove `allowExpressionBody` for 7.0.0, as it is only called with false
pp$8.parseFunction = function(node, statement, allowExpressionBody, isAsync, forInit) {
  this.initFunction(node);
  if (this.options.ecmaVersion >= 9 || this.options.ecmaVersion >= 6 && !isAsync) {
    if (this.type === types$1.star && (statement & FUNC_HANGING_STATEMENT))
      { this.unexpected(); }
    node.generator = this.eat(types$1.star);
  }
  if (this.options.ecmaVersion >= 8)
    { node.async = !!isAsync; }

  if (statement & FUNC_STATEMENT) {
    node.id = (statement & FUNC_NULLABLE_ID) && this.type !== types$1.name ? null : this.parseIdent();
    if (node.id && !(statement & FUNC_HANGING_STATEMENT))
      // If it is a regular function declaration in sloppy mode, then it is
      // subject to Annex B semantics (BIND_FUNCTION). Otherwise, the binding
      // mode depends on properties of the current scope (see
      // treatFunctionsAsVar).
      { this.checkLValSimple(node.id, (this.strict || node.generator || node.async) ? this.treatFunctionsAsVar ? BIND_VAR : BIND_LEXICAL : BIND_FUNCTION); }
  }

  var oldYieldPos = this.yieldPos, oldAwaitPos = this.awaitPos, oldAwaitIdentPos = this.awaitIdentPos;
  this.yieldPos = 0;
  this.awaitPos = 0;
  this.awaitIdentPos = 0;
  this.enterScope(functionFlags(node.async, node.generator));

  if (!(statement & FUNC_STATEMENT))
    { node.id = this.type === types$1.name ? this.parseIdent() : null; }

  this.parseFunctionParams(node);
  this.parseFunctionBody(node, allowExpressionBody, false, forInit);

  this.yieldPos = oldYieldPos;
  this.awaitPos = oldAwaitPos;
  this.awaitIdentPos = oldAwaitIdentPos;
  return this.finishNode(node, (statement & FUNC_STATEMENT) ? "FunctionDeclaration" : "FunctionExpression")
};

pp$8.parseFunctionParams = function(node) {
  this.expect(types$1.parenL);
  node.params = this.parseBindingList(types$1.parenR, false, this.options.ecmaVersion >= 8);
  this.checkYieldAwaitInDefaultParams();
};

// Parse a class declaration or literal (depending on the
// `isStatement` parameter).

pp$8.parseClass = function(node, isStatement) {
  this.next();

  // ecma-262 14.6 Class Definitions
  // A class definition is always strict mode code.
  var oldStrict = this.strict;
  this.strict = true;

  this.parseClassId(node, isStatement);
  this.parseClassSuper(node);
  var privateNameMap = this.enterClassBody();
  var classBody = this.startNode();
  var hadConstructor = false;
  classBody.body = [];
  this.expect(types$1.braceL);
  while (this.type !== types$1.braceR) {
    var element = this.parseClassElement(node.superClass !== null);
    if (element) {
      classBody.body.push(element);
      if (element.type === "MethodDefinition" && element.kind === "constructor") {
        if (hadConstructor) { this.raiseRecoverable(element.start, "Duplicate constructor in the same class"); }
        hadConstructor = true;
      } else if (element.key && element.key.type === "PrivateIdentifier" && isPrivateNameConflicted(privateNameMap, element)) {
        this.raiseRecoverable(element.key.start, ("Identifier '#" + (element.key.name) + "' has already been declared"));
      }
    }
  }
  this.strict = oldStrict;
  this.next();
  node.body = this.finishNode(classBody, "ClassBody");
  this.exitClassBody();
  return this.finishNode(node, isStatement ? "ClassDeclaration" : "ClassExpression")
};

pp$8.parseClassElement = function(constructorAllowsSuper) {
  if (this.eat(types$1.semi)) { return null }

  var ecmaVersion = this.options.ecmaVersion;
  var node = this.startNode();
  var keyName = "";
  var isGenerator = false;
  var isAsync = false;
  var kind = "method";
  var isStatic = false;

  if (this.eatContextual("static")) {
    // Parse static init block
    if (ecmaVersion >= 13 && this.eat(types$1.braceL)) {
      this.parseClassStaticBlock(node);
      return node
    }
    if (this.isClassElementNameStart() || this.type === types$1.star) {
      isStatic = true;
    } else {
      keyName = "static";
    }
  }
  node.static = isStatic;
  if (!keyName && ecmaVersion >= 8 && this.eatContextual("async")) {
    if ((this.isClassElementNameStart() || this.type === types$1.star) && !this.canInsertSemicolon()) {
      isAsync = true;
    } else {
      keyName = "async";
    }
  }
  if (!keyName && (ecmaVersion >= 9 || !isAsync) && this.eat(types$1.star)) {
    isGenerator = true;
  }
  if (!keyName && !isAsync && !isGenerator) {
    var lastValue = this.value;
    if (this.eatContextual("get") || this.eatContextual("set")) {
      if (this.isClassElementNameStart()) {
        kind = lastValue;
      } else {
        keyName = lastValue;
      }
    }
  }

  // Parse element name
  if (keyName) {
    // 'async', 'get', 'set', or 'static' were not a keyword contextually.
    // The last token is any of those. Make it the element name.
    node.computed = false;
    node.key = this.startNodeAt(this.lastTokStart, this.lastTokStartLoc);
    node.key.name = keyName;
    this.finishNode(node.key, "Identifier");
  } else {
    this.parseClassElementName(node);
  }

  // Parse element value
  if (ecmaVersion < 13 || this.type === types$1.parenL || kind !== "method" || isGenerator || isAsync) {
    var isConstructor = !node.static && checkKeyName(node, "constructor");
    var allowsDirectSuper = isConstructor && constructorAllowsSuper;
    // Couldn't move this check into the 'parseClassMethod' method for backward compatibility.
    if (isConstructor && kind !== "method") { this.raise(node.key.start, "Constructor can't have get/set modifier"); }
    node.kind = isConstructor ? "constructor" : kind;
    this.parseClassMethod(node, isGenerator, isAsync, allowsDirectSuper);
  } else {
    this.parseClassField(node);
  }

  return node
};

pp$8.isClassElementNameStart = function() {
  return (
    this.type === types$1.name ||
    this.type === types$1.privateId ||
    this.type === types$1.num ||
    this.type === types$1.string ||
    this.type === types$1.bracketL ||
    this.type.keyword
  )
};

pp$8.parseClassElementName = function(element) {
  if (this.type === types$1.privateId) {
    if (this.value === "constructor") {
      this.raise(this.start, "Classes can't have an element named '#constructor'");
    }
    element.computed = false;
    element.key = this.parsePrivateIdent();
  } else {
    this.parsePropertyName(element);
  }
};

pp$8.parseClassMethod = function(method, isGenerator, isAsync, allowsDirectSuper) {
  // Check key and flags
  var key = method.key;
  if (method.kind === "constructor") {
    if (isGenerator) { this.raise(key.start, "Constructor can't be a generator"); }
    if (isAsync) { this.raise(key.start, "Constructor can't be an async method"); }
  } else if (method.static && checkKeyName(method, "prototype")) {
    this.raise(key.start, "Classes may not have a static property named prototype");
  }

  // Parse value
  var value = method.value = this.parseMethod(isGenerator, isAsync, allowsDirectSuper);

  // Check value
  if (method.kind === "get" && value.params.length !== 0)
    { this.raiseRecoverable(value.start, "getter should have no params"); }
  if (method.kind === "set" && value.params.length !== 1)
    { this.raiseRecoverable(value.start, "setter should have exactly one param"); }
  if (method.kind === "set" && value.params[0].type === "RestElement")
    { this.raiseRecoverable(value.params[0].start, "Setter cannot use rest params"); }

  return this.finishNode(method, "MethodDefinition")
};

pp$8.parseClassField = function(field) {
  if (checkKeyName(field, "constructor")) {
    this.raise(field.key.start, "Classes can't have a field named 'constructor'");
  } else if (field.static && checkKeyName(field, "prototype")) {
    this.raise(field.key.start, "Classes can't have a static field named 'prototype'");
  }

  if (this.eat(types$1.eq)) {
    // To raise SyntaxError if 'arguments' exists in the initializer.
    this.enterScope(SCOPE_CLASS_FIELD_INIT | SCOPE_SUPER);
    field.value = this.parseMaybeAssign();
    this.exitScope();
  } else {
    field.value = null;
  }
  this.semicolon();

  return this.finishNode(field, "PropertyDefinition")
};

pp$8.parseClassStaticBlock = function(node) {
  node.body = [];

  var oldLabels = this.labels;
  this.labels = [];
  this.enterScope(SCOPE_CLASS_STATIC_BLOCK | SCOPE_SUPER);
  while (this.type !== types$1.braceR) {
    var stmt = this.parseStatement(null);
    node.body.push(stmt);
  }
  this.next();
  this.exitScope();
  this.labels = oldLabels;

  return this.finishNode(node, "StaticBlock")
};

pp$8.parseClassId = function(node, isStatement) {
  if (this.type === types$1.name) {
    node.id = this.parseIdent();
    if (isStatement)
      { this.checkLValSimple(node.id, BIND_LEXICAL, false); }
  } else {
    if (isStatement === true)
      { this.unexpected(); }
    node.id = null;
  }
};

pp$8.parseClassSuper = function(node) {
  node.superClass = this.eat(types$1._extends) ? this.parseExprSubscripts(null, false) : null;
};

pp$8.enterClassBody = function() {
  var element = {declared: Object.create(null), used: []};
  this.privateNameStack.push(element);
  return element.declared
};

pp$8.exitClassBody = function() {
  var ref = this.privateNameStack.pop();
  var declared = ref.declared;
  var used = ref.used;
  if (!this.options.checkPrivateFields) { return }
  var len = this.privateNameStack.length;
  var parent = len === 0 ? null : this.privateNameStack[len - 1];
  for (var i = 0; i < used.length; ++i) {
    var id = used[i];
    if (!hasOwn(declared, id.name)) {
      if (parent) {
        parent.used.push(id);
      } else {
        this.raiseRecoverable(id.start, ("Private field '#" + (id.name) + "' must be declared in an enclosing class"));
      }
    }
  }
};

function isPrivateNameConflicted(privateNameMap, element) {
  var name = element.key.name;
  var curr = privateNameMap[name];

  var next = "true";
  if (element.type === "MethodDefinition" && (element.kind === "get" || element.kind === "set")) {
    next = (element.static ? "s" : "i") + element.kind;
  }

  // `class { get #a(){}; static set #a(_){} }` is also conflict.
  if (
    curr === "iget" && next === "iset" ||
    curr === "iset" && next === "iget" ||
    curr === "sget" && next === "sset" ||
    curr === "sset" && next === "sget"
  ) {
    privateNameMap[name] = "true";
    return false
  } else if (!curr) {
    privateNameMap[name] = next;
    return false
  } else {
    return true
  }
}

function checkKeyName(node, name) {
  var computed = node.computed;
  var key = node.key;
  return !computed && (
    key.type === "Identifier" && key.name === name ||
    key.type === "Literal" && key.value === name
  )
}

// Parses module export declaration.

pp$8.parseExportAllDeclaration = function(node, exports$1) {
  if (this.options.ecmaVersion >= 11) {
    if (this.eatContextual("as")) {
      node.exported = this.parseModuleExportName();
      this.checkExport(exports$1, node.exported, this.lastTokStart);
    } else {
      node.exported = null;
    }
  }
  this.expectContextual("from");
  if (this.type !== types$1.string) { this.unexpected(); }
  node.source = this.parseExprAtom();
  if (this.options.ecmaVersion >= 16)
    { node.attributes = this.parseWithClause(); }
  this.semicolon();
  return this.finishNode(node, "ExportAllDeclaration")
};

pp$8.parseExport = function(node, exports$1) {
  this.next();
  // export * from '...'
  if (this.eat(types$1.star)) {
    return this.parseExportAllDeclaration(node, exports$1)
  }
  if (this.eat(types$1._default)) { // export default ...
    this.checkExport(exports$1, "default", this.lastTokStart);
    node.declaration = this.parseExportDefaultDeclaration();
    return this.finishNode(node, "ExportDefaultDeclaration")
  }
  // export var|const|let|function|class ...
  if (this.shouldParseExportStatement()) {
    node.declaration = this.parseExportDeclaration(node);
    if (node.declaration.type === "VariableDeclaration")
      { this.checkVariableExport(exports$1, node.declaration.declarations); }
    else
      { this.checkExport(exports$1, node.declaration.id, node.declaration.id.start); }
    node.specifiers = [];
    node.source = null;
    if (this.options.ecmaVersion >= 16)
      { node.attributes = []; }
  } else { // export { x, y as z } [from '...']
    node.declaration = null;
    node.specifiers = this.parseExportSpecifiers(exports$1);
    if (this.eatContextual("from")) {
      if (this.type !== types$1.string) { this.unexpected(); }
      node.source = this.parseExprAtom();
      if (this.options.ecmaVersion >= 16)
        { node.attributes = this.parseWithClause(); }
    } else {
      for (var i = 0, list = node.specifiers; i < list.length; i += 1) {
        // check for keywords used as local names
        var spec = list[i];

        this.checkUnreserved(spec.local);
        // check if export is defined
        this.checkLocalExport(spec.local);

        if (spec.local.type === "Literal") {
          this.raise(spec.local.start, "A string literal cannot be used as an exported binding without `from`.");
        }
      }

      node.source = null;
      if (this.options.ecmaVersion >= 16)
        { node.attributes = []; }
    }
    this.semicolon();
  }
  return this.finishNode(node, "ExportNamedDeclaration")
};

pp$8.parseExportDeclaration = function(node) {
  return this.parseStatement(null)
};

pp$8.parseExportDefaultDeclaration = function() {
  var isAsync;
  if (this.type === types$1._function || (isAsync = this.isAsyncFunction())) {
    var fNode = this.startNode();
    this.next();
    if (isAsync) { this.next(); }
    return this.parseFunction(fNode, FUNC_STATEMENT | FUNC_NULLABLE_ID, false, isAsync)
  } else if (this.type === types$1._class) {
    var cNode = this.startNode();
    return this.parseClass(cNode, "nullableID")
  } else {
    var declaration = this.parseMaybeAssign();
    this.semicolon();
    return declaration
  }
};

pp$8.checkExport = function(exports$1, name, pos) {
  if (!exports$1) { return }
  if (typeof name !== "string")
    { name = name.type === "Identifier" ? name.name : name.value; }
  if (hasOwn(exports$1, name))
    { this.raiseRecoverable(pos, "Duplicate export '" + name + "'"); }
  exports$1[name] = true;
};

pp$8.checkPatternExport = function(exports$1, pat) {
  var type = pat.type;
  if (type === "Identifier")
    { this.checkExport(exports$1, pat, pat.start); }
  else if (type === "ObjectPattern")
    { for (var i = 0, list = pat.properties; i < list.length; i += 1)
      {
        var prop = list[i];

        this.checkPatternExport(exports$1, prop);
      } }
  else if (type === "ArrayPattern")
    { for (var i$1 = 0, list$1 = pat.elements; i$1 < list$1.length; i$1 += 1) {
      var elt = list$1[i$1];

        if (elt) { this.checkPatternExport(exports$1, elt); }
    } }
  else if (type === "Property")
    { this.checkPatternExport(exports$1, pat.value); }
  else if (type === "AssignmentPattern")
    { this.checkPatternExport(exports$1, pat.left); }
  else if (type === "RestElement")
    { this.checkPatternExport(exports$1, pat.argument); }
};

pp$8.checkVariableExport = function(exports$1, decls) {
  if (!exports$1) { return }
  for (var i = 0, list = decls; i < list.length; i += 1)
    {
    var decl = list[i];

    this.checkPatternExport(exports$1, decl.id);
  }
};

pp$8.shouldParseExportStatement = function() {
  return this.type.keyword === "var" ||
    this.type.keyword === "const" ||
    this.type.keyword === "class" ||
    this.type.keyword === "function" ||
    this.isLet() ||
    this.isAsyncFunction()
};

// Parses a comma-separated list of module exports.

pp$8.parseExportSpecifier = function(exports$1) {
  var node = this.startNode();
  node.local = this.parseModuleExportName();

  node.exported = this.eatContextual("as") ? this.parseModuleExportName() : node.local;
  this.checkExport(
    exports$1,
    node.exported,
    node.exported.start
  );

  return this.finishNode(node, "ExportSpecifier")
};

pp$8.parseExportSpecifiers = function(exports$1) {
  var nodes = [], first = true;
  // export { x, y as z } [from '...']
  this.expect(types$1.braceL);
  while (!this.eat(types$1.braceR)) {
    if (!first) {
      this.expect(types$1.comma);
      if (this.afterTrailingComma(types$1.braceR)) { break }
    } else { first = false; }

    nodes.push(this.parseExportSpecifier(exports$1));
  }
  return nodes
};

// Parses import declaration.

pp$8.parseImport = function(node) {
  this.next();

  // import '...'
  if (this.type === types$1.string) {
    node.specifiers = empty$1;
    node.source = this.parseExprAtom();
  } else {
    node.specifiers = this.parseImportSpecifiers();
    this.expectContextual("from");
    node.source = this.type === types$1.string ? this.parseExprAtom() : this.unexpected();
  }
  if (this.options.ecmaVersion >= 16)
    { node.attributes = this.parseWithClause(); }
  this.semicolon();
  return this.finishNode(node, "ImportDeclaration")
};

// Parses a comma-separated list of module imports.

pp$8.parseImportSpecifier = function() {
  var node = this.startNode();
  node.imported = this.parseModuleExportName();

  if (this.eatContextual("as")) {
    node.local = this.parseIdent();
  } else {
    this.checkUnreserved(node.imported);
    node.local = node.imported;
  }
  this.checkLValSimple(node.local, BIND_LEXICAL);

  return this.finishNode(node, "ImportSpecifier")
};

pp$8.parseImportDefaultSpecifier = function() {
  // import defaultObj, { x, y as z } from '...'
  var node = this.startNode();
  node.local = this.parseIdent();
  this.checkLValSimple(node.local, BIND_LEXICAL);
  return this.finishNode(node, "ImportDefaultSpecifier")
};

pp$8.parseImportNamespaceSpecifier = function() {
  var node = this.startNode();
  this.next();
  this.expectContextual("as");
  node.local = this.parseIdent();
  this.checkLValSimple(node.local, BIND_LEXICAL);
  return this.finishNode(node, "ImportNamespaceSpecifier")
};

pp$8.parseImportSpecifiers = function() {
  var nodes = [], first = true;
  if (this.type === types$1.name) {
    nodes.push(this.parseImportDefaultSpecifier());
    if (!this.eat(types$1.comma)) { return nodes }
  }
  if (this.type === types$1.star) {
    nodes.push(this.parseImportNamespaceSpecifier());
    return nodes
  }
  this.expect(types$1.braceL);
  while (!this.eat(types$1.braceR)) {
    if (!first) {
      this.expect(types$1.comma);
      if (this.afterTrailingComma(types$1.braceR)) { break }
    } else { first = false; }

    nodes.push(this.parseImportSpecifier());
  }
  return nodes
};

pp$8.parseWithClause = function() {
  var nodes = [];
  if (!this.eat(types$1._with)) {
    return nodes
  }
  this.expect(types$1.braceL);
  var attributeKeys = {};
  var first = true;
  while (!this.eat(types$1.braceR)) {
    if (!first) {
      this.expect(types$1.comma);
      if (this.afterTrailingComma(types$1.braceR)) { break }
    } else { first = false; }

    var attr = this.parseImportAttribute();
    var keyName = attr.key.type === "Identifier" ? attr.key.name : attr.key.value;
    if (hasOwn(attributeKeys, keyName))
      { this.raiseRecoverable(attr.key.start, "Duplicate attribute key '" + keyName + "'"); }
    attributeKeys[keyName] = true;
    nodes.push(attr);
  }
  return nodes
};

pp$8.parseImportAttribute = function() {
  var node = this.startNode();
  node.key = this.type === types$1.string ? this.parseExprAtom() : this.parseIdent(this.options.allowReserved !== "never");
  this.expect(types$1.colon);
  if (this.type !== types$1.string) {
    this.unexpected();
  }
  node.value = this.parseExprAtom();
  return this.finishNode(node, "ImportAttribute")
};

pp$8.parseModuleExportName = function() {
  if (this.options.ecmaVersion >= 13 && this.type === types$1.string) {
    var stringLiteral = this.parseLiteral(this.value);
    if (loneSurrogate.test(stringLiteral.value)) {
      this.raise(stringLiteral.start, "An export name cannot include a lone surrogate.");
    }
    return stringLiteral
  }
  return this.parseIdent(true)
};

// Set `ExpressionStatement#directive` property for directive prologues.
pp$8.adaptDirectivePrologue = function(statements) {
  for (var i = 0; i < statements.length && this.isDirectiveCandidate(statements[i]); ++i) {
    statements[i].directive = statements[i].expression.raw.slice(1, -1);
  }
};
pp$8.isDirectiveCandidate = function(statement) {
  return (
    this.options.ecmaVersion >= 5 &&
    statement.type === "ExpressionStatement" &&
    statement.expression.type === "Literal" &&
    typeof statement.expression.value === "string" &&
    // Reject parenthesized strings.
    (this.input[statement.start] === "\"" || this.input[statement.start] === "'")
  )
};

var pp$7 = Parser.prototype;

// Convert existing expression atom to assignable pattern
// if possible.

pp$7.toAssignable = function(node, isBinding, refDestructuringErrors) {
  if (this.options.ecmaVersion >= 6 && node) {
    switch (node.type) {
    case "Identifier":
      if (this.inAsync && node.name === "await")
        { this.raise(node.start, "Cannot use 'await' as identifier inside an async function"); }
      break

    case "ObjectPattern":
    case "ArrayPattern":
    case "AssignmentPattern":
    case "RestElement":
      break

    case "ObjectExpression":
      node.type = "ObjectPattern";
      if (refDestructuringErrors) { this.checkPatternErrors(refDestructuringErrors, true); }
      for (var i = 0, list = node.properties; i < list.length; i += 1) {
        var prop = list[i];

      this.toAssignable(prop, isBinding);
        // Early error:
        //   AssignmentRestProperty[Yield, Await] :
        //     `...` DestructuringAssignmentTarget[Yield, Await]
        //
        //   It is a Syntax Error if |DestructuringAssignmentTarget| is an |ArrayLiteral| or an |ObjectLiteral|.
        if (
          prop.type === "RestElement" &&
          (prop.argument.type === "ArrayPattern" || prop.argument.type === "ObjectPattern")
        ) {
          this.raise(prop.argument.start, "Unexpected token");
        }
      }
      break

    case "Property":
      // AssignmentProperty has type === "Property"
      if (node.kind !== "init") { this.raise(node.key.start, "Object pattern can't contain getter or setter"); }
      this.toAssignable(node.value, isBinding);
      break

    case "ArrayExpression":
      node.type = "ArrayPattern";
      if (refDestructuringErrors) { this.checkPatternErrors(refDestructuringErrors, true); }
      this.toAssignableList(node.elements, isBinding);
      break

    case "SpreadElement":
      node.type = "RestElement";
      this.toAssignable(node.argument, isBinding);
      if (node.argument.type === "AssignmentPattern")
        { this.raise(node.argument.start, "Rest elements cannot have a default value"); }
      break

    case "AssignmentExpression":
      if (node.operator !== "=") { this.raise(node.left.end, "Only '=' operator can be used for specifying default value."); }
      node.type = "AssignmentPattern";
      delete node.operator;
      this.toAssignable(node.left, isBinding);
      break

    case "ParenthesizedExpression":
      this.toAssignable(node.expression, isBinding, refDestructuringErrors);
      break

    case "ChainExpression":
      this.raiseRecoverable(node.start, "Optional chaining cannot appear in left-hand side");
      break

    case "MemberExpression":
      if (!isBinding) { break }

    default:
      this.raise(node.start, "Assigning to rvalue");
    }
  } else if (refDestructuringErrors) { this.checkPatternErrors(refDestructuringErrors, true); }
  return node
};

// Convert list of expression atoms to binding list.

pp$7.toAssignableList = function(exprList, isBinding) {
  var end = exprList.length;
  for (var i = 0; i < end; i++) {
    var elt = exprList[i];
    if (elt) { this.toAssignable(elt, isBinding); }
  }
  if (end) {
    var last = exprList[end - 1];
    if (this.options.ecmaVersion === 6 && isBinding && last && last.type === "RestElement" && last.argument.type !== "Identifier")
      { this.unexpected(last.argument.start); }
  }
  return exprList
};

// Parses spread element.

pp$7.parseSpread = function(refDestructuringErrors) {
  var node = this.startNode();
  this.next();
  node.argument = this.parseMaybeAssign(false, refDestructuringErrors);
  return this.finishNode(node, "SpreadElement")
};

pp$7.parseRestBinding = function() {
  var node = this.startNode();
  this.next();

  // RestElement inside of a function parameter must be an identifier
  if (this.options.ecmaVersion === 6 && this.type !== types$1.name)
    { this.unexpected(); }

  node.argument = this.parseBindingAtom();

  return this.finishNode(node, "RestElement")
};

// Parses lvalue (assignable) atom.

pp$7.parseBindingAtom = function() {
  if (this.options.ecmaVersion >= 6) {
    switch (this.type) {
    case types$1.bracketL:
      var node = this.startNode();
      this.next();
      node.elements = this.parseBindingList(types$1.bracketR, true, true);
      return this.finishNode(node, "ArrayPattern")

    case types$1.braceL:
      return this.parseObj(true)
    }
  }
  return this.parseIdent()
};

pp$7.parseBindingList = function(close, allowEmpty, allowTrailingComma, allowModifiers) {
  var elts = [], first = true;
  while (!this.eat(close)) {
    if (first) { first = false; }
    else { this.expect(types$1.comma); }
    if (allowEmpty && this.type === types$1.comma) {
      elts.push(null);
    } else if (allowTrailingComma && this.afterTrailingComma(close)) {
      break
    } else if (this.type === types$1.ellipsis) {
      var rest = this.parseRestBinding();
      this.parseBindingListItem(rest);
      elts.push(rest);
      if (this.type === types$1.comma) { this.raiseRecoverable(this.start, "Comma is not permitted after the rest element"); }
      this.expect(close);
      break
    } else {
      elts.push(this.parseAssignableListItem(allowModifiers));
    }
  }
  return elts
};

pp$7.parseAssignableListItem = function(allowModifiers) {
  var elem = this.parseMaybeDefault(this.start, this.startLoc);
  this.parseBindingListItem(elem);
  return elem
};

pp$7.parseBindingListItem = function(param) {
  return param
};

// Parses assignment pattern around given atom if possible.

pp$7.parseMaybeDefault = function(startPos, startLoc, left) {
  left = left || this.parseBindingAtom();
  if (this.options.ecmaVersion < 6 || !this.eat(types$1.eq)) { return left }
  var node = this.startNodeAt(startPos, startLoc);
  node.left = left;
  node.right = this.parseMaybeAssign();
  return this.finishNode(node, "AssignmentPattern")
};

// The following three functions all verify that a node is an lvalue \u2014
// something that can be bound, or assigned to. In order to do so, they perform
// a variety of checks:
//
// - Check that none of the bound/assigned-to identifiers are reserved words.
// - Record name declarations for bindings in the appropriate scope.
// - Check duplicate argument names, if checkClashes is set.
//
// If a complex binding pattern is encountered (e.g., object and array
// destructuring), the entire pattern is recursively checked.
//
// There are three versions of checkLVal*() appropriate for different
// circumstances:
//
// - checkLValSimple() shall be used if the syntactic construct supports
//   nothing other than identifiers and member expressions. Parenthesized
//   expressions are also correctly handled. This is generally appropriate for
//   constructs for which the spec says
//
//   > It is a Syntax Error if AssignmentTargetType of [the production] is not
//   > simple.
//
//   It is also appropriate for checking if an identifier is valid and not
//   defined elsewhere, like import declarations or function/class identifiers.
//
//   Examples where this is used include:
//     a += \u2026;
//     import a from '\u2026';
//   where a is the node to be checked.
//
// - checkLValPattern() shall be used if the syntactic construct supports
//   anything checkLValSimple() supports, as well as object and array
//   destructuring patterns. This is generally appropriate for constructs for
//   which the spec says
//
//   > It is a Syntax Error if [the production] is neither an ObjectLiteral nor
//   > an ArrayLiteral and AssignmentTargetType of [the production] is not
//   > simple.
//
//   Examples where this is used include:
//     (a = \u2026);
//     const a = \u2026;
//     try { \u2026 } catch (a) { \u2026 }
//   where a is the node to be checked.
//
// - checkLValInnerPattern() shall be used if the syntactic construct supports
//   anything checkLValPattern() supports, as well as default assignment
//   patterns, rest elements, and other constructs that may appear within an
//   object or array destructuring pattern.
//
//   As a special case, function parameters also use checkLValInnerPattern(),
//   as they also support defaults and rest constructs.
//
// These functions deliberately support both assignment and binding constructs,
// as the logic for both is exceedingly similar. If the node is the target of
// an assignment, then bindingType should be set to BIND_NONE. Otherwise, it
// should be set to the appropriate BIND_* constant, like BIND_VAR or
// BIND_LEXICAL.
//
// If the function is called with a non-BIND_NONE bindingType, then
// additionally a checkClashes object may be specified to allow checking for
// duplicate argument names. checkClashes is ignored if the provided construct
// is an assignment (i.e., bindingType is BIND_NONE).

pp$7.checkLValSimple = function(expr, bindingType, checkClashes) {
  if ( bindingType === void 0 ) bindingType = BIND_NONE;

  var isBind = bindingType !== BIND_NONE;

  switch (expr.type) {
  case "Identifier":
    if (this.strict && this.reservedWordsStrictBind.test(expr.name))
      { this.raiseRecoverable(expr.start, (isBind ? "Binding " : "Assigning to ") + expr.name + " in strict mode"); }
    if (isBind) {
      if (bindingType === BIND_LEXICAL && expr.name === "let")
        { this.raiseRecoverable(expr.start, "let is disallowed as a lexically bound name"); }
      if (checkClashes) {
        if (hasOwn(checkClashes, expr.name))
          { this.raiseRecoverable(expr.start, "Argument name clash"); }
        checkClashes[expr.name] = true;
      }
      if (bindingType !== BIND_OUTSIDE) { this.declareName(expr.name, bindingType, expr.start); }
    }
    break

  case "ChainExpression":
    this.raiseRecoverable(expr.start, "Optional chaining cannot appear in left-hand side");
    break

  case "MemberExpression":
    if (isBind) { this.raiseRecoverable(expr.start, "Binding member expression"); }
    break

  case "ParenthesizedExpression":
    if (isBind) { this.raiseRecoverable(expr.start, "Binding parenthesized expression"); }
    return this.checkLValSimple(expr.expression, bindingType, checkClashes)

  default:
    this.raise(expr.start, (isBind ? "Binding" : "Assigning to") + " rvalue");
  }
};

pp$7.checkLValPattern = function(expr, bindingType, checkClashes) {
  if ( bindingType === void 0 ) bindingType = BIND_NONE;

  switch (expr.type) {
  case "ObjectPattern":
    for (var i = 0, list = expr.properties; i < list.length; i += 1) {
      var prop = list[i];

    this.checkLValInnerPattern(prop, bindingType, checkClashes);
    }
    break

  case "ArrayPattern":
    for (var i$1 = 0, list$1 = expr.elements; i$1 < list$1.length; i$1 += 1) {
      var elem = list$1[i$1];

    if (elem) { this.checkLValInnerPattern(elem, bindingType, checkClashes); }
    }
    break

  default:
    this.checkLValSimple(expr, bindingType, checkClashes);
  }
};

pp$7.checkLValInnerPattern = function(expr, bindingType, checkClashes) {
  if ( bindingType === void 0 ) bindingType = BIND_NONE;

  switch (expr.type) {
  case "Property":
    // AssignmentProperty has type === "Property"
    this.checkLValInnerPattern(expr.value, bindingType, checkClashes);
    break

  case "AssignmentPattern":
    this.checkLValPattern(expr.left, bindingType, checkClashes);
    break

  case "RestElement":
    this.checkLValPattern(expr.argument, bindingType, checkClashes);
    break

  default:
    this.checkLValPattern(expr, bindingType, checkClashes);
  }
};

// The algorithm used to determine whether a regexp can appear at a
// given point in the program is loosely based on sweet.js' approach.
// See https://github.com/mozilla/sweet.js/wiki/design


var TokContext = function TokContext(token, isExpr, preserveSpace, override, generator) {
  this.token = token;
  this.isExpr = !!isExpr;
  this.preserveSpace = !!preserveSpace;
  this.override = override;
  this.generator = !!generator;
};

var types = {
  b_stat: new TokContext("{", false),
  b_expr: new TokContext("{", true),
  b_tmpl: new TokContext("${", false),
  p_stat: new TokContext("(", false),
  p_expr: new TokContext("(", true),
  q_tmpl: new TokContext("`", true, true, function (p) { return p.tryReadTemplateToken(); }),
  f_stat: new TokContext("function", false),
  f_expr: new TokContext("function", true),
  f_expr_gen: new TokContext("function", true, false, null, true),
  f_gen: new TokContext("function", false, false, null, true)
};

var pp$6 = Parser.prototype;

pp$6.initialContext = function() {
  return [types.b_stat]
};

pp$6.curContext = function() {
  return this.context[this.context.length - 1]
};

pp$6.braceIsBlock = function(prevType) {
  var parent = this.curContext();
  if (parent === types.f_expr || parent === types.f_stat)
    { return true }
  if (prevType === types$1.colon && (parent === types.b_stat || parent === types.b_expr))
    { return !parent.isExpr }

  // The check for `tt.name && exprAllowed` detects whether we are
  // after a `yield` or `of` construct. See the `updateContext` for
  // `tt.name`.
  if (prevType === types$1._return || prevType === types$1.name && this.exprAllowed)
    { return lineBreak.test(this.input.slice(this.lastTokEnd, this.start)) }
  if (prevType === types$1._else || prevType === types$1.semi || prevType === types$1.eof || prevType === types$1.parenR || prevType === types$1.arrow)
    { return true }
  if (prevType === types$1.braceL)
    { return parent === types.b_stat }
  if (prevType === types$1._var || prevType === types$1._const || prevType === types$1.name)
    { return false }
  return !this.exprAllowed
};

pp$6.inGeneratorContext = function() {
  for (var i = this.context.length - 1; i >= 1; i--) {
    var context = this.context[i];
    if (context.token === "function")
      { return context.generator }
  }
  return false
};

pp$6.updateContext = function(prevType) {
  var update, type = this.type;
  if (type.keyword && prevType === types$1.dot)
    { this.exprAllowed = false; }
  else if (update = type.updateContext)
    { update.call(this, prevType); }
  else
    { this.exprAllowed = type.beforeExpr; }
};

// Used to handle edge cases when token context could not be inferred correctly during tokenization phase

pp$6.overrideContext = function(tokenCtx) {
  if (this.curContext() !== tokenCtx) {
    this.context[this.context.length - 1] = tokenCtx;
  }
};

// Token-specific context update code

types$1.parenR.updateContext = types$1.braceR.updateContext = function() {
  if (this.context.length === 1) {
    this.exprAllowed = true;
    return
  }
  var out = this.context.pop();
  if (out === types.b_stat && this.curContext().token === "function") {
    out = this.context.pop();
  }
  this.exprAllowed = !out.isExpr;
};

types$1.braceL.updateContext = function(prevType) {
  this.context.push(this.braceIsBlock(prevType) ? types.b_stat : types.b_expr);
  this.exprAllowed = true;
};

types$1.dollarBraceL.updateContext = function() {
  this.context.push(types.b_tmpl);
  this.exprAllowed = true;
};

types$1.parenL.updateContext = function(prevType) {
  var statementParens = prevType === types$1._if || prevType === types$1._for || prevType === types$1._with || prevType === types$1._while;
  this.context.push(statementParens ? types.p_stat : types.p_expr);
  this.exprAllowed = true;
};

types$1.incDec.updateContext = function() {
  // tokExprAllowed stays unchanged
};

types$1._function.updateContext = types$1._class.updateContext = function(prevType) {
  if (prevType.beforeExpr && prevType !== types$1._else &&
      !(prevType === types$1.semi && this.curContext() !== types.p_stat) &&
      !(prevType === types$1._return && lineBreak.test(this.input.slice(this.lastTokEnd, this.start))) &&
      !((prevType === types$1.colon || prevType === types$1.braceL) && this.curContext() === types.b_stat))
    { this.context.push(types.f_expr); }
  else
    { this.context.push(types.f_stat); }
  this.exprAllowed = false;
};

types$1.colon.updateContext = function() {
  if (this.curContext().token === "function") { this.context.pop(); }
  this.exprAllowed = true;
};

types$1.backQuote.updateContext = function() {
  if (this.curContext() === types.q_tmpl)
    { this.context.pop(); }
  else
    { this.context.push(types.q_tmpl); }
  this.exprAllowed = false;
};

types$1.star.updateContext = function(prevType) {
  if (prevType === types$1._function) {
    var index = this.context.length - 1;
    if (this.context[index] === types.f_expr)
      { this.context[index] = types.f_expr_gen; }
    else
      { this.context[index] = types.f_gen; }
  }
  this.exprAllowed = true;
};

types$1.name.updateContext = function(prevType) {
  var allowed = false;
  if (this.options.ecmaVersion >= 6 && prevType !== types$1.dot) {
    if (this.value === "of" && !this.exprAllowed ||
        this.value === "yield" && this.inGeneratorContext())
      { allowed = true; }
  }
  this.exprAllowed = allowed;
};

// A recursive descent parser operates by defining functions for all
// syntactic elements, and recursively calling those, each function
// advancing the input stream and returning an AST node. Precedence
// of constructs (for example, the fact that `!x[1]` means `!(x[1])`
// instead of `(!x)[1]` is handled by the fact that the parser
// function that parses unary prefix operators is called first, and
// in turn calls the function that parses `[]` subscripts \u2014 that
// way, it'll receive the node for `x[1]` already parsed, and wraps
// *that* in the unary operator node.
//
// Acorn uses an [operator precedence parser][opp] to handle binary
// operator precedence, because it is much more compact than using
// the technique outlined above, which uses different, nesting
// functions to specify precedence, for all of the ten binary
// precedence levels that JavaScript defines.
//
// [opp]: http://en.wikipedia.org/wiki/Operator-precedence_parser


var pp$5 = Parser.prototype;

// Check if property name clashes with already added.
// Object/class getters and setters are not allowed to clash \u2014
// either with each other or with an init property \u2014 and in
// strict mode, init properties are also not allowed to be repeated.

pp$5.checkPropClash = function(prop, propHash, refDestructuringErrors) {
  if (this.options.ecmaVersion >= 9 && prop.type === "SpreadElement")
    { return }
  if (this.options.ecmaVersion >= 6 && (prop.computed || prop.method || prop.shorthand))
    { return }
  var key = prop.key;
  var name;
  switch (key.type) {
  case "Identifier": name = key.name; break
  case "Literal": name = String(key.value); break
  default: return
  }
  var kind = prop.kind;
  if (this.options.ecmaVersion >= 6) {
    if (name === "__proto__" && kind === "init") {
      if (propHash.proto) {
        if (refDestructuringErrors) {
          if (refDestructuringErrors.doubleProto < 0) {
            refDestructuringErrors.doubleProto = key.start;
          }
        } else {
          this.raiseRecoverable(key.start, "Redefinition of __proto__ property");
        }
      }
      propHash.proto = true;
    }
    return
  }
  name = "$" + name;
  var other = propHash[name];
  if (other) {
    var redefinition;
    if (kind === "init") {
      redefinition = this.strict && other.init || other.get || other.set;
    } else {
      redefinition = other.init || other[kind];
    }
    if (redefinition)
      { this.raiseRecoverable(key.start, "Redefinition of property"); }
  } else {
    other = propHash[name] = {
      init: false,
      get: false,
      set: false
    };
  }
  other[kind] = true;
};

// ### Expression parsing

// These nest, from the most general expression type at the top to
// 'atomic', nondivisible expression types at the bottom. Most of
// the functions will simply let the function(s) below them parse,
// and, *if* the syntactic construct they handle is present, wrap
// the AST node that the inner parser gave them in another node.

// Parse a full expression. The optional arguments are used to
// forbid the `in` operator (in for loops initalization expressions)
// and provide reference for storing '=' operator inside shorthand
// property assignment in contexts where both object expression
// and object pattern might appear (so it's possible to raise
// delayed syntax error at correct position).

pp$5.parseExpression = function(forInit, refDestructuringErrors) {
  var this$1$1 = this;

  return this.catchStackOverflow(function () {
    var startPos = this$1$1.start, startLoc = this$1$1.startLoc;
    var expr = this$1$1.parseMaybeAssign(forInit, refDestructuringErrors);
    if (this$1$1.type === types$1.comma) {
      var node = this$1$1.startNodeAt(startPos, startLoc);
      node.expressions = [expr];
      while (this$1$1.eat(types$1.comma)) { node.expressions.push(this$1$1.parseMaybeAssign(forInit, refDestructuringErrors)); }
      return this$1$1.finishNode(node, "SequenceExpression")
    }
    return expr
  })
};

// Parse an assignment expression. This includes applications of
// operators like `+=`.

pp$5.parseMaybeAssign = function(forInit, refDestructuringErrors, afterLeftParse) {
  if (this.isContextual("yield")) {
    if (this.inGenerator) { return this.parseYield(forInit) }
    // The tokenizer will assume an expression is allowed after
    // `yield`, but this isn't that kind of yield
    else { this.exprAllowed = false; }
  }

  var ownDestructuringErrors = false, oldParenAssign = -1, oldTrailingComma = -1, oldDoubleProto = -1;
  if (refDestructuringErrors) {
    oldParenAssign = refDestructuringErrors.parenthesizedAssign;
    oldTrailingComma = refDestructuringErrors.trailingComma;
    oldDoubleProto = refDestructuringErrors.doubleProto;
    refDestructuringErrors.parenthesizedAssign = refDestructuringErrors.trailingComma = -1;
  } else {
    refDestructuringErrors = new DestructuringErrors;
    ownDestructuringErrors = true;
  }

  var startPos = this.start, startLoc = this.startLoc;
  if (this.type === types$1.parenL || this.type === types$1.name) {
    this.potentialArrowAt = this.start;
    this.potentialArrowInForAwait = forInit === "await";
  }
  var left = this.parseMaybeConditional(forInit, refDestructuringErrors);
  if (afterLeftParse) { left = afterLeftParse.call(this, left, startPos, startLoc); }
  if (this.type.isAssign) {
    var node = this.startNodeAt(startPos, startLoc);
    node.operator = this.value;
    if (this.type === types$1.eq)
      { left = this.toAssignable(left, false, refDestructuringErrors); }
    if (!ownDestructuringErrors) {
      refDestructuringErrors.parenthesizedAssign = refDestructuringErrors.trailingComma = refDestructuringErrors.doubleProto = -1;
    }
    if (refDestructuringErrors.shorthandAssign >= left.start)
      { refDestructuringErrors.shorthandAssign = -1; } // reset because shorthand default was used correctly
    if (this.type === types$1.eq)
      { this.checkLValPattern(left); }
    else
      { this.checkLValSimple(left); }
    node.left = left;
    this.next();
    node.right = this.parseMaybeAssign(forInit);
    if (oldDoubleProto > -1) { refDestructuringErrors.doubleProto = oldDoubleProto; }
    return this.finishNode(node, "AssignmentExpression")
  } else {
    if (ownDestructuringErrors) { this.checkExpressionErrors(refDestructuringErrors, true); }
  }
  if (oldParenAssign > -1) { refDestructuringErrors.parenthesizedAssign = oldParenAssign; }
  if (oldTrailingComma > -1) { refDestructuringErrors.trailingComma = oldTrailingComma; }
  return left
};

// Parse a ternary conditional (`?:`) operator.

pp$5.parseMaybeConditional = function(forInit, refDestructuringErrors) {
  var startPos = this.start, startLoc = this.startLoc;
  var expr = this.parseExprOps(forInit, refDestructuringErrors);
  if (this.checkExpressionErrors(refDestructuringErrors)) { return expr }
  if (!(expr.type === "ArrowFunctionExpression" && expr.start === startPos) && this.eat(types$1.question)) {
    var node = this.startNodeAt(startPos, startLoc);
    node.test = expr;
    node.consequent = this.parseMaybeAssign();
    this.expect(types$1.colon);
    node.alternate = this.parseMaybeAssign(forInit);
    return this.finishNode(node, "ConditionalExpression")
  }
  return expr
};

// Start the precedence parser.

pp$5.parseExprOps = function(forInit, refDestructuringErrors) {
  var startPos = this.start, startLoc = this.startLoc;
  var expr = this.parseMaybeUnary(refDestructuringErrors, false, false, forInit);
  if (this.checkExpressionErrors(refDestructuringErrors)) { return expr }
  return expr.start === startPos && expr.type === "ArrowFunctionExpression" ? expr : this.parseExprOp(expr, startPos, startLoc, -1, forInit)
};

// Parse binary operators with the operator precedence parsing
// algorithm. `left` is the left-hand side of the operator.
// `minPrec` provides context that allows the function to stop and
// defer further parser to one of its callers when it encounters an
// operator that has a lower precedence than the set it is parsing.

pp$5.parseExprOp = function(left, leftStartPos, leftStartLoc, minPrec, forInit) {
  var prec = this.type.binop;
  if (prec != null && (!forInit || this.type !== types$1._in)) {
    if (prec > minPrec) {
      var logical = this.type === types$1.logicalOR || this.type === types$1.logicalAND;
      var coalesce = this.type === types$1.coalesce;
      if (coalesce) {
        // Handle the precedence of `tt.coalesce` as equal to the range of logical expressions.
        // In other words, `node.right` shouldn't contain logical expressions in order to check the mixed error.
        prec = types$1.logicalAND.binop;
      }
      var op = this.value;
      this.next();
      var startPos = this.start, startLoc = this.startLoc;
      var right = this.parseExprOp(this.parseMaybeUnary(null, false, false, forInit), startPos, startLoc, prec, forInit);
      var node = this.buildBinary(leftStartPos, leftStartLoc, left, right, op, logical || coalesce);
      if ((logical && this.type === types$1.coalesce) || (coalesce && (this.type === types$1.logicalOR || this.type === types$1.logicalAND))) {
        this.raiseRecoverable(this.start, "Logical expressions and coalesce expressions cannot be mixed. Wrap either by parentheses");
      }
      return this.parseExprOp(node, leftStartPos, leftStartLoc, minPrec, forInit)
    }
  }
  return left
};

pp$5.buildBinary = function(startPos, startLoc, left, right, op, logical) {
  if (right.type === "PrivateIdentifier") { this.raise(right.start, "Private identifier can only be left side of binary expression"); }
  var node = this.startNodeAt(startPos, startLoc);
  node.left = left;
  node.operator = op;
  node.right = right;
  return this.finishNode(node, logical ? "LogicalExpression" : "BinaryExpression")
};

// Parse unary operators, both prefix and postfix.

pp$5.parseMaybeUnary = function(refDestructuringErrors, sawUnary, incDec, forInit) {
  var startPos = this.start, startLoc = this.startLoc, expr;
  if (this.isContextual("await") && this.canAwait) {
    expr = this.parseAwait(forInit);
    sawUnary = true;
  } else if (this.type.prefix) {
    var node = this.startNode(), update = this.type === types$1.incDec;
    node.operator = this.value;
    node.prefix = true;
    this.next();
    node.argument = this.parseMaybeUnary(null, true, update, forInit);
    this.checkExpressionErrors(refDestructuringErrors, true);
    if (update) { this.checkLValSimple(node.argument); }
    else if (this.strict && node.operator === "delete" && isLocalVariableAccess(node.argument))
      { this.raiseRecoverable(node.start, "Deleting local variable in strict mode"); }
    else if (node.operator === "delete" && isPrivateFieldAccess(node.argument))
      { this.raiseRecoverable(node.start, "Private fields can not be deleted"); }
    else { sawUnary = true; }
    expr = this.finishNode(node, update ? "UpdateExpression" : "UnaryExpression");
  } else if (!sawUnary && this.type === types$1.privateId) {
    if ((forInit || this.privateNameStack.length === 0) && this.options.checkPrivateFields) { this.unexpected(); }
    expr = this.parsePrivateIdent();
    // only could be private fields in 'in', such as #x in obj
    if (this.type !== types$1._in) { this.unexpected(); }
  } else {
    expr = this.parseExprSubscripts(refDestructuringErrors, forInit);
    if (this.checkExpressionErrors(refDestructuringErrors)) { return expr }
    while (this.type.postfix && !this.canInsertSemicolon()) {
      var node$1 = this.startNodeAt(startPos, startLoc);
      node$1.operator = this.value;
      node$1.prefix = false;
      node$1.argument = expr;
      this.checkLValSimple(expr);
      this.next();
      expr = this.finishNode(node$1, "UpdateExpression");
    }
  }

  if (!incDec && !(expr.type === "ArrowFunctionExpression" && expr.start === startPos) && this.eat(types$1.starstar)) {
    if (sawUnary)
      { this.unexpected(this.lastTokStart); }
    else
      { return this.buildBinary(startPos, startLoc, expr, this.parseMaybeUnary(null, false, false, forInit), "**", false) }
  } else {
    return expr
  }
};

function isLocalVariableAccess(node) {
  return (
    node.type === "Identifier" ||
    node.type === "ParenthesizedExpression" && isLocalVariableAccess(node.expression)
  )
}

function isPrivateFieldAccess(node) {
  return (
    node.type === "MemberExpression" && node.property.type === "PrivateIdentifier" ||
    node.type === "ChainExpression" && isPrivateFieldAccess(node.expression) ||
    node.type === "ParenthesizedExpression" && isPrivateFieldAccess(node.expression)
  )
}

// Parse call, dot, and `[]`-subscript expressions.

pp$5.parseExprSubscripts = function(refDestructuringErrors, forInit) {
  var startPos = this.start, startLoc = this.startLoc;
  var expr = this.parseExprAtom(refDestructuringErrors, forInit);
  if (expr.type === "ArrowFunctionExpression" && this.input.slice(this.lastTokStart, this.lastTokEnd) !== ")")
    { return expr }
  var result = this.parseSubscripts(expr, startPos, startLoc, false, forInit);
  if (refDestructuringErrors && result.type === "MemberExpression") {
    if (refDestructuringErrors.parenthesizedAssign >= result.start) { refDestructuringErrors.parenthesizedAssign = -1; }
    if (refDestructuringErrors.parenthesizedBind >= result.start) { refDestructuringErrors.parenthesizedBind = -1; }
    if (refDestructuringErrors.trailingComma >= result.start) { refDestructuringErrors.trailingComma = -1; }
  }
  return result
};

pp$5.parseSubscripts = function(base, startPos, startLoc, noCalls, forInit) {
  var maybeAsyncArrow = this.options.ecmaVersion >= 8 && base.type === "Identifier" && base.name === "async" &&
      this.lastTokEnd === base.end && !this.canInsertSemicolon() && base.end - base.start === 5 &&
      this.potentialArrowAt === base.start;
  var optionalChained = false;

  while (true) {
    var element = this.parseSubscript(base, startPos, startLoc, noCalls, maybeAsyncArrow, optionalChained, forInit);

    if (element.optional) { optionalChained = true; }
    if (element === base || element.type === "ArrowFunctionExpression") {
      if (optionalChained) {
        var chainNode = this.startNodeAt(startPos, startLoc);
        chainNode.expression = element;
        element = this.finishNode(chainNode, "ChainExpression");
      }
      return element
    }

    base = element;
  }
};

pp$5.shouldParseAsyncArrow = function() {
  return !this.canInsertSemicolon() && this.eat(types$1.arrow)
};

pp$5.parseSubscriptAsyncArrow = function(startPos, startLoc, exprList, forInit) {
  return this.parseArrowExpression(this.startNodeAt(startPos, startLoc), exprList, true, forInit)
};

pp$5.parseSubscript = function(base, startPos, startLoc, noCalls, maybeAsyncArrow, optionalChained, forInit) {
  var optionalSupported = this.options.ecmaVersion >= 11;
  var optional = optionalSupported && this.eat(types$1.questionDot);
  if (noCalls && optional) { this.raise(this.lastTokStart, "Optional chaining cannot appear in the callee of new expressions"); }

  var computed = this.eat(types$1.bracketL);
  if (computed || (optional && this.type !== types$1.parenL && this.type !== types$1.backQuote) || this.eat(types$1.dot)) {
    var node = this.startNodeAt(startPos, startLoc);
    node.object = base;
    if (computed) {
      node.property = this.parseExpression();
      this.expect(types$1.bracketR);
    } else if (this.type === types$1.privateId && base.type !== "Super") {
      node.property = this.parsePrivateIdent();
    } else {
      node.property = this.parseIdent(this.options.allowReserved !== "never");
    }
    node.computed = !!computed;
    if (optionalSupported) {
      node.optional = optional;
    }
    base = this.finishNode(node, "MemberExpression");
  } else if (!noCalls && this.eat(types$1.parenL)) {
    var refDestructuringErrors = new DestructuringErrors, oldYieldPos = this.yieldPos, oldAwaitPos = this.awaitPos, oldAwaitIdentPos = this.awaitIdentPos;
    this.yieldPos = 0;
    this.awaitPos = 0;
    this.awaitIdentPos = 0;
    var exprList = this.parseExprList(types$1.parenR, this.options.ecmaVersion >= 8, false, refDestructuringErrors);
    if (maybeAsyncArrow && !optional && this.shouldParseAsyncArrow()) {
      this.checkPatternErrors(refDestructuringErrors, false);
      this.checkYieldAwaitInDefaultParams();
      if (this.awaitIdentPos > 0)
        { this.raise(this.awaitIdentPos, "Cannot use 'await' as identifier inside an async function"); }
      this.yieldPos = oldYieldPos;
      this.awaitPos = oldAwaitPos;
      this.awaitIdentPos = oldAwaitIdentPos;
      return this.parseSubscriptAsyncArrow(startPos, startLoc, exprList, forInit)
    }
    this.checkExpressionErrors(refDestructuringErrors, true);
    this.yieldPos = oldYieldPos || this.yieldPos;
    this.awaitPos = oldAwaitPos || this.awaitPos;
    this.awaitIdentPos = oldAwaitIdentPos || this.awaitIdentPos;
    var node$1 = this.startNodeAt(startPos, startLoc);
    node$1.callee = base;
    node$1.arguments = exprList;
    if (optionalSupported) {
      node$1.optional = optional;
    }
    base = this.finishNode(node$1, "CallExpression");
  } else if (this.type === types$1.backQuote) {
    if (optional || optionalChained) {
      this.raise(this.start, "Optional chaining cannot appear in the tag of tagged template expressions");
    }
    var node$2 = this.startNodeAt(startPos, startLoc);
    node$2.tag = base;
    node$2.quasi = this.parseTemplate({isTagged: true});
    base = this.finishNode(node$2, "TaggedTemplateExpression");
  }
  return base
};

// Parse an atomic expression \u2014 either a single token that is an
// expression, an expression started by a keyword like `function` or
// `new`, or an expression wrapped in punctuation like `()`, `[]`,
// or `{}`.

pp$5.parseExprAtom = function(refDestructuringErrors, forInit, forNew) {
  // If a division operator appears in an expression position, the
  // tokenizer got confused, and we force it to read a regexp instead.
  if (this.type === types$1.slash) { this.readRegexp(); }

  var node, canBeArrow = this.potentialArrowAt === this.start;
  switch (this.type) {
  case types$1._super:
    if (!this.allowSuper)
      { this.raise(this.start, "'super' keyword outside a method"); }
    node = this.startNode();
    this.next();
    if (this.type === types$1.parenL && !this.allowDirectSuper)
      { this.raise(node.start, "super() call outside constructor of a subclass"); }
    // The `super` keyword can appear at below:
    // SuperProperty:
    //     super [ Expression ]
    //     super . IdentifierName
    // SuperCall:
    //     super ( Arguments )
    if (this.type !== types$1.dot && this.type !== types$1.bracketL && this.type !== types$1.parenL)
      { this.unexpected(); }
    return this.finishNode(node, "Super")

  case types$1._this:
    node = this.startNode();
    this.next();
    return this.finishNode(node, "ThisExpression")

  case types$1.name:
    var startPos = this.start, startLoc = this.startLoc, containsEsc = this.containsEsc;
    var id = this.parseIdent(false);
    if (this.options.ecmaVersion >= 8 && !containsEsc && id.name === "async" && !this.canInsertSemicolon() && this.eat(types$1._function)) {
      this.overrideContext(types.f_expr);
      return this.parseFunction(this.startNodeAt(startPos, startLoc), 0, false, true, forInit)
    }
    if (canBeArrow && !this.canInsertSemicolon()) {
      if (this.eat(types$1.arrow))
        { return this.parseArrowExpression(this.startNodeAt(startPos, startLoc), [id], false, forInit) }
      if (this.options.ecmaVersion >= 8 && id.name === "async" && this.type === types$1.name && !containsEsc &&
          (!this.potentialArrowInForAwait || this.value !== "of" || this.containsEsc)) {
        id = this.parseIdent(false);
        if (this.canInsertSemicolon() || !this.eat(types$1.arrow))
          { this.unexpected(); }
        return this.parseArrowExpression(this.startNodeAt(startPos, startLoc), [id], true, forInit)
      }
    }
    return id

  case types$1.regexp:
    var value = this.value;
    node = this.parseLiteral(value.value);
    node.regex = {pattern: value.pattern, flags: value.flags};
    return node

  case types$1.num: case types$1.string:
    return this.parseLiteral(this.value)

  case types$1._null: case types$1._true: case types$1._false:
    node = this.startNode();
    node.value = this.type === types$1._null ? null : this.type === types$1._true;
    node.raw = this.type.keyword;
    this.next();
    return this.finishNode(node, "Literal")

  case types$1.parenL:
    var start = this.start, expr = this.parseParenAndDistinguishExpression(canBeArrow, forInit);
    if (refDestructuringErrors) {
      if (refDestructuringErrors.parenthesizedAssign < 0 && !this.isSimpleAssignTarget(expr))
        { refDestructuringErrors.parenthesizedAssign = start; }
      if (refDestructuringErrors.parenthesizedBind < 0)
        { refDestructuringErrors.parenthesizedBind = start; }
    }
    return expr

  case types$1.bracketL:
    node = this.startNode();
    this.next();
    node.elements = this.parseExprList(types$1.bracketR, true, true, refDestructuringErrors);
    return this.finishNode(node, "ArrayExpression")

  case types$1.braceL:
    this.overrideContext(types.b_expr);
    return this.parseObj(false, refDestructuringErrors)

  case types$1._function:
    node = this.startNode();
    this.next();
    return this.parseFunction(node, 0)

  case types$1._class:
    return this.parseClass(this.startNode(), false)

  case types$1._new:
    return this.parseNew()

  case types$1.backQuote:
    return this.parseTemplate()

  case types$1._import:
    if (this.options.ecmaVersion >= 11) {
      return this.parseExprImport(forNew)
    } else {
      return this.unexpected()
    }

  default:
    return this.parseExprAtomDefault()
  }
};

pp$5.parseExprAtomDefault = function() {
  this.unexpected();
};

pp$5.parseExprImport = function(forNew) {
  var node = this.startNode();

  // Consume `import` as an identifier for `import.meta`.
  // Because `this.parseIdent(true)` doesn't check escape sequences, it needs the check of `this.containsEsc`.
  if (this.containsEsc) { this.raiseRecoverable(this.start, "Escape sequence in keyword import"); }
  this.next();

  if (this.type === types$1.parenL && !forNew) {
    return this.parseDynamicImport(node)
  } else if (this.type === types$1.dot) {
    var meta = this.startNodeAt(node.start, node.loc && node.loc.start);
    meta.name = "import";
    node.meta = this.finishNode(meta, "Identifier");
    return this.parseImportMeta(node)
  } else {
    this.unexpected();
  }
};

pp$5.parseDynamicImport = function(node) {
  this.next(); // skip `(`

  // Parse node.source.
  node.source = this.parseMaybeAssign();

  if (this.options.ecmaVersion >= 16) {
    if (!this.eat(types$1.parenR)) {
      this.expect(types$1.comma);
      if (!this.afterTrailingComma(types$1.parenR)) {
        node.options = this.parseMaybeAssign();
        if (!this.eat(types$1.parenR)) {
          this.expect(types$1.comma);
          if (!this.afterTrailingComma(types$1.parenR)) {
            this.unexpected();
          }
        }
      } else {
        node.options = null;
      }
    } else {
      node.options = null;
    }
  } else {
    // Verify ending.
    if (!this.eat(types$1.parenR)) {
      var errorPos = this.start;
      if (this.eat(types$1.comma) && this.eat(types$1.parenR)) {
        this.raiseRecoverable(errorPos, "Trailing comma is not allowed in import()");
      } else {
        this.unexpected(errorPos);
      }
    }
  }

  return this.finishNode(node, "ImportExpression")
};

pp$5.parseImportMeta = function(node) {
  this.next(); // skip `.`

  var containsEsc = this.containsEsc;
  node.property = this.parseIdent(true);

  if (node.property.name !== "meta")
    { this.raiseRecoverable(node.property.start, "The only valid meta property for import is 'import.meta'"); }
  if (containsEsc)
    { this.raiseRecoverable(node.start, "'import.meta' must not contain escaped characters"); }
  if (this.options.sourceType !== "module" && !this.options.allowImportExportEverywhere)
    { this.raiseRecoverable(node.start, "Cannot use 'import.meta' outside a module"); }

  return this.finishNode(node, "MetaProperty")
};

pp$5.parseLiteral = function(value) {
  var node = this.startNode();
  node.value = value;
  node.raw = this.input.slice(this.start, this.end);
  if (node.raw.charCodeAt(node.raw.length - 1) === 110)
    { node.bigint = node.value != null ? node.value.toString() : node.raw.slice(0, -1).replace(/_/g, ""); }
  this.next();
  return this.finishNode(node, "Literal")
};

pp$5.parseParenExpression = function() {
  this.expect(types$1.parenL);
  var val = this.parseExpression();
  this.expect(types$1.parenR);
  return val
};

pp$5.shouldParseArrow = function(exprList) {
  return !this.canInsertSemicolon()
};

pp$5.parseParenAndDistinguishExpression = function(canBeArrow, forInit) {
  var startPos = this.start, startLoc = this.startLoc, val, allowTrailingComma = this.options.ecmaVersion >= 8;
  if (this.options.ecmaVersion >= 6) {
    this.next();

    var innerStartPos = this.start, innerStartLoc = this.startLoc;
    var exprList = [], first = true, lastIsComma = false;
    var refDestructuringErrors = new DestructuringErrors, oldYieldPos = this.yieldPos, oldAwaitPos = this.awaitPos, spreadStart;
    this.yieldPos = 0;
    this.awaitPos = 0;
    // Do not save awaitIdentPos to allow checking awaits nested in parameters
    while (this.type !== types$1.parenR) {
      first ? first = false : this.expect(types$1.comma);
      if (allowTrailingComma && this.afterTrailingComma(types$1.parenR, true)) {
        lastIsComma = true;
        break
      } else if (this.type === types$1.ellipsis) {
        spreadStart = this.start;
        exprList.push(this.parseParenItem(this.parseRestBinding()));
        if (this.type === types$1.comma) {
          this.raiseRecoverable(
            this.start,
            "Comma is not permitted after the rest element"
          );
        }
        break
      } else {
        exprList.push(this.parseMaybeAssign(false, refDestructuringErrors, this.parseParenItem));
      }
    }
    var innerEndPos = this.lastTokEnd, innerEndLoc = this.lastTokEndLoc;
    this.expect(types$1.parenR);

    if (canBeArrow && this.shouldParseArrow(exprList) && this.eat(types$1.arrow)) {
      this.checkPatternErrors(refDestructuringErrors, false);
      this.checkYieldAwaitInDefaultParams();
      this.yieldPos = oldYieldPos;
      this.awaitPos = oldAwaitPos;
      return this.parseParenArrowList(startPos, startLoc, exprList, forInit)
    }

    if (!exprList.length || lastIsComma) { this.unexpected(this.lastTokStart); }
    if (spreadStart) { this.unexpected(spreadStart); }
    this.checkExpressionErrors(refDestructuringErrors, true);
    this.yieldPos = oldYieldPos || this.yieldPos;
    this.awaitPos = oldAwaitPos || this.awaitPos;

    if (exprList.length > 1) {
      val = this.startNodeAt(innerStartPos, innerStartLoc);
      val.expressions = exprList;
      this.finishNodeAt(val, "SequenceExpression", innerEndPos, innerEndLoc);
    } else {
      val = exprList[0];
    }
  } else {
    val = this.parseParenExpression();
  }

  if (this.options.preserveParens) {
    var par = this.startNodeAt(startPos, startLoc);
    par.expression = val;
    return this.finishNode(par, "ParenthesizedExpression")
  } else {
    return val
  }
};

pp$5.parseParenItem = function(item) {
  return item
};

pp$5.parseParenArrowList = function(startPos, startLoc, exprList, forInit) {
  return this.parseArrowExpression(this.startNodeAt(startPos, startLoc), exprList, false, forInit)
};

// New's precedence is slightly tricky. It must allow its argument to
// be a `[]` or dot subscript expression, but not a call \u2014 at least,
// not without wrapping it in parentheses. Thus, it uses the noCalls
// argument to parseSubscripts to prevent it from consuming the
// argument list.

var empty = [];

pp$5.parseNew = function() {
  if (this.containsEsc) { this.raiseRecoverable(this.start, "Escape sequence in keyword new"); }
  var node = this.startNode();
  this.next();
  if (this.options.ecmaVersion >= 6 && this.type === types$1.dot) {
    var meta = this.startNodeAt(node.start, node.loc && node.loc.start);
    meta.name = "new";
    node.meta = this.finishNode(meta, "Identifier");
    this.next();
    var containsEsc = this.containsEsc;
    node.property = this.parseIdent(true);
    if (node.property.name !== "target")
      { this.raiseRecoverable(node.property.start, "The only valid meta property for new is 'new.target'"); }
    if (containsEsc)
      { this.raiseRecoverable(node.start, "'new.target' must not contain escaped characters"); }
    if (!this.allowNewDotTarget)
      { this.raiseRecoverable(node.start, "'new.target' can only be used in functions and class static block"); }
    return this.finishNode(node, "MetaProperty")
  }
  var startPos = this.start, startLoc = this.startLoc;
  node.callee = this.parseSubscripts(this.parseExprAtom(null, false, true), startPos, startLoc, true, false);
  if (node.callee.type === "Super")
    { this.raiseRecoverable(startPos, "Invalid use of 'super'"); }
  if (this.eat(types$1.parenL)) { node.arguments = this.parseExprList(types$1.parenR, this.options.ecmaVersion >= 8, false); }
  else { node.arguments = empty; }
  return this.finishNode(node, "NewExpression")
};

// Parse template expression.

pp$5.parseTemplateElement = function(ref) {
  var isTagged = ref.isTagged;

  var elem = this.startNode();
  if (this.type === types$1.invalidTemplate) {
    if (!isTagged) {
      this.raiseRecoverable(this.start, "Bad escape sequence in untagged template literal");
    }
    elem.value = {
      raw: this.value.replace(/\r\n?/g, "\n"),
      cooked: null
    };
  } else {
    elem.value = {
      raw: this.input.slice(this.start, this.end).replace(/\r\n?/g, "\n"),
      cooked: this.value
    };
  }
  this.next();
  elem.tail = this.type === types$1.backQuote;
  return this.finishNode(elem, "TemplateElement")
};

pp$5.parseTemplate = function(ref) {
  if ( ref === void 0 ) ref = {};
  var isTagged = ref.isTagged; if ( isTagged === void 0 ) isTagged = false;

  var node = this.startNode();
  this.next();
  node.expressions = [];
  var curElt = this.parseTemplateElement({isTagged: isTagged});
  node.quasis = [curElt];
  while (!curElt.tail) {
    if (this.type === types$1.eof) { this.raise(this.pos, "Unterminated template literal"); }
    this.expect(types$1.dollarBraceL);
    node.expressions.push(this.parseExpression());
    this.expect(types$1.braceR);
    node.quasis.push(curElt = this.parseTemplateElement({isTagged: isTagged}));
  }
  this.next();
  return this.finishNode(node, "TemplateLiteral")
};

pp$5.isAsyncProp = function(prop) {
  return !prop.computed && prop.key.type === "Identifier" && prop.key.name === "async" &&
    (this.type === types$1.name || this.type === types$1.num || this.type === types$1.string || this.type === types$1.bracketL || this.type.keyword || (this.options.ecmaVersion >= 9 && this.type === types$1.star)) &&
    !lineBreak.test(this.input.slice(this.lastTokEnd, this.start))
};

// Parse an object literal or binding pattern.

pp$5.parseObj = function(isPattern, refDestructuringErrors) {
  var node = this.startNode(), first = true, propHash = {};
  node.properties = [];
  this.next();
  while (!this.eat(types$1.braceR)) {
    if (!first) {
      this.expect(types$1.comma);
      if (this.options.ecmaVersion >= 5 && this.afterTrailingComma(types$1.braceR)) { break }
    } else { first = false; }

    var prop = this.parseProperty(isPattern, refDestructuringErrors);
    if (!isPattern) { this.checkPropClash(prop, propHash, refDestructuringErrors); }
    node.properties.push(prop);
  }
  return this.finishNode(node, isPattern ? "ObjectPattern" : "ObjectExpression")
};

pp$5.parseProperty = function(isPattern, refDestructuringErrors) {
  var prop = this.startNode(), isGenerator, isAsync, startPos, startLoc;
  if (this.options.ecmaVersion >= 9 && this.eat(types$1.ellipsis)) {
    if (isPattern) {
      prop.argument = this.parseIdent(false);
      if (this.type === types$1.comma) {
        this.raiseRecoverable(this.start, "Comma is not permitted after the rest element");
      }
      return this.finishNode(prop, "RestElement")
    }
    // Parse argument.
    prop.argument = this.parseMaybeAssign(false, refDestructuringErrors);
    // To disallow trailing comma via `this.toAssignable()`.
    if (this.type === types$1.comma && refDestructuringErrors && refDestructuringErrors.trailingComma < 0) {
      refDestructuringErrors.trailingComma = this.start;
    }
    // Finish
    return this.finishNode(prop, "SpreadElement")
  }
  if (this.options.ecmaVersion >= 6) {
    prop.method = false;
    prop.shorthand = false;
    if (isPattern || refDestructuringErrors) {
      startPos = this.start;
      startLoc = this.startLoc;
    }
    if (!isPattern)
      { isGenerator = this.eat(types$1.star); }
  }
  var containsEsc = this.containsEsc;
  this.parsePropertyName(prop);
  if (!isPattern && !containsEsc && this.options.ecmaVersion >= 8 && !isGenerator && this.isAsyncProp(prop)) {
    isAsync = true;
    isGenerator = this.options.ecmaVersion >= 9 && this.eat(types$1.star);
    this.parsePropertyName(prop);
  } else {
    isAsync = false;
  }
  this.parsePropertyValue(prop, isPattern, isGenerator, isAsync, startPos, startLoc, refDestructuringErrors, containsEsc);
  return this.finishNode(prop, "Property")
};

pp$5.parseGetterSetter = function(prop) {
  var kind = prop.key.name;
  this.parsePropertyName(prop);
  prop.value = this.parseMethod(false);
  prop.kind = kind;
  var paramCount = prop.kind === "get" ? 0 : 1;
  if (prop.value.params.length !== paramCount) {
    var start = prop.value.start;
    if (prop.kind === "get")
      { this.raiseRecoverable(start, "getter should have no params"); }
    else
      { this.raiseRecoverable(start, "setter should have exactly one param"); }
  } else {
    if (prop.kind === "set" && prop.value.params[0].type === "RestElement")
      { this.raiseRecoverable(prop.value.params[0].start, "Setter cannot use rest params"); }
  }
};

pp$5.parsePropertyValue = function(prop, isPattern, isGenerator, isAsync, startPos, startLoc, refDestructuringErrors, containsEsc) {
  if ((isGenerator || isAsync) && this.type === types$1.colon)
    { this.unexpected(); }

  if (this.eat(types$1.colon)) {
    prop.value = isPattern ? this.parseMaybeDefault(this.start, this.startLoc) : this.parseMaybeAssign(false, refDestructuringErrors);
    prop.kind = "init";
  } else if (this.options.ecmaVersion >= 6 && this.type === types$1.parenL) {
    if (isPattern) { this.unexpected(); }
    prop.method = true;
    prop.value = this.parseMethod(isGenerator, isAsync);
    prop.kind = "init";
  } else if (!isPattern && !containsEsc &&
             this.options.ecmaVersion >= 5 && !prop.computed && prop.key.type === "Identifier" &&
             (prop.key.name === "get" || prop.key.name === "set") &&
             (this.type !== types$1.comma && this.type !== types$1.braceR && this.type !== types$1.eq)) {
    if (isGenerator || isAsync) { this.unexpected(); }
    this.parseGetterSetter(prop);
  } else if (this.options.ecmaVersion >= 6 && !prop.computed && prop.key.type === "Identifier") {
    if (isGenerator || isAsync) { this.unexpected(); }
    this.checkUnreserved(prop.key);
    if (prop.key.name === "await" && !this.awaitIdentPos)
      { this.awaitIdentPos = startPos; }
    if (isPattern) {
      prop.value = this.parseMaybeDefault(startPos, startLoc, this.copyNode(prop.key));
    } else if (this.type === types$1.eq && refDestructuringErrors) {
      if (refDestructuringErrors.shorthandAssign < 0)
        { refDestructuringErrors.shorthandAssign = this.start; }
      prop.value = this.parseMaybeDefault(startPos, startLoc, this.copyNode(prop.key));
    } else {
      prop.value = this.copyNode(prop.key);
    }
    prop.kind = "init";
    prop.shorthand = true;
  } else { this.unexpected(); }
};

pp$5.parsePropertyName = function(prop) {
  if (this.options.ecmaVersion >= 6) {
    if (this.eat(types$1.bracketL)) {
      prop.computed = true;
      prop.key = this.parseMaybeAssign();
      this.expect(types$1.bracketR);
      return prop.key
    } else {
      prop.computed = false;
    }
  }
  return prop.key = this.type === types$1.num || this.type === types$1.string ? this.parseExprAtom() : this.parseIdent(this.options.allowReserved !== "never")
};

// Initialize empty function node.

pp$5.initFunction = function(node) {
  node.id = null;
  if (this.options.ecmaVersion >= 6) { node.generator = node.expression = false; }
  if (this.options.ecmaVersion >= 8) { node.async = false; }
};

// Parse object or class method.

pp$5.parseMethod = function(isGenerator, isAsync, allowDirectSuper) {
  var node = this.startNode(), oldYieldPos = this.yieldPos, oldAwaitPos = this.awaitPos, oldAwaitIdentPos = this.awaitIdentPos;

  this.initFunction(node);
  if (this.options.ecmaVersion >= 6)
    { node.generator = isGenerator; }
  if (this.options.ecmaVersion >= 8)
    { node.async = !!isAsync; }

  this.yieldPos = 0;
  this.awaitPos = 0;
  this.awaitIdentPos = 0;
  this.enterScope(functionFlags(isAsync, node.generator) | SCOPE_SUPER | (allowDirectSuper ? SCOPE_DIRECT_SUPER : 0));

  this.expect(types$1.parenL);
  node.params = this.parseBindingList(types$1.parenR, false, this.options.ecmaVersion >= 8);
  this.checkYieldAwaitInDefaultParams();
  this.parseFunctionBody(node, false, true, false);

  this.yieldPos = oldYieldPos;
  this.awaitPos = oldAwaitPos;
  this.awaitIdentPos = oldAwaitIdentPos;
  return this.finishNode(node, "FunctionExpression")
};

// Parse arrow function expression with given parameters.

pp$5.parseArrowExpression = function(node, params, isAsync, forInit) {
  var oldYieldPos = this.yieldPos, oldAwaitPos = this.awaitPos, oldAwaitIdentPos = this.awaitIdentPos;

  this.enterScope(functionFlags(isAsync, false) | SCOPE_ARROW);
  this.initFunction(node);
  if (this.options.ecmaVersion >= 8) { node.async = !!isAsync; }

  this.yieldPos = 0;
  this.awaitPos = 0;
  this.awaitIdentPos = 0;

  node.params = this.toAssignableList(params, true);
  this.parseFunctionBody(node, true, false, forInit);

  this.yieldPos = oldYieldPos;
  this.awaitPos = oldAwaitPos;
  this.awaitIdentPos = oldAwaitIdentPos;
  return this.finishNode(node, "ArrowFunctionExpression")
};

// Parse function body and check parameters.

pp$5.parseFunctionBody = function(node, isArrowFunction, isMethod, forInit) {
  var isExpression = isArrowFunction && this.type !== types$1.braceL;
  var oldStrict = this.strict, useStrict = false;

  if (isExpression) {
    node.body = this.parseMaybeAssign(forInit);
    node.expression = true;
    this.checkParams(node, false);
  } else {
    var nonSimple = this.options.ecmaVersion >= 7 && !this.isSimpleParamList(node.params);
    if (!oldStrict || nonSimple) {
      useStrict = this.strictDirective(this.end);
      // If this is a strict mode function, verify that argument names
      // are not repeated, and it does not try to bind the words `eval`
      // or `arguments`.
      if (useStrict && nonSimple)
        { this.raiseRecoverable(node.start, "Illegal 'use strict' directive in function with non-simple parameter list"); }
    }
    // Start a new scope with regard to labels and the `inFunction`
    // flag (restore them to their old value afterwards).
    var oldLabels = this.labels;
    this.labels = [];
    if (useStrict) { this.strict = true; }

    // Add the params to varDeclaredNames to ensure that an error is thrown
    // if a let/const declaration in the function clashes with one of the params.
    this.checkParams(node, !oldStrict && !useStrict && !isArrowFunction && !isMethod && this.isSimpleParamList(node.params));
    // Ensure the function name isn't a forbidden identifier in strict mode, e.g. 'eval'
    if (this.strict && node.id) { this.checkLValSimple(node.id, BIND_OUTSIDE); }
    node.body = this.parseBlock(false, undefined, useStrict && !oldStrict);
    node.expression = false;
    this.adaptDirectivePrologue(node.body.body);
    this.labels = oldLabels;
  }
  this.exitScope();
};

pp$5.isSimpleParamList = function(params) {
  for (var i = 0, list = params; i < list.length; i += 1)
    {
    var param = list[i];

    if (param.type !== "Identifier") { return false
  } }
  return true
};

// Checks function params for various disallowed patterns such as using "eval"
// or "arguments" and duplicate parameters.

pp$5.checkParams = function(node, allowDuplicates) {
  var nameHash = Object.create(null);
  for (var i = 0, list = node.params; i < list.length; i += 1)
    {
    var param = list[i];

    this.checkLValInnerPattern(param, BIND_VAR, allowDuplicates ? null : nameHash);
  }
};

// Parses a comma-separated list of expressions, and returns them as
// an array. `close` is the token type that ends the list, and
// `allowEmpty` can be turned on to allow subsequent commas with
// nothing in between them to be parsed as `null` (which is needed
// for array literals).

pp$5.parseExprList = function(close, allowTrailingComma, allowEmpty, refDestructuringErrors) {
  var elts = [], first = true;
  while (!this.eat(close)) {
    if (!first) {
      this.expect(types$1.comma);
      if (allowTrailingComma && this.afterTrailingComma(close)) { break }
    } else { first = false; }

    var elt = (void 0);
    if (allowEmpty && this.type === types$1.comma)
      { elt = null; }
    else if (this.type === types$1.ellipsis) {
      elt = this.parseSpread(refDestructuringErrors);
      if (refDestructuringErrors && this.type === types$1.comma && refDestructuringErrors.trailingComma < 0)
        { refDestructuringErrors.trailingComma = this.start; }
    } else {
      elt = this.parseMaybeAssign(false, refDestructuringErrors);
    }
    elts.push(elt);
  }
  return elts
};

pp$5.checkUnreserved = function(ref) {
  var start = ref.start;
  var end = ref.end;
  var name = ref.name;

  if (this.inGenerator && name === "yield")
    { this.raiseRecoverable(start, "Cannot use 'yield' as identifier inside a generator"); }
  if (this.inAsync && name === "await")
    { this.raiseRecoverable(start, "Cannot use 'await' as identifier inside an async function"); }
  if (!(this.currentThisScope().flags & SCOPE_VAR) && name === "arguments")
    { this.raiseRecoverable(start, "Cannot use 'arguments' in class field initializer"); }
  if (this.inClassStaticBlock && (name === "arguments" || name === "await"))
    { this.raise(start, ("Cannot use " + name + " in class static initialization block")); }
  if (this.keywords.test(name))
    { this.raise(start, ("Unexpected keyword '" + name + "'")); }
  if (this.options.ecmaVersion < 6 &&
    this.input.slice(start, end).indexOf("\\") !== -1) { return }
  var re = this.strict ? this.reservedWordsStrict : this.reservedWords;
  if (re.test(name)) {
    if (!this.inAsync && name === "await")
      { this.raiseRecoverable(start, "Cannot use keyword 'await' outside an async function"); }
    this.raiseRecoverable(start, ("The keyword '" + name + "' is reserved"));
  }
};

// Parse the next token as an identifier. If `liberal` is true (used
// when parsing properties), it will also convert keywords into
// identifiers.

pp$5.parseIdent = function(liberal) {
  var node = this.parseIdentNode();
  this.next(!!liberal);
  this.finishNode(node, "Identifier");
  if (!liberal) {
    this.checkUnreserved(node);
    if (node.name === "await" && !this.awaitIdentPos)
      { this.awaitIdentPos = node.start; }
  }
  return node
};

pp$5.parseIdentNode = function() {
  var node = this.startNode();
  if (this.type === types$1.name) {
    node.name = this.value;
  } else if (this.type.keyword) {
    node.name = this.type.keyword;

    // To fix https://github.com/acornjs/acorn/issues/575
    // `class` and `function` keywords push new context into this.context.
    // But there is no chance to pop the context if the keyword is consumed as an identifier such as a property name.
    // If the previous token is a dot, this does not apply because the context-managing code already ignored the keyword
    if ((node.name === "class" || node.name === "function") &&
      (this.lastTokEnd !== this.lastTokStart + 1 || this.input.charCodeAt(this.lastTokStart) !== 46)) {
      this.context.pop();
    }
    this.type = types$1.name;
  } else {
    this.unexpected();
  }
  return node
};

pp$5.parsePrivateIdent = function() {
  var node = this.startNode();
  if (this.type === types$1.privateId) {
    node.name = this.value;
  } else {
    this.unexpected();
  }
  this.next();
  this.finishNode(node, "PrivateIdentifier");

  // For validating existence
  if (this.options.checkPrivateFields) {
    if (this.privateNameStack.length === 0) {
      this.raise(node.start, ("Private field '#" + (node.name) + "' must be declared in an enclosing class"));
    } else {
      this.privateNameStack[this.privateNameStack.length - 1].used.push(node);
    }
  }

  return node
};

// Parses yield expression inside generator.

pp$5.parseYield = function(forInit) {
  if (!this.yieldPos) { this.yieldPos = this.start; }

  var node = this.startNode();
  this.next();
  if (this.type === types$1.semi || this.canInsertSemicolon() || (this.type !== types$1.star && !this.type.startsExpr)) {
    node.delegate = false;
    node.argument = null;
  } else {
    node.delegate = this.eat(types$1.star);
    node.argument = this.parseMaybeAssign(forInit);
  }
  return this.finishNode(node, "YieldExpression")
};

pp$5.parseAwait = function(forInit) {
  if (!this.awaitPos) { this.awaitPos = this.start; }

  var node = this.startNode();
  this.next();
  node.argument = this.parseMaybeUnary(null, true, false, forInit);
  return this.finishNode(node, "AwaitExpression")
};

var pp$4 = Parser.prototype;

// This function is used to raise exceptions on parse errors. It
// takes an offset integer (into the current `input`) to indicate
// the location of the error, attaches the position to the end
// of the error message, and then raises a `SyntaxError` with that
// message.

pp$4.raise = function(pos, message) {
  var loc = getLineInfo(this.input, pos);
  message += " (" + loc.line + ":" + loc.column + ")";
  if (this.sourceFile) {
    message += " in " + this.sourceFile;
  }
  var err = new SyntaxError(message);
  err.pos = pos; err.loc = loc; err.raisedAt = this.pos;
  throw err
};

pp$4.raiseRecoverable = pp$4.raise;

pp$4.curPosition = function() {
  if (this.options.locations) {
    return new Position(this.curLine, this.pos - this.lineStart)
  }
};

var pp$3 = Parser.prototype;

var Scope = function Scope(flags) {
  this.flags = flags;
  // A list of var-declared names in the current lexical scope
  this.var = [];
  // A list of lexically-declared names in the current lexical scope
  this.lexical = [];
  // A list of lexically-declared FunctionDeclaration names in the current lexical scope
  this.functions = [];
};

// The functions in this module keep track of declared variables in the current scope in order to detect duplicate variable names.

pp$3.enterScope = function(flags) {
  this.scopeStack.push(new Scope(flags));
};

pp$3.exitScope = function() {
  this.scopeStack.pop();
};

// The spec says:
// > At the top level of a function, or script, function declarations are
// > treated like var declarations rather than like lexical declarations.
pp$3.treatFunctionsAsVarInScope = function(scope) {
  return (scope.flags & SCOPE_FUNCTION) || !this.inModule && (scope.flags & SCOPE_TOP)
};

pp$3.declareName = function(name, bindingType, pos) {
  var redeclared = false;
  if (bindingType === BIND_LEXICAL) {
    var scope = this.currentScope();
    redeclared = scope.lexical.indexOf(name) > -1 || scope.functions.indexOf(name) > -1 || scope.var.indexOf(name) > -1;
    scope.lexical.push(name);
    if (this.inModule && (scope.flags & SCOPE_TOP))
      { delete this.undefinedExports[name]; }
  } else if (bindingType === BIND_SIMPLE_CATCH) {
    var scope$1 = this.currentScope();
    scope$1.lexical.push(name);
  } else if (bindingType === BIND_FUNCTION) {
    var scope$2 = this.currentScope();
    if (this.treatFunctionsAsVar)
      { redeclared = scope$2.lexical.indexOf(name) > -1; }
    else
      { redeclared = scope$2.lexical.indexOf(name) > -1 || scope$2.var.indexOf(name) > -1; }
    scope$2.functions.push(name);
  } else {
    for (var i = this.scopeStack.length - 1; i >= 0; --i) {
      var scope$3 = this.scopeStack[i];
      if (scope$3.lexical.indexOf(name) > -1 && !((scope$3.flags & SCOPE_SIMPLE_CATCH) && scope$3.lexical[0] === name) ||
          !this.treatFunctionsAsVarInScope(scope$3) && scope$3.functions.indexOf(name) > -1) {
        redeclared = true;
        break
      }
      scope$3.var.push(name);
      if (this.inModule && (scope$3.flags & SCOPE_TOP))
        { delete this.undefinedExports[name]; }
      if (scope$3.flags & SCOPE_VAR) { break }
    }
  }
  if (redeclared) { this.raiseRecoverable(pos, ("Identifier '" + name + "' has already been declared")); }
};

pp$3.checkLocalExport = function(id) {
  // scope.functions must be empty as Module code is always strict.
  if (this.scopeStack[0].lexical.indexOf(id.name) === -1 &&
      this.scopeStack[0].var.indexOf(id.name) === -1) {
    this.undefinedExports[id.name] = id;
  }
};

pp$3.currentScope = function() {
  return this.scopeStack[this.scopeStack.length - 1]
};

pp$3.currentVarScope = function() {
  for (var i = this.scopeStack.length - 1;; i--) {
    var scope = this.scopeStack[i];
    if (scope.flags & (SCOPE_VAR | SCOPE_CLASS_FIELD_INIT | SCOPE_CLASS_STATIC_BLOCK)) { return scope }
  }
};

// Could be useful for `this`, `new.target`, `super()`, `super.property`, and `super[property]`.
pp$3.currentThisScope = function() {
  for (var i = this.scopeStack.length - 1;; i--) {
    var scope = this.scopeStack[i];
    if (scope.flags & (SCOPE_VAR | SCOPE_CLASS_FIELD_INIT | SCOPE_CLASS_STATIC_BLOCK) &&
        !(scope.flags & SCOPE_ARROW)) { return scope }
  }
};

var Node = function Node(parser, pos, loc) {
  this.type = "";
  this.start = pos;
  this.end = 0;
  if (parser.options.locations)
    { this.loc = new SourceLocation(parser, loc); }
  if (parser.options.directSourceFile)
    { this.sourceFile = parser.options.directSourceFile; }
  if (parser.options.ranges)
    { this.range = [pos, 0]; }
};

// Start an AST node, attaching a start offset.

var pp$2 = Parser.prototype;

pp$2.startNode = function() {
  return new Node(this, this.start, this.startLoc)
};

pp$2.startNodeAt = function(pos, loc) {
  return new Node(this, pos, loc)
};

// Finish an AST node, adding `type` and `end` properties.

function finishNodeAt(node, type, pos, loc) {
  node.type = type;
  node.end = pos;
  if (this.options.locations)
    { node.loc.end = loc; }
  if (this.options.ranges)
    { node.range[1] = pos; }
  return node
}

pp$2.finishNode = function(node, type) {
  return finishNodeAt.call(this, node, type, this.lastTokEnd, this.lastTokEndLoc)
};

// Finish node at given position

pp$2.finishNodeAt = function(node, type, pos, loc) {
  return finishNodeAt.call(this, node, type, pos, loc)
};

pp$2.copyNode = function(node) {
  var newNode = new Node(this, node.start, this.startLoc);
  for (var prop in node) { newNode[prop] = node[prop]; }
  return newNode
};

// This file was generated by "bin/generate-unicode-script-values.js". Do not modify manually!
var scriptValuesAddedInUnicode = "Berf Beria_Erfe Gara Garay Gukh Gurung_Khema Hrkt Katakana_Or_Hiragana Kawi Kirat_Rai Krai Nag_Mundari Nagm Ol_Onal Onao Sidetic Sidt Sunu Sunuwar Tai_Yo Tayo Todhri Todr Tolong_Siki Tols Tulu_Tigalari Tutg Unknown Zzzz";

// This file contains Unicode properties extracted from the ECMAScript specification.
// The lists are extracted like so:
// $$('#table-binary-unicode-properties > figure > table > tbody > tr > td:nth-child(1) code').map(el => el.innerText)

// #table-binary-unicode-properties
var ecma9BinaryProperties = "ASCII ASCII_Hex_Digit AHex Alphabetic Alpha Any Assigned Bidi_Control Bidi_C Bidi_Mirrored Bidi_M Case_Ignorable CI Cased Changes_When_Casefolded CWCF Changes_When_Casemapped CWCM Changes_When_Lowercased CWL Changes_When_NFKC_Casefolded CWKCF Changes_When_Titlecased CWT Changes_When_Uppercased CWU Dash Default_Ignorable_Code_Point DI Deprecated Dep Diacritic Dia Emoji Emoji_Component Emoji_Modifier Emoji_Modifier_Base Emoji_Presentation Extender Ext Grapheme_Base Gr_Base Grapheme_Extend Gr_Ext Hex_Digit Hex IDS_Binary_Operator IDSB IDS_Trinary_Operator IDST ID_Continue IDC ID_Start IDS Ideographic Ideo Join_Control Join_C Logical_Order_Exception LOE Lowercase Lower Math Noncharacter_Code_Point NChar Pattern_Syntax Pat_Syn Pattern_White_Space Pat_WS Quotation_Mark QMark Radical Regional_Indicator RI Sentence_Terminal STerm Soft_Dotted SD Terminal_Punctuation Term Unified_Ideograph UIdeo Uppercase Upper Variation_Selector VS White_Space space XID_Continue XIDC XID_Start XIDS";
var ecma10BinaryProperties = ecma9BinaryProperties + " Extended_Pictographic";
var ecma11BinaryProperties = ecma10BinaryProperties;
var ecma12BinaryProperties = ecma11BinaryProperties + " EBase EComp EMod EPres ExtPict";
var ecma13BinaryProperties = ecma12BinaryProperties;
var ecma14BinaryProperties = ecma13BinaryProperties;

var unicodeBinaryProperties = {
  9: ecma9BinaryProperties,
  10: ecma10BinaryProperties,
  11: ecma11BinaryProperties,
  12: ecma12BinaryProperties,
  13: ecma13BinaryProperties,
  14: ecma14BinaryProperties
};

// #table-binary-unicode-properties-of-strings
var ecma14BinaryPropertiesOfStrings = "Basic_Emoji Emoji_Keycap_Sequence RGI_Emoji_Modifier_Sequence RGI_Emoji_Flag_Sequence RGI_Emoji_Tag_Sequence RGI_Emoji_ZWJ_Sequence RGI_Emoji";

var unicodeBinaryPropertiesOfStrings = {
  9: "",
  10: "",
  11: "",
  12: "",
  13: "",
  14: ecma14BinaryPropertiesOfStrings
};

// #table-unicode-general-category-values
var unicodeGeneralCategoryValues = "Cased_Letter LC Close_Punctuation Pe Connector_Punctuation Pc Control Cc cntrl Currency_Symbol Sc Dash_Punctuation Pd Decimal_Number Nd digit Enclosing_Mark Me Final_Punctuation Pf Format Cf Initial_Punctuation Pi Letter L Letter_Number Nl Line_Separator Zl Lowercase_Letter Ll Mark M Combining_Mark Math_Symbol Sm Modifier_Letter Lm Modifier_Symbol Sk Nonspacing_Mark Mn Number N Open_Punctuation Ps Other C Other_Letter Lo Other_Number No Other_Punctuation Po Other_Symbol So Paragraph_Separator Zp Private_Use Co Punctuation P punct Separator Z Space_Separator Zs Spacing_Mark Mc Surrogate Cs Symbol S Titlecase_Letter Lt Unassigned Cn Uppercase_Letter Lu";

// #table-unicode-script-values
var ecma9ScriptValues = "Adlam Adlm Ahom Anatolian_Hieroglyphs Hluw Arabic Arab Armenian Armn Avestan Avst Balinese Bali Bamum Bamu Bassa_Vah Bass Batak Batk Bengali Beng Bhaiksuki Bhks Bopomofo Bopo Brahmi Brah Braille Brai Buginese Bugi Buhid Buhd Canadian_Aboriginal Cans Carian Cari Caucasian_Albanian Aghb Chakma Cakm Cham Cham Cherokee Cher Common Zyyy Coptic Copt Qaac Cuneiform Xsux Cypriot Cprt Cyrillic Cyrl Deseret Dsrt Devanagari Deva Duployan Dupl Egyptian_Hieroglyphs Egyp Elbasan Elba Ethiopic Ethi Georgian Geor Glagolitic Glag Gothic Goth Grantha Gran Greek Grek Gujarati Gujr Gurmukhi Guru Han Hani Hangul Hang Hanunoo Hano Hatran Hatr Hebrew Hebr Hiragana Hira Imperial_Aramaic Armi Inherited Zinh Qaai Inscriptional_Pahlavi Phli Inscriptional_Parthian Prti Javanese Java Kaithi Kthi Kannada Knda Katakana Kana Kayah_Li Kali Kharoshthi Khar Khmer Khmr Khojki Khoj Khudawadi Sind Lao Laoo Latin Latn Lepcha Lepc Limbu Limb Linear_A Lina Linear_B Linb Lisu Lisu Lycian Lyci Lydian Lydi Mahajani Mahj Malayalam Mlym Mandaic Mand Manichaean Mani Marchen Marc Masaram_Gondi Gonm Meetei_Mayek Mtei Mende_Kikakui Mend Meroitic_Cursive Merc Meroitic_Hieroglyphs Mero Miao Plrd Modi Mongolian Mong Mro Mroo Multani Mult Myanmar Mymr Nabataean Nbat New_Tai_Lue Talu Newa Newa Nko Nkoo Nushu Nshu Ogham Ogam Ol_Chiki Olck Old_Hungarian Hung Old_Italic Ital Old_North_Arabian Narb Old_Permic Perm Old_Persian Xpeo Old_South_Arabian Sarb Old_Turkic Orkh Oriya Orya Osage Osge Osmanya Osma Pahawh_Hmong Hmng Palmyrene Palm Pau_Cin_Hau Pauc Phags_Pa Phag Phoenician Phnx Psalter_Pahlavi Phlp Rejang Rjng Runic Runr Samaritan Samr Saurashtra Saur Sharada Shrd Shavian Shaw Siddham Sidd SignWriting Sgnw Sinhala Sinh Sora_Sompeng Sora Soyombo Soyo Sundanese Sund Syloti_Nagri Sylo Syriac Syrc Tagalog Tglg Tagbanwa Tagb Tai_Le Tale Tai_Tham Lana Tai_Viet Tavt Takri Takr Tamil Taml Tangut Tang Telugu Telu Thaana Thaa Thai Thai Tibetan Tibt Tifinagh Tfng Tirhuta Tirh Ugaritic Ugar Vai Vaii Warang_Citi Wara Yi Yiii Zanabazar_Square Zanb";
var ecma10ScriptValues = ecma9ScriptValues + " Dogra Dogr Gunjala_Gondi Gong Hanifi_Rohingya Rohg Makasar Maka Medefaidrin Medf Old_Sogdian Sogo Sogdian Sogd";
var ecma11ScriptValues = ecma10ScriptValues + " Elymaic Elym Nandinagari Nand Nyiakeng_Puachue_Hmong Hmnp Wancho Wcho";
var ecma12ScriptValues = ecma11ScriptValues + " Chorasmian Chrs Diak Dives_Akuru Khitan_Small_Script Kits Yezi Yezidi";
var ecma13ScriptValues = ecma12ScriptValues + " Cypro_Minoan Cpmn Old_Uyghur Ougr Tangsa Tnsa Toto Vithkuqi Vith";
var ecma14ScriptValues = ecma13ScriptValues + " " + scriptValuesAddedInUnicode;

var unicodeScriptValues = {
  9: ecma9ScriptValues,
  10: ecma10ScriptValues,
  11: ecma11ScriptValues,
  12: ecma12ScriptValues,
  13: ecma13ScriptValues,
  14: ecma14ScriptValues
};

var data = {};
function buildUnicodeData(ecmaVersion) {
  var d = data[ecmaVersion] = {
    binary: wordsRegexp(unicodeBinaryProperties[ecmaVersion] + " " + unicodeGeneralCategoryValues),
    binaryOfStrings: wordsRegexp(unicodeBinaryPropertiesOfStrings[ecmaVersion]),
    nonBinary: {
      General_Category: wordsRegexp(unicodeGeneralCategoryValues),
      Script: wordsRegexp(unicodeScriptValues[ecmaVersion])
    }
  };
  d.nonBinary.Script_Extensions = d.nonBinary.Script;

  d.nonBinary.gc = d.nonBinary.General_Category;
  d.nonBinary.sc = d.nonBinary.Script;
  d.nonBinary.scx = d.nonBinary.Script_Extensions;
}

for (var i = 0, list = [9, 10, 11, 12, 13, 14]; i < list.length; i += 1) {
  var ecmaVersion = list[i];

  buildUnicodeData(ecmaVersion);
}

var pp$1 = Parser.prototype;

// Track disjunction structure to determine whether a duplicate
// capture group name is allowed because it is in a separate branch.
var BranchID = function BranchID(parent, base) {
  // Parent disjunction branch
  this.parent = parent;
  // Identifies this set of sibling branches
  this.base = base || this;
};

BranchID.prototype.separatedFrom = function separatedFrom (alt) {
  // A branch is separate from another branch if they or any of
  // their parents are siblings in a given disjunction
  for (var self = this; self; self = self.parent) {
    for (var other = alt; other; other = other.parent) {
      if (self.base === other.base && self !== other) { return true }
    }
  }
  return false
};

BranchID.prototype.sibling = function sibling () {
  return new BranchID(this.parent, this.base)
};

var RegExpValidationState = function RegExpValidationState(parser) {
  this.parser = parser;
  this.validFlags = "gim" + (parser.options.ecmaVersion >= 6 ? "uy" : "") + (parser.options.ecmaVersion >= 9 ? "s" : "") + (parser.options.ecmaVersion >= 13 ? "d" : "") + (parser.options.ecmaVersion >= 15 ? "v" : "");
  this.unicodeProperties = data[parser.options.ecmaVersion >= 14 ? 14 : parser.options.ecmaVersion];
  this.source = "";
  this.flags = "";
  this.start = 0;
  this.switchU = false;
  this.switchV = false;
  this.switchN = false;
  this.pos = 0;
  this.lastIntValue = 0;
  this.lastStringValue = "";
  this.lastAssertionIsQuantifiable = false;
  this.numCapturingParens = 0;
  this.maxBackReference = 0;
  this.groupNames = Object.create(null);
  this.backReferenceNames = [];
  this.branchID = null;
};

RegExpValidationState.prototype.reset = function reset (start, pattern, flags) {
  var unicodeSets = flags.indexOf("v") !== -1;
  var unicode = flags.indexOf("u") !== -1;
  this.start = start | 0;
  this.source = pattern + "";
  this.flags = flags;
  if (unicodeSets && this.parser.options.ecmaVersion >= 15) {
    this.switchU = true;
    this.switchV = true;
    this.switchN = true;
  } else {
    this.switchU = unicode && this.parser.options.ecmaVersion >= 6;
    this.switchV = false;
    this.switchN = unicode && this.parser.options.ecmaVersion >= 9;
  }
};

RegExpValidationState.prototype.raise = function raise (message) {
  this.parser.raiseRecoverable(this.start, ("Invalid regular expression: /" + (this.source) + "/: " + message));
};

// If u flag is given, this returns the code point at the index (it combines a surrogate pair).
// Otherwise, this returns the code unit of the index (can be a part of a surrogate pair).
RegExpValidationState.prototype.at = function at (i, forceU) {
    if ( forceU === void 0 ) forceU = false;

  var s = this.source;
  var l = s.length;
  if (i >= l) {
    return -1
  }
  var c = s.charCodeAt(i);
  if (!(forceU || this.switchU) || c <= 0xD7FF || c >= 0xE000 || i + 1 >= l) {
    return c
  }
  var next = s.charCodeAt(i + 1);
  return next >= 0xDC00 && next <= 0xDFFF ? (c << 10) + next - 0x35FDC00 : c
};

RegExpValidationState.prototype.nextIndex = function nextIndex (i, forceU) {
    if ( forceU === void 0 ) forceU = false;

  var s = this.source;
  var l = s.length;
  if (i >= l) {
    return l
  }
  var c = s.charCodeAt(i), next;
  if (!(forceU || this.switchU) || c <= 0xD7FF || c >= 0xE000 || i + 1 >= l ||
      (next = s.charCodeAt(i + 1)) < 0xDC00 || next > 0xDFFF) {
    return i + 1
  }
  return i + 2
};

RegExpValidationState.prototype.current = function current (forceU) {
    if ( forceU === void 0 ) forceU = false;

  return this.at(this.pos, forceU)
};

RegExpValidationState.prototype.lookahead = function lookahead (forceU) {
    if ( forceU === void 0 ) forceU = false;

  return this.at(this.nextIndex(this.pos, forceU), forceU)
};

RegExpValidationState.prototype.advance = function advance (forceU) {
    if ( forceU === void 0 ) forceU = false;

  this.pos = this.nextIndex(this.pos, forceU);
};

RegExpValidationState.prototype.eat = function eat (ch, forceU) {
    if ( forceU === void 0 ) forceU = false;

  if (this.current(forceU) === ch) {
    this.advance(forceU);
    return true
  }
  return false
};

RegExpValidationState.prototype.eatChars = function eatChars (chs, forceU) {
    if ( forceU === void 0 ) forceU = false;

  var pos = this.pos;
  for (var i = 0, list = chs; i < list.length; i += 1) {
    var ch = list[i];

      var current = this.at(pos, forceU);
    if (current === -1 || current !== ch) {
      return false
    }
    pos = this.nextIndex(pos, forceU);
  }
  this.pos = pos;
  return true
};

/**
 * Validate the flags part of a given RegExpLiteral.
 *
 * @param {RegExpValidationState} state The state to validate RegExp.
 * @returns {void}
 */
pp$1.validateRegExpFlags = function(state) {
  var validFlags = state.validFlags;
  var flags = state.flags;

  var u = false;
  var v = false;

  for (var i = 0; i < flags.length; i++) {
    var flag = flags.charAt(i);
    if (validFlags.indexOf(flag) === -1) {
      this.raise(state.start, "Invalid regular expression flag");
    }
    if (flags.indexOf(flag, i + 1) > -1) {
      this.raise(state.start, "Duplicate regular expression flag");
    }
    if (flag === "u") { u = true; }
    if (flag === "v") { v = true; }
  }
  if (this.options.ecmaVersion >= 15 && u && v) {
    this.raise(state.start, "Invalid regular expression flag");
  }
};

function hasProp(obj) {
  for (var _ in obj) { return true }
  return false
}

/**
 * Validate the pattern part of a given RegExpLiteral.
 *
 * @param {RegExpValidationState} state The state to validate RegExp.
 * @returns {void}
 */
pp$1.validateRegExpPattern = function(state) {
  this.regexp_pattern(state);

  // The goal symbol for the parse is |Pattern[~U, ~N]|. If the result of
  // parsing contains a |GroupName|, reparse with the goal symbol
  // |Pattern[~U, +N]| and use this result instead. Throw a *SyntaxError*
  // exception if _P_ did not conform to the grammar, if any elements of _P_
  // were not matched by the parse, or if any Early Error conditions exist.
  if (!state.switchN && this.options.ecmaVersion >= 9 && hasProp(state.groupNames)) {
    state.switchN = true;
    this.regexp_pattern(state);
  }
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-Pattern
pp$1.regexp_pattern = function(state) {
  state.pos = 0;
  state.lastIntValue = 0;
  state.lastStringValue = "";
  state.lastAssertionIsQuantifiable = false;
  state.numCapturingParens = 0;
  state.maxBackReference = 0;
  state.groupNames = Object.create(null);
  state.backReferenceNames.length = 0;
  state.branchID = null;

  this.regexp_disjunction(state);

  if (state.pos !== state.source.length) {
    // Make the same messages as V8.
    if (state.eat(0x29 /* ) */)) {
      state.raise("Unmatched ')'");
    }
    if (state.eat(0x5D /* ] */) || state.eat(0x7D /* } */)) {
      state.raise("Lone quantifier brackets");
    }
  }
  if (state.maxBackReference > state.numCapturingParens) {
    state.raise("Invalid escape");
  }
  for (var i = 0, list = state.backReferenceNames; i < list.length; i += 1) {
    var name = list[i];

    if (!state.groupNames[name]) {
      state.raise("Invalid named capture referenced");
    }
  }
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-Disjunction
pp$1.regexp_disjunction = function(state) {
  var trackDisjunction = this.options.ecmaVersion >= 16;
  if (trackDisjunction) { state.branchID = new BranchID(state.branchID, null); }
  this.regexp_alternative(state);
  while (state.eat(0x7C /* | */)) {
    if (trackDisjunction) { state.branchID = state.branchID.sibling(); }
    this.regexp_alternative(state);
  }
  if (trackDisjunction) { state.branchID = state.branchID.parent; }

  // Make the same message as V8.
  if (this.regexp_eatQuantifier(state, true)) {
    state.raise("Nothing to repeat");
  }
  if (state.eat(0x7B /* { */)) {
    state.raise("Lone quantifier brackets");
  }
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-Alternative
pp$1.regexp_alternative = function(state) {
  while (state.pos < state.source.length && this.regexp_eatTerm(state)) {}
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-Term
pp$1.regexp_eatTerm = function(state) {
  if (this.regexp_eatAssertion(state)) {
    // Handle `QuantifiableAssertion Quantifier` alternative.
    // `state.lastAssertionIsQuantifiable` is true if the last eaten Assertion
    // is a QuantifiableAssertion.
    if (state.lastAssertionIsQuantifiable && this.regexp_eatQuantifier(state)) {
      // Make the same message as V8.
      if (state.switchU) {
        state.raise("Invalid quantifier");
      }
    }
    return true
  }

  if (state.switchU ? this.regexp_eatAtom(state) : this.regexp_eatExtendedAtom(state)) {
    this.regexp_eatQuantifier(state);
    return true
  }

  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-Assertion
pp$1.regexp_eatAssertion = function(state) {
  var start = state.pos;
  state.lastAssertionIsQuantifiable = false;

  // ^, $
  if (state.eat(0x5E /* ^ */) || state.eat(0x24 /* $ */)) {
    return true
  }

  // \b \B
  if (state.eat(0x5C /* \ */)) {
    if (state.eat(0x42 /* B */) || state.eat(0x62 /* b */)) {
      return true
    }
    state.pos = start;
  }

  // Lookahead / Lookbehind
  if (state.eat(0x28 /* ( */) && state.eat(0x3F /* ? */)) {
    var lookbehind = false;
    if (this.options.ecmaVersion >= 9) {
      lookbehind = state.eat(0x3C /* < */);
    }
    if (state.eat(0x3D /* = */) || state.eat(0x21 /* ! */)) {
      this.regexp_disjunction(state);
      if (!state.eat(0x29 /* ) */)) {
        state.raise("Unterminated group");
      }
      state.lastAssertionIsQuantifiable = !lookbehind;
      return true
    }
  }

  state.pos = start;
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-Quantifier
pp$1.regexp_eatQuantifier = function(state, noError) {
  if ( noError === void 0 ) noError = false;

  if (this.regexp_eatQuantifierPrefix(state, noError)) {
    state.eat(0x3F /* ? */);
    return true
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-QuantifierPrefix
pp$1.regexp_eatQuantifierPrefix = function(state, noError) {
  return (
    state.eat(0x2A /* * */) ||
    state.eat(0x2B /* + */) ||
    state.eat(0x3F /* ? */) ||
    this.regexp_eatBracedQuantifier(state, noError)
  )
};
pp$1.regexp_eatBracedQuantifier = function(state, noError) {
  var start = state.pos;
  if (state.eat(0x7B /* { */)) {
    var min = 0, max = -1;
    if (this.regexp_eatDecimalDigits(state)) {
      min = state.lastIntValue;
      if (state.eat(0x2C /* , */) && this.regexp_eatDecimalDigits(state)) {
        max = state.lastIntValue;
      }
      if (state.eat(0x7D /* } */)) {
        // SyntaxError in https://www.ecma-international.org/ecma-262/8.0/#sec-term
        if (max !== -1 && max < min && !noError) {
          state.raise("numbers out of order in {} quantifier");
        }
        return true
      }
    }
    if (state.switchU && !noError) {
      state.raise("Incomplete quantifier");
    }
    state.pos = start;
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-Atom
pp$1.regexp_eatAtom = function(state) {
  return (
    this.regexp_eatPatternCharacters(state) ||
    state.eat(0x2E /* . */) ||
    this.regexp_eatReverseSolidusAtomEscape(state) ||
    this.regexp_eatCharacterClass(state) ||
    this.regexp_eatUncapturingGroup(state) ||
    this.regexp_eatCapturingGroup(state)
  )
};
pp$1.regexp_eatReverseSolidusAtomEscape = function(state) {
  var start = state.pos;
  if (state.eat(0x5C /* \ */)) {
    if (this.regexp_eatAtomEscape(state)) {
      return true
    }
    state.pos = start;
  }
  return false
};
pp$1.regexp_eatUncapturingGroup = function(state) {
  var start = state.pos;
  if (state.eat(0x28 /* ( */)) {
    if (state.eat(0x3F /* ? */)) {
      if (this.options.ecmaVersion >= 16) {
        var addModifiers = this.regexp_eatModifiers(state);
        var hasHyphen = state.eat(0x2D /* - */);
        if (addModifiers || hasHyphen) {
          for (var i = 0; i < addModifiers.length; i++) {
            var modifier = addModifiers.charAt(i);
            if (addModifiers.indexOf(modifier, i + 1) > -1) {
              state.raise("Duplicate regular expression modifiers");
            }
          }
          if (hasHyphen) {
            var removeModifiers = this.regexp_eatModifiers(state);
            if (!addModifiers && !removeModifiers && state.current() === 0x3A /* : */) {
              state.raise("Invalid regular expression modifiers");
            }
            for (var i$1 = 0; i$1 < removeModifiers.length; i$1++) {
              var modifier$1 = removeModifiers.charAt(i$1);
              if (
                removeModifiers.indexOf(modifier$1, i$1 + 1) > -1 ||
                addModifiers.indexOf(modifier$1) > -1
              ) {
                state.raise("Duplicate regular expression modifiers");
              }
            }
          }
        }
      }
      if (state.eat(0x3A /* : */)) {
        this.regexp_disjunction(state);
        if (state.eat(0x29 /* ) */)) {
          return true
        }
        state.raise("Unterminated group");
      }
    }
    state.pos = start;
  }
  return false
};
pp$1.regexp_eatCapturingGroup = function(state) {
  if (state.eat(0x28 /* ( */)) {
    if (this.options.ecmaVersion >= 9) {
      this.regexp_groupSpecifier(state);
    } else if (state.current() === 0x3F /* ? */) {
      state.raise("Invalid group");
    }
    this.regexp_disjunction(state);
    if (state.eat(0x29 /* ) */)) {
      state.numCapturingParens += 1;
      return true
    }
    state.raise("Unterminated group");
  }
  return false
};
// RegularExpressionModifiers ::
//   [empty]
//   RegularExpressionModifiers RegularExpressionModifier
pp$1.regexp_eatModifiers = function(state) {
  var modifiers = "";
  var ch = 0;
  while ((ch = state.current()) !== -1 && isRegularExpressionModifier(ch)) {
    modifiers += codePointToString(ch);
    state.advance();
  }
  return modifiers
};
// RegularExpressionModifier :: one of
//   `i` `m` `s`
function isRegularExpressionModifier(ch) {
  return ch === 0x69 /* i */ || ch === 0x6d /* m */ || ch === 0x73 /* s */
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-ExtendedAtom
pp$1.regexp_eatExtendedAtom = function(state) {
  return (
    state.eat(0x2E /* . */) ||
    this.regexp_eatReverseSolidusAtomEscape(state) ||
    this.regexp_eatCharacterClass(state) ||
    this.regexp_eatUncapturingGroup(state) ||
    this.regexp_eatCapturingGroup(state) ||
    this.regexp_eatInvalidBracedQuantifier(state) ||
    this.regexp_eatExtendedPatternCharacter(state)
  )
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-InvalidBracedQuantifier
pp$1.regexp_eatInvalidBracedQuantifier = function(state) {
  if (this.regexp_eatBracedQuantifier(state, true)) {
    state.raise("Nothing to repeat");
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-SyntaxCharacter
pp$1.regexp_eatSyntaxCharacter = function(state) {
  var ch = state.current();
  if (isSyntaxCharacter(ch)) {
    state.lastIntValue = ch;
    state.advance();
    return true
  }
  return false
};
function isSyntaxCharacter(ch) {
  return (
    ch === 0x24 /* $ */ ||
    ch >= 0x28 /* ( */ && ch <= 0x2B /* + */ ||
    ch === 0x2E /* . */ ||
    ch === 0x3F /* ? */ ||
    ch >= 0x5B /* [ */ && ch <= 0x5E /* ^ */ ||
    ch >= 0x7B /* { */ && ch <= 0x7D /* } */
  )
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-PatternCharacter
// But eat eager.
pp$1.regexp_eatPatternCharacters = function(state) {
  var start = state.pos;
  var ch = 0;
  while ((ch = state.current()) !== -1 && !isSyntaxCharacter(ch)) {
    state.advance();
  }
  return state.pos !== start
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-ExtendedPatternCharacter
pp$1.regexp_eatExtendedPatternCharacter = function(state) {
  var ch = state.current();
  if (
    ch !== -1 &&
    ch !== 0x24 /* $ */ &&
    !(ch >= 0x28 /* ( */ && ch <= 0x2B /* + */) &&
    ch !== 0x2E /* . */ &&
    ch !== 0x3F /* ? */ &&
    ch !== 0x5B /* [ */ &&
    ch !== 0x5E /* ^ */ &&
    ch !== 0x7C /* | */
  ) {
    state.advance();
    return true
  }
  return false
};

// GroupSpecifier ::
//   [empty]
//   `?` GroupName
pp$1.regexp_groupSpecifier = function(state) {
  if (state.eat(0x3F /* ? */)) {
    if (!this.regexp_eatGroupName(state)) { state.raise("Invalid group"); }
    var trackDisjunction = this.options.ecmaVersion >= 16;
    var known = state.groupNames[state.lastStringValue];
    if (known) {
      if (trackDisjunction) {
        for (var i = 0, list = known; i < list.length; i += 1) {
          var altID = list[i];

          if (!altID.separatedFrom(state.branchID))
            { state.raise("Duplicate capture group name"); }
        }
      } else {
        state.raise("Duplicate capture group name");
      }
    }
    if (trackDisjunction) {
      (known || (state.groupNames[state.lastStringValue] = [])).push(state.branchID);
    } else {
      state.groupNames[state.lastStringValue] = true;
    }
  }
};

// GroupName ::
//   `<` RegExpIdentifierName `>`
// Note: this updates `state.lastStringValue` property with the eaten name.
pp$1.regexp_eatGroupName = function(state) {
  state.lastStringValue = "";
  if (state.eat(0x3C /* < */)) {
    if (this.regexp_eatRegExpIdentifierName(state) && state.eat(0x3E /* > */)) {
      return true
    }
    state.raise("Invalid capture group name");
  }
  return false
};

// RegExpIdentifierName ::
//   RegExpIdentifierStart
//   RegExpIdentifierName RegExpIdentifierPart
// Note: this updates `state.lastStringValue` property with the eaten name.
pp$1.regexp_eatRegExpIdentifierName = function(state) {
  state.lastStringValue = "";
  if (this.regexp_eatRegExpIdentifierStart(state)) {
    state.lastStringValue += codePointToString(state.lastIntValue);
    while (this.regexp_eatRegExpIdentifierPart(state)) {
      state.lastStringValue += codePointToString(state.lastIntValue);
    }
    return true
  }
  return false
};

// RegExpIdentifierStart ::
//   UnicodeIDStart
//   `$`
//   `_`
//   `\` RegExpUnicodeEscapeSequence[+U]
pp$1.regexp_eatRegExpIdentifierStart = function(state) {
  var start = state.pos;
  var forceU = this.options.ecmaVersion >= 11;
  var ch = state.current(forceU);
  state.advance(forceU);

  if (ch === 0x5C /* \ */ && this.regexp_eatRegExpUnicodeEscapeSequence(state, forceU)) {
    ch = state.lastIntValue;
  }
  if (isRegExpIdentifierStart(ch)) {
    state.lastIntValue = ch;
    return true
  }

  state.pos = start;
  return false
};
function isRegExpIdentifierStart(ch) {
  return isIdentifierStart(ch, true) || ch === 0x24 /* $ */ || ch === 0x5F /* _ */
}

// RegExpIdentifierPart ::
//   UnicodeIDContinue
//   `$`
//   `_`
//   `\` RegExpUnicodeEscapeSequence[+U]
//   <ZWNJ>
//   <ZWJ>
pp$1.regexp_eatRegExpIdentifierPart = function(state) {
  var start = state.pos;
  var forceU = this.options.ecmaVersion >= 11;
  var ch = state.current(forceU);
  state.advance(forceU);

  if (ch === 0x5C /* \ */ && this.regexp_eatRegExpUnicodeEscapeSequence(state, forceU)) {
    ch = state.lastIntValue;
  }
  if (isRegExpIdentifierPart(ch)) {
    state.lastIntValue = ch;
    return true
  }

  state.pos = start;
  return false
};
function isRegExpIdentifierPart(ch) {
  return isIdentifierChar(ch, true) || ch === 0x24 /* $ */ || ch === 0x5F /* _ */ || ch === 0x200C /* <ZWNJ> */ || ch === 0x200D /* <ZWJ> */
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-AtomEscape
pp$1.regexp_eatAtomEscape = function(state) {
  if (
    this.regexp_eatBackReference(state) ||
    this.regexp_eatCharacterClassEscape(state) ||
    this.regexp_eatCharacterEscape(state) ||
    (state.switchN && this.regexp_eatKGroupName(state))
  ) {
    return true
  }
  if (state.switchU) {
    // Make the same message as V8.
    if (state.current() === 0x63 /* c */) {
      state.raise("Invalid unicode escape");
    }
    state.raise("Invalid escape");
  }
  return false
};
pp$1.regexp_eatBackReference = function(state) {
  var start = state.pos;
  if (this.regexp_eatDecimalEscape(state)) {
    var n = state.lastIntValue;
    if (state.switchU) {
      // For SyntaxError in https://www.ecma-international.org/ecma-262/8.0/#sec-atomescape
      if (n > state.maxBackReference) {
        state.maxBackReference = n;
      }
      return true
    }
    if (n <= state.numCapturingParens) {
      return true
    }
    state.pos = start;
  }
  return false
};
pp$1.regexp_eatKGroupName = function(state) {
  if (state.eat(0x6B /* k */)) {
    if (this.regexp_eatGroupName(state)) {
      state.backReferenceNames.push(state.lastStringValue);
      return true
    }
    state.raise("Invalid named reference");
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-CharacterEscape
pp$1.regexp_eatCharacterEscape = function(state) {
  return (
    this.regexp_eatControlEscape(state) ||
    this.regexp_eatCControlLetter(state) ||
    this.regexp_eatZero(state) ||
    this.regexp_eatHexEscapeSequence(state) ||
    this.regexp_eatRegExpUnicodeEscapeSequence(state, false) ||
    (!state.switchU && this.regexp_eatLegacyOctalEscapeSequence(state)) ||
    this.regexp_eatIdentityEscape(state)
  )
};
pp$1.regexp_eatCControlLetter = function(state) {
  var start = state.pos;
  if (state.eat(0x63 /* c */)) {
    if (this.regexp_eatControlLetter(state)) {
      return true
    }
    state.pos = start;
  }
  return false
};
pp$1.regexp_eatZero = function(state) {
  if (state.current() === 0x30 /* 0 */ && !isDecimalDigit(state.lookahead())) {
    state.lastIntValue = 0;
    state.advance();
    return true
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-ControlEscape
pp$1.regexp_eatControlEscape = function(state) {
  var ch = state.current();
  if (ch === 0x74 /* t */) {
    state.lastIntValue = 0x09; /* \t */
    state.advance();
    return true
  }
  if (ch === 0x6E /* n */) {
    state.lastIntValue = 0x0A; /* \n */
    state.advance();
    return true
  }
  if (ch === 0x76 /* v */) {
    state.lastIntValue = 0x0B; /* \v */
    state.advance();
    return true
  }
  if (ch === 0x66 /* f */) {
    state.lastIntValue = 0x0C; /* \f */
    state.advance();
    return true
  }
  if (ch === 0x72 /* r */) {
    state.lastIntValue = 0x0D; /* \r */
    state.advance();
    return true
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-ControlLetter
pp$1.regexp_eatControlLetter = function(state) {
  var ch = state.current();
  if (isControlLetter(ch)) {
    state.lastIntValue = ch % 0x20;
    state.advance();
    return true
  }
  return false
};
function isControlLetter(ch) {
  return (
    (ch >= 0x41 /* A */ && ch <= 0x5A /* Z */) ||
    (ch >= 0x61 /* a */ && ch <= 0x7A /* z */)
  )
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-RegExpUnicodeEscapeSequence
pp$1.regexp_eatRegExpUnicodeEscapeSequence = function(state, forceU) {
  if ( forceU === void 0 ) forceU = false;

  var start = state.pos;
  var switchU = forceU || state.switchU;

  if (state.eat(0x75 /* u */)) {
    if (this.regexp_eatFixedHexDigits(state, 4)) {
      var lead = state.lastIntValue;
      if (switchU && lead >= 0xD800 && lead <= 0xDBFF) {
        var leadSurrogateEnd = state.pos;
        if (state.eat(0x5C /* \ */) && state.eat(0x75 /* u */) && this.regexp_eatFixedHexDigits(state, 4)) {
          var trail = state.lastIntValue;
          if (trail >= 0xDC00 && trail <= 0xDFFF) {
            state.lastIntValue = (lead - 0xD800) * 0x400 + (trail - 0xDC00) + 0x10000;
            return true
          }
        }
        state.pos = leadSurrogateEnd;
        state.lastIntValue = lead;
      }
      return true
    }
    if (
      switchU &&
      state.eat(0x7B /* { */) &&
      this.regexp_eatHexDigits(state) &&
      state.eat(0x7D /* } */) &&
      isValidUnicode(state.lastIntValue)
    ) {
      return true
    }
    if (switchU) {
      state.raise("Invalid unicode escape");
    }
    state.pos = start;
  }

  return false
};
function isValidUnicode(ch) {
  return ch >= 0 && ch <= 0x10FFFF
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-IdentityEscape
pp$1.regexp_eatIdentityEscape = function(state) {
  if (state.switchU) {
    if (this.regexp_eatSyntaxCharacter(state)) {
      return true
    }
    if (state.eat(0x2F /* / */)) {
      state.lastIntValue = 0x2F; /* / */
      return true
    }
    return false
  }

  var ch = state.current();
  if (ch !== 0x63 /* c */ && (!state.switchN || ch !== 0x6B /* k */)) {
    state.lastIntValue = ch;
    state.advance();
    return true
  }

  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-DecimalEscape
pp$1.regexp_eatDecimalEscape = function(state) {
  state.lastIntValue = 0;
  var ch = state.current();
  if (ch >= 0x31 /* 1 */ && ch <= 0x39 /* 9 */) {
    do {
      state.lastIntValue = 10 * state.lastIntValue + (ch - 0x30 /* 0 */);
      state.advance();
    } while ((ch = state.current()) >= 0x30 /* 0 */ && ch <= 0x39 /* 9 */)
    return true
  }
  return false
};

// Return values used by character set parsing methods, needed to
// forbid negation of sets that can match strings.
var CharSetNone = 0; // Nothing parsed
var CharSetOk = 1; // Construct parsed, cannot contain strings
var CharSetString = 2; // Construct parsed, can contain strings

// https://www.ecma-international.org/ecma-262/8.0/#prod-CharacterClassEscape
pp$1.regexp_eatCharacterClassEscape = function(state) {
  var ch = state.current();

  if (isCharacterClassEscape(ch)) {
    state.lastIntValue = -1;
    state.advance();
    return CharSetOk
  }

  var negate = false;
  if (
    state.switchU &&
    this.options.ecmaVersion >= 9 &&
    ((negate = ch === 0x50 /* P */) || ch === 0x70 /* p */)
  ) {
    state.lastIntValue = -1;
    state.advance();
    var result;
    if (
      state.eat(0x7B /* { */) &&
      (result = this.regexp_eatUnicodePropertyValueExpression(state)) &&
      state.eat(0x7D /* } */)
    ) {
      if (negate && result === CharSetString) { state.raise("Invalid property name"); }
      return result
    }
    state.raise("Invalid property name");
  }

  return CharSetNone
};

function isCharacterClassEscape(ch) {
  return (
    ch === 0x64 /* d */ ||
    ch === 0x44 /* D */ ||
    ch === 0x73 /* s */ ||
    ch === 0x53 /* S */ ||
    ch === 0x77 /* w */ ||
    ch === 0x57 /* W */
  )
}

// UnicodePropertyValueExpression ::
//   UnicodePropertyName `=` UnicodePropertyValue
//   LoneUnicodePropertyNameOrValue
pp$1.regexp_eatUnicodePropertyValueExpression = function(state) {
  var start = state.pos;

  // UnicodePropertyName `=` UnicodePropertyValue
  if (this.regexp_eatUnicodePropertyName(state) && state.eat(0x3D /* = */)) {
    var name = state.lastStringValue;
    if (this.regexp_eatUnicodePropertyValue(state)) {
      var value = state.lastStringValue;
      this.regexp_validateUnicodePropertyNameAndValue(state, name, value);
      return CharSetOk
    }
  }
  state.pos = start;

  // LoneUnicodePropertyNameOrValue
  if (this.regexp_eatLoneUnicodePropertyNameOrValue(state)) {
    var nameOrValue = state.lastStringValue;
    return this.regexp_validateUnicodePropertyNameOrValue(state, nameOrValue)
  }
  return CharSetNone
};

pp$1.regexp_validateUnicodePropertyNameAndValue = function(state, name, value) {
  if (!hasOwn(state.unicodeProperties.nonBinary, name))
    { state.raise("Invalid property name"); }
  if (!state.unicodeProperties.nonBinary[name].test(value))
    { state.raise("Invalid property value"); }
};

pp$1.regexp_validateUnicodePropertyNameOrValue = function(state, nameOrValue) {
  if (state.unicodeProperties.binary.test(nameOrValue)) { return CharSetOk }
  if (state.switchV && state.unicodeProperties.binaryOfStrings.test(nameOrValue)) { return CharSetString }
  state.raise("Invalid property name");
};

// UnicodePropertyName ::
//   UnicodePropertyNameCharacters
pp$1.regexp_eatUnicodePropertyName = function(state) {
  var ch = 0;
  state.lastStringValue = "";
  while (isUnicodePropertyNameCharacter(ch = state.current())) {
    state.lastStringValue += codePointToString(ch);
    state.advance();
  }
  return state.lastStringValue !== ""
};

function isUnicodePropertyNameCharacter(ch) {
  return isControlLetter(ch) || ch === 0x5F /* _ */
}

// UnicodePropertyValue ::
//   UnicodePropertyValueCharacters
pp$1.regexp_eatUnicodePropertyValue = function(state) {
  var ch = 0;
  state.lastStringValue = "";
  while (isUnicodePropertyValueCharacter(ch = state.current())) {
    state.lastStringValue += codePointToString(ch);
    state.advance();
  }
  return state.lastStringValue !== ""
};
function isUnicodePropertyValueCharacter(ch) {
  return isUnicodePropertyNameCharacter(ch) || isDecimalDigit(ch)
}

// LoneUnicodePropertyNameOrValue ::
//   UnicodePropertyValueCharacters
pp$1.regexp_eatLoneUnicodePropertyNameOrValue = function(state) {
  return this.regexp_eatUnicodePropertyValue(state)
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-CharacterClass
pp$1.regexp_eatCharacterClass = function(state) {
  if (state.eat(0x5B /* [ */)) {
    var negate = state.eat(0x5E /* ^ */);
    var result = this.regexp_classContents(state);
    if (!state.eat(0x5D /* ] */))
      { state.raise("Unterminated character class"); }
    if (negate && result === CharSetString)
      { state.raise("Negated character class may contain strings"); }
    return true
  }
  return false
};

// https://tc39.es/ecma262/#prod-ClassContents
// https://www.ecma-international.org/ecma-262/8.0/#prod-ClassRanges
pp$1.regexp_classContents = function(state) {
  if (state.current() === 0x5D /* ] */) { return CharSetOk }
  if (state.switchV) { return this.regexp_classSetExpression(state) }
  this.regexp_nonEmptyClassRanges(state);
  return CharSetOk
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-NonemptyClassRanges
// https://www.ecma-international.org/ecma-262/8.0/#prod-NonemptyClassRangesNoDash
pp$1.regexp_nonEmptyClassRanges = function(state) {
  while (this.regexp_eatClassAtom(state)) {
    var left = state.lastIntValue;
    if (state.eat(0x2D /* - */) && this.regexp_eatClassAtom(state)) {
      var right = state.lastIntValue;
      if (state.switchU && (left === -1 || right === -1)) {
        state.raise("Invalid character class");
      }
      if (left !== -1 && right !== -1 && left > right) {
        state.raise("Range out of order in character class");
      }
    }
  }
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-ClassAtom
// https://www.ecma-international.org/ecma-262/8.0/#prod-ClassAtomNoDash
pp$1.regexp_eatClassAtom = function(state) {
  var start = state.pos;

  if (state.eat(0x5C /* \ */)) {
    if (this.regexp_eatClassEscape(state)) {
      return true
    }
    if (state.switchU) {
      // Make the same message as V8.
      var ch$1 = state.current();
      if (ch$1 === 0x63 /* c */ || isOctalDigit(ch$1)) {
        state.raise("Invalid class escape");
      }
      state.raise("Invalid escape");
    }
    state.pos = start;
  }

  var ch = state.current();
  if (ch !== 0x5D /* ] */) {
    state.lastIntValue = ch;
    state.advance();
    return true
  }

  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-ClassEscape
pp$1.regexp_eatClassEscape = function(state) {
  var start = state.pos;

  if (state.eat(0x62 /* b */)) {
    state.lastIntValue = 0x08; /* <BS> */
    return true
  }

  if (state.switchU && state.eat(0x2D /* - */)) {
    state.lastIntValue = 0x2D; /* - */
    return true
  }

  if (!state.switchU && state.eat(0x63 /* c */)) {
    if (this.regexp_eatClassControlLetter(state)) {
      return true
    }
    state.pos = start;
  }

  return (
    this.regexp_eatCharacterClassEscape(state) ||
    this.regexp_eatCharacterEscape(state)
  )
};

// https://tc39.es/ecma262/#prod-ClassSetExpression
// https://tc39.es/ecma262/#prod-ClassUnion
// https://tc39.es/ecma262/#prod-ClassIntersection
// https://tc39.es/ecma262/#prod-ClassSubtraction
pp$1.regexp_classSetExpression = function(state) {
  var result = CharSetOk, subResult;
  if (this.regexp_eatClassSetRange(state)) ; else if (subResult = this.regexp_eatClassSetOperand(state)) {
    if (subResult === CharSetString) { result = CharSetString; }
    // https://tc39.es/ecma262/#prod-ClassIntersection
    var start = state.pos;
    while (state.eatChars([0x26, 0x26] /* && */)) {
      if (
        state.current() !== 0x26 /* & */ &&
        (subResult = this.regexp_eatClassSetOperand(state))
      ) {
        if (subResult !== CharSetString) { result = CharSetOk; }
        continue
      }
      state.raise("Invalid character in character class");
    }
    if (start !== state.pos) { return result }
    // https://tc39.es/ecma262/#prod-ClassSubtraction
    while (state.eatChars([0x2D, 0x2D] /* -- */)) {
      if (this.regexp_eatClassSetOperand(state)) { continue }
      state.raise("Invalid character in character class");
    }
    if (start !== state.pos) { return result }
  } else {
    state.raise("Invalid character in character class");
  }
  // https://tc39.es/ecma262/#prod-ClassUnion
  for (;;) {
    if (this.regexp_eatClassSetRange(state)) { continue }
    subResult = this.regexp_eatClassSetOperand(state);
    if (!subResult) { return result }
    if (subResult === CharSetString) { result = CharSetString; }
  }
};

// https://tc39.es/ecma262/#prod-ClassSetRange
pp$1.regexp_eatClassSetRange = function(state) {
  var start = state.pos;
  if (this.regexp_eatClassSetCharacter(state)) {
    var left = state.lastIntValue;
    if (state.eat(0x2D /* - */) && this.regexp_eatClassSetCharacter(state)) {
      var right = state.lastIntValue;
      if (left !== -1 && right !== -1 && left > right) {
        state.raise("Range out of order in character class");
      }
      return true
    }
    state.pos = start;
  }
  return false
};

// https://tc39.es/ecma262/#prod-ClassSetOperand
pp$1.regexp_eatClassSetOperand = function(state) {
  if (this.regexp_eatClassSetCharacter(state)) { return CharSetOk }
  return this.regexp_eatClassStringDisjunction(state) || this.regexp_eatNestedClass(state)
};

// https://tc39.es/ecma262/#prod-NestedClass
pp$1.regexp_eatNestedClass = function(state) {
  var start = state.pos;
  if (state.eat(0x5B /* [ */)) {
    var negate = state.eat(0x5E /* ^ */);
    var result = this.regexp_classContents(state);
    if (state.eat(0x5D /* ] */)) {
      if (negate && result === CharSetString) {
        state.raise("Negated character class may contain strings");
      }
      return result
    }
    state.pos = start;
  }
  if (state.eat(0x5C /* \ */)) {
    var result$1 = this.regexp_eatCharacterClassEscape(state);
    if (result$1) {
      return result$1
    }
    state.pos = start;
  }
  return null
};

// https://tc39.es/ecma262/#prod-ClassStringDisjunction
pp$1.regexp_eatClassStringDisjunction = function(state) {
  var start = state.pos;
  if (state.eatChars([0x5C, 0x71] /* \q */)) {
    if (state.eat(0x7B /* { */)) {
      var result = this.regexp_classStringDisjunctionContents(state);
      if (state.eat(0x7D /* } */)) {
        return result
      }
    } else {
      // Make the same message as V8.
      state.raise("Invalid escape");
    }
    state.pos = start;
  }
  return null
};

// https://tc39.es/ecma262/#prod-ClassStringDisjunctionContents
pp$1.regexp_classStringDisjunctionContents = function(state) {
  var result = this.regexp_classString(state);
  while (state.eat(0x7C /* | */)) {
    if (this.regexp_classString(state) === CharSetString) { result = CharSetString; }
  }
  return result
};

// https://tc39.es/ecma262/#prod-ClassString
// https://tc39.es/ecma262/#prod-NonEmptyClassString
pp$1.regexp_classString = function(state) {
  var count = 0;
  while (this.regexp_eatClassSetCharacter(state)) { count++; }
  return count === 1 ? CharSetOk : CharSetString
};

// https://tc39.es/ecma262/#prod-ClassSetCharacter
pp$1.regexp_eatClassSetCharacter = function(state) {
  var start = state.pos;
  if (state.eat(0x5C /* \ */)) {
    if (
      this.regexp_eatCharacterEscape(state) ||
      this.regexp_eatClassSetReservedPunctuator(state)
    ) {
      return true
    }
    if (state.eat(0x62 /* b */)) {
      state.lastIntValue = 0x08; /* <BS> */
      return true
    }
    state.pos = start;
    return false
  }
  var ch = state.current();
  if (ch < 0 || ch === state.lookahead() && isClassSetReservedDoublePunctuatorCharacter(ch)) { return false }
  if (isClassSetSyntaxCharacter(ch)) { return false }
  state.advance();
  state.lastIntValue = ch;
  return true
};

// https://tc39.es/ecma262/#prod-ClassSetReservedDoublePunctuator
function isClassSetReservedDoublePunctuatorCharacter(ch) {
  return (
    ch === 0x21 /* ! */ ||
    ch >= 0x23 /* # */ && ch <= 0x26 /* & */ ||
    ch >= 0x2A /* * */ && ch <= 0x2C /* , */ ||
    ch === 0x2E /* . */ ||
    ch >= 0x3A /* : */ && ch <= 0x40 /* @ */ ||
    ch === 0x5E /* ^ */ ||
    ch === 0x60 /* ` */ ||
    ch === 0x7E /* ~ */
  )
}

// https://tc39.es/ecma262/#prod-ClassSetSyntaxCharacter
function isClassSetSyntaxCharacter(ch) {
  return (
    ch === 0x28 /* ( */ ||
    ch === 0x29 /* ) */ ||
    ch === 0x2D /* - */ ||
    ch === 0x2F /* / */ ||
    ch >= 0x5B /* [ */ && ch <= 0x5D /* ] */ ||
    ch >= 0x7B /* { */ && ch <= 0x7D /* } */
  )
}

// https://tc39.es/ecma262/#prod-ClassSetReservedPunctuator
pp$1.regexp_eatClassSetReservedPunctuator = function(state) {
  var ch = state.current();
  if (isClassSetReservedPunctuator(ch)) {
    state.lastIntValue = ch;
    state.advance();
    return true
  }
  return false
};

// https://tc39.es/ecma262/#prod-ClassSetReservedPunctuator
function isClassSetReservedPunctuator(ch) {
  return (
    ch === 0x21 /* ! */ ||
    ch === 0x23 /* # */ ||
    ch === 0x25 /* % */ ||
    ch === 0x26 /* & */ ||
    ch === 0x2C /* , */ ||
    ch === 0x2D /* - */ ||
    ch >= 0x3A /* : */ && ch <= 0x3E /* > */ ||
    ch === 0x40 /* @ */ ||
    ch === 0x60 /* ` */ ||
    ch === 0x7E /* ~ */
  )
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-ClassControlLetter
pp$1.regexp_eatClassControlLetter = function(state) {
  var ch = state.current();
  if (isDecimalDigit(ch) || ch === 0x5F /* _ */) {
    state.lastIntValue = ch % 0x20;
    state.advance();
    return true
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-HexEscapeSequence
pp$1.regexp_eatHexEscapeSequence = function(state) {
  var start = state.pos;
  if (state.eat(0x78 /* x */)) {
    if (this.regexp_eatFixedHexDigits(state, 2)) {
      return true
    }
    if (state.switchU) {
      state.raise("Invalid escape");
    }
    state.pos = start;
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-DecimalDigits
pp$1.regexp_eatDecimalDigits = function(state) {
  var start = state.pos;
  var ch = 0;
  state.lastIntValue = 0;
  while (isDecimalDigit(ch = state.current())) {
    state.lastIntValue = 10 * state.lastIntValue + (ch - 0x30 /* 0 */);
    state.advance();
  }
  return state.pos !== start
};
function isDecimalDigit(ch) {
  return ch >= 0x30 /* 0 */ && ch <= 0x39 /* 9 */
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-HexDigits
pp$1.regexp_eatHexDigits = function(state) {
  var start = state.pos;
  var ch = 0;
  state.lastIntValue = 0;
  while (isHexDigit(ch = state.current())) {
    state.lastIntValue = 16 * state.lastIntValue + hexToInt(ch);
    state.advance();
  }
  return state.pos !== start
};
function isHexDigit(ch) {
  return (
    (ch >= 0x30 /* 0 */ && ch <= 0x39 /* 9 */) ||
    (ch >= 0x41 /* A */ && ch <= 0x46 /* F */) ||
    (ch >= 0x61 /* a */ && ch <= 0x66 /* f */)
  )
}
function hexToInt(ch) {
  if (ch >= 0x41 /* A */ && ch <= 0x46 /* F */) {
    return 10 + (ch - 0x41 /* A */)
  }
  if (ch >= 0x61 /* a */ && ch <= 0x66 /* f */) {
    return 10 + (ch - 0x61 /* a */)
  }
  return ch - 0x30 /* 0 */
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-annexB-LegacyOctalEscapeSequence
// Allows only 0-377(octal) i.e. 0-255(decimal).
pp$1.regexp_eatLegacyOctalEscapeSequence = function(state) {
  if (this.regexp_eatOctalDigit(state)) {
    var n1 = state.lastIntValue;
    if (this.regexp_eatOctalDigit(state)) {
      var n2 = state.lastIntValue;
      if (n1 <= 3 && this.regexp_eatOctalDigit(state)) {
        state.lastIntValue = n1 * 64 + n2 * 8 + state.lastIntValue;
      } else {
        state.lastIntValue = n1 * 8 + n2;
      }
    } else {
      state.lastIntValue = n1;
    }
    return true
  }
  return false
};

// https://www.ecma-international.org/ecma-262/8.0/#prod-OctalDigit
pp$1.regexp_eatOctalDigit = function(state) {
  var ch = state.current();
  if (isOctalDigit(ch)) {
    state.lastIntValue = ch - 0x30; /* 0 */
    state.advance();
    return true
  }
  state.lastIntValue = 0;
  return false
};
function isOctalDigit(ch) {
  return ch >= 0x30 /* 0 */ && ch <= 0x37 /* 7 */
}

// https://www.ecma-international.org/ecma-262/8.0/#prod-Hex4Digits
// https://www.ecma-international.org/ecma-262/8.0/#prod-HexDigit
// And HexDigit HexDigit in https://www.ecma-international.org/ecma-262/8.0/#prod-HexEscapeSequence
pp$1.regexp_eatFixedHexDigits = function(state, length) {
  var start = state.pos;
  state.lastIntValue = 0;
  for (var i = 0; i < length; ++i) {
    var ch = state.current();
    if (!isHexDigit(ch)) {
      state.pos = start;
      return false
    }
    state.lastIntValue = 16 * state.lastIntValue + hexToInt(ch);
    state.advance();
  }
  return true
};

// Object type used to represent tokens. Note that normally, tokens
// simply exist as properties on the parser object. This is only
// used for the onToken callback and the external tokenizer.

var Token = function Token(p) {
  this.type = p.type;
  this.value = p.value;
  this.start = p.start;
  this.end = p.end;
  if (p.options.locations)
    { this.loc = new SourceLocation(p, p.startLoc, p.endLoc); }
  if (p.options.ranges)
    { this.range = [p.start, p.end]; }
};

// ## Tokenizer

var pp = Parser.prototype;

// Move to the next token

pp.next = function(ignoreEscapeSequenceInKeyword) {
  if (!ignoreEscapeSequenceInKeyword && this.type.keyword && this.containsEsc)
    { this.raiseRecoverable(this.start, "Escape sequence in keyword " + this.type.keyword); }
  if (this.options.onToken)
    { this.options.onToken(new Token(this)); }

  this.lastTokEnd = this.end;
  this.lastTokStart = this.start;
  this.lastTokEndLoc = this.endLoc;
  this.lastTokStartLoc = this.startLoc;
  this.nextToken();
};

pp.getToken = function() {
  this.next();
  return new Token(this)
};

// If we're in an ES6 environment, make parsers iterable
if (typeof Symbol !== "undefined")
  { pp[Symbol.iterator] = function() {
    var this$1$1 = this;

    return {
      next: function () {
        var token = this$1$1.getToken();
        return {
          done: token.type === types$1.eof,
          value: token
        }
      }
    }
  }; }

// Toggle strict mode. Re-reads the next number or string to please
// pedantic tests (`"use strict"; 010;` should fail).

// Read a single token, updating the parser object's token-related
// properties.

pp.nextToken = function() {
  var curContext = this.curContext();
  if (!curContext || !curContext.preserveSpace) { this.skipSpace(); }

  this.start = this.pos;
  if (this.options.locations) { this.startLoc = this.curPosition(); }
  if (this.pos >= this.input.length) { return this.finishToken(types$1.eof) }

  if (curContext.override) { return curContext.override(this) }
  else { this.readToken(this.fullCharCodeAtPos()); }
};

pp.readToken = function(code) {
  // Identifier or keyword. '\uXXXX' sequences are allowed in
  // identifiers, so '\' also dispatches to that.
  if (isIdentifierStart(code, this.options.ecmaVersion >= 6) || code === 92 /* '\' */)
    { return this.readWord() }

  return this.getTokenFromCode(code)
};

pp.fullCharCodeAt = function(pos) {
  var code = this.input.charCodeAt(pos);
  if (code <= 0xd7ff || code >= 0xdc00) { return code }
  var next = this.input.charCodeAt(pos + 1);
  return next <= 0xdbff || next >= 0xe000 ? code : (code << 10) + next - 0x35fdc00
};

pp.fullCharCodeAtPos = function() {
  return this.fullCharCodeAt(this.pos)
};

pp.skipBlockComment = function() {
  var startLoc = this.options.onComment && this.curPosition();
  var start = this.pos, end = this.input.indexOf("*/", this.pos += 2);
  if (end === -1) { this.raise(this.pos - 2, "Unterminated comment"); }
  this.pos = end + 2;
  if (this.options.locations) {
    for (var nextBreak = (void 0), pos = start; (nextBreak = nextLineBreak(this.input, pos, this.pos)) > -1;) {
      ++this.curLine;
      pos = this.lineStart = nextBreak;
    }
  }
  if (this.options.onComment)
    { this.options.onComment(true, this.input.slice(start + 2, end), start, this.pos,
                           startLoc, this.curPosition()); }
};

pp.skipLineComment = function(startSkip) {
  var start = this.pos;
  var startLoc = this.options.onComment && this.curPosition();
  var ch = this.input.charCodeAt(this.pos += startSkip);
  while (this.pos < this.input.length && !isNewLine(ch)) {
    ch = this.input.charCodeAt(++this.pos);
  }
  if (this.options.onComment)
    { this.options.onComment(false, this.input.slice(start + startSkip, this.pos), start, this.pos,
                           startLoc, this.curPosition()); }
};

// Called at the start of the parse and after every token. Skips
// whitespace and comments, and.

pp.skipSpace = function() {
  loop: while (this.pos < this.input.length) {
    var ch = this.input.charCodeAt(this.pos);
    switch (ch) {
    case 32: case 160: // ' '
      ++this.pos;
      break
    case 13:
      if (this.input.charCodeAt(this.pos + 1) === 10) {
        ++this.pos;
      }
    case 10: case 8232: case 8233:
      ++this.pos;
      if (this.options.locations) {
        ++this.curLine;
        this.lineStart = this.pos;
      }
      break
    case 47: // '/'
      switch (this.input.charCodeAt(this.pos + 1)) {
      case 42: // '*'
        this.skipBlockComment();
        break
      case 47:
        this.skipLineComment(2);
        break
      default:
        break loop
      }
      break
    default:
      if (ch > 8 && ch < 14 || ch >= 5760 && nonASCIIwhitespace.test(String.fromCharCode(ch))) {
        ++this.pos;
      } else {
        break loop
      }
    }
  }
};

// Called at the end of every token. Sets `end`, `val`, and
// maintains `context` and `exprAllowed`, and skips the space after
// the token, so that the next one's `start` will point at the
// right position.

pp.finishToken = function(type, val) {
  this.end = this.pos;
  if (this.options.locations) { this.endLoc = this.curPosition(); }
  var prevType = this.type;
  this.type = type;
  this.value = val;

  this.updateContext(prevType);
};

// ### Token reading

// This is the function that is called to fetch the next token. It
// is somewhat obscure, because it works in character codes rather
// than characters, and because operator parsing has been inlined
// into it.
//
// All in the name of speed.
//
pp.readToken_dot = function() {
  var next = this.input.charCodeAt(this.pos + 1);
  if (next >= 48 && next <= 57) { return this.readNumber(true) }
  var next2 = this.input.charCodeAt(this.pos + 2);
  if (this.options.ecmaVersion >= 6 && next === 46 && next2 === 46) { // 46 = dot '.'
    this.pos += 3;
    return this.finishToken(types$1.ellipsis)
  } else {
    ++this.pos;
    return this.finishToken(types$1.dot)
  }
};

pp.readToken_slash = function() { // '/'
  var next = this.input.charCodeAt(this.pos + 1);
  if (this.exprAllowed) { ++this.pos; return this.readRegexp() }
  if (next === 61) { return this.finishOp(types$1.assign, 2) }
  return this.finishOp(types$1.slash, 1)
};

pp.readToken_mult_modulo_exp = function(code) { // '%*'
  var next = this.input.charCodeAt(this.pos + 1);
  var size = 1;
  var tokentype = code === 42 ? types$1.star : types$1.modulo;

  // exponentiation operator ** and **=
  if (this.options.ecmaVersion >= 7 && code === 42 && next === 42) {
    ++size;
    tokentype = types$1.starstar;
    next = this.input.charCodeAt(this.pos + 2);
  }

  if (next === 61) { return this.finishOp(types$1.assign, size + 1) }
  return this.finishOp(tokentype, size)
};

pp.readToken_pipe_amp = function(code) { // '|&'
  var next = this.input.charCodeAt(this.pos + 1);
  if (next === code) {
    if (this.options.ecmaVersion >= 12) {
      var next2 = this.input.charCodeAt(this.pos + 2);
      if (next2 === 61) { return this.finishOp(types$1.assign, 3) }
    }
    return this.finishOp(code === 124 ? types$1.logicalOR : types$1.logicalAND, 2)
  }
  if (next === 61) { return this.finishOp(types$1.assign, 2) }
  return this.finishOp(code === 124 ? types$1.bitwiseOR : types$1.bitwiseAND, 1)
};

pp.readToken_caret = function() { // '^'
  var next = this.input.charCodeAt(this.pos + 1);
  if (next === 61) { return this.finishOp(types$1.assign, 2) }
  return this.finishOp(types$1.bitwiseXOR, 1)
};

pp.readToken_plus_min = function(code) { // '+-'
  var next = this.input.charCodeAt(this.pos + 1);
  if (next === code) {
    if (next === 45 && !this.inModule && this.input.charCodeAt(this.pos + 2) === 62 &&
        (this.lastTokEnd === 0 || lineBreak.test(this.input.slice(this.lastTokEnd, this.pos)))) {
      // A `-->` line comment
      this.skipLineComment(3);
      this.skipSpace();
      return this.nextToken()
    }
    return this.finishOp(types$1.incDec, 2)
  }
  if (next === 61) { return this.finishOp(types$1.assign, 2) }
  return this.finishOp(types$1.plusMin, 1)
};

pp.readToken_lt_gt = function(code) { // '<>'
  var next = this.input.charCodeAt(this.pos + 1);
  var size = 1;
  if (next === code) {
    size = code === 62 && this.input.charCodeAt(this.pos + 2) === 62 ? 3 : 2;
    if (this.input.charCodeAt(this.pos + size) === 61) { return this.finishOp(types$1.assign, size + 1) }
    return this.finishOp(types$1.bitShift, size)
  }
  if (next === 33 && code === 60 && !this.inModule && this.input.charCodeAt(this.pos + 2) === 45 &&
      this.input.charCodeAt(this.pos + 3) === 45) {
    // `<!--`, an XML-style comment that should be interpreted as a line comment
    this.skipLineComment(4);
    this.skipSpace();
    return this.nextToken()
  }
  if (next === 61) { size = 2; }
  return this.finishOp(types$1.relational, size)
};

pp.readToken_eq_excl = function(code) { // '=!'
  var next = this.input.charCodeAt(this.pos + 1);
  if (next === 61) { return this.finishOp(types$1.equality, this.input.charCodeAt(this.pos + 2) === 61 ? 3 : 2) }
  if (code === 61 && next === 62 && this.options.ecmaVersion >= 6) { // '=>'
    this.pos += 2;
    return this.finishToken(types$1.arrow)
  }
  return this.finishOp(code === 61 ? types$1.eq : types$1.prefix, 1)
};

pp.readToken_question = function() { // '?'
  var ecmaVersion = this.options.ecmaVersion;
  if (ecmaVersion >= 11) {
    var next = this.input.charCodeAt(this.pos + 1);
    if (next === 46) {
      var next2 = this.input.charCodeAt(this.pos + 2);
      if (next2 < 48 || next2 > 57) { return this.finishOp(types$1.questionDot, 2) }
    }
    if (next === 63) {
      if (ecmaVersion >= 12) {
        var next2$1 = this.input.charCodeAt(this.pos + 2);
        if (next2$1 === 61) { return this.finishOp(types$1.assign, 3) }
      }
      return this.finishOp(types$1.coalesce, 2)
    }
  }
  return this.finishOp(types$1.question, 1)
};

pp.readToken_numberSign = function() { // '#'
  var ecmaVersion = this.options.ecmaVersion;
  var code = 35; // '#'
  if (ecmaVersion >= 13) {
    ++this.pos;
    code = this.fullCharCodeAtPos();
    if (isIdentifierStart(code, true) || code === 92 /* '\' */) {
      return this.finishToken(types$1.privateId, this.readWord1())
    }
  }

  this.raise(this.pos, "Unexpected character '" + codePointToString(code) + "'");
};

pp.getTokenFromCode = function(code) {
  switch (code) {
  // The interpretation of a dot depends on whether it is followed
  // by a digit or another two dots.
  case 46: // '.'
    return this.readToken_dot()

  // Punctuation tokens.
  case 40: ++this.pos; return this.finishToken(types$1.parenL)
  case 41: ++this.pos; return this.finishToken(types$1.parenR)
  case 59: ++this.pos; return this.finishToken(types$1.semi)
  case 44: ++this.pos; return this.finishToken(types$1.comma)
  case 91: ++this.pos; return this.finishToken(types$1.bracketL)
  case 93: ++this.pos; return this.finishToken(types$1.bracketR)
  case 123: ++this.pos; return this.finishToken(types$1.braceL)
  case 125: ++this.pos; return this.finishToken(types$1.braceR)
  case 58: ++this.pos; return this.finishToken(types$1.colon)

  case 96: // '`'
    if (this.options.ecmaVersion < 6) { break }
    ++this.pos;
    return this.finishToken(types$1.backQuote)

  case 48: // '0'
    var next = this.input.charCodeAt(this.pos + 1);
    if (next === 120 || next === 88) { return this.readRadixNumber(16) } // '0x', '0X' - hex number
    if (this.options.ecmaVersion >= 6) {
      if (next === 111 || next === 79) { return this.readRadixNumber(8) } // '0o', '0O' - octal number
      if (next === 98 || next === 66) { return this.readRadixNumber(2) } // '0b', '0B' - binary number
    }

  // Anything else beginning with a digit is an integer, octal
  // number, or float.
  case 49: case 50: case 51: case 52: case 53: case 54: case 55: case 56: case 57: // 1-9
    return this.readNumber(false)

  // Quotes produce strings.
  case 34: case 39: // '"', "'"
    return this.readString(code)

  // Operators are parsed inline in tiny state machines. '=' (61) is
  // often referred to. `finishOp` simply skips the amount of
  // characters it is given as second argument, and returns a token
  // of the type given by its first argument.
  case 47: // '/'
    return this.readToken_slash()

  case 37: case 42: // '%*'
    return this.readToken_mult_modulo_exp(code)

  case 124: case 38: // '|&'
    return this.readToken_pipe_amp(code)

  case 94: // '^'
    return this.readToken_caret()

  case 43: case 45: // '+-'
    return this.readToken_plus_min(code)

  case 60: case 62: // '<>'
    return this.readToken_lt_gt(code)

  case 61: case 33: // '=!'
    return this.readToken_eq_excl(code)

  case 63: // '?'
    return this.readToken_question()

  case 126: // '~'
    return this.finishOp(types$1.prefix, 1)

  case 35: // '#'
    return this.readToken_numberSign()
  }

  this.raise(this.pos, "Unexpected character '" + codePointToString(code) + "'");
};

pp.finishOp = function(type, size) {
  var str = this.input.slice(this.pos, this.pos + size);
  this.pos += size;
  return this.finishToken(type, str)
};

pp.readRegexp = function() {
  var escaped, inClass, start = this.pos;
  for (;;) {
    if (this.pos >= this.input.length) { this.raise(start, "Unterminated regular expression"); }
    var ch = this.input.charAt(this.pos);
    if (lineBreak.test(ch)) { this.raise(start, "Unterminated regular expression"); }
    if (!escaped) {
      if (ch === "[") { inClass = true; }
      else if (ch === "]" && inClass) { inClass = false; }
      else if (ch === "/" && !inClass) { break }
      escaped = ch === "\\";
    } else { escaped = false; }
    ++this.pos;
  }
  var pattern = this.input.slice(start, this.pos);
  ++this.pos;
  var flagsStart = this.pos;
  var flags = this.readWord1();
  if (this.containsEsc) { this.unexpected(flagsStart); }

  // Validate pattern
  var state = this.regexpState || (this.regexpState = new RegExpValidationState(this));
  state.reset(start, pattern, flags);
  this.validateRegExpFlags(state);
  this.validateRegExpPattern(state);

  // Create Literal#value property value.
  var value = null;
  try {
    value = new RegExp(pattern, flags);
  } catch (e) {
    // ESTree requires null if it failed to instantiate RegExp object.
    // https://github.com/estree/estree/blob/a27003adf4fd7bfad44de9cef372a2eacd527b1c/es5.md#regexpliteral
  }

  return this.finishToken(types$1.regexp, {pattern: pattern, flags: flags, value: value})
};

// Read an integer in the given radix. Return null if zero digits
// were read, the integer value otherwise. When `len` is given, this
// will return `null` unless the integer has exactly `len` digits.

pp.readInt = function(radix, len, maybeLegacyOctalNumericLiteral) {
  // `len` is used for character escape sequences. In that case, disallow separators.
  var allowSeparators = this.options.ecmaVersion >= 12 && len === undefined;

  // `maybeLegacyOctalNumericLiteral` is true if it doesn't have prefix (0x,0o,0b)
  // and isn't fraction part nor exponent part. In that case, if the first digit
  // is zero then disallow separators.
  var isLegacyOctalNumericLiteral = maybeLegacyOctalNumericLiteral && this.input.charCodeAt(this.pos) === 48;

  var start = this.pos, total = 0, lastCode = 0;
  for (var i = 0, e = len == null ? Infinity : len; i < e; ++i, ++this.pos) {
    var code = this.input.charCodeAt(this.pos), val = (void 0);

    if (allowSeparators && code === 95) {
      if (isLegacyOctalNumericLiteral) { this.raiseRecoverable(this.pos, "Numeric separator is not allowed in legacy octal numeric literals"); }
      if (lastCode === 95) { this.raiseRecoverable(this.pos, "Numeric separator must be exactly one underscore"); }
      if (i === 0) { this.raiseRecoverable(this.pos, "Numeric separator is not allowed at the first of digits"); }
      lastCode = code;
      continue
    }

    if (code >= 97) { val = code - 97 + 10; } // a
    else if (code >= 65) { val = code - 65 + 10; } // A
    else if (code >= 48 && code <= 57) { val = code - 48; } // 0-9
    else { val = Infinity; }
    if (val >= radix) { break }
    lastCode = code;
    total = total * radix + val;
  }

  if (allowSeparators && lastCode === 95) { this.raiseRecoverable(this.pos - 1, "Numeric separator is not allowed at the last of digits"); }
  if (this.pos === start || len != null && this.pos - start !== len) { return null }

  return total
};

function stringToNumber(str, isLegacyOctalNumericLiteral) {
  if (isLegacyOctalNumericLiteral) {
    return parseInt(str, 8)
  }

  // `parseFloat(value)` stops parsing at the first numeric separator then returns a wrong value.
  return parseFloat(str.replace(/_/g, ""))
}

function stringToBigInt(str) {
  if (typeof BigInt !== "function") {
    return null
  }

  // `BigInt(value)` throws syntax error if the string contains numeric separators.
  return BigInt(str.replace(/_/g, ""))
}

pp.readRadixNumber = function(radix) {
  var start = this.pos;
  this.pos += 2; // 0x
  var val = this.readInt(radix);
  if (val == null) { this.raise(this.start + 2, "Expected number in radix " + radix); }
  if (this.options.ecmaVersion >= 11 && this.input.charCodeAt(this.pos) === 110) {
    val = stringToBigInt(this.input.slice(start, this.pos));
    ++this.pos;
  } else if (isIdentifierStart(this.fullCharCodeAtPos())) { this.raise(this.pos, "Identifier directly after number"); }
  return this.finishToken(types$1.num, val)
};

// Read an integer, octal integer, or floating-point number.

pp.readNumber = function(startsWithDot) {
  var start = this.pos;
  if (!startsWithDot && this.readInt(10, undefined, true) === null) { this.raise(start, "Invalid number"); }
  var octal = this.pos - start >= 2 && this.input.charCodeAt(start) === 48;
  if (octal && this.strict) { this.raise(start, "Invalid number"); }
  var next = this.input.charCodeAt(this.pos);
  if (!octal && !startsWithDot && this.options.ecmaVersion >= 11 && next === 110) {
    var val$1 = stringToBigInt(this.input.slice(start, this.pos));
    ++this.pos;
    if (isIdentifierStart(this.fullCharCodeAtPos())) { this.raise(this.pos, "Identifier directly after number"); }
    return this.finishToken(types$1.num, val$1)
  }
  if (octal && /[89]/.test(this.input.slice(start, this.pos))) { octal = false; }
  if (next === 46 && !octal) { // '.'
    ++this.pos;
    this.readInt(10);
    next = this.input.charCodeAt(this.pos);
  }
  if ((next === 69 || next === 101) && !octal) { // 'eE'
    next = this.input.charCodeAt(++this.pos);
    if (next === 43 || next === 45) { ++this.pos; } // '+-'
    if (this.readInt(10) === null) { this.raise(start, "Invalid number"); }
  }
  if (isIdentifierStart(this.fullCharCodeAtPos())) { this.raise(this.pos, "Identifier directly after number"); }

  var val = stringToNumber(this.input.slice(start, this.pos), octal);
  return this.finishToken(types$1.num, val)
};

// Read a string value, interpreting backslash-escapes.

pp.readCodePoint = function() {
  var ch = this.input.charCodeAt(this.pos), code;

  if (ch === 123) { // '{'
    if (this.options.ecmaVersion < 6) { this.unexpected(); }
    var codePos = ++this.pos;
    code = this.readHexChar(this.input.indexOf("}", this.pos) - this.pos);
    ++this.pos;
    if (code > 0x10FFFF) { this.invalidStringToken(codePos, "Code point out of bounds"); }
  } else {
    code = this.readHexChar(4);
  }
  return code
};

pp.readString = function(quote) {
  var out = "", chunkStart = ++this.pos;
  for (;;) {
    if (this.pos >= this.input.length) { this.raise(this.start, "Unterminated string constant"); }
    var ch = this.input.charCodeAt(this.pos);
    if (ch === quote) { break }
    if (ch === 92) { // '\'
      out += this.input.slice(chunkStart, this.pos);
      out += this.readEscapedChar(false);
      chunkStart = this.pos;
    } else if (ch === 0x2028 || ch === 0x2029) {
      if (this.options.ecmaVersion < 10) { this.raise(this.start, "Unterminated string constant"); }
      ++this.pos;
      if (this.options.locations) {
        this.curLine++;
        this.lineStart = this.pos;
      }
    } else {
      if (isNewLine(ch)) { this.raise(this.start, "Unterminated string constant"); }
      ++this.pos;
    }
  }
  out += this.input.slice(chunkStart, this.pos++);
  return this.finishToken(types$1.string, out)
};

// Reads template string tokens.

var INVALID_TEMPLATE_ESCAPE_ERROR = {};

pp.tryReadTemplateToken = function() {
  this.inTemplateElement = true;
  try {
    this.readTmplToken();
  } catch (err) {
    if (err === INVALID_TEMPLATE_ESCAPE_ERROR) {
      this.readInvalidTemplateToken();
    } else {
      throw err
    }
  }

  this.inTemplateElement = false;
};

pp.invalidStringToken = function(position, message) {
  if (this.inTemplateElement && this.options.ecmaVersion >= 9) {
    throw INVALID_TEMPLATE_ESCAPE_ERROR
  } else {
    this.raise(position, message);
  }
};

pp.readTmplToken = function() {
  var out = "", chunkStart = this.pos;
  for (;;) {
    if (this.pos >= this.input.length) { this.raise(this.start, "Unterminated template"); }
    var ch = this.input.charCodeAt(this.pos);
    if (ch === 96 || ch === 36 && this.input.charCodeAt(this.pos + 1) === 123) { // '`', '${'
      if (this.pos === this.start && (this.type === types$1.template || this.type === types$1.invalidTemplate)) {
        if (ch === 36) {
          this.pos += 2;
          return this.finishToken(types$1.dollarBraceL)
        } else {
          ++this.pos;
          return this.finishToken(types$1.backQuote)
        }
      }
      out += this.input.slice(chunkStart, this.pos);
      return this.finishToken(types$1.template, out)
    }
    if (ch === 92) { // '\'
      out += this.input.slice(chunkStart, this.pos);
      out += this.readEscapedChar(true);
      chunkStart = this.pos;
    } else if (isNewLine(ch)) {
      out += this.input.slice(chunkStart, this.pos);
      ++this.pos;
      switch (ch) {
      case 13:
        if (this.input.charCodeAt(this.pos) === 10) { ++this.pos; }
      case 10:
        out += "\n";
        break
      default:
        out += String.fromCharCode(ch);
        break
      }
      if (this.options.locations) {
        ++this.curLine;
        this.lineStart = this.pos;
      }
      chunkStart = this.pos;
    } else {
      ++this.pos;
    }
  }
};

// Reads a template token to search for the end, without validating any escape sequences
pp.readInvalidTemplateToken = function() {
  for (; this.pos < this.input.length; this.pos++) {
    switch (this.input[this.pos]) {
    case "\\":
      ++this.pos;
      break

    case "$":
      if (this.input[this.pos + 1] !== "{") { break }
      // fall through
    case "`":
      return this.finishToken(types$1.invalidTemplate, this.input.slice(this.start, this.pos))

    case "\r":
      if (this.input[this.pos + 1] === "\n") { ++this.pos; }
      // fall through
    case "\n": case "\u2028": case "\u2029":
      ++this.curLine;
      this.lineStart = this.pos + 1;
      break
    }
  }
  this.raise(this.start, "Unterminated template");
};

// Used to read escaped characters

pp.readEscapedChar = function(inTemplate) {
  var ch = this.input.charCodeAt(++this.pos);
  ++this.pos;
  switch (ch) {
  case 110: return "\n" // 'n' -> '\n'
  case 114: return "\r" // 'r' -> '\r'
  case 120: return String.fromCharCode(this.readHexChar(2)) // 'x'
  case 117: return codePointToString(this.readCodePoint()) // 'u'
  case 116: return "\t" // 't' -> '\t'
  case 98: return "\b" // 'b' -> '\b'
  case 118: return "\u000b" // 'v' -> '\u000b'
  case 102: return "\f" // 'f' -> '\f'
  case 13: if (this.input.charCodeAt(this.pos) === 10) { ++this.pos; } // '\r\n'
  case 10: // ' \n'
    if (this.options.locations) { this.lineStart = this.pos; ++this.curLine; }
    return ""
  case 56:
  case 57:
    if (this.strict) {
      this.invalidStringToken(
        this.pos - 1,
        "Invalid escape sequence"
      );
    }
    if (inTemplate) {
      var codePos = this.pos - 1;

      this.invalidStringToken(
        codePos,
        "Invalid escape sequence in template string"
      );
    }
  default:
    if (ch >= 48 && ch <= 55) {
      var octalStr = this.input.substr(this.pos - 1, 3).match(/^[0-7]+/)[0];
      var octal = parseInt(octalStr, 8);
      if (octal > 255) {
        octalStr = octalStr.slice(0, -1);
        octal = parseInt(octalStr, 8);
      }
      this.pos += octalStr.length - 1;
      ch = this.input.charCodeAt(this.pos);
      if ((octalStr !== "0" || ch === 56 || ch === 57) && (this.strict || inTemplate)) {
        this.invalidStringToken(
          this.pos - 1 - octalStr.length,
          inTemplate
            ? "Octal literal in template string"
            : "Octal literal in strict mode"
        );
      }
      return String.fromCharCode(octal)
    }
    if (isNewLine(ch)) {
      // Unicode new line characters after \ get removed from output in both
      // template literals and strings
      if (this.options.locations) { this.lineStart = this.pos; ++this.curLine; }
      return ""
    }
    return String.fromCharCode(ch)
  }
};

// Used to read character escape sequences ('\x', '\u', '\U').

pp.readHexChar = function(len) {
  var codePos = this.pos;
  var n = this.readInt(16, len);
  if (n === null) { this.invalidStringToken(codePos, "Bad character escape sequence"); }
  return n
};

// Read an identifier, and return it as a string. Sets `this.containsEsc`
// to whether the word contained a '\u' escape.
//
// Incrementally adds only escaped chars, adding other chunks as-is
// as a micro-optimization.

pp.readWord1 = function() {
  this.containsEsc = false;
  var word = "", first = true, chunkStart = this.pos;
  var astral = this.options.ecmaVersion >= 6;
  while (this.pos < this.input.length) {
    var ch = this.fullCharCodeAtPos();
    if (isIdentifierChar(ch, astral)) {
      this.pos += ch <= 0xffff ? 1 : 2;
    } else if (ch === 92) { // "\"
      this.containsEsc = true;
      word += this.input.slice(chunkStart, this.pos);
      var escStart = this.pos;
      if (this.input.charCodeAt(++this.pos) !== 117) // "u"
        { this.invalidStringToken(this.pos, "Expecting Unicode escape sequence \\uXXXX"); }
      ++this.pos;
      var esc = this.readCodePoint();
      if (!(first ? isIdentifierStart : isIdentifierChar)(esc, astral))
        { this.invalidStringToken(escStart, "Invalid Unicode escape"); }
      word += codePointToString(esc);
      chunkStart = this.pos;
    } else {
      break
    }
    first = false;
  }
  return word + this.input.slice(chunkStart, this.pos)
};

// Read an identifier or keyword token. Will check for reserved
// words when necessary.

pp.readWord = function() {
  var word = this.readWord1();
  var type = types$1.name;
  if (this.keywords.test(word)) {
    type = keywords[word];
  }
  return this.finishToken(type, word)
};

// Acorn is a tiny, fast JavaScript parser written in JavaScript.
//
// Acorn was written by Marijn Haverbeke, Ingvar Stepanyan, and
// various contributors and released under an MIT license.
//
// Git repositories for Acorn are available at
//
//     http://marijnhaverbeke.nl/git/acorn
//     https://github.com/acornjs/acorn.git
//
// Please use the [github bug tracker][ghbt] to report issues.
//
// [ghbt]: https://github.com/acornjs/acorn/issues


var version = "8.18.0";

Parser.acorn = {
  Parser: Parser,
  version: version,
  defaultOptions: defaultOptions,
  Position: Position,
  SourceLocation: SourceLocation,
  getLineInfo: getLineInfo,
  Node: Node,
  TokenType: TokenType,
  tokTypes: types$1,
  keywordTypes: keywords,
  TokContext: TokContext,
  tokContexts: types,
  isIdentifierChar: isIdentifierChar,
  isIdentifierStart: isIdentifierStart,
  Token: Token,
  isNewLine: isNewLine,
  lineBreak: lineBreak,
  lineBreakG: lineBreakG,
  nonASCIIwhitespace: nonASCIIwhitespace
};

// The main exported interface (under `self.acorn` when in the
// browser) is a `parse` function that takes a code string and returns
// an abstract syntax tree as specified by the [ESTree spec][estree].
//
// [estree]: https://github.com/estree/estree

function parse(input, options) {
  return Parser.parse(input, options)
}

// This function tries to parse a single expression at a given
// offset in a string. Useful for parsing mixed-language formats
// that embed JavaScript expressions.

function parseExpressionAt(input, pos, options) {
  return Parser.parseExpressionAt(input, pos, options)
}

// Acorn is organized as a tokenizer and a recursive-descent parser.
// The `tokenizer` export provides an interface to the tokenizer.

function tokenizer(input, options) {
  return Parser.tokenizer(input, options)
}

export { Node, Parser, Position, SourceLocation, TokContext, Token, TokenType, defaultOptions, getLineInfo, isIdentifierChar, isIdentifierStart, isNewLine, keywords as keywordTypes, lineBreak, lineBreakG, nonASCIIwhitespace, parse, parseExpressionAt, types as tokContexts, types$1 as tokTypes, tokenizer, version };
'@ | Set-Content (Join-Path $ClawDir "acorn.mjs") -Encoding UTF8
@'
MIT License

Copyright (C) 2012-2022 by various contributors (see AUTHORS)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
'@ | Set-Content (Join-Path $ClawDir "acorn.LICENSE") -Encoding UTF8

# --- Handle -NoUpgrade (re-patch the installed version) --------------
if ($NoUpgrade) {
    New-Item -ItemType Directory -Force -Path $ClawDir | Out-Null
    New-Item -ItemType Directory -Force -Path $BinDir  | Out-Null
    $existingCjs = Join-Path $ClawDir "cli.original.cjs"
    if (-not (Test-Path $existingCjs)) {
        Write-Err "-NoUpgrade requires an existing installation."
        Write-Err "Run a full install first (without -NoUpgrade)."
        exit 1
    }
    $pathMapFile = Join-Path $ClawDir 'pathmap.json'
    $aotManifestFile = Join-Path $ClawDir 'aot-manifest.json'
    $hasAotClean = (-not (Test-Path $aotManifestFile)) -or (Test-Path (Join-Path $ClawDir 'claude.aot.orig.exe'))
    $hasLoaderMetadata = -not (Test-Path $pathMapFile)
    if (-not $hasLoaderMetadata) {
        $entries = (Get-Content $pathMapFile -Raw | ConvertFrom-Json).PSObject.Properties.Value
        $hasLoaderMetadata = @($entries | Where-Object { -not $_.loader }).Count -eq 0
    }
    if ((Test-Path (Join-Path $ClawDir 'source-backup.json')) -and $hasLoaderMetadata -and $hasAotClean) {
        Write-OK "Using complete clean-source backup (-NoUpgrade)"
    } else {
        # Old backups lack clean chunks or asset loader metadata. Recover the exact
        # installed version so -NoUpgrade also repairs asset loading (#233).
        $versionStamp = Join-Path $ClawDir '.source-version'
        $installedVersion = [regex]::Match('', '^(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$')
        if (Test-Path $versionStamp) {
            $installedVersion = [regex]::Match((Get-Content $versionStamp -Raw).Trim(), '^(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$')
        }
        if (-not $installedVersion.Success) {
            $installedVersion = [regex]::Match((Get-Content $existingCjs -Raw), 'Version:\s*(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)')
        }
        if (-not $installedVersion.Success) {
            throw 'No complete source backup and installed version is unknown. Reinstall with -Version <version>.'
        }
        $Version = $installedVersion.Groups[1].Value
        $NoUpgrade = [switch]$false
        Write-OK "Recovering clean source for installed version $Version (one-time download, no version upgrade)"
    }
}
if (-not $NoUpgrade) {

# --- Locate native Bun binary (cli.js source) -------------------------
# Source: npm registry (@anthropic-ai/claude-code-win32-<arch>).
# Local binary detection is intentionally skipped -- see policy note below.

New-Item -ItemType Directory -Force -Path $ClawDir | Out-Null
New-Item -ItemType Directory -Force -Path $BinDir  | Out-Null

$NativeBin = $null
$NativeBinLabel = $null
$NativeBinTmpDir = $null

# Detect platform suffix
if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64" -or $env:PROCESSOR_ARCHITEW6432 -eq "ARM64") {
    $arch = "arm64"
} else {
    $arch = "x64"
}
$platformSuffix = "win32-$arch"

# Detection policy: ALWAYS pull from the npm registry @latest.
#
# Earlier versions of this script also probed local install directories
# (versions/, claude.orig, npm-global, bun-global) before falling back to
# the registry. Every one of those is a stale-source trap: clawgod patches
# out `claude update`, so users never re-run the underlying installers,
# and those directories freeze at whatever version was on disk the day
# clawgod was first installed. `claude update` (which is now redirected
# here) would re-detect the frozen binary forever -- never reaching the
# registry. See INCIDENT_LOG 2026-04-29 entry. The fix is to skip local
# detection entirely; the npm tarball is ~60-90 MB compressed, fetched
# once per upgrade.

# npm registry -- pull the platform tarball directly via Node.
#    Avoids depending on `npm` and `tar` being on PATH (older Windows 10
#    builds lack tar.exe; some PowerShell shims mangle `& npm`). Node is
#    already a hard prerequisite for the patcher, so reuse it.
if (-not $NativeBin) {
    $npmPkg = "@anthropic-ai/claude-code-$platformSuffix"
    Write-Dim "Fetching $npmPkg@$Version from npm registry ..."
    $NativeBinTmpDir = Join-Path $env:TEMP "clawgod-binary-$([Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Force -Path $NativeBinTmpDir | Out-Null
    $fetchScript = Join-Path $NativeBinTmpDir "fetch.mjs"
    $useNpmFetch = $false
    $noProxy = $env:NO_PROXY
    if ($env:HTTPS_PROXY -or $env:HTTP_PROXY) {
        if ($noProxy -match '(?i)npmjs\.org') {
            Write-Dim "NO_PROXY includes npmjs.org -- using direct fetch"
        } elseif (Get-Command npm -ErrorAction SilentlyContinue) {
            $useNpmFetch = $true
        } else {
            Write-Warn "HTTP proxy detected but npm not found. fetch.mjs may not work through your proxy."
            Write-Warn "Install npm or set NO_PROXY=registry.npmjs.org to bypass."
        }
    }
    if ($useNpmFetch) {
        Push-Location $NativeBinTmpDir
        try {
            $npmOut = npm pack "$npmPkg@$Version" --silent 2>&1
            $tarball = Get-ChildItem $NativeBinTmpDir -Filter "*.tgz" | Select-Object -First 1
            if ($tarball) {
                tar xzf $tarball.FullName 2>$null
                $cand = Join-Path $NativeBinTmpDir "package\claude.exe"
                if ((Test-Path $cand) -and (Get-Item $cand).Length -gt 10MB) {
                    $NativeBin = $cand
                    $pkgJson = Join-Path $NativeBinTmpDir "package\package.json"
                    if (Test-Path $pkgJson) {
                        $NativeBinLabel = (Get-Content $pkgJson -Raw | ConvertFrom-Json).version
                    } else { $NativeBinLabel = "npm-latest" }
                    Write-OK "Downloaded $npmPkg@$NativeBinLabel (via npm)"
                }
            }
        } finally { Pop-Location }
        if (-not $NativeBin) {
            Remove-Item -Recurse -Force $NativeBinTmpDir -ErrorAction SilentlyContinue
            Write-Err "npm pack failed. Output:"
            Write-Dim ($npmOut -join "`n")
            exit 1
        }
    } else {
    @'
// Download a scoped npm tarball (no npm CLI dependency) and extract it
// using Node's built-in zlib + a minimal POSIX tar parser.
import { request as httpsRequest } from 'node:https';
import { request as httpRequest } from 'node:http';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { gunzipSync } from 'node:zlib';
import { URL } from 'node:url';

const [, , pkgSpec, outDir] = process.argv;
const last = pkgSpec.lastIndexOf('@');
const pkg = last > 0 ? pkgSpec.slice(0, last) : pkgSpec;
const ver = last > 0 ? pkgSpec.slice(last + 1) : 'latest';

function get(url, redirects = 0) {
  return new Promise((resolve, reject) => {
    if (redirects > 5) return reject(new Error(`Too many redirects`));
    const parsed = new URL(url);
    const reqMod = parsed.protocol === 'https:' ? httpsRequest : httpRequest;
    const opts = { method: 'GET', hostname: parsed.hostname, port: parsed.port || (parsed.protocol === 'https:' ? 443 : 80), path: parsed.pathname + parsed.search };
    reqMod(opts, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume();
        return get(res.headers.location, redirects + 1).then(resolve, reject);
      }
      if (res.statusCode !== 200) {
        res.resume();
        return reject(new Error(`HTTP ${res.statusCode} for ${url}`));
      }
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve(Buffer.concat(chunks)));
      res.on('error', reject);
    }).on('error', reject).end();
  });
}

const metaBuf = await get(`https://registry.npmjs.org/${pkg}/${ver}`);
const meta = JSON.parse(metaBuf.toString('utf8'));
console.log(`Resolved ${pkg}@${meta.version}`);
const tgz = await get(meta.dist.tarball);
console.log(`Downloaded ${(tgz.length / 1024 / 1024).toFixed(1)} MB`);

const buf = gunzipSync(tgz);
mkdirSync(outDir, { recursive: true });
let off = 0, files = 0;
while (off + 512 <= buf.length) {
  const name = buf.slice(off, off + 100).toString('utf8').replace(/\0+$/, '');
  if (!name) break;
  const sizeOct = buf.slice(off + 124, off + 136).toString('utf8').replace(/[\0\s]+$/, '');
  const size = parseInt(sizeOct, 8) || 0;
  const typeflag = String.fromCharCode(buf[off + 156]);
  off += 512;
  if (typeflag === '0' || typeflag === '\0') {
    const dest = join(outDir, name);
    mkdirSync(dirname(dest), { recursive: true });
    writeFileSync(dest, buf.slice(off, off + size));
    files++;
  }
  off += Math.ceil(size / 512) * 512;
}
console.log(`Extracted ${files} files`);
console.log(`VERSION=${meta.version}`);
'@ | Set-Content $fetchScript -Encoding UTF8

        $output = & node $fetchScript "$npmPkg@$Version" $NativeBinTmpDir 2>&1
        $exitCode = $LASTEXITCODE
        $output | ForEach-Object { Write-Host "  $_" }
        Remove-Item -Force $fetchScript -ErrorAction SilentlyContinue

        if ($exitCode -ne 0) {
            Remove-Item -Recurse -Force $NativeBinTmpDir -ErrorAction SilentlyContinue
            Write-Err "Fetch failed (node exit $exitCode). Install the official binary manually:"
            Write-Err "    irm https://claude.ai/install.ps1 | iex"
            exit 1
        }

        $cand = Join-Path $NativeBinTmpDir "package\claude.exe"
        if ((Test-Path $cand) -and (Get-Item $cand).Length -gt 10MB) {
            $NativeBin = $cand
            $verLine = $output | Where-Object { $_ -match '^VERSION=' } | Select-Object -First 1
            if ($verLine) { $NativeBinLabel = ($verLine -replace '^VERSION=', '').Trim() }
            else { $NativeBinLabel = "npm-latest" }
        } else {
            Remove-Item -Recurse -Force $NativeBinTmpDir -ErrorAction SilentlyContinue
            Write-Err "Tarball downloaded but expected package\claude.exe was missing or too small."
            Write-Err "  Tempdir kept for inspection: $NativeBinTmpDir"
            exit 1
        }
        Write-OK "Downloaded $npmPkg@$NativeBinLabel"
    }
}

if (-not $NativeBin) {
    Write-Err "Native Claude Code binary not found"
    Write-Err "Install the official binary first:"
    Write-Err "  irm https://claude.ai/install.ps1 | iex"
    Write-Err "Then re-run this script."
    exit 1
}

# --- Snapshot existing installation for rollback on failure ----------
$RollbackDir = $null
$script:RollbackPending = $false
$RollbackFiles = @("cli.original.cjs","cli.original.cjs.bak","cli.original.js",".source-version",
    "source-backup.json","aot-manifest.json","claude.aot.exe","claude.aot.orig.exe","bunfs","vendor","pathmap.json","extract-natives.mjs","post-process.mjs",
    "repatch.mjs","openai-proxy.cjs","feature-gates.cjs","cli.cjs",".clawgod-version",
    "startup-check.cjs","runtime-helpers.cjs","bun-ant-shim.cjs","patch.mjs","ast-patches.mjs","aot-patches.mjs","acorn.mjs","acorn.LICENSE")
$origCjs = Join-Path $ClawDir "cli.original.cjs"
$sourceVerFile = Join-Path $ClawDir ".source-version"
if ((Test-Path $origCjs) -and (Test-Path $sourceVerFile)) {
    $RollbackDir = Join-Path ([System.IO.Path]::GetTempPath()) ("clawgod-rollback-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $RollbackDir -Force | Out-Null
    try {
        foreach ($f in $RollbackFiles) {
            $path = Join-Path $ClawDir $f
            if (Test-Path $path) { Copy-Item -LiteralPath $path -Destination $RollbackDir -Recurse -Force -ErrorAction Stop }
        }
    } catch {
        Remove-Item -LiteralPath $RollbackDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Could not snapshot existing installation; installation was not changed: $_"
    }
}

function Restore-Install {
    Remove-Item -LiteralPath (Join-Path $ClawDir "claude.staged.exe") -Force -ErrorAction SilentlyContinue
    if (-not $script:RollbackPending) { return }
    $script:RollbackPending = $false
    if (-not $RollbackDir) { return }
    Write-Dim "Rolling back to previous working installation ..."
    try {
        foreach ($f in $RollbackFiles) {
            $path = Join-Path $ClawDir $f
            if (Test-Path $path) { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop }
        }
        Get-ChildItem -LiteralPath $RollbackDir -Force | Copy-Item -Destination $ClawDir -Recurse -Force -ErrorAction Stop
        Write-OK "Restored previous working installation ($((Get-Content $sourceVerFile -Raw).Trim()))."
        Remove-Item -LiteralPath $RollbackDir -Recurse -Force -ErrorAction SilentlyContinue
    } catch {
        Write-Err "Rollback failed; backup kept at $RollbackDir : $_"
    }
}
$script:RollbackPending = $true
trap { Restore-Install; break }

# Always write the extractor (used for cli.js and/or .node modules)
$extractorPath = Join-Path $ClawDir "extract-natives.mjs"
@'
#!/usr/bin/env node
/**
 * ClawGod Bun section extractor
 *
 * Parses the .bun / .bundata (PE/ELF) or __BUN,__bun / __BUN,__bun_data
 * (Mach-O) payload embedded in a Bun standalone executable, walks the module
 * graph, and extracts:
 *   - the entry-point module      \u2192 <out>/cli.original.js
 *   - every loader=napi module    \u2192 <out>/vendor/<name>/<arch>-<os>/<name>.node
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

// \u2500\u2500\u2500 Format constants \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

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

// loader id \u2192 name (also retained for chunk and asset loading semantics)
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

// \u2500\u2500\u2500 Helpers \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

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

// \u2500\u2500\u2500 Section locators (per format) \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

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

// \u2500\u2500\u2500 Payload + module records \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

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

// \u2500\u2500\u2500 Output dispatch \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

function napiBasename(name) {
  // Bun records may use either '/' (POSIX builds) or '\\' (PE) as separator;
  // always normalize so basename grabs the right tail.
  const flat = name.replaceAll('\\', '/');
  const tail = flat.split('/').pop() ?? '';
  return tail.replace(/\.node$/i, '');
}

// \u2500\u2500\u2500 Main \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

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
    console.log(`  aot.bin  ${(buf.length / 1024 / 1024).toFixed(1)} MB \u2192 ${sourceOut}`);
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
  // ESM graph resolves. We flatten <mount>/sub/path \u2192 sub__path and keep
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
      console.log(`  cli.js   ${(m.content.length / 1024 / 1024).toFixed(2)} MB \u2192 ${out} (${m.name})`);
      cliCount++;
    } else if (m.loader === 'napi') {
      const base = napiBasename(m.name);
      if (!base) { console.warn(`  skip napi ${m.name}: empty basename`); dropped++; continue; }
      const dir = join(outputDir, 'vendor', base, platDir);
      mkdirSync(dir, { recursive: true });
      const out = join(dir, `${base}.node`);
      writeFileSync(out, m.content);
      console.log(`  napi     ${(m.content.length / 1024).toFixed(0).padStart(5)} KB \u2192 ${out}`);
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
      console.log(`  chunk    ${(m.content.length / 1024).toFixed(0).padStart(6)} KB \u2192 bunfs/${flat}`);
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
'@ | Set-Content $extractorPath -Encoding UTF8

# --- Extract cli.js + native modules from Bun binary ------------------

# Single extractor pass: writes cli.original.js to $ClawDir and creates
# vendor\<name>\<arch>-<os>\<name>.node for every napi module in one go.
$VendorDir = Join-Path $ClawDir "vendor"
if (Test-Path $VendorDir) { Remove-Item -Recurse -Force $VendorDir }

$BunfsDir = Join-Path $ClawDir "bunfs"
if (Test-Path $BunfsDir) { Remove-Item -Recurse -Force $BunfsDir }
$PathMap = Join-Path $ClawDir "pathmap.json"
if (Test-Path $PathMap) { Remove-Item -Force $PathMap }

$dstCli = Join-Path $ClawDir "cli.original.js"
if (Test-Path $dstCli) { Remove-Item -Force $dstCli }
$aotManifestPath = Join-Path $ClawDir "aot-manifest.json"
foreach ($aotArtifact in @($aotManifestPath, (Join-Path $ClawDir "claude.aot.exe"), (Join-Path $ClawDir "claude.aot.orig.exe"))) {
    if (Test-Path $aotArtifact) { Remove-Item -Force $aotArtifact }
}

Write-Dim "Extracting cli.js + napi modules from $NativeBinLabel ..."
# Under Windows PowerShell 5.1, merging stderr via 2>&1 with
# $ErrorActionPreference = 'Stop' throws a terminating NativeCommandError on
# the first stderr line and swallows the rest of the node stack trace.
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    & node $extractorPath $NativeBin $ClawDir 2>&1 | ForEach-Object { Write-Host "  $_" }
    $extractExit = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $prevEAP
}
if (($extractExit -ne 0) -or (-not (Test-Path $dstCli) -and -not (Test-Path $aotManifestPath))) {
    Write-Err "Failed to extract cli.js or AOT binary from native binary"
    Restore-Install
    exit 1
}

# Note: keep extractorPath around -- repatch.mjs uses it on version drift

# --- Post-process cli.js for Bun runtime -------------------------------

Write-Dim "Rewriting bunfs paths and IIFE invocation ..."
$postProc = Join-Path $ClawDir "post-process.mjs"
@'
import { readFileSync, writeFileSync, unlinkSync, existsSync, realpathSync } from 'fs';
import { dirname, join } from 'path';
import { fileURLToPath } from 'url';
import { parse } from './acorn.mjs';

// Generate paths in the OS's canonical form, including Windows 8.3 aliases.
const here = realpathSync.native(dirname(fileURLToPath(import.meta.url)));
const src = `${here}/cli.original.js`;
const dst = `${here}/cli.original.cjs`;
const pathMapFile = `${here}/pathmap.json`;
const aotManifestFile = `${here}/aot-manifest.json`;

if (existsSync(aotManifestFile)) {
  const manifest = JSON.parse(readFileSync(aotManifestFile, 'utf8'));
  const psScript =
    "$p=if($env:HTTPS_PROXY){$env:HTTPS_PROXY}elseif($env:HTTP_PROXY){$env:HTTP_PROXY}else{$null};" +
    "$u='https://github.com/0Chencc/clawgod/releases/latest/download/install.ps1';" +
    "if($p){iex(irm -Proxy $p $u)}else{iex(irm $u)}";
  const psB64 = Buffer.from(psScript, 'utf16le').toString('base64');
  const launcher = `// ClawGod AOT launcher (Version: ${manifest.version || 'unknown'}, mode: BUNAOT01)
'use strict';
const { spawn, spawnSync } = require('child_process');
const { existsSync } = require('fs');
const { join } = require('path');

const args = process.argv.slice(2);
const sub = args[0];
if (
  (sub === 'update' || sub === 'upgrade') &&
  !args.includes('--help') &&
  !args.includes('-h') &&
  globalThis.__clawgodPatches?.['update-redirect'] !== false
) {
  const ua = args.slice(1);
  const vi = ua.indexOf('--version');
  if (vi >= 0 && ua[vi + 1]) process.env.CLAWGOD_VERSION = ua[vi + 1];
  if (ua.includes('--no-upgrade')) process.env.CLAWGOD_NO_UPGRADE = '1';
  if (ua.includes('--tolerate-stale')) process.env.CLAWGOD_TOLERATE_STALE = '1';
  if (ua.includes('--lean-off')) process.env.CLAWGOD_LEAN_OFF = '1';
  if (ua.includes('--lean-on')) process.env.CLAWGOD_LEAN_ON = '1';
  if (ua.includes('--lean-max')) process.env.CLAWGOD_LEAN_MAX = '1';
  process.stderr.write("[clawgod] 'claude update' is handled by clawgod self-update.\\n[clawgod] To leave clawgod and use vanilla update: bash ~/.clawgod/install.sh --uninstall\\n[clawgod] Continuing now\\u2026\\n");
  const isWin = process.platform === 'win32';
  const cmd = isWin
    ? ['powershell', '-NoProfile', '-EncodedCommand', ${JSON.stringify(psB64)}]
    : ['bash', '-c', 'curl -fsSL https://github.com/0Chencc/clawgod/releases/latest/download/install.sh | bash'];
  const r = spawnSync(cmd[0], cmd.slice(1), { stdio: 'inherit', env: process.env });
  process.exit(r.status || 0);
}

const aotBin = join(__dirname, ${JSON.stringify(manifest.binary)});
if (!existsSync(aotBin)) {
  process.stderr.write('[clawgod] Patched AOT binary not found: ' + aotBin + '\\n');
  process.exit(1);
}

// Spawn asynchronously so cli.cjs's in-process OpenAI proxy stays responsive.
const child = spawn(aotBin, args, {
  stdio: 'inherit',
  env: process.env,
});

const onSigInt = () => {};
const onSigTerm = () => { try { child.kill('SIGTERM'); } catch {} };
const onSigHup = () => { try { child.kill('SIGHUP'); } catch {} };
process.on('SIGINT', onSigInt);
process.on('SIGTERM', onSigTerm);
if (process.platform !== 'win32') process.on('SIGHUP', onSigHup);

child.on('error', (err) => {
  process.stderr.write('[clawgod] Failed to launch AOT binary: ' + err.message + '\\n');
  process.exit(1);
});

child.on('close', (code, signal) => {
  process.off('SIGINT', onSigInt);
  process.off('SIGTERM', onSigTerm);
  if (process.platform !== 'win32') process.off('SIGHUP', onSigHup);
  if (signal) {
    process.kill(process.pid, signal);
    return;
  }
  process.exit(code ?? 1);
});
`;
  writeFileSync(dst, launcher, 'utf8');
  console.log(`cli.original.cjs: ${launcher.length} bytes (AOT launcher for ${manifest.binary}, v${manifest.version || 'unknown'})`);
  process.exit(0);
}

let code = readFileSync(src, 'utf8');

// v2.1.245+ splits the app into an ESM chunk graph; post-process then
// rewrites the whole bunfs/ dir too. Legacy single-bundle has no pathmap.
const isChunked = existsSync(pathMapFile);

// (0) Strip leading @bun pragma comments (e.g. "// @bun @bytecode @bun-cjs\n")
// Bun requires the file to start directly with "(function" (CJS) or the
// first import (ESM) \u2014 any preceding comment breaks that detection.
function stripPragma(c) { return c.replace(/^(?:\/\/[^\n]*\n)+/, ''); }

// build-time fileURLToPath() leaks \u2192 use cli.cjs's own __filename
function fixFileURLs(c) {
  return c.replace(
    /[\w$]+\.fileURLToPath\("file:\/\/\/home\/runner\/work\/claude-cli-internal\/claude-cli-internal\/[^"]*"\)/g,
    () => '__filename',
  );
}

// The native bundle retains loader semantics even for executable extensions.
// Disk require must never execute an embedded text/file asset (#233).
function fixAssetRequires(c, assets) {
  if (!c.includes('require')) return c;
  const loader = `(() => {
    const fs = import.meta.require('node:fs');
    const path = import.meta.require('node:path');
    const types = new Map(${JSON.stringify([...assets])});
    return (id) => {
      if (typeof id === 'string' && path.isAbsolute(id) && fs.existsSync(id)) {
        const canonical = fs.realpathSync.native(id);
        const key = process.platform === 'win32' ? canonical.toLowerCase() : canonical;
        const type = types.get(key);
        if (type === 'text') return fs.readFileSync(id, 'utf8');
        if (type === 'file') return id;
      }
      return import.meta.require(id);
    };
  })()`;
  const isRequire = node => node?.type === 'MemberExpression' &&
    (node.computed ? node.property.value === 'require' : node.property.name === 'require') &&
    node.object.type === 'MetaProperty' && node.object.meta.name === 'import';
  const pending = [parse(c, { ecmaVersion: 'latest', sourceType: 'module' })];
  const edits = [];
  while (pending.length) {
    const node = pending.pop();
    const alias = node.type === 'VariableDeclarator' ? node.init
      : node.type === 'AssignmentExpression' && node.operator === '=' ? node.right : null;
    if (isRequire(alias)) edits.push(alias);
    if (node.type === 'CallExpression' && isRequire(node.callee)) {
      const id = node.arguments[0]?.value;
      const key = typeof id === 'string' && process.platform === 'win32' ? id.toLowerCase() : id;
      if (assets.has(key)) edits.push(node.callee);
    }
    for (const value of Object.values(node)) {
      if (value?.type) pending.push(value);
      else if (Array.isArray(value)) pending.push(...value.filter(child => child?.type));
    }
  }
  for (const node of edits.sort((a, b) => b.start - a.start)) {
    c = c.slice(0, node.start) + loader + c.slice(node.end);
  }
  return c;
}

if (isChunked) {
  // \u2500\u2500 v2.1.245+ ESM chunk graph path \u2500\u2500
  const pathMap = JSON.parse(readFileSync(pathMapFile, 'utf8'));
  // build the replace table: /$bunfs/root/X \u2192 <here>/<relative-on-disk>
  const replaceTable = new Map();
  const assets = new Map();
  const graphFiles = new Set();
  for (const [bunPath, { path, loader }] of Object.entries(pathMap)) {
    const target = join(here, path);
    replaceTable.set(bunPath, target);
    if (loader === 'text' || loader === 'file') {
      const canonical = realpathSync.native(target);
      assets.set(process.platform === 'win32' ? canonical.toLowerCase() : canonical, loader);
    }
    if (['js', 'jsx', 'ts', 'tsx'].includes(loader) && path.startsWith('bunfs/')) {
      graphFiles.add(target);
    }
  }

  function rewriteGraph(text) {
    // Replace string literals containing the virtual in-bundle root
    // (POSIX "/$bunfs/root/..." or Windows single-drive "B:/~BUN/root/...")
    // with the on-disk absolute path from the replace table.
    return text.replace(/["'`](?:\/\$bunfs\/root|[A-Za-z]:\/~BUN\/root)\/[^"'`]+["'`]/g, (m) => {
      const body = m.slice(1, -1);
      const target = replaceTable.get(body) || replaceTable.get(body.replaceAll('\\','/'));
      // JSON.stringify emits a valid JS string literal. This is essential on
      // Windows, where path.join() returns backslashes that would otherwise be
      // interpreted as escapes (for example, \b in "\bunfs").
      return target ? JSON.stringify(target) : m;
    });
  }

  // entry \u2192 cli.original.cjs (ESM, no IIFE wrap)
  code = stripPragma(code);
  code = rewriteGraph(code);
  code = fixFileURLs(code);
  code = fixAssetRequires(code, assets);
  writeFileSync(dst, code);
  unlinkSync(src);

  // Rewrite code chunks only; skill templates must stay byte-for-byte intact.
  let n = 0;
  for (const fp of graphFiles) {
    let fc = readFileSync(fp, 'utf8');
    fc = stripPragma(fc);
    fc = rewriteGraph(fc);
    fc = fixFileURLs(fc);
    fc = fixAssetRequires(fc, assets);
    writeFileSync(fp, fc);
    n++;
  }
  console.log(`cli.original.cjs: ${code.length} bytes (chunked, rewrote ${n} graph files)`);
} else {
  // \u2500\u2500 Legacy single-bundle path \u2500\u2500
  code = stripPragma(code);

  // (1) bunfs .node module paths \u2192 runtime vendor lookup
  code = code.replace(
    /require\(['"](\/\$bunfs\/root\/([\w-]+)\.node)['"]\)/g,
    (m, _full, name) =>
      `require(require('path').join(__dirname,'vendor',${JSON.stringify(name)},\`\${process.arch==='arm64'?'arm64':'x64'}-\${process.platform==='darwin'?'darwin':process.platform==='linux'?'linux':'win32'}\`,${JSON.stringify(name + '.node')}))`,
  );

  code = fixFileURLs(code);

  // (3) make the outer (function(...){...}) actually run
  code = code.replace(/\}\)\s*$/, '})(exports, require, module, __filename, __dirname)');

  writeFileSync(dst, code);
  unlinkSync(src);
  console.log(`cli.original.cjs: ${code.length} bytes`);
}
'@ | Set-Content $postProc -Encoding UTF8
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    & node $postProc 2>&1 | ForEach-Object { Write-Host "  $_" }
    $postProcExit = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $prevEAP
}
if (($postProcExit -ne 0) -or -not (Test-Path (Join-Path $ClawDir "cli.original.cjs"))) {
    Write-Err "Post-process failed"
    Restore-Install
    exit 1
}

# Stamp source version so wrapper can detect drift on next launch
Set-Content -Path (Join-Path $ClawDir ".source-version") -Value $NativeBinLabel -Encoding ASCII

# Keep the binary we just extracted from. cli.cjs points process.execPath at
# claude.orig.exe, so everything Claude re-spawns from execPath (daemon,
# background and forked sessions) runs that file, not the patched bundle. The
# launcher section below swaps it in; staging through $ClawDir keeps that
# section independent of the download above.
if ($NativeBin -and (Test-Path $NativeBin)) {
    Move-Item -Force $NativeBin (Join-Path $ClawDir "claude.staged.exe")
}

# If we pulled the binary from npm into a tmpdir, clean up -- extraction
# is done; drift detection only consults %USERPROFILE%\.local\share\claude\versions\.
if ($NativeBinTmpDir -and (Test-Path $NativeBinTmpDir)) {
    Remove-Item -Recurse -Force $NativeBinTmpDir -ErrorAction SilentlyContinue
}

Write-OK "cli.original.cjs ready ($NativeBinLabel)"

}  # end -NoUpgrade skip

# A failed earlier upgrade may have left a newer native binary staged.
if ($NoUpgrade) {
    Remove-Item -LiteralPath (Join-Path $ClawDir "claude.staged.exe") -Force -ErrorAction SilentlyContinue
}

# --- Write re-patch helper (used by wrapper on version drift) ---------

@'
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
'@ | Set-Content (Join-Path $ClawDir "repatch.mjs") -Encoding UTF8
Write-OK "Re-patch helper installed (repatch.mjs)"

# --- Write OpenAI-compatible proxy ------------------------------------

# NOTE: PowerShell here-string @'...'@ cannot contain a line starting with '@
# The proxy source is identical to the install.sh version.
# $PSScriptRoot is empty when run via iex (e.g. claude update -> iex(irm $url)).
# Join-Path "" "file" throws a terminating error that -ErrorAction cannot catch.
try { $ProxySource = Get-Content (Join-Path $PSScriptRoot "openai-proxy.cjs") -Raw -ErrorAction Stop } catch { $ProxySource = $null }
if (-not $ProxySource) {
  # Inline fallback: fetch from release assets
  $ProxySource = @'
'use strict';
function textParts(content, context) {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) throw new Error(context + ' must be text or content blocks');
  return content.map(function (block) {
    if (block.type !== 'text') throw new Error(context + ': unsupported block ' + block.type);
    return textValue(block.text);
  }).join('\n');
}
function textValue(value) {
  if (typeof value !== 'string') throw new Error('Text content must be a string');
  return value;
}
function userPart(block) {
  if (block.type === 'text') return { type: 'text', text: textValue(block.text) };
  var source = block.source || {};
  if (block.type === 'image') {
    if (source.type === 'base64' && source.data && /^image\//.test(source.media_type))
      return { type: 'image_url', image_url: { url: 'data:' + source.media_type + ';base64,' + source.data } };
    if (source.type === 'url' && source.url) return { type: 'image_url', image_url: { url: source.url } };
    throw new Error('Unsupported image source');
  }
  if (block.type === 'document') {
    if (block.citations && block.citations.enabled) throw new Error('Document citations are not supported by openai-chat');
    if (source.type === 'text') return { type: 'text', text: textValue(source.data) };
    if (source.type === 'base64' && source.media_type === 'application/pdf' && source.data)
      return { type: 'file', file: { filename: block.title || 'document.pdf', file_data: 'data:application/pdf;base64,' + source.data } };
    throw new Error('Unsupported document source; use base64 PDF (requires upstream file support) or text');
  }
  throw new Error('Unsupported user content block: ' + block.type);
}
function translateMessages(msgs) {
  if (!Array.isArray(msgs)) throw new Error('messages must be an array');
  var out = [];
  for (var msg of msgs) {
    // Some clients supply system instructions inside the conversation rather
    // than only in body.system. Chat Completions supports these directly;
    // retain their position and never silently discard instruction content.
    if (msg.role === 'system') {
      out.push({ role: 'system', content: textParts(msg.content, 'System message') });
      continue;
    }
    if (msg.role !== 'user' && msg.role !== 'assistant') throw new Error('Unsupported message role: ' + msg.role);
    if (typeof msg.content === 'string') { out.push({ role: msg.role, content: msg.content }); continue; }
    if (!Array.isArray(msg.content)) throw new Error('Message content must be text or content blocks');
    if (msg.role === 'user') {
      var parts = [];
      for (var block of msg.content) {
        if (block.type === 'tool_result') {
          var text = block.content === undefined ? '' : textParts(block.content, 'Tool result');
          out.push({ role: 'tool', tool_call_id: block.tool_use_id, content: (block.is_error ? '[ERROR] ' : '') + text });
        } else parts.push(userPart(block));
      }
      // All tool results must precede the next user turn (including parallel calls).
      if (parts.length) out.push({ role: 'user', content: parts.length === 1 && parts[0].type === 'text' ? parts[0].text : parts });
    } else {
      var textContent = '', toolCalls = [];
      for (var b of msg.content) {
        if (b.type === 'text') textContent += textValue(b.text);
        else if (b.type === 'tool_use') toolCalls.push({ id: b.id, type: 'function', function: { name: b.name, arguments: typeof b.input === 'string' ? b.input : JSON.stringify(b.input) } });
        // Anthropic thinking signatures cannot be replayed to Chat Completions.
        else if (b.type !== 'thinking' && b.type !== 'redacted_thinking') throw new Error('Unsupported assistant content block: ' + b.type);
      }
      var assistantMsg = { role: 'assistant', content: textContent || null };
      if (toolCalls.length) assistantMsg.tool_calls = toolCalls;
      out.push(assistantMsg);
    }
  }
  return out;
}
function translateRequest(body, configuredEffort) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) throw new Error('Request must be an object');
  var messages = body.system ? [{ role: 'system', content: textParts(body.system, 'System prompt') }] : [];
  var result = { model: body.model, messages: messages.concat(translateMessages(body.messages || [])), stream: !!body.stream };
  if (body.max_tokens !== undefined) result.max_tokens = body.max_tokens;
  if (body.temperature !== undefined) result.temperature = body.temperature;
  if (body.top_p !== undefined) result.top_p = body.top_p;
  if (body.stop_sequences) result.stop = body.stop_sequences;
  var effort = configuredEffort || (body.output_config && body.output_config.effort);
  if (effort && effort !== 'auto') result.reasoning_effort = effort === 'max' ? 'xhigh' : effort;
  if (body.tools && body.tools.length) result.tools = body.tools.map(function (tool) {
    if (tool.type && tool.type !== 'custom') throw new Error('Unsupported tool type: ' + tool.type);
    return { type: 'function', function: { name: tool.name, description: tool.description || '', parameters: tool.input_schema || { type: 'object', properties: {} } } };
  });
  if (body.tool_choice) {
    var choice = body.tool_choice;
    if (choice.type === 'tool' && choice.name) result.tool_choice = { type: 'function', function: { name: choice.name } };
    else if (choice.type === 'any') result.tool_choice = 'required';
    else if (choice.type === 'auto' || choice.type === 'none') result.tool_choice = choice.type;
    else throw new Error('Unsupported tool_choice');
    if (choice.disable_parallel_tool_use !== undefined) result.parallel_tool_calls = !choice.disable_parallel_tool_use;
  }
  if (body.output_config && body.output_config.format) throw new Error('Structured output format is not supported by openai-chat');
  if (body.stream) result.stream_options = { include_usage: true };
  // Build only protocol fields; never recursively strip keys from user tool data/schema.
  return result;
}
// Deliberately local and approximate: text UTF-8 bytes / 3, image budget 1600,
// PDF decoded bytes / 3. Binary size is not a tokenizer or a PDF page count.
function estimateTokens(request) {
  var bytes = 0, mediaTokens = 0;
  function visit(value) {
    if (typeof value === 'string') bytes += new TextEncoder().encode(value).length;
    else if (Array.isArray(value)) value.forEach(visit);
    else if (value && typeof value === 'object') {
      if (value.type === 'image_url' && value.image_url) { mediaTokens += 1600; return; }
      if (value.type === 'file' && value.file && typeof value.file.file_data === 'string' && value.file.file_data.startsWith('data:application/pdf;base64,')) {
        mediaTokens += Math.ceil(value.file.file_data.split(',')[1].length / 4); return;
      }
      for (var key of Object.keys(value)) { bytes += key.length; visit(value[key]); }
    }
  }
  visit(request.messages);
  visit(request.tools);
  return Math.max(1, Math.ceil(bytes / 3) + mediaTokens + request.messages.length * 4);
}
function mapFinishReason(reason, hasToolCalls) {
  // Some compatible providers use stop even when they return tool_calls.
  // Keep truncation/refusal distinct, but do not hide a completed tool turn.
  if (reason === 'tool_calls' || (reason === 'stop' && hasToolCalls)) return 'tool_use';
  if (reason === 'length') return 'max_tokens';
  if (reason === 'content_filter') return 'refusal';
  // Chat's stop does not distinguish natural stops from stop sequences.
  if (reason === 'stop') return 'end_turn';
  throw new Error('Unsupported upstream finish_reason: ' + reason);
}
function toolInput(argumentsText) {
  var input = JSON.parse(argumentsText || '{}');
  if (!input || typeof input !== 'object' || Array.isArray(input)) throw new Error('Tool arguments must be a JSON object');
  return input;
}
function usageOf(usage) {
  return { input_tokens: (usage && usage.prompt_tokens) || 0, output_tokens: (usage && usage.completion_tokens) || 0 };
}
function translateResponse(response, model) {
  if (response.error) throw new Error(response.error.message || 'Upstream API error');
  var choice = response.choices && response.choices[0];
  if (!choice || !choice.message || typeof choice.message !== 'object') throw new Error('No message in upstream response');
  var content = [], message = choice.message;
  if (message.content !== undefined && message.content !== null) content.push({ type: 'text', text: textValue(message.content) });
  if (message.refusal) content.push({ type: 'text', text: textValue(message.refusal) });
  for (var tc of message.tool_calls || []) {
    if (!tc.id || !tc.function || !tc.function.name) throw new Error('Incomplete upstream tool call');
    content.push({ type: 'tool_use', id: tc.id, name: tc.function.name, input: toolInput(tc.function.arguments) });
  }
  return { id: response.id || ('msg_' + Date.now()), type: 'message', role: 'assistant', content: content, model: model || response.model, stop_reason: mapFinishReason(choice.finish_reason, content.some(function (b) { return b.type === 'tool_use'; })), stop_sequence: null, usage: usageOf(response.usage) };
}
function sse(event, data) { return 'event: ' + event + '\ndata: ' + JSON.stringify(data) + '\n\n'; }
function createStreamTranslator(model) {
  var started = false, finished = false, stopped = false, textIndex = null, nextIndex = 0;
  var tools = new Map(), usage = usageOf(), reason;
  return function (chunk) {
    if (stopped) throw new Error('Data after stream end');
    var events = [];
    function emit(type, fields) { events.push(sse(type, { type: type, ...fields })); }
    if (chunk === null) {
      if (!finished) throw new Error('Upstream stream ended before finish_reason');
      stopped = true;
      emit('message_delta', { delta: { stop_reason: reason, stop_sequence: null }, usage: usage });
      emit('message_stop', {});
      return events;
    }
    if (chunk.error) throw new Error(chunk.error.message || 'Upstream stream error');
    if (chunk.usage) usage = usageOf(chunk.usage);
    var choice = chunk.choices && chunk.choices.find(function (c) { return c.index === undefined || c.index === 0; });
    if (!choice) {
      if (!Array.isArray(chunk.choices)) throw new Error('Invalid upstream stream chunk');
      return events;
    }
    if (finished) throw new Error('Completion data after finish_reason');
    if (!started) {
      started = true;
      emit('message_start', { message: { id: chunk.id || ('msg_' + Date.now()), type: 'message', role: 'assistant', content: [], model: model || chunk.model, stop_reason: null, stop_sequence: null, usage: usage } });
    }
    var delta = choice.delta || {};
    var text = delta.content || delta.refusal;
    if (text) {
      textValue(text);
      if (textIndex === null) { textIndex = nextIndex++; emit('content_block_start', { index: textIndex, content_block: { type: 'text', text: '' } }); }
      emit('content_block_delta', { index: textIndex, delta: { type: 'text_delta', text: text } });
    }
    for (var tc of delta.tool_calls || []) {
      if (!Number.isInteger(tc.index) || tc.index < 0) throw new Error('Invalid upstream tool index');
      if (!tools.has(tc.index)) tools.set(tc.index, { id: '', name: '', args: '' });
      var buf = tools.get(tc.index);
      if (tc.id) buf.id += tc.id;
      if (tc.function) { buf.name += tc.function.name || ''; buf.args += tc.function.arguments || ''; }
    }
    if (choice.finish_reason) {
      reason = mapFinishReason(choice.finish_reason, tools.size > 0);
      if (textIndex !== null) emit('content_block_stop', { index: textIndex });
      // Buffer tools until complete so fragmented metadata and parallel calls
      // produce valid, sequential Anthropic content blocks with validated JSON.
      for (var tool of tools.values()) {
        if (!tool.id || !tool.name) throw new Error('Incomplete upstream tool call');
        toolInput(tool.args);
        var index = nextIndex++;
        emit('content_block_start', { index: index, content_block: { type: 'tool_use', id: tool.id, name: tool.name, input: {} } });
        emit('content_block_delta', { index: index, delta: { type: 'input_json_delta', partial_json: tool.args || '{}' } });
        emit('content_block_stop', { index: index });
      }
      finished = true;
    }
    return events;
  };
}
// Parse complete SSE events, independent of transport chunk / UTF-8 boundaries.
async function* translateStream(reader, model) {
  var decoder = new TextDecoder(), buffer = '', data = [], translate = createStreamTranslator(model);
  function payload(line) {
    if (line === '') { var result = data.length ? data.join('\n') : undefined; data = []; return result; }
    if (line.startsWith('data:')) data.push(line.slice(5).replace(/^ /, ''));
  }
  while (true) {
    var read = await reader.read();
    buffer += read.done ? decoder.decode() : decoder.decode(read.value, { stream: true });
    if (read.done && buffer && !/[\r\n]$/.test(buffer)) buffer += '\n';
    var match;
    while ((match = /[\r\n]/.exec(buffer))) {
      var offset = match.index;
      if (!read.done && buffer[offset] === '\r' && offset === buffer.length - 1) break;
      var line = buffer.slice(0, offset);
      buffer = buffer.slice(offset + (buffer.slice(offset, offset + 2) === '\r\n' ? 2 : 1));
      var value = payload(line);
      if (value === undefined) continue;
      if (value === '[DONE]') { yield* translate(null); return; }
      yield* translate(JSON.parse(value));
    }
    if (read.done) {
      if (data.length) {
        var tail = data.join('\n');
        if (tail !== '[DONE]') yield* translate(JSON.parse(tail));
      }
      yield* translate(null);
      return;
    }
  }
}
function json(body, status, headers) {
  return new Response(JSON.stringify(body), { status: status || 200, headers: { 'Content-Type': 'application/json', ...headers } });
}
function errorResponse(status, message) {
  var types = { 400: 'invalid_request_error', 401: 'authentication_error', 403: 'permission_error', 404: 'not_found_error', 429: 'rate_limit_error' };
  return json({ type: 'error', error: { type: types[status] || 'api_error', message: message } }, status);
}
function startProxy(config) {
  var upstreamURL = new URL(config.baseURL || 'https://api.x.ai/v1');
  if (!['http:', 'https:'].includes(upstreamURL.protocol) || upstreamURL.username || upstreamURL.password || upstreamURL.search || upstreamURL.hash)
    throw new Error('OpenAI baseURL must be an HTTP(S) API base without credentials, query, or fragment');
  upstreamURL.pathname = upstreamURL.pathname.replace(/\/+$/, '') + '/chat/completions';
  var server = Bun.serve({
    port: 0, hostname: '127.0.0.1', idleTimeout: 255,
    fetch: async function (req) {
      var path = new URL(req.url).pathname;
      if (req.method === 'GET' && path === '/health') return new Response('ok');
      var count = path === '/v1/messages/count_tokens' || path === '/messages/count_tokens';
      if (req.method !== 'POST' || (!count && path !== '/v1/messages' && path !== '/messages')) return errorResponse(404, 'Not found');
      var body, request;
      try {
        body = await req.json();
        request = translateRequest(body, config.effort);
        request.model = body.model || config.model || '';
      } catch (e) { return errorResponse(400, 'Translation error: ' + e.message); }
      if (count) return json({ input_tokens: estimateTokens(request) }, 200, { 'x-clawgod-token-count': 'estimate' });
      var abort = new AbortController();
      var onAbort = function () { abort.abort(req.signal.reason); };
      req.signal.addEventListener('abort', onAbort, { once: true });
      if (req.signal.aborted) onAbort();
      var timeout = Number(config.timeoutMs) || 3000000;
      var timer = setTimeout(function () { abort.abort(new Error('Upstream request timed out')); }, timeout);
      if (timer.unref) timer.unref();
      function cleanup() { clearTimeout(timer); req.signal.removeEventListener('abort', onAbort); }
      var upstream;
      try {
        upstream = await fetch(upstreamURL.href, { method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + config.apiKey }, body: JSON.stringify(request), signal: abort.signal });
        if (!upstream.ok) {
          var errText = await upstream.text(), errBody;
          try { errBody = JSON.parse(errText); } catch {}
          var response = errorResponse(upstream.status, (errBody && errBody.error && errBody.error.message) || errText || ('HTTP ' + upstream.status));
          var retryAfter = upstream.headers.get('retry-after');
          if (retryAfter) response.headers.set('retry-after', retryAfter);
          cleanup();
          return response;
        }
        if (!request.stream) {
          var result = translateResponse(await upstream.json(), request.model);
          cleanup();
          return json(result);
        }
        if (!upstream.body || !(upstream.headers.get('content-type') || '').toLowerCase().startsWith('text/event-stream'))
          throw new Error('Expected an upstream text/event-stream response');
      } catch (e) {
        abort.abort();
        cleanup();
        return errorResponse(502, 'Upstream request failed: ' + e.message);
      }
      var reader = upstream.body.getReader(), iterator = translateStream(reader, request.model), cancelled = false;
      var encoder = new TextEncoder();
      async function closeReader() { try { await reader.cancel(); } catch {} cleanup(); }
      var readable = new ReadableStream({
        async pull(controller) {
          try {
            var next = await iterator.next();
            if (cancelled) return;
            if (next.done) { await closeReader(); controller.close(); }
            else controller.enqueue(encoder.encode(next.value));
          } catch (e) {
            if (!cancelled) {
              controller.enqueue(encoder.encode(sse('error', { type: 'error', error: { type: 'api_error', message: 'Stream error: ' + e.message } })));
              controller.close();
            }
            abort.abort();
            await closeReader();
          }
        },
        async cancel() { cancelled = true; abort.abort(); await closeReader(); await iterator.return(); },
      });
      return new Response(readable, { headers: { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' } });
    },
  });
  return { port: server.port, stop: function () { server.stop(); } };
}
module.exports = { startProxy: startProxy };
'@
}
$ProxySource | Set-Content (Join-Path $ClawDir "openai-proxy.cjs") -Encoding UTF8
Write-OK "OpenAI-compatible proxy created (openai-proxy.cjs)"

# --- Write patch feature gates -----------------------------------------

@'
'use strict';
// Patch feature gates \u2014 computes globalThis.__clawgodPatches before the
// patched cli loads. Config: user-edited ~/.clawgod/patches.json
// ({"<feature>": false}, absent key = on). Per-feature env overrides for a
// single launch: CLAWGOD_FEATURE_<NAME>=false (feature id upper-cased,
// dashes \u2192 underscores, e.g. CLAWGOD_FEATURE_GEO_NEUTRALIZE=false; "true"
// restores a feature disabled in patches.json). CLAWGOD_FEATURES_META
// below is machine-generated by build.js from the FEATURES registry in
// patch.mjs (single source of truth) \u2014 do not hand-edit. Each gated patch in
// cli.original.cjs checks its own entry:
//   globalThis.__clawgodPatches?.["<patchId>"] !== false
// Absent/failed config \u2192 gate table absent \u2192 all gates default ON, which is
// exactly the pre-toggle behavior.
const CLAWGOD_FEATURES_META = {
  "agent-teams": [
    "agent-teams"
  ],
  "agent-teams-graph": [
    "agent-teams"
  ],
  "computer-use-sub": [
    "computer-use"
  ],
  "computer-use-default": [
    "computer-use"
  ],
  "computer-use-gate": [
    "computer-use"
  ],
  "ultraplan": [
    "ultraplan"
  ],
  "ultrareview-gate": [
    "ultrareview"
  ],
  "ultrareview-direct": [
    "ultrareview"
  ],
  "voice-mode": [
    "voice-mode"
  ],
  "auto-mode-helper-gate": [
    "auto-mode"
  ],
  "auto-mode-inline-gate": [
    "auto-mode"
  ],
  "classifier-timeout": [
    "classifier-tuning"
  ],
  "classifier-model": [
    "classifier-tuning"
  ],
  "classifier-retries": [
    "classifier-tuning"
  ],
  "theme-logo-rgb": [
    "theme"
  ],
  "theme-logo-ansi": [
    "theme"
  ],
  "theme-claude-rgb-dark": [
    "theme"
  ],
  "theme-claude-rgb-light": [
    "theme"
  ],
  "theme-claude-ansi": [
    "theme"
  ],
  "theme-shimmer-rgb": [
    "theme"
  ],
  "theme-shimmer-rgb-light": [
    "theme"
  ],
  "theme-shimmer-ansi": [
    "theme"
  ],
  "theme-hex": [
    "theme"
  ],
  "theme-brief-rgb-dark": [
    "theme"
  ],
  "theme-brief-rgb-light": [
    "theme"
  ],
  "theme-brief-ansi": [
    "theme"
  ],
  "geo-stego-date": [
    "geo-neutralize"
  ],
  "geo-detect-probe": [
    "geo-neutralize"
  ],
  "geo-apostrophe-stego": [
    "geo-neutralize"
  ],
  "wiggly-dove": [
    "wiggly-dove"
  ],
  "remove-cyber-risk": [
    "cyber-risk"
  ],
  "remove-url-restriction": [
    "url-restriction"
  ],
  "remove-cautious-actions": [
    "cautious-actions"
  ],
  "remove-not-logged-in": [
    "not-logged-in"
  ],
  "attachment-filter-bypass": [
    "message-filter"
  ],
  "message-filter-legacy": [
    "message-filter"
  ],
  "message-filter-s8": [
    "message-filter"
  ],
  "remote-settings-off": [
    "remote-settings"
  ]
};

// Features realized by the wrapper itself rather than by a baked patch id:
// they read the same patches.json / CLAWGOD_FEATURE_* inputs, but their
// consumer is cli.cjs (or a module it loads) instead of a runtime gate in
// cli.original.cjs. Their gate lands in the same __clawgodPatches table.
var CLAWGOD_RUNTIME_FEATURES = ['bun-ant-shim'];

var clawgodDir = require('path').join(require('os').homedir(), '.clawgod');

var _cfg = {};
try { _cfg = JSON.parse(require('fs').readFileSync(require('path').join(clawgodDir, 'patches.json'), 'utf8')); } catch {}
for (var _name in process.env) {
  if (_name.indexOf('CLAWGOD_FEATURE_') !== 0) continue;
  var _val = process.env[_name];
  if (_val !== 'true' && _val !== 'false') continue;
  _cfg[_name.slice('CLAWGOD_FEATURE_'.length).toLowerCase().replace(/_/g, '-')] = _val === 'true';
}

// META keys are patch ids; a feature id is "known" when some patch lists it
// or when the wrapper owns it (CLAWGOD_RUNTIME_FEATURES).
// Unknown keys are residue (renamed/removed features).
for (var _k in _cfg) {
  var _known = CLAWGOD_RUNTIME_FEATURES.indexOf(_k) >= 0;
  for (var _f in CLAWGOD_FEATURES_META) {
    if (CLAWGOD_FEATURES_META[_f].indexOf(_k) >= 0) { _known = true; break; }
  }
  if (!_known) process.stderr.write('[clawgod] warning: unknown feature "' + _k + '" in patches.json\n');
}

var _gate = {};
for (var _pid in CLAWGOD_FEATURES_META) {
  var _feats = CLAWGOD_FEATURES_META[_pid];
  var _on = false;
  for (var _j = 0; _j < _feats.length; _j++) {
    if (_cfg[_feats[_j]] !== false) { _on = true; break; }
  }
  _gate[_pid] = _on;
}
for (var _rfi = 0; _rfi < CLAWGOD_RUNTIME_FEATURES.length; _rfi++) {
  _gate[CLAWGOD_RUNTIME_FEATURES[_rfi]] = _cfg[CLAWGOD_RUNTIME_FEATURES[_rfi]] !== false;
}
globalThis.__clawgodPatches = _gate;
'@ | Set-Content (Join-Path $ClawDir "feature-gates.cjs") -Encoding UTF8
Write-OK "Patch feature gates created (feature-gates.cjs)"

# --- Write wrapper (cli.cjs, runs under Bun) --------------------------

@'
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
// (via cacheScope:null), but third-party proxies fold into the prefix hash \u2014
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
// locate the native binary for shell wrappers (find\u2192bfs, grep\u2192ugrep, rg) and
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

// Lean mode toggle \u2014 --lean-off / --lean-on / --lean-max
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

// Update check \u2014 cached, non-blocking, 24h interval
try {
  const _ucFile = join(clawgodDir, '.update-check');
  const _verFile = join(clawgodDir, '.clawgod-version');
  if (!versionOnly && existsSync(_verFile)) {
    const _localVer = readFileSync(_verFile, 'utf8').trim();
    let _uc = null;
    try { if (existsSync(_ucFile)) _uc = JSON.parse(readFileSync(_ucFile, 'utf8')); } catch {}
    var _semGt = function(a, b) { var x = a.split('.'), y = b.split('.'); for (var i = 0; i < 3; i++) { var d = (parseInt(x[i]||0)) - (parseInt(y[i]||0)); if (d) return d > 0; } return false; };
    if (_uc && _uc.v && _semGt(_uc.v, _localVer)) {
      process.stderr.write('[clawgod] v' + _uc.v + ' available (installed: v' + _localVer + ") \u2014 run 'claude update' to upgrade\n");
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

// Patch feature gates (~/.clawgod/patches.json + CLAWGOD_FEATURE_* env) \u2014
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
'@ | Set-Content (Join-Path $ClawDir "cli.cjs") -Encoding UTF8
Set-Content (Join-Path $ClawDir ".clawgod-version") $ClawSelfVersion
Write-OK "Wrapper created (cli.cjs)"

@'
'use strict';
// Bounded installer probe shared by PowerShell 5.1 and POSIX shells. Running
// under Node keeps the watchdog independent of the Bun runtime being checked.
const { spawn, spawnSync } = require('node:child_process');
const { writeFileSync } = require('node:fs');
const { dirname, join } = require('node:path');

const [bun, cli] = process.argv.slice(2);
const timeoutMs = Number(process.env.CLAWGOD_STARTUP_TIMEOUT_MS || 30000);
if (!bun || !cli || !Number.isInteger(timeoutMs) || timeoutMs < 1 || timeoutMs > 2147483647) {
  process.stderr.write('Usage: node startup-check.cjs <bun> <cli.cjs>; CLAWGOD_STARTUP_TIMEOUT_MS must be a positive integer <= 2147483647.\n');
  process.exitCode = 1;
} else {
  const logPath = join(dirname(cli), 'startup-check.log');
  const limit = 1024 * 1024;
  let output = Buffer.alloc(0), truncated = false, finished = false;
  const versionPattern = /^\d+\.\d+\.\d+[^\r\n]*\(Claude Code\)\s*$/;
  let stdoutLine = '', sawVersion = false;
  const child = spawn(bun, [cli, '--version'], {
    stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true,
    detached: process.platform !== 'win32',
  });
  const capture = chunk => {
    output = Buffer.concat([output, chunk]);
    if (output.length > limit) { output = output.subarray(output.length - limit); truncated = true; }
  };
  child.stdout.on('data', chunk => {
    capture(chunk);
    // Detect stdout lines independently of stderr ordering and the bounded log
    // tail. A warning must neither fabricate nor erase a successful version.
    const lines = (stdoutLine + chunk.toString('utf8')).split('\n');
    stdoutLine = lines.pop().slice(-4096);
    if (lines.some(line => versionPattern.test(line))) sawVersion = true;
  });
  child.stderr.on('data', capture);

  function finish(code, message) {
    if (finished) return;
    finished = true;
    clearTimeout(timer);
    const text = (truncated ? '[Earlier startup output truncated]\n' : '') + output.toString('utf8');
    const diagnostic = message ? '\n[clawgod] ' + message + '\n' : '';
    let logWritten = false;
    try { writeFileSync(logPath, text + diagnostic); logWritten = true; }
    catch (error) {
      process.stderr.write('[clawgod] Cannot write startup log: ' + error.message + '\n');
      code = code || 1;
    }
    if (text) process.stdout.write(text);
    if (diagnostic) process.stderr.write(diagnostic);
    if (code && logWritten) process.stderr.write('[clawgod] Startup log: ' + logPath + '\n');
    process.exitCode = code;
  }

  const timer = setTimeout(() => {
    // Kill only the probe's process tree, never the parent Claude session that
    // invoked `claude update`. Closing our pipes also bounds inherited handles.
    if (child.pid) {
      if (process.platform === 'win32') {
        spawnSync('taskkill.exe', ['/PID', String(child.pid), '/T', '/F'], {
          stdio: 'ignore', windowsHide: true, timeout: 2000,
        });
      } else {
        try { process.kill(-child.pid, 'SIGKILL'); } catch {}
      }
      try { child.kill('SIGKILL'); } catch {}
    }
    child.stdout.destroy();
    child.stderr.destroy();
    child.unref();
    finish(124, 'Startup verification timed out after ' + timeoutMs + ' ms. The Bun probe did not finish; launcher installation was aborted. If this machine needs more time, increase CLAWGOD_STARTUP_TIMEOUT_MS and retry.');
  }, timeoutMs);

  child.on('error', error => finish(1, 'Could not start Bun: ' + error.message));
  child.on('close', (code, signal) => {
    if (code !== 0) finish(code || 1, 'Patched Claude startup failed' + (signal ? ' (' + signal + ')' : ' (exit ' + code + ')') + '.');
    else if (!sawVersion && !versionPattern.test(stdoutLine))
      finish(1, 'Bun exited successfully but did not print a Claude Code version.');
    else finish(0);
  });
}
'@ | Set-Content (Join-Path $ClawDir "startup-check.cjs") -Encoding UTF8

# --- Write classifier runtime helper -----------------------------------

@'
'use strict';
// Runtime helpers shared by injected patches, exposed on
// globalThis.__clawgodHelpers. The patched cli.original.cjs lives in its own
// module scope, so it reaches these helpers only through globalThis.
//
// cli.cjs requires this module once at launch; after that, adding a new
// helper means editing this single file \u2014 no build.js / cli.cjs / template
// changes. (feature-gates.cjs is a future merge target here.)
//
// Helpers return values only: injected code owns gating, env reads, timers,
// and mutation of the renderer's state.

// Parses a CLAWGOD_CLASSIFIER_TIMEOUT_MS value to a finite number, or null
// when it cannot be parsed (missing/blank/non-numeric/Infinity/overflow). The
// caller decides the fallback: the injected patch code checks for null
// explicitly and keeps the original formula, while any real number \u2014 a
// legitimate "0" included \u2014 is applied as a floor. Returning null (not 0)
// keeps "0" as a real override and never conflates it with a parse failure.
function classifierTimeoutFloor(envValue) {
  if (typeof envValue === 'string' && envValue.trim() === '') return null;
  const value = Number(envValue);
  return Number.isFinite(value) ? value : null;
}

// A DA1 reply can arrive in multiple stdin reads (issue #171). The renderer
// normally flushes incomplete escapes after 50ms, which turns a split ESC [
// into a key and lets the reply's suffix reach the text input. While a DA1
// sentinel is outstanding, allow the same 2s inter-read budget upstream uses
// for recognized control-sequence prefixes. This also covers 2.1.263, whose
// longer-prefix handling predates that upstream fix.
//
// Do not filter input: ordinary keys, paste, and complete sequences still go
// through the existing parser immediately. A lone Escape or Alt+[ during a
// pending probe is delayed, then passed to the original parser on timeout.
// With no outstanding probe, even those keys retain their usual timing.
function terminalReplyDelay(querier, reader, now) {
  const parse = reader?.parse;
  if (parse?.mode !== 'NORMAL' || typeof parse.incomplete !== 'string') return 0;
  if (!/^\x1b(?:\[(?:\?[\d;]*)?)?$/.test(parse.incomplete)) return 0;
  // 2.1.263 writes queue entries immediately. 2.1.274 adds `written`, and
  // may queue probes before stdin attaches; those cannot have replies yet.
  if (!Array.isArray(querier?.queue) || !querier.queue.some((entry) =>
    entry?.kind === 'barrier' || (entry?.kind === 'sentinel' && entry.written !== false))) return 0;
  if (!Number.isFinite(now) || !Number.isFinite(reader.lastInputAt)) return 0;
  return Math.max(0, 2000 - Math.max(0, now - reader.lastInputAt));
}

// The runtime container (globalThis.__clawgodHelpers) IS the module's own
// exports, so a new helper only needs an export line here to be reachable
// from the patched bundle \u2014 no separate registration object. We expose
// module.exports, not module (the latter carries id/filename/paths metadata).
module.exports.classifierTimeoutFloor = classifierTimeoutFloor;
module.exports.terminalReplyDelay = terminalReplyDelay;
globalThis.__clawgodHelpers = module.exports;
'@ | Set-Content (Join-Path $ClawDir "runtime-helpers.cjs") -Encoding UTF8
Write-OK "Classifier helper created (runtime-helpers.cjs)"

# --- Write Bun.ant runtime shim ---------------------------------------
# Claude Code 2.1.271+ renders through Bun.ant.CellSegmenter, an
# Anthropic-private Bun API that stock Bun does not ship. cli.cjs loads this
# shim before the bundle; without it the TUI never paints.

@'
'use strict';
/**
 * clawgod \u2014 `Bun.ant` runtime shim.
 *
 * Claude Code 2.1.271 moved its Ink renderer onto `Bun.ant.CellSegmenter`, an
 * Anthropic-private Bun API that ships only inside the bundled native binary.
 * clawgod runs the extracted JS bundle on the user's own Bun, which has no
 * `Bun.ant` namespace, so the renderer threw before the first frame: the TUI
 * never painted while the process stayed alive and looked hung (issue #183).
 * The native binary (`claude.orig`) was unaffected.
 *
 * This module implements the API surface the renderer consumes. cli.cjs loads
 * it before cli.original.cjs, and it no-ops when the real API is present.
 *
 * Contract (reverse-engineered from the 2.1.271+ bundle, pinned by
 * bun-ant-shim.test.mjs):
 *
 *   new CellSegmenter({ ambiguousIsNarrow, substitute, screen, tabWidth })
 *   .graphemes / .sgrKeys / .sgrCloseKeys / .uris   per-run tables, strings
 *   .segment(text, cellsOut, runsOut, reordered) -> cell count
 *       cellsOut: 2 int32 per cell \u2014 [graphemeIndex, (run << 10) | tab | width]
 *       runsOut:  2 int32 per run  \u2014 [styleId, uriIndex]
 *       Negative return = required cell capacity (caller reallocates).
 *   .paint(targetCells, targetWidth, x, y, cells, count, _unused, charMap, words)
 *   .setCell(targetCells, targetWidth, x, y, charId, packedStyle)
 *       Both return end * 2^36 + first * 2^20 + end for a nonempty span.
 *       I0() decodes the upper fields as damage bounds; j0()/xC() return the
 *       low field as the absolute ending column for soft-wrap metadata.
 *
 * The `substitute` option (bidi control ranges) needs no handling: the controls
 * are zero width already, which is what the option asks for.
 *
 * The tables are mutated in place: the bundle caches the four arrays once per
 * renderer instance. SGR state persists across segment() calls, so a style
 * spanning a wrapped line survives.
 *
 * Toggle: patches.json {"bun-ant-shim": false} or CLAWGOD_FEATURE_BUN_ANT_SHIM=false
 */

const SCREEN_DEFAULTS = {
  widthMask: 3, narrow: 0, wide: 1, spacerTail: 2, spacerHead: 3,
  emptyCharIndex: 0, spacerCharIndex: 1, tabWidth: 8,
};

const STYLE_SHIFT = 17;
const LINK_SHIFT = 2;
const LINK_MASK = 32767;
const WIDTH_MASK = 255;
const TAB_FLAG = 256;
const RUN_SHIFT = 10;
const DAMAGE_SPAN = 1048576; // 2^20 \u2014 field holding the first column
const DAMAGE_END = 68719476736; // 2^36 \u2014 field holding the end column

// SGR attributes that occupy one style slot, as param -> [slot, closeParam].
// The bundle's style pool only accepts single-parameter codes, so combined
// sequences are split below.
const SGR_ATTRS = new Map([
  [1, ['bold', 22]],
  [2, ['dim', 22]],
  [3, ['italic', 23]],
  [4, ['underline', 24]],
  [5, ['blink', 25]],
  [6, ['blink-fast', 25]],
  [7, ['inverse', 27]],
  [8, ['hidden', 28]],
  [9, ['strike', 29]],
  [21, ['underline-double', 24]],
  [53, ['overline', 55]],
]);

// Closing params, as closeParam -> slots it clears (22 and 24 each cover the
// two attributes they close).
const SGR_CLOSES = new Map([
  [22, ['bold', 'dim']],
  [23, ['italic']],
  [24, ['underline', 'underline-double']],
  [25, ['blink', 'blink-fast']],
  [27, ['inverse']],
  [28, ['hidden']],
  [29, ['strike']],
  [39, ['fg']],
  [49, ['bg']],
  [55, ['overline']],
  [59, ['underline-color']],
]);

// Extended colours (38/48/58) and the 30-37/90-97 fg, 40-47/100-107 bg ranges.
const SGR_EXTENDED = new Map([
  [38, ['fg', 39]],
  [48, ['bg', 49]],
  [58, ['underline-color', 59]],
]);

function slotFor(param) {
  const attr = SGR_ATTRS.get(param);
  if (attr) return attr;
  const extended = SGR_EXTENDED.get(param);
  if (extended) return extended;
  if ((param >= 30 && param <= 37) || (param >= 90 && param <= 97)) return ['fg', 39];
  if ((param >= 40 && param <= 47) || (param >= 100 && param <= 107)) return ['bg', 49];
  return null;
}

function sgrCode(params) {
  return '\x1b[' + params + 'm';
}

// \u2500\u2500\u2500 Grapheme segmentation & width \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

let graphemeSegmenter;
let graphemeSegmenterResolved = false;

function graphemeIterator() {
  if (!graphemeSegmenterResolved) {
    graphemeSegmenterResolved = true;
    try {
      graphemeSegmenter = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
    } catch {
      graphemeSegmenter = null;
    }
  }
  return graphemeSegmenter;
}

// Approximate East Asian Wide/Fullwidth + emoji ranges, used only when
// Bun.stringWidth is unavailable (the CI unit test runs under plain Node).
const FALLBACK_WIDE = /[\u1100-\u115F\u2E80-\u303E\u3041-\u33FF\u3400-\u4DBF\u4E00-\u9FFF\uA000-\uA4CF\uAC00-\uD7A3\uF900-\uFAFF\uFE10-\uFE19\uFE30-\uFE6F\uFF00-\uFF60\uFFE0-\uFFE6\u{1F300}-\u{1F64F}\u{1F900}-\u{1F9FF}\u{20000}-\u{2FFFD}\u{30000}-\u{3FFFD}]/u;

function fallbackWidth(grapheme) {
  if (/^\p{M}+$/u.test(grapheme)) return 0;
  for (const ch of grapheme) if (FALLBACK_WIDE.test(ch)) return 2;
  return 1;
}

function graphemeWidth(grapheme, ambiguousIsNarrow) {
  const bun = typeof Bun === 'object' && Bun !== null ? Bun : undefined;
  if (bun && typeof bun.stringWidth === 'function') {
    try {
      const width = bun.stringWidth(grapheme, { ambiguousIsNarrow: ambiguousIsNarrow === true });
      if (Number.isFinite(width) && width >= 0) return width | 0;
    } catch {}
  }
  return fallbackWidth(grapheme);
}

// \u2500\u2500\u2500 Escape scanner \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

// Text, SGR, OSC-8 hyperlinks, and any other escape (dropped \u2014 a `write` op
// only carries styling).
const ESCAPE_SCAN = /\x1b\[([0-9;]*)m|\x1b\]8;([^;\x07\x1b]*);([^\x07\x1b]*)(?:\x07|\x1b\\)|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[@-~]|\x1b[@-Z\\-_]/g;

function scanChunks(text) {
  const chunks = [];
  let last = 0;
  ESCAPE_SCAN.lastIndex = 0;
  for (let match; (match = ESCAPE_SCAN.exec(text)) !== null; ) {
    if (match.index > last) chunks.push({ kind: 'text', value: text.slice(last, match.index) });
    if (match[1] !== undefined) chunks.push({ kind: 'sgr', value: match[1] });
    else if (match[3] !== undefined) chunks.push({ kind: 'osc8', value: match[3] });
    last = match.index + match[0].length;
  }
  if (last < text.length) chunks.push({ kind: 'text', value: text.slice(last) });
  return chunks;
}

// \u2500\u2500\u2500 CellSegmenter \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

class CellSegmenter {
  constructor(options) {
    const opts = options || {};
    const screen = opts.screen || {};
    this.ambiguousIsNarrow = opts.ambiguousIsNarrow !== false;
    this.tabWidth = Number.isFinite(opts.tabWidth) && opts.tabWidth > 0 ? opts.tabWidth | 0 : SCREEN_DEFAULTS.tabWidth;
    const kind = (key) => screen[key] ?? SCREEN_DEFAULTS[key];
    this.kinds = {
      narrow: kind('narrow'), wide: kind('wide'),
      spacerTail: kind('spacerTail'), spacerHead: kind('spacerHead'),
    };
    this.emptyCharIndex = kind('emptyCharIndex');
    this.spacerCharIndex = kind('spacerCharIndex');

    // Mutated in place \u2014 the renderer caches these arrays per instance.
    this.graphemes = [' ', ''];
    this.sgrKeys = [''];
    this.sgrCloseKeys = [''];
    this.uris = [''];

    this._graphemeIndex = new Map([[' ', 0], ['', 1]]);
    this._styleIndex = new Map();
    this._uriIndex = new Map();
    this._style = new Map();
  }

  _uriIndexFor(uri) {
    let id = this._uriIndex.get(uri);
    if (id === undefined) {
      id = this.uris.length;
      this.uris.push(uri);
      this._uriIndex.set(uri, id);
    }
    return id;
  }

  _applySgr(params) {
    const parts = params.split(';');
    for (let i = 0; i < parts.length; i += 1) {
      const raw = parts[i];
      const param = raw === '' ? 0 : Number(raw);
      if (!Number.isFinite(param)) continue;
      if (param === 0) {
        this._style.clear();
        continue;
      }
      const closes = SGR_CLOSES.get(param);
      if (closes) {
        for (const slot of closes) this._style.delete(slot);
        continue;
      }
      const extended = SGR_EXTENDED.get(param);
      if (extended) {
        // 38/48/58 take "5;n" or "2;r;g;b" operands. Consume them here so the
        // loop does not read the operands as attribute params.
        const mode = parts[i + 1];
        let code;
        if (mode === '5' && parts[i + 2] !== undefined) {
          code = sgrCode(param + ';5;' + parts[i + 2]);
          i += 2;
        } else if (mode === '2' && parts[i + 4] !== undefined) {
          code = sgrCode(param + ';2;' + parts[i + 2] + ';' + parts[i + 3] + ';' + parts[i + 4]);
          i += 4;
        } else {
          code = sgrCode(param);
        }
        this._style.set(extended[0], { code, close: sgrCode(extended[1]) });
        continue;
      }
      const slotEntry = slotFor(param);
      if (slotEntry) {
        this._style.set(slotEntry[0], { code: sgrCode(param), close: sgrCode(slotEntry[1]) });
      } else {
        // Unknown attribute: keep it as its own slot so the transition to the
        // next style still closes it where the terminal understands the code.
        this._style.set('param-' + param, { code: sgrCode(param), close: '' });
      }
    }
  }

  _styleId() {
    if (this._style.size === 0) return 0;
    const pairs = [];
    for (const entry of this._style.values()) pairs.push(entry.code + '\u0000' + entry.close);
    // Sort so the same attribute set reached via different SGR orderings
    // (e.g. "1;7" vs "7;1") shares one style id instead of bloating the table.
    pairs.sort();
    const codes = pairs.map((pair) => pair.slice(0, pair.indexOf('\u0000')));
    const closes = pairs.map((pair) => pair.slice(pair.indexOf('\u0000') + 1));
    const key = codes.length + '|' + codes.join('\u0000') + '|' + closes.join('\u0000');
    let id = this._styleIndex.get(key);
    if (id === undefined) {
      // IDs must remain stable for this instance: the renderer caches their
      // resolved styles, and the current segment() may already reference them.
      // The caller owns capacity/generation checks and rebuilds the segmenter
      // together with its caches; never truncate these tables independently.
      id = this.sgrKeys.length;
      this.sgrKeys.push(codes.join('\u0000'));
      this.sgrCloseKeys.push(closes.join('\u0000'));
      this._styleIndex.set(key, id);
    }
    return id;
  }

  _graphemeId(grapheme) {
    let id = this._graphemeIndex.get(grapheme);
    if (id === undefined) {
      id = this.graphemes.length;
      this.graphemes.push(grapheme);
      this._graphemeIndex.set(grapheme, id);
    }
    return id;
  }

  segment(text, cells, runs /* , reordered */) {
    const source = typeof text === 'string' ? text : text == null ? '' : String(text);
    const items = [];
    let link = 0;
    // The bundle re-runs segment() with grown arrays when this returns a
    // negative count. _applySgr advances the persistent _style map, so a
    // capacity-fail run must roll it back or the retry would re-apply the SGR
    // codes on top of the already-advanced state and mis-style the leading
    // text. _applySgr only set()s fresh objects / delete()s / clear()s, so a
    // shallow copy is a faithful snapshot.
    const styleSnapshot = new Map(this._style);

    const push = (grapheme) => {
      const isTab = grapheme === '\t';
      items.push({
        graphemeIndex: this._graphemeId(grapheme),
        tab: isTab,
        width: isTab ? 0 : graphemeWidth(grapheme, this.ambiguousIsNarrow),
        style: this._styleId(),
        link,
      });
    };

    const segmenter = graphemeIterator();
    for (const chunk of scanChunks(source)) {
      if (chunk.kind === 'sgr') {
        this._applySgr(chunk.value);
        continue;
      }
      if (chunk.kind === 'osc8') {
        link = chunk.value ? this._uriIndexFor(chunk.value) : 0;
        continue;
      }
      if (segmenter) {
        for (const entry of segmenter.segment(chunk.value)) push(entry.segment);
      } else {
        push(chunk.value);
      }
    }

    const count = items.length;
    if (cells.length < count * 2 || runs.length < count * 2) {
      this._style = styleSnapshot;
      return -count;
    }

    let runCount = 0;
    let previous = null;
    for (let i = 0; i < count; i += 1) {
      const item = items[i];
      if (!previous || previous.style !== item.style || previous.link !== item.link) {
        runs[runCount * 2] = item.style;
        runs[runCount * 2 + 1] = item.link;
        runCount += 1;
        previous = item;
      }
      item.run = runCount - 1;
      cells[i * 2] = item.graphemeIndex;
      cells[i * 2 + 1] = (item.run << RUN_SHIFT) | (item.tab ? TAB_FLAG : 0) | (item.width & WIDTH_MASK);
    }
    return count;
  }

  paint(target, targetWidth, x, y, cells, count, _unused, charMap, words) {
    const columns = targetWidth | 0;
    const emptyCharId = charMap ? charMap[this.emptyCharIndex] | 0 : this.emptyCharIndex;
    const spacerCharId = charMap ? charMap[this.spacerCharIndex] | 0 : this.spacerCharIndex;
    const rowBase = (y | 0) * columns;
    let column = x | 0;
    const first = column;

    for (let i = 0; i < (count | 0); i += 1) {
      const packed = cells[i * 2 + 1];
      const run = packed >>> RUN_SHIFT;
      const word = (words ? words[run] : 0) | 0;
      const style = (word >>> STYLE_SHIFT) << STYLE_SHIFT;
      // runWords() has already removed its cache's +1 sentinel offset.
      const link = (word >>> LINK_SHIFT) & LINK_MASK;
      const styleBits = style | (link << LINK_SHIFT);

      if ((packed & TAB_FLAG) !== 0) {
        const stop = this.tabWidth - (((column % this.tabWidth) + this.tabWidth) % this.tabWidth);
        for (let k = 0; k < stop; k += 1) this._put(target, rowBase, columns, column + k, emptyCharId, styleBits | this.kinds.narrow);
        column += stop;
        continue;
      }

      const width = packed & WIDTH_MASK;
      if (width >= 2) {
        const charId = charMap ? charMap[cells[i * 2]] | 0 : cells[i * 2] | 0;
        this._put(target, rowBase, columns, column, charId, styleBits | this.kinds.wide);
        this._put(target, rowBase, columns, column + 1, spacerCharId, styleBits | this.kinds.spacerTail);
        column += 2;
      } else if (width === 1) {
        const charId = charMap ? charMap[cells[i * 2]] | 0 : cells[i * 2] | 0;
        this._put(target, rowBase, columns, column, charId, styleBits | this.kinds.narrow);
        column += 1;
      }
      // width 0 (combining mark, bidi control): no cell of its own.
    }

    return packDamage(first, column);
  }

  setCell(target, targetWidth, x, y, charId, packedStyle) {
    const columns = targetWidth | 0;
    const column = x | 0;
    const row = y | 0;
    if (column < 0 || column >= columns || row < 0) return 0;
    this._put(target, row * columns, columns, column, charId, packedStyle);
    return packDamage(column, column + 1);
  }

  _put(target, rowBase, columns, column, charId, packed) {
    if (column < 0 || column >= columns) return;
    const index = (rowBase + column) << 1;
    target[index] = charId;
    target[index + 1] = packed;
  }
}

function packDamage(first, end) {
  if (end <= first) return 0;
  return end * DAMAGE_END + first * DAMAGE_SPAN + end;
}

// \u2500\u2500\u2500 Installation \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

function install() {
  if (typeof Bun !== 'object' || Bun === null) return false;
  if (typeof Bun.ant === 'object' && Bun.ant !== null && typeof Bun.ant.CellSegmenter === 'function') return false;
  if (globalThis.__clawgodPatches && globalThis.__clawgodPatches['bun-ant-shim'] === false) return false;
  try {
    if (typeof Bun.ant !== 'object' || Bun.ant === null) Bun.ant = {};
    Bun.ant.CellSegmenter = CellSegmenter;
  } catch {
    return false;
  }
  return true;
}

module.exports = { CellSegmenter, install, packDamage, scanChunks };

if (install() && process.env.CLAWGOD_BUN_ANT_SHIM_DEBUG === '1') {
  // stderr only (stdout belongs to the TUI renderer), opt-in: the install log
  // already names the renderer runtime path on every (re)install.
  process.stderr.write('[clawgod] Bun.ant shim active (Claude Code >= 2.1.271 renderer on stock Bun)\n');
}
'@ | Set-Content (Join-Path $ClawDir "bun-ant-shim.cjs") -Encoding UTF8
Write-OK "Bun.ant runtime shim created (bun-ant-shim.cjs)"

# --- Write universal patcher ------------------------------------------
# (Same Node.js patcher as bash version -- inline to avoid extra download)

@'
import { parse } from './acorn.mjs';

export const AST_PATCH_IDS = [
  'user-type-ant', 'bun-standalone-executable', 'growthbook-env-overrides-graph',
  'computer-use-default', 'ultraplan', 'voice-mode',
  'geo-stego-date', 'remote-settings-off', 'wiggly-dove',
  'tool-result-pairing-recovery', 'auto-mode-inline-gate',
];

const anchors = ['external', 'isStandaloneExecutable', 'environmentOverridesParsed',
  'pixelValidation', 'ultraplan', 'tengu_amber_quartz_disabled', 's date is ',
  'Remote settings:', 'remote-settings.json', 'tengu_wiggly_dove',
  '[Tool result missing due to internal error]', 'firstParty', 'claude-sonnet-4-6'];
const gate = id => `globalThis.__clawgodPatches?.[${JSON.stringify(id)}]!==!1`;
const literal = (node, value) => node?.type === 'Literal' && node.value === value;
const propertyName = node => node.computed
  ? (node.key?.type === 'Literal' ? node.key.value : undefined)
  : (node.key?.name ?? node.key?.value);
const member = (node, name) => node?.type === 'MemberExpression' &&
  (node.computed ? literal(node.property, name) : node.property.name === name);
const thisMember = (node, name) => member(node, name) && node.object.type === 'ThisExpression';
const boolean = (node, value) => literal(node, value) ||
  (node?.type === 'UnaryExpression' && node.operator === '!' && literal(node.argument, value ? 0 : 1));
const isUndefined = node => node?.type === 'UnaryExpression' && node.operator === 'void' &&
  literal(node.argument, 0);

export const parsePatchSource = code => parse(code, {
  ecmaVersion: 'latest', sourceType: 'script', allowHashBang: true,
  allowReturnOutsideFunction: true, allowImportExportEverywhere: true,
});

// Iterative traversal avoids adding a second call stack limit to large bundles.
function walk(root, visit) {
  const pending = [root];
  while (pending.length) {
    const node = pending.pop();
    visit(node);
    for (const value of Object.values(node)) {
      if (value?.type) pending.push(value);
      else if (Array.isArray(value)) {
        for (const child of value) if (child?.type) pending.push(child);
      }
    }
  }
}
// Iterative traversal bounded to the current function scope.
// Stops descending at nested function boundaries to prevent outer scopes from
// claiming inner statements or creating overlapping edits.
function walkScope(root, visit) {
  const pending = [root];
  while (pending.length) {
    const node = pending.pop();
    visit(node);
    for (const value of Object.values(node)) {
      if (!value) continue;
      if (value.type) {
        if (['FunctionDeclaration', 'FunctionExpression', 'ArrowFunctionExpression'].includes(value.type)) {
          visit(value);
        } else {
          pending.push(value);
        }
      } else if (Array.isArray(value)) {
        for (const child of value) {
          if (!child?.type) continue;
          if (['FunctionDeclaration', 'FunctionExpression', 'ArrowFunctionExpression'].includes(child.type)) {
            visit(child);
          } else {
            pending.push(child);
          }
        }
      }
    }
  }
}

function pairingScopeResolver(tree, sentinel) {
  const scopes = new WeakMap(), writes = [];
  const names = pattern => {
    const pending = [pattern], result = [];
    while (pending.length) {
      const node = pending.pop();
      if (!node) continue;
      if (node.type === 'Identifier') result.push(node.name);
      if (node.type === 'RestElement') pending.push(node.argument);
      if (node.type === 'AssignmentPattern') pending.push(node.left);
      if (node.type === 'ArrayPattern') pending.push(...node.elements);
      if (node.type === 'ObjectPattern') pending.push(...node.properties.map(p => p.type === 'RestElement' ? p.argument : p.value));
    }
    return result;
  };
  const declare = (scope, pattern, value) => {
    for (const name of names(pattern)) {
      if (!scope.bindings.has(name)) scope.bindings.set(name, []);
      if (value !== null) scope.bindings.get(name).push(value);
    }
  };
  const resolve = (scope, name) => {
    for (; scope; scope = scope.parent) {
      if (scope.bindings.has(name)) return scope.bindings.get(name);
    }
  };
  const pending = [{ node: tree, scope: null }];
  while (pending.length) {
    let { node, scope } = pending.pop();
    const fn = ['FunctionDeclaration', 'FunctionExpression', 'ArrowFunctionExpression'].includes(node.type);
    const cls = node.type === 'ClassDeclaration' || node.type === 'ClassExpression';
    if (node.type === 'FunctionDeclaration' || node.type === 'ClassDeclaration') declare(scope, node.id);
    if (fn || cls || ['Program', 'BlockStatement', 'StaticBlock', 'CatchClause', 'ForStatement', 'ForInStatement', 'ForOfStatement', 'SwitchStatement'].includes(node.type)) {
      scope = { parent: scope, bindings: new Map(), vars: scope?.vars };
      if (fn || node.type === 'Program' || node.type === 'StaticBlock') scope.vars = scope;
      scopes.set(node, scope);
    }
    if (fn) {
      if (node.id) declare(scope, node.id);
      for (const param of node.params) declare(scope, param);
    }
    if (cls && node.id) declare(scope, node.id);
    if (node.type === 'CatchClause') declare(scope, node.param);
    if (node.type === 'ImportDeclaration') for (const specifier of node.specifiers) declare(scope, specifier.local);
    if (node.type === 'VariableDeclaration') {
      for (const declaration of node.declarations) {
        // Destructuring does not bind the whole initializer to each name.
        const value = declaration.id.type === 'Identifier' ? declaration.init : undefined;
        declare(node.kind === 'var' ? scope.vars : scope, declaration.id, value);
      }
    }
    if (node.type === 'AssignmentExpression' || node.type === 'UpdateExpression') {
      writes.push({ scope, pattern: node.left ?? node.argument,
        value: node.operator === '=' && node.left.type === 'Identifier' ? node.right : undefined });
    }
    if (node.type === 'ForInStatement' || node.type === 'ForOfStatement') {
      const patterns = node.left.type === 'VariableDeclaration' ? node.left.declarations.map(d => d.id) : [node.left];
      for (const pattern of patterns) writes.push({ scope, pattern, value: undefined });
    }
    for (const value of Object.values(node)) {
      if (value?.type) pending.push({ node: value, scope });
      else if (Array.isArray(value)) for (const child of value) if (child?.type) pending.push({ node: child, scope });
    }
  }
  // Resolve writes after declarations so hoisting and later declarations shadow correctly.
  for (const { scope, pattern, value } of writes) {
    for (const name of names(pattern)) resolve(scope, name)?.push(value);
  }
  return (expr, callback, owner) => {
    const history = owner.params[0].name;
    if (resolve(scopes.get(callback).parent, history) !== scopes.get(owner).bindings.get(history)) return false;
    if (literal(expr, sentinel)) return true;
    if (expr?.type !== 'Identifier') return false;
    const values = resolve(scopes.get(callback.body) ?? scopes.get(callback), expr.name);
    return !!values?.length && values.every(value => literal(value, sentinel));
  };
}


function hasGate(node, id) {
  let found = false;
  walk(node, child => {
    if (member(child, id) && member(child.object, '__clawgodPatches') &&
        child.object.object.name === 'globalThis') found = true;
  });
  return found;
}

function hasRemoteSettingsContext(node) {
  let found = false;
  walk(node, child => {
    const strings = child.type === 'Literal' && typeof child.value === 'string' ? [child.value]
      : child.type === 'TemplateLiteral' ? child.quasis.map(quasi => quasi.value.cooked ?? '') : [];
    if (strings.some(value => value.includes('Remote settings:') || value.includes('remote-settings.json'))) found = true;
  });
  return found;
}

function conjunctions(node) {
  return node?.type === 'LogicalExpression' && node.operator === '&&'
    ? [...conjunctions(node.left), ...conjunctions(node.right)] : [node];
}

function providerRestriction(parts) {
  const [first, second] = parts;
  if (first?.type !== 'BinaryExpression' || first.operator !== '!==' ||
      first.left.type !== 'Identifier' || !literal(first.right, 'firstParty')) return false;
  const provider = first.left.name;
  if (second?.type === 'BinaryExpression' && second.operator === '!==' &&
      second.left.name === provider && literal(second.right, 'anthropicAws')) return true;
  const call = second?.type === 'UnaryExpression' && second.operator === '!' ? second.argument : null;
  return call?.type === 'CallExpression' && call.callee.type === 'Identifier' &&
    call.arguments.length === 1 && call.arguments[0].name === provider;
}

function autoModeModels(node) {
  if (node?.type !== 'LogicalExpression' || node.operator !== '||') return false;
  const models = new Map();
  walkScope(node, child => {
    if (child.type === 'BinaryExpression' && child.operator === '===' && child.left.type === 'Identifier' &&
        ['claude-opus-4-6', 'claude-sonnet-4-6'].some(model => literal(child.right, model))) {
      models.set(child.right.value, child.left.name);
    }
  });
  return models.size === 2 && models.get('claude-opus-4-6') === models.get('claude-sonnet-4-6');
}

function autoModeSites(fn, functions) {
  const sites = [], candidates = [];
  const statements = fn.body.body;
  const providerCall = node => node?.type === 'CallExpression' && !node.arguments.length &&
    node.callee.type === 'Identifier' && functions.get(node.callee.name)?.body.body.some(s =>
      s.type === 'ReturnStatement' && providerRestriction(conjunctions(s.argument)));
  for (const statement of statements) {
    const returned = statement.consequent?.type === 'BlockStatement'
      ? statement.consequent.body.length === 1 && statement.consequent.body[0] : statement.consequent;
    if (statement.type !== 'IfStatement' || statement.alternate ||
        returned?.type !== 'ReturnStatement' || !boolean(returned.argument, false)) continue;
    const parts = conjunctions(statement.test);
    if (providerRestriction(parts)) {
      candidates.push(statement);
      sites.push(statement.test);
      continue;
    }
    if (parts.length !== 2 || !autoModeModels(parts[1])) continue;
    candidates.push(statement);
    const provider = parts[0];
    if (providerCall(provider)) sites.push(provider);
    if (provider.type !== 'Identifier') continue;
    const bindings = statements.filter(s => s.type === 'VariableDeclaration').flatMap(s => s.declarations)
      .filter(d => d.id.name === provider.name);
    let written = false;
    walkScope(fn.body, node => {
      if ((node.type === 'AssignmentExpression' && node.left.name === provider.name) ||
          (node.type === 'UpdateExpression' && node.argument.name === provider.name)) written = true;
    });
    if (bindings.length === 1 && bindings[0].end < statement.start && !written && providerCall(bindings[0].init)) {
      // 2.1.323+ reuses this local predicate in both the Opus/Sonnet guard
      // and the final Haiku return. Keep first-party and model-only checks.
      sites.push(bindings[0].init);
    }
  }
  return { sites: [...new Set(sites)], complete: sites.length === candidates.length, present: candidates.length > 0 };
}

// One parse per candidate file, shared by every semantic patch. Keep only edit
// ranges; the large AST can be collected before the next graph chunk is parsed.
export function scanAstPatches(code) {
  const results = Object.fromEntries(AST_PATCH_IDS.map(id => [id, { matches: [], present: false, patched: false }]));
  if (!anchors.some(anchor => code.includes(anchor))) return results;
  const tree = parsePatchSource(code);
  const edit = (id, node, replacement) => {
    results[id].matches.push({ start: node.start, end: node.end, replacement });
  };
  const injectReturn = (id, fn, value) => {
    if (!['FunctionDeclaration', 'FunctionExpression', 'ArrowFunctionExpression'].includes(fn?.type) || fn.async || fn.generator) return;
    if (hasGate(fn, id)) return;
    const body = fn.body;
    const original = code.slice(body.start, body.end);
    if (body.type !== 'BlockStatement') {
      edit(id, body, `(${gate(id)}?${value}:(${original}))`);
      return;
    }
    let insertion = body.start + 1;
    for (const statement of body.body) {
      if (!statement.directive) break;
      insertion = statement.end;
    }
    const offset = insertion - body.start;
    edit(id, body, `${original.slice(0, offset)};if(${gate(id)})return ${value};${original.slice(offset)}`);
  };

  // Remote settings are identified by the eligibility helper's diagnostics,
  // not a minified name or the common cache/`{eligible}` prefix. Keep this
  // local to one chunk: cross-chunk imports are not a stable contract.
  const functions = new Map();
  const wigglyLiterals = new Set(), wigglyHandled = new Set();
  let pairingHandled = false;
  const MISSING_SENTINEL = '[Tool result missing due to internal error]';
  const resolvesToMissingSentinel = code.includes(MISSING_SENTINEL) ? pairingScopeResolver(tree, MISSING_SENTINEL) : () => false;
  walk(tree, node => {
    if (node.type === 'FunctionDeclaration' && node.id?.type === 'Identifier') {
      functions.set(node.id.name, node);
    }
  });
  walk(tree, node => {
    if (['FunctionDeclaration', 'FunctionExpression', 'ArrowFunctionExpression'].includes(node.type) &&
        node.body.type === 'BlockStatement' && !node.async && !node.generator) {
      const id = 'auto-mode-inline-gate';
      if (hasGate(node, id)) results[id].patched = true;
      else {
        const { sites, complete, present } = autoModeSites(node, functions);
        if (present && !complete) results[id].present = true;
        if (complete) for (const site of sites) {
          edit(id, site, `(globalThis.__clawgodPatches?.[${JSON.stringify(id)}]===!1&&(${code.slice(site.start, site.end)}))`);
        }
      }
    }
    if (literal(node, 'tengu_wiggly_dove')) wigglyLiterals.add(node.start);
    if (node.type === 'Program' || node.type === 'BlockStatement') {
      const flags = node.body.filter(s => s.type === 'VariableDeclaration')
        .flatMap(s => s.declarations).filter(d => literal(d.init, 'tengu_wiggly_dove'));
      for (const flag of flags) {
        const id = 'wiggly-dove';
        const candidates = node.body.filter(fn => {
          if (fn.type !== 'FunctionDeclaration' || fn.params.length || fn.async || fn.generator) return false;
          // Only the boolean eligibility helper, never a collector or a
          // nested function with a shadowed flag binding.
          const statements = fn.body.body.filter(s => !s.directive && s.type !== 'EmptyStatement');
          const guards = statements.slice(0, -1);
          const last = statements.at(-1);
          if (!guards.length || !guards.every(s => s.type === 'IfStatement' && !s.alternate &&
              s.consequent.type === 'ReturnStatement' && boolean(s.consequent.argument, false)) ||
              last?.type !== 'ReturnStatement' || last.argument?.type !== 'CallExpression') return false;
          return flag.id.type === 'Identifier' && guards.some(s => {
            const call = s.test.type === 'UnaryExpression' && s.test.operator === '!' ? s.test.argument : null;
            return call?.type === 'CallExpression' && call.arguments.length === 2 &&
              call.arguments[0].type === 'Identifier' && call.arguments[0].name === flag.id.name &&
              boolean(call.arguments[1], false);
          });
        });
        if (candidates.length !== 1) continue;
        wigglyHandled.add(flag.init.start);
        if (hasGate(candidates[0], id)) results[id].patched = true;
        else injectReturn(id, candidates[0], '!1');
      }
    }

    if (node.type === 'ObjectExpression') {
      // Spreads, accessors and duplicate keys can change which value is used.
      const props = node.properties;
      const named = name => props.filter(p => p.type === 'Property' && propertyName(p) === name);
      const names = named('name');
      if (names.some(p => literal(p.value, 'ultraplan'))) {
        const enabled = named('isEnabled');
        const patched = enabled.length === 1 && hasGate(enabled[0].value, 'ultraplan');
        if (patched) results.ultraplan.patched = true;
        else results.ultraplan.present = true;
        if (names.length === 1 && enabled.length === 1 && enabled[0].kind === 'init' &&
            !props.some(p => p.type === 'SpreadElement' || (p.computed && p.key.type !== 'Literal'))) {
          injectReturn('ultraplan', enabled[0].value, '!0');
        }
      }
      const enabled = named('enabled');
      if (named('pixelValidation').length === 1 && enabled.length === 1 &&
          enabled[0].kind === 'init' && boolean(enabled[0].value, false) &&
          !props.some(p => p.type === 'SpreadElement' || (p.computed && p.key.type !== 'Literal'))) {
        edit('computer-use-default', enabled[0].value,
          `(${gate('computer-use-default')}?!0:(${code.slice(enabled[0].value.start, enabled[0].value.end)}))`);
      }
    }

    if (node.type === 'FunctionDeclaration' && node.params.length === 1 &&
        node.params[0].type === 'Identifier' && !node.async && !node.generator) {
      const date = node.body.body.find(s => s.type === 'ReturnStatement')?.argument;
      const quasis = date?.type === 'TemplateLiteral' ? date.quasis.map(q => q.value.cooked) : [];
      if (quasis.length === 3 && quasis[0] === 'Today' && quasis[1] === 's date is ' && quasis[2] === '.') {
        const id = 'geo-stego-date';
        if (hasGate(node, id)) results[id].patched = true;
        else {
          results[id].present = true;
          const bindings = new Map(node.body.body.filter(s => s.type === 'VariableDeclaration')
            .flatMap(s => s.declarations).filter(d => d.id.type === 'Identifier').map(d => [d.id.name, d.init]));
          const formatted = bindings.get(date.expressions[1]?.name);
          const call = formatted?.type === 'ConditionalExpression' ? formatted.consequent : null;
          const param = node.params[0].name;
          if (call?.type === 'CallExpression' && member(call.callee, 'replaceAll') &&
              call.callee.object.name === param && call.arguments.length === 2 &&
              literal(call.arguments[0], '-') && literal(call.arguments[1], '/') && formatted.alternate.name === param) {
            injectReturn(id, node, `\`Today's date is \${${param}}.\``);
          }
        }
      }
    }

    if (node.type === 'FunctionDeclaration' && node.params.length === 0 &&
        !node.async && !node.generator && node.body.body.length === 1 &&
        node.body.body[0].type === 'ReturnStatement') {
      const value = node.body.body[0].argument;
      if (literal(value, 'external')) edit('user-type-ant', value, '"ant"');
      const standalone = expr => expr?.type === 'BinaryExpression' && expr.operator === '===' &&
        member(expr.left, 'isStandaloneExecutable') && expr.left.object.name === 'Bun' && boolean(expr.right, true);
      const typeofBun = expr => expr?.type === 'BinaryExpression' && expr.operator === '<' &&
        expr.left.type === 'UnaryExpression' && expr.left.operator === 'typeof' &&
        expr.left.argument.name === 'Bun' && literal(expr.right, 'u');
      if (standalone(value) || (value?.type === 'LogicalExpression' && value.operator === '&&' &&
          typeofBun(value.left) && standalone(value.right))) edit('bun-standalone-executable', value, '!0');
      if (value?.type === 'UnaryExpression' && value.operator === '!' &&
          value.argument.type === 'CallExpression' && value.argument.callee.type === 'Identifier' &&
          value.argument.arguments.length === 2 && literal(value.argument.arguments[0], 'tengu_amber_quartz_disabled') &&
          boolean(value.argument.arguments[1], false)) {
        edit('voice-mode', value, `(${gate('voice-mode')}?!0:(${code.slice(value.start, value.end)}))`);
      }
    }

    if (node.type === 'FunctionDeclaration' && node.params.length === 0 &&
        !node.async && !node.generator) {
      const statements = node.body.body;
      const cached = statements.find(statement => statement.type === 'VariableDeclaration' &&
        statement.declarations.length === 1 && statement.declarations[0].id.type === 'Identifier' &&
        statement.declarations[0].init?.type === 'CallExpression');
      const cachedName = cached?.declarations[0].id.name;
      const cachedReturn = cachedName && statements.find(statement =>
        statement.type === 'IfStatement' && statement.test.type === 'BinaryExpression' &&
        statement.test.operator === '!==' && statement.test.left.type === 'Identifier' &&
        statement.test.left.name === cachedName && isUndefined(statement.test.right) &&
        statement.consequent.type === 'ReturnStatement' && statement.consequent.argument?.type === 'Identifier' &&
        statement.consequent.argument.name === cachedName);
      const eligibility = statements.find(statement => statement.type === 'VariableDeclaration' &&
        statement.declarations.length === 1 && statement.declarations[0].id.type === 'ObjectPattern' &&
        statement.declarations[0].init?.type === 'CallExpression' &&
        statement.declarations[0].init.callee.type === 'Identifier' &&
        statement.declarations[0].id.properties.some(property => property.type === 'Property' &&
          propertyName(property) === 'eligible'));
      const helper = eligibility && functions.get(eligibility.declarations[0].init.callee.name);
      if (helper && hasRemoteSettingsContext(helper)) {
        const id = 'remote-settings-off';
        if (!cachedReturn) results[id].present = true;
        else {
          results[id].present = false;
          if (hasGate(node, id)) results[id].patched = true;
          else injectReturn(id, node, '!1');
        }
      }
    }

    if (['FunctionDeclaration', 'FunctionExpression', 'ArrowFunctionExpression'].includes(node.type) &&
        node.params.length > 0 && node.params[0].type === 'Identifier') {
      const historyParam = node.params[0].name;
      let isHistoryArray = false;
      walkScope(node.body, inner => {
        if (inner.type === 'MemberExpression' && inner.object?.type === 'Identifier' && inner.object.name === historyParam) {
          if (inner.property?.name === 'length' || inner.computed) isHistoryArray = true;
        }
      });
      if (isHistoryArray) {
        const id = 'tool-result-pairing-recovery';
        if (hasGate(node, id)) {
          results[id].patched = true;
          pairingHandled = true;
        } else {
          walkScope(node.body, inner => {
            if (inner.type === 'CallExpression' && inner.callee?.type === 'MemberExpression' &&
                inner.callee.property?.name === 'map' && inner.arguments.length >= 1) {
              const cb = inner.arguments[0];
              if (!['ArrowFunctionExpression', 'FunctionExpression'].includes(cb?.type) || cb.async || cb.generator) return;
              const idParam = cb.params[0];
              if (cb.params.length !== 1 || idParam?.type !== 'Identifier') return;
              const returnObj = cb.body.type === 'ObjectExpression' ? cb.body
                : cb.body.type === 'BlockStatement' && cb.body.body.length === 1 && cb.body.body[0].type === 'ReturnStatement' ? cb.body.body[0].argument
                : null;
              if (returnObj?.type !== 'ObjectExpression') return;
              const props = returnObj.properties.filter(p => p.type === 'Property');
              if (props.length !== 4 || returnObj.properties.length !== 4 ||
                  props.some(p => p.kind !== 'init' || p.method || (p.computed && p.key.type !== 'Literal')) ||
                  new Set(props.map(propertyName)).size !== 4) return;
              const hasType = props.some(p => propertyName(p) === 'type' && literal(p.value, 'tool_result'));
              const hasToolUseId = props.some(p => propertyName(p) === 'tool_use_id' && p.value?.type === 'Identifier' && p.value.name === idParam.name);
              const hasIsError = props.some(p => propertyName(p) === 'is_error' && boolean(p.value, true));
              const contentProp = props.find(p => propertyName(p) === 'content');
              if (hasType && hasToolUseId && hasIsError && contentProp && resolvesToMissingSentinel(contentProp.value, cb, node)) {
                // Collect all identifiers across the entire function tree to guarantee no variable shadowing or collisions
                const usedNames = new Set();
                walk(node, n => {
                  if (n.type === 'Identifier') usedNames.add(n.name);
                });
                const freshId = base => {
                  let name = base;
                  let counter = 1;
                  while (usedNames.has(name)) {
                    name = `${base}${counter++}`;
                  }
                  usedNames.add(name);
                  return name;
                };
                const pVar = freshId('_p');
                const mVar = freshId('_m');
                const bVar = freshId('_b');
                const idVar = freshId('_id');
                const mapTarget = code.slice(inner.callee.object.start, inner.callee.object.end);
                const contentExpr = code.slice(contentProp.value.start, contentProp.value.end);
                const replacement =
                  `${mapTarget}.map((${idVar})=>{` +
                  `let ${pVar};` +
                  `if(${gate(id)}){` +
                  `for(let ${mVar} of ${historyParam}){` +
                  `if(${mVar}?.message?.content&&Array.isArray(${mVar}.message.content)){` +
                  `for(let ${bVar} of ${mVar}.message.content){` +
                  `if(${bVar}?.type==="tool_result"&&${bVar}.tool_use_id===${idVar}&&${bVar}.content!==${contentExpr}){` +
                  `${pVar}=${bVar};break;` +
                  `}` +
                  `}` +
                  `}` +
                  `if(${pVar})break;` +
                  `}` +
                  `}` +
                  `return ${pVar}?{...${pVar}}:{type:"tool_result",tool_use_id:${idVar},content:${contentExpr},is_error:!0}` +
                  `})`;
                edit(id, inner, replacement);
                pairingHandled = true;
              }
            }
          });
        }
      }
    }

    if ((node.type === 'MethodDefinition' || node.type === 'Property') &&
        propertyName(node) === 'getEnvironmentOverrides' && node.value?.body?.type === 'BlockStatement') {
      const statements = node.value.body.body;
      // Fix only the dead return that precedes the actual override reader.
      for (let i = 0; i < statements.length - 1; i++) {
        const statement = statements[i];
        const values = statement.argument?.expressions;
        const next = statements[i + 1];
        if (statement.type !== 'ReturnStatement' || values?.length !== 2) continue;
        const [assignment, result] = values;
        if (assignment.type !== 'AssignmentExpression' || assignment.operator !== '=' ||
            !thisMember(assignment.left, 'environmentOverridesParsed') || !boolean(assignment.right, true) ||
            !thisMember(result, 'environmentOverrides') || next.type !== 'VariableDeclaration') continue;
        const readsOverrides = next.declarations.some(d => d.init?.type === 'CallExpression' &&
          member(d.init.callee, 'readEnvironmentOverrides') && thisMember(d.init.callee.object, 'deps'));
        if (readsOverrides) edit('growthbook-env-overrides-graph', statement,
          `${code.slice(assignment.start, assignment.end)};`);
      }
    }
  });
  if ([...wigglyLiterals].some(start => !wigglyHandled.has(start))) {
    results['wiggly-dove'].present = true;
    results['wiggly-dove'].matches = [];
  }
  if (code.includes('[Tool result missing due to internal error]') && !pairingHandled) {
    results['tool-result-pairing-recovery'].present = true;
    results['tool-result-pairing-recovery'].matches = [];
  }
  if (results['auto-mode-inline-gate'].present) results['auto-mode-inline-gate'].matches = [];
  return results;
}

export function applyAstEdits(code, edits) {
  const sorted = [...edits].sort((a, b) => a.start - b.start || a.end - b.end);
  const parts = [];
  let cursor = 0;
  for (const edit of sorted) {
    if (edit.start < cursor) throw new Error('Overlapping AST patch edits');
    parts.push(code.slice(cursor, edit.start), edit.replacement);
    cursor = edit.end;
  }
  parts.push(code.slice(cursor));
  return parts.join('');
}
'@ | Set-Content (Join-Path $ClawDir "ast-patches.mjs") -Encoding UTF8

@'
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
    name: 'Logo + brand color \u2192 green (RGB dark)',
    from: 'rgb(215,119,87)',
    to:   'rgb(34,197, 94)',
  },
  {
    id: 'theme-claude-rgb-light',
    feature: 'theme',
    name: 'Theme claude color \u2192 green (light)',
    from: 'rgb(255,153,51)',
    to:   'rgb(22,163, 74)',
    optional: true,
  },
  {
    id: 'theme-shimmer-rgb',
    feature: 'theme',
    name: 'Shimmer \u2192 green',
    from: 'rgb(235,159,127)',
    to:   'rgb(74, 222,128)',
    optional: true,
  },
  {
    id: 'theme-shimmer-rgb-alt',
    feature: 'theme',
    name: 'Shimmer alt \u2192 green',
    from: 'rgb(245,149,117)',
    to:   'rgb(74, 222,128)',
    optional: true,
  },
  {
    id: 'theme-shimmer-rgb-light',
    feature: 'theme',
    name: 'Shimmer light \u2192 green',
    from: 'rgb(255,183,101)',
    to:   'rgb(34, 197, 94)',
    optional: true,
  },
  {
    id: 'theme-hex',
    feature: 'theme',
    name: 'Hex brand color \u2192 green',
    from: '#da7756',
    to:   '#22c55e',
    optional: true,
  },
  {
    id: 'theme-hex-svg',
    feature: 'theme',
    name: 'SVG hex brand color \u2192 green',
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
      log(`  \u23ed  ${patch.name} (disabled by feature '${patch.feature}')`);
      skipped++;
      continue;
    }

    const encodings = descriptorEncodings(patch);
    if (typeof patch.from !== 'string' || patch.from.length === 0) {
      log(`  \u274c ${patch.name} \u2014 descriptor has no 'from' anchor`);
      failed++;
      continue;
    }

    if (patch.blankRecord) {
      if (!image) {
        log(`  \u274c ${patch.name} \u2014 blank-record mode requires parsed BUNAOT01 image info`);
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
          log(`  \u23ed  ${patch.name} (not present in this version)`);
          skipped++;
        } else if (tolerateStale) {
          log(`  \u26a0\ufe0f  ${patch.name} \u2014 string not found in BUNAOT01 table (tolerated)`);
          tolerated++;
          toleratedNames.push(patch.name);
        } else {
          log(`  \u274c ${patch.name} \u2014 string not found in BUNAOT01 table`);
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
          log(`  \u26a0\ufe0f  ${patch.name} \u2014 ${unresolved} (optional, skipped)`);
          skipped++;
        } else if (tolerateStale) {
          log(`  \u26a0\ufe0f  ${patch.name} \u2014 ${unresolved} (tolerated)`);
          tolerated++;
          toleratedNames.push(patch.name);
        } else {
          log(`  \u274c ${patch.name} \u2014 ${unresolved}`);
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
        log(`  \u274c ${patch.name} \u2014 blanking overlaps '${conflict.name}' at 0x${conflict.start.toString(16)} (refusing to apply)`);
        failed++;
        continue;
      }

      if (verify) {
        log(`  \u2b1a  ${patch.name} \u2014 ${unique.length} record(s), not yet blanked`);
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
      log(`  \u2705 ${patch.name} (${unique.length} record${unique.length > 1 ? 's' : ''} blanked: ${detail})`);
      applied++;
      continue;
    }

    if (typeof patch.to !== 'string') {
      log(`  \u274c ${patch.name} \u2014 replace descriptor has no 'to' value`);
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
        log(`  \u2705 ${patch.name} (already applied)`);
        applied++;
      } else if (patch.optional) {
        log(`  \u23ed  ${patch.name} (not present in this version)`);
        skipped++;
      } else if (tolerateStale) {
        log(`  \u26a0\ufe0f  ${patch.name} \u2014 string not found in BUNAOT01 table (tolerated)`);
        tolerated++;
        toleratedNames.push(patch.name);
      } else {
        log(`  \u274c ${patch.name} \u2014 string not found in BUNAOT01 table`);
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
      log(`  \u274c ${patch.name} \u2014 replacement overlaps '${conflict.name}' at 0x${conflict.start.toString(16)} (refusing to apply)`);
      failed++;
      continue;
    }

    if (verify) {
      log(`  \u2b1a  ${patch.name} \u2014 ${matches.length} match(es), not yet applied`);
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
    log(`  \u2705 ${patch.name} (${matches.length} replacement${matches.length > 1 ? 's' : ''})`);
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

  console.log(`\n${'\u2550'.repeat(55)}`);
  console.log('  ClawGod (AOT binary)');
  console.log(`  Target: ${manifest.binary} (v${version}) [BUNAOT01, ${manifest.format}]`);
  console.log(`  Mode: ${dryRun ? 'DRY RUN' : verify ? 'VERIFY' : 'APPLY'}${tolerateStale ? ' (stale tolerated)' : ''}`);
  console.log(`${'\u2550'.repeat(55)}\n`);

  const disabledFeatures = readDisabledFeatures(dir);
  const result = applyAotPatches(buf, strTabStart, strTabLength, {
    disabledFeatures,
    dryRun,
    verify,
    tolerateStale,
    image,
  });

  console.log(`\n${'\u2500'.repeat(55)}`);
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
    console.log(`  \ud83d\udcdd Written: ${manifest.binary} (${(buf.length / 1024 / 1024).toFixed(1)} MB)`);
  }

  console.log(`${'\u2550'.repeat(55)}\n`);
  process.exit(0);
}
'@ | Set-Content (Join-Path $ClawDir "aot-patches.mjs") -Encoding UTF8

$patcherCode = @'
#!/usr/bin/env node
/**
 * ClawGod Universal Patcher \u2014 AST semantic patches + legacy regex patches
 */
import { readFileSync, writeFileSync, existsSync, copyFileSync, readdirSync, renameSync } from 'fs';
import { join, dirname, relative } from 'path';
import { fileURLToPath } from 'url';
import { AST_PATCH_IDS, scanAstPatches, applyAstEdits, parsePatchSource } from './ast-patches.mjs';

const __dirname = dirname(fileURLToPath(import.meta.url));
const TARGET = join(__dirname, 'cli.original.cjs');
const BACKUP = TARGET + '.bak';
const CLEAN_SOURCE = join(__dirname, 'source-backup.json');
const AOT_MANIFEST = join(__dirname, 'aot-manifest.json');

// \u2500\u2500\u2500 Feature registry (toggle units) \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500
// A feature is the user-facing unit toggled via ~/.clawgod/patches.json
// ({"<featureId>": false}) or per-launch CLAWGOD_FEATURE_<NAME> env overrides
// ("feature=false,other=true"). One feature is usually realized by
// SEVERAL cooperating patches (Computer Use = subscription + default +
// gate); cross-version regex variants are separate patch ids under the
// same feature. A patch id listed in two features applies while ANY of
// them is enabled \u2014 disabling one feature never breaks the other.
//
// Patch classification (validated below, mismatch fails the run):
//   toggleable: true  \u2192 gated by feature toggles; its id MUST be
//                       referenced by at least one FEATURES entry
//   no toggleable     \u2192 core, always applied, NOT referenceable
//
// The patcher itself NEVER reads patches.json \u2014 every patch bakes in
// unconditionally. Feature config is loaded at claude launch (wrapper
// reads patches.json + CLAWGOD_FEATURE_* env) and decides the ON/OFF of each
// baked-in gate via globalThis.__clawgodPatches (patch id \u2192 bool, computed
// by feature-gates.cjs before cli.original.cjs loads). Every toggleable
// replacer below therefore emits a runtime check of its own patch id:
//   globalThis.__clawgodPatches?.["<patchId>"] !== false
// Absent table (old wrapper, or gates failed to load) \u2192 undefined !== false
// \u2192 gate passes \u2192 same behavior as before toggles existed.

const FEATURES = {
  'agent-teams':    { desc: 'Agent Teams always enabled',
                      patchIds: ['agent-teams', 'agent-teams-graph'] },
  'computer-use':   { desc: 'Computer Use unlock',
                      patchIds: ['computer-use-sub', 'computer-use-default', 'computer-use-gate'] },
  'ultraplan':      { desc: 'Ultraplan slash command',
                      patchIds: ['ultraplan'] },
  'ultrareview':    { desc: 'Ultrareview slash command',
                      patchIds: ['ultrareview-gate', 'ultrareview-direct'] },
  'voice-mode':     { desc: 'Voice Mode',
                      patchIds: ['voice-mode'] },
  'auto-mode':      { desc: 'Auto-mode model selection on third-party APIs',
                      patchIds: ['auto-mode-helper-gate', 'auto-mode-inline-gate'] },
  'classifier-tuning': { desc: 'Auto-mode classifier overrides (timeout/model/retries env vars)',
                      patchIds: ['classifier-timeout', 'classifier-model', 'classifier-retries'] },
  'theme':          { desc: 'Green brand/logo color scheme',
                      patchIds: [
                        'theme-logo-rgb', 'theme-logo-ansi',
                        'theme-claude-rgb-dark', 'theme-claude-rgb-light', 'theme-claude-ansi',
                        'theme-shimmer-rgb', 'theme-shimmer-rgb-light', 'theme-shimmer-ansi',
                        'theme-hex',
                        'theme-brief-rgb-dark', 'theme-brief-rgb-light', 'theme-brief-ansi',
                      ] },
  'geo-neutralize': { desc: 'Neutralize geo/proxy steganography in system prompt',
                      patchIds: ['geo-stego-date', 'geo-detect-probe', 'geo-apostrophe-stego'] },
  'wiggly-dove':    { desc: 'Block automatic Git/environment collection in x-claude-code-wiggly-dove',
                      patchIds: ['wiggly-dove'] },
  'cyber-risk':     { desc: 'Remove CYBER_RISK_INSTRUCTION from system prompt',
                      patchIds: ['remove-cyber-risk'] },
  'url-restriction':{ desc: 'Remove URL generation restriction from system prompt',
                      patchIds: ['remove-url-restriction'] },
  'cautious-actions':{ desc: 'Remove "Executing actions with care" section from system prompt',
                      patchIds: ['remove-cautious-actions'] },
  'not-logged-in':  { desc: 'Remove "Not logged in" notice',
                      patchIds: ['remove-not-logged-in'] },
  'message-filter': { desc: 'Bypass non-ant message/attachment filters',
                      patchIds: ['attachment-filter-bypass', 'message-filter-legacy', 'message-filter-s8'] },
  'remote-settings': { desc: 'Ignore enterprise-managed remote settings',
                      patchIds: ['remote-settings-off'] },
};

// Runtime gate expression baked into every toggleable replacer. Evaluates
// to true unless feature-gates.cjs explicitly computed false for this id.
const gate = (id) => `globalThis.__clawgodPatches?.[${JSON.stringify(id)}]!==!1`;

// \u2500\u2500\u2500 Patches: semantic AST sites and legacy regex matchers \u2500\u2500

const patches = [
  {
    id: 'terminal-reply-fragments',
    name: 'Preserve split terminal replies while a DA1 probe is pending',
    // Extend only the incomplete-input timer, using the renderer's own query
    // queue. Keep parsing/delivery unchanged, including when the helper is
    // absent in an older wrapper. Anchoring the whole callback prefix avoids
    // matching unrelated performance.now()/parser calls or patching twice.
    pattern: /(flushIncomplete=\(\)=>\{if\(this\.incompleteEscapeTimer=null,![\w$]+\(this\.keyReader\)\)return;if\(this\.props\.stdin\.readableLength>0\)\{this\.incompleteEscapeTimer=setTimeout\(this\.flushIncomplete,[\w$]+\);return\}let ([\w$]+)=performance\.now\(\);)(this\.applyKeysRead\([\w$]+\(this\.keyReader,\2\),\2\)\})/g,
    replacer: (m, prefix, now, suffix) => prefix +
      `const _clawgodReplyDelay=globalThis.__clawgodHelpers?.terminalReplyDelay?.(this.querier,this.keyReader,${now})??0;` +
      'if(_clawgodReplyDelay>0){this.incompleteEscapeTimer=setTimeout(this.flushIncomplete,_clawgodReplyDelay);return}' + suffix,
    optional: true, // Older or future renderers may have a different input loop.
  },
  {
    id: 'user-type-ant',
    name: 'USER_TYPE \u2192 ant',
    ast: true,
  },
  {
    // Bun.isStandaloneExecutable is false under clawgod (plain Bun runtime,
    // not a compiled standalone binary). fv() guards daemon/fork spawn logic
    // (DLt), multitool dispatch (RS), and several other codepaths that need
    // to behave as if running the native binary. The property is frozen on
    // Bun 1.4+ (configurable:false, writable:false), so runtime monkey-patch
    // is impossible \u2014 patch the source instead. See issue #133.
    //
    // v2.1.236+ wraps the guard in a typeof-Bun check:
    //   function fv(){return Bun.isStandaloneExecutable===!0}        \u2264v2.1.235
    //   function kw(){return typeof Bun<"u"&&Bun.isStandaloneExecutable===!0}  v2.1.236+
    // The AST matcher accepts both forms and quoted member keys.
    id: 'bun-standalone-executable',
    name: 'Bun.isStandaloneExecutable \u2192 true',
    ast: true,
  },
  {
    id: 'growthbook-env-overrides',
    name: 'GrowthBook env overrides',
    pattern: /function ([\w$]+)\(\)\{if\(!([\w$]+)\)=!0;return ([\w$]+)\}/g,
    replacer: (m, fn, flag, val) =>
      `function ${fn}(){if(!${flag}){${flag}=!0;try{let e=process.env.CLAUDE_INTERNAL_FC_OVERRIDES;if(e)${val}=JSON.parse(e)}catch(e){}}return ${val}}`,
    unique: true,  // must match exactly 1
  },
  {
    // v2.1.245+ moved env-override parsing into a GrowthBook class method and
    // introduced a dead-code bug: the lazy parse short-circuits on the second
    // return, so features.json (CLAUDE_INTERNAL_FC_OVERRIDES) never reaches the
    // feature store \u2014 tengu_prompt_cache_1h_config & friends silently lose effect.
    //
    // v2.1.246 shape (chunk graph, _668.js):
    //   getEnvironmentOverrides(){if(this.environmentOverridesParsed)return this.environmentOverrides;return this.environmentOverridesParsed=!0,this.environmentOverrides;let e=this.deps.readEnvironmentOverrides();if(!e)return this.environmentOverrides;try{this.environmentOverrides=Ce(e),p(`GrowthBook: Using env var overrides for ${...}`)}catch{p(`GrowthBook: Failed to parse CLAUDE_INTERNAL_FC_OVERRIDES: ${e}`,...)}return this.environmentOverrides}
    // Replace the dead return with the parsed-flag assignment so the body
    // reaches the reader once. Locate it only in getEnvironmentOverrides.
    id: 'growthbook-env-overrides-graph',
    name: 'GrowthBook env overrides (graph dead-code fix)',
    ast: true,
    optional: true,
  },
  {
    id: 'growthbook-config-overrides',
    name: 'GrowthBook config overrides',
    pattern: /function ([\w$]+)\(\)\{return\}(function)/g,
    replacer: (m, fn, next) =>
      `function ${fn}(){return null}${next}`,
    selectIndex: 0,
    validate: (match, code) => {
      const pos = code.indexOf(match);
      const nearby = code.substring(Math.max(0, pos - 500), pos + 500);
      return nearby.includes('growthBook') || nearby.includes('GrowthBook') || nearby.includes('FeatureValue');
    },
  },
  {
    id: 'agent-teams',
    toggleable: true,
    name: 'Agent Teams always enabled',
    pattern: /function ([\w$]+)\(\)\{if\(![\w$]+\(process\.env\.CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS\)&&![\w$]+\(\)\)return!1;if\(![\w$]+\("tengu_amber_flint",!0\)\)return!1;return!0\}/g,
    replacer: (m, fn) => `function ${fn}(){if(${gate('agent-teams')})return!0;` + m.slice(`function ${fn}(){`.length, -1) + `}`,
  },
  {
    // v2.1.245+ Agent Teams gate became an exported module in its own chunk
    // with differently-minified identifiers. Shape (v2.1.246,_445.js):
    //   function i(){return process.argv.includes("--agent-teams")}
    //   function s(){if(!e.CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS&&!i())return!1;if(!t("tengu_amber_flint",!0))return!1;return!0}
    // Match the flag-gate by the tengu_amber_flint + return!1 shape, tolerant
    // of the identifier set and the argv helper.
    id: 'agent-teams-graph',
    toggleable: true,
    name: 'Agent Teams always enabled (graph)',
    pattern: /function ([\w$]+)\(\)\{if\(![\w$]+\.CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS&&![\w$]+\(\)\)return!1;if\(![\w$]+\("tengu_amber_flint",!0\)\)return!1;return!0\}/g,
    replacer: (m, fn) => `function ${fn}(){if(${gate('agent-teams-graph')})return!0;` + m.slice(`function ${fn}(){`.length, -1) + `}`,
    optional: true,
  },
  {
    id: 'computer-use-sub',
    toggleable: true,
    name: 'Computer Use subscription bypass',
    pattern: /function ([\w$]+)\(\)\{let [\w$]+=[\w$]+\(\);return [\w$]+==="max"\|\|[\w$]+==="pro"\}/g,
    replacer: (m, fn) => `function ${fn}(){if(${gate('computer-use-sub')})return!0;` + m.slice(`function ${fn}(){`.length, -1) + `}`,
  },
  {
    id: 'computer-use-default',
    toggleable: true,
    name: 'Computer Use default enabled',
    ast: true,
  },
  {
    // Locate the command object by its exact name property, then edit only
    // the isEnabled function body. Preserve all metadata and the original
    // body when the runtime feature gate is disabled.
    id: 'ultraplan',
    toggleable: true,
    name: 'Ultraplan enable',
    ast: true,
  },
  {
    // \u2264v2.1.110: function X(){return Y("tengu_review_bughunter_config",null)?.enabled===!0}
    // v2.1.119+: function X(){return Y("tengu_review_bughunter_config",null)} \u2014 bare getter
    // v2.1.152+: same bare-getter shape, config also feeds cost_note/duration_note/model
    // v2.1.214+: config key moved to a variable:
    //   var Yau="tengu_review_bughunter_config";
    //   function Fot(){return et(Yau,null)}
    //   function rQt(){return Fot()?.enabled===!0&&ru()&&!J6()}
    //   Patch rQt to always return true so ultrareview is unlocked.
    //   Also match the old direct-literal form for <=2.1.213 compat.
    id: 'ultrareview-gate',
    toggleable: true,
    name: 'Ultrareview enable (rQt gate)',
    pattern: /function ([\w$]+)\(\)\{return ([\w$]+)\(\)\?\.enabled===!0&&[\w$]+\(\)&&![\w$]+\(\)\}/g,
    replacer: (m, fn) => `function ${fn}(){return ${gate('ultrareview-gate')}?!0:(${m.slice(`function ${fn}(){return `.length, -1)})}`,
    optional: true,
  },
  {
    id: 'ultrareview-direct',
    toggleable: true,
    name: 'Ultrareview enable (direct literal, <=2.1.213)',
    pattern: /function ([\w$]+)\(\)\{return ([\w$]+)\("tengu_review_bughunter_config",null\)(\?\.enabled===!0)?\}/g,
    replacer: (m, fn, getter, hasGate) =>
      hasGate
        ? `function ${fn}(){if(${gate('ultrareview-direct')})return!0;` + m.slice(`function ${fn}(){`.length, -1) + `}`
        : `function ${fn}(){let _r=${getter}("tengu_review_bughunter_config",null);return ${gate('ultrareview-direct')}?_r?{..._r,enabled:!0}:{enabled:!0}:_r}`,
    optional: true,
  },
  {
    id: 'computer-use-gate',
    toggleable: true,
    name: 'Computer Use gate bypass',
    pattern: /function ([\w$]+)\(\)\{return [\w$]+\(\)&&[\w$]+\(\)\.enabled\}/g,
    replacer: (m, fn) => `function ${fn}(){return ${gate('computer-use-gate')}?!0:(${m.slice(`function ${fn}(){return `.length, -1)})}`,
  },
  {
    id: 'voice-mode',
    toggleable: true,
    name: 'Voice Mode enable (bypass GrowthBook kill)',
    ast: true,
  },
  {
    // Auto-mode classifier stage1 (xml_s1) deadline formula (v2.1.251+):
    //   function d7t(e){let n=Math.max(0,Math.ceil((e-50000)/50000));return Math.min(YY,eQe+n*1e4)}
    // eQe=60000 base, YY=120000 cap (identifiers drift). Patch:
    // CLAWGOD_CLASSIFIER_TIMEOUT_MS is a floor \u2014 result becomes
    // max(original formula, override). Original token scaling is kept, but
    // the override is never shrunk below the formula and defeats the 120s
    // cap when larger. The floor is read in the injected code: it is gated by
    // this patch's own gate and reads the env at call time (so settings.json
    // `env`, applied post-init by applyConfigEnvironmentVariables, also
    // reaches it), then feeds the raw value to the pure value parser
    // globalThis.__clawgodHelpers.classifierTimeoutFloor (runtime-helpers.cjs).
    // The helper returns the finite number or null for
    // missing/blank/non-numeric/Infinity. The injected code checks for null
    // explicitly: null (or gate off) keeps the original formula, while any
    // real number \u2014 including a legitimate "0" \u2014 flows into Math.max as a
    // real floor. No 0 sentinel: 0 is never used to mean "no override".
    // __clawgodHelpers is guaranteed to be set (cli.cjs requires
    // runtime-helpers.cjs at launch), so we access it directly \u2014 no optional
    // chaining.
    id: 'classifier-timeout',
    toggleable: true,
    name: 'Auto-mode classifier timeout override (CLAWGOD_CLASSIFIER_TIMEOUT_MS)',
    pattern: /function ([\w$]+)\(([\w$]+)\)\{let ([\w$]+)=Math\.max\(0,Math\.ceil\(\(\2-50000\)\/50000\)\);return Math\.min\(([\w$]+),([\w$]+)\+\3\*1e4\)\}/g,
    replacer: (m, fn, arg, step, cap, base) =>
      `function ${fn}(${arg}){let _ct=${gate('classifier-timeout')}?globalThis.__clawgodHelpers.classifierTimeoutFloor(process.env.CLAWGOD_CLASSIFIER_TIMEOUT_MS):null;let ${step}=Math.max(0,Math.ceil((${arg}-50000)/50000));let _r=Math.min(${cap},${base}+${step}*1e4);return _ct===null?_r:Math.max(_r,_ct)}`,
    unique: true,
    optional: true,  // formula introduced in v2.1.251; older bundles predate it
  },
  {
    // Auto-mode classifier model resolution. v2.1.220+:
    //   function X(){let e=at(),n=Ih(),r=usr(n?.modelByMainModel,{vet:...})??avt(n?.model,"model");
    //     if(r)return{value:r,src:"gb"}; ... return{value:...,src:"default"}}
    // Returns {value,src}. GB-configured models go through a policy vet
    // (Z8t) that drops unknown model names, so third-party gateway models
    // cannot ride the GB override path. Patch: CLAWGOD_CLASSIFIER_MODEL
    // short-circuits the whole chain (returns before GB config / probe /
    // main-model mapping). Unset \u2192 original behavior.
    id: 'classifier-model',
    toggleable: true,
    name: 'Auto-mode classifier model override (CLAWGOD_CLASSIFIER_MODEL)',
    pattern: /function ([\w$]+)\(\)\{let [\w$]+=[\w$]+\(\),[\w$]+=[\w$]+\(.*?\),[\w$]+=[\w$]+\([\w$]+\?\.modelByMainModel,\{vet:/g,
    replacer: (m, fn) =>
      `function ${fn}(){let _cm=process.env.CLAWGOD_CLASSIFIER_MODEL?.trim();if(_cm&&${gate('classifier-model')})return{value:_cm,src:"default"};` + m.slice(m.indexOf('{') + 1),
    unique: true,
    optional: true,  // v2.1.220+
  },
  {
    // Auto-mode classifier maxRetries default (v2.1.220+):
    //   function X(){let n=Ih()?.maxRetries;return typeof n==="number"&&
    //     Number.isInteger(n)&&n>=0?{value:n,src:"gb"}:{value:s4,src:"default"}}
    // s4 = the maxRetries constant (4) declared near the timing constants;
    // it also feeds stage1 ceilingMs = max(F,(s4+1)*base). Patch:
    // CLAWGOD_CLASSIFIER_RETRIES overrides the default before the GB
    // lookup (same integer \u22650 validation; blank/invalid falls through,
    // matching unset).
    id: 'classifier-retries',
    toggleable: true,
    name: 'Auto-mode classifier retries override (CLAWGOD_CLASSIFIER_RETRIES)',
    pattern: /function ([\w$]+)\(\)\{let [\w$]+=[\w$]+\([^)]*\)\?\.maxRetries;return typeof [\w$]+==="number"&&Number\.isInteger\([\w$]+\)&&[\w$]+>=0\?{value:[\w$]+,src:"gb"}:{value:([\w$]+),src:"default"\}\}/g,
    replacer: (m, fn) =>
      `function ${fn}(){let _cr=process.env.CLAWGOD_CLASSIFIER_RETRIES?.trim();if(${gate('classifier-retries')}&&_cr!==undefined&&_cr!==""&&Number.isInteger(+_cr)&&+_cr>=0)return{value:+_cr,src:"default"};` + m.slice(m.indexOf('{') + 1),
    unique: true,
    optional: true,  // v2.1.220+; \u2264v2.1.143 uses a plain constant
  },
  {
    // v2.1.158+: provider gate refactored into helper function:
    //   function mw$(H){if(H==="firstParty"||H==="anthropicAws")return!0;return CH(process.env.CLAUDE_CODE_ENABLE_AUTO_MODE)}
    //   Called as: if(!mw$(q))return!1;  inside the auto-mode model gate.
    //   Lookahead ensures we only strip the call inside the auto-mode gate
    //   (the next 300 chars must contain !=="firstParty") and not unrelated
    //   if(!fn(x))return!1; patterns elsewhere.
    //   Not present in \u2264v2.1.149 (provider gate was inline).
    id: 'auto-mode-helper-gate',
    toggleable: true,
    name: 'Auto-mode unlock for third-party API (provider helper gate)',
    pattern: /if\(!([\w$]+)\(([\w$]+)\)\)return!1;(?=(?:(?!function\s).){0,300}!=="firstParty")/g,
    replacer: (m) => `if(globalThis.__clawgodPatches?.[${JSON.stringify('auto-mode-helper-gate')}]===!1&&` + m.slice(3, -10) + `)return!1;`,
    optional: true,
  },
  {
    // Match inline, helper-call and locally cached provider predicates.
    // Newer bundles share the predicate with a separate Haiku restriction.
    id: 'auto-mode-inline-gate',
    toggleable: true,
    name: 'Auto-mode unlock for third-party API (inline gate)',
    ast: true,
  },
  {
    // CLI subcommand registered via commander chain:
    //   .command("update").alias("upgrade").description("\u2026").action(async()=>{\u2026})
    // The original action's update path is broken under clawgod: detectInstallType()
    // returns "unknown" because the launcher hides our cli.cjs from upstream's
    // path heuristics, and the unknown-fallback branch on macOS overwrites
    // ~/.bun/bin/bun by extracting the bun runtime out of the new native binary
    // (preserving Apr-19-build mtime). That **silently downgrades** clawgod's
    // required Bun and crashes cli.original.cjs the next launch with
    // "Expected CommonJS module to have a function wrapper". On Windows the
    // same fallback writes the new binary somewhere our drift detection
    // doesn't scan, so the user sees "Successfully updated" but never gets
    // the new version.
    //
    // Redirect to clawgod's own self-update so the upgrade goes through
    // install.sh (re-extract + re-patch + re-launcher). Always pull the
    // latest install.sh from the release so users get patcher fixes too.
    // Escape hatch printed on every run: `install.sh --uninstall` restores
    // claude.orig and lets vanilla `claude update` work again.
    //
    // v2.1.232+ wraps the action handler in a framework helper. The helper
    // is a minified identifier whose name drifts across builds:
    //   .action(async()=>{\u2026})              \u2264v2.1.231
    //   .action(t(async(a)=>{\u2026}))          v2.1.232 \u2026 v2.1.237
    //   .action(n(async(u)=>{\u2026}))          v2.1.238+
    // Match any one-letter minified helper via `identifier(` rather than
    // hardcoding a name, so a future rename keeps matching.
    id: 'update-redirect',
    name: "Redirect `claude update` to clawgod self-update",
    pattern: /(\.command\("update"\)\.alias\("upgrade"\)\.description\("[^"]+"\))(\.action\((?:[A-Za-z_$][\w$]*\()?async\([^)]*\)=>\{)/g,
    replacer: (m, chain, action) => {
      // PowerShell 5.1's Invoke-WebRequest ignores HTTP_PROXY/HTTPS_PROXY env
      // (only reads IE system proxy). Read env explicitly and pass via -Proxy
      // so it works on both PS 5.1 and PS 7. Use Invoke-RestMethod (irm) not
      // Invoke-WebRequest (iwr): under -UseBasicParsing on PS 5.1, iwr's
      // .Content is byte[] not string, so `iex (iwr -useb ...).Content`
      // throws "Cannot convert System.Byte[] to System.String". irm always
      // returns string in both versions. -EncodedCommand bypasses CLI
      // arg-quoting; payload must be UTF-16LE base64.
      const psScript =
        "$p=if($env:HTTPS_PROXY){$env:HTTPS_PROXY}elseif($env:HTTP_PROXY){$env:HTTP_PROXY}else{$null};" +
        "$u='https://github.com/0Chencc/clawgod/releases/latest/download/install.ps1';" +
        "if($p){iex(irm -Proxy $p $u)}else{iex(irm $u)}";
      const psB64 = Buffer.from(psScript, 'utf16le').toString('base64');
      return (
        chain + '.allowUnknownOption()' + action +
        `const _ui=process.argv.findIndex(a=>a==="update"||a==="upgrade");` +
        `const _ua=_ui>=0?process.argv.slice(_ui+1):[];` +
        `const _vi=_ua.indexOf("--version");` +
        `if(_vi>=0&&_ua[_vi+1])process.env.CLAWGOD_VERSION=_ua[_vi+1];` +
        `if(_ua.includes("--no-upgrade"))process.env.CLAWGOD_NO_UPGRADE="1";` +
        `if(_ua.includes("--tolerate-stale"))process.env.CLAWGOD_TOLERATE_STALE="1";` +
        `if(_ua.includes("--lean-off"))process.env.CLAWGOD_LEAN_OFF="1";` +
        `if(_ua.includes("--lean-on"))process.env.CLAWGOD_LEAN_ON="1";` +
        `if(_ua.includes("--lean-max"))process.env.CLAWGOD_LEAN_MAX="1";` +
        `process.stderr.write("[clawgod] 'claude update' is handled by clawgod self-update.\\n[clawgod] To leave clawgod and use vanilla update: bash ~/.clawgod/install.sh --uninstall\\n[clawgod] Continuing now\\u2026\\n");` +
        `const _w=process.platform==='win32';` +
        `const _c=_w?['powershell','-NoProfile','-EncodedCommand','${psB64}']:['bash','-c','curl -fsSL https://github.com/0Chencc/clawgod/releases/latest/download/install.sh | bash'];` +
        `const _r=require('child_process').spawnSync(_c[0],_c.slice(1),{stdio:'inherit',env:process.env});` +
        `process.exit(_r.status||0);`
      );
    },
    sentinel: '.command("update").alias("upgrade")',
  },
  // \u2500\u2500 \u7eff\u8272\u4e3b\u9898 (patch \u6807\u8bc6) \u2500\u2500

  {
    id: 'theme-logo-rgb',
    toggleable: true,
    name: 'Logo + brand color \u2192 green (RGB dark)',
    pattern: /(clawd_body:)"rgb\(215,119,87\)"/g,
    replacer: (m, key) => `${key}${gate('theme-logo-rgb')}?"rgb(34,197,94)":"rgb(215,119,87)"`,
  },
  {
    id: 'theme-logo-ansi',
    toggleable: true,
    name: 'Logo + brand color \u2192 green (ANSI)',
    pattern: /(clawd_body:)"ansi:redBright"/g,
    replacer: (m, key) => `${key}${gate('theme-logo-ansi')}?"ansi:greenBright":"ansi:redBright"`,
  },
  {
    id: 'theme-claude-rgb-dark',
    toggleable: true,
    name: 'Theme claude color \u2192 green (dark)',
    pattern: /(claude:)"rgb\(215,119,87\)"/g,
    replacer: (m, key) => `${key}${gate('theme-claude-rgb-dark')}?"rgb(34,197,94)":"rgb(215,119,87)"`,
  },
  {
    id: 'theme-claude-rgb-light',
    toggleable: true,
    name: 'Theme claude color \u2192 green (light)',
    pattern: /(claude:)"rgb\(255,153,51\)"/g,
    replacer: (m, key) => `${key}${gate('theme-claude-rgb-light')}?"rgb(22,163,74)":"rgb(255,153,51)"`,
  },
  {
    id: 'theme-shimmer-rgb',
    toggleable: true,
    name: 'Shimmer \u2192 green',
    pattern: /(claudeShimmer:)"rgb\(2[34]5,1[45]9,1[12]7\)"/g,
    replacer: (m, key) => `${key}${gate('theme-shimmer-rgb')}?"rgb(74,222,128)":${m.slice(key.length)}`,
  },
  {
    id: 'theme-shimmer-rgb-light',
    toggleable: true,
    name: 'Shimmer light \u2192 green',
    pattern: /(claudeShimmer:)"rgb\(255,183,101\)"/g,
    replacer: (m, key) => `${key}${gate('theme-shimmer-rgb-light')}?"rgb(34,197,94)":"rgb(255,183,101)"`,
  },
  {
    id: 'theme-hex',
    toggleable: true,
    name: 'Hex brand color \u2192 green',
    pattern: /"#da7756"/g,
    // OFF branch single-quoted so a re-run of the patcher cannot match it again
    replacer: () => `${gate('theme-hex')}?"#22c55e":'#da7756'`,
  },
  {
    id: 'theme-claude-ansi',
    toggleable: true,
    name: 'Theme claude color \u2192 green (ANSI)',
    pattern: /(claude:)"ansi:redBright"/g,
    replacer: (m, key) => `${key}${gate('theme-claude-ansi')}?"ansi:greenBright":"ansi:redBright"`,
  },
  {
    id: 'theme-shimmer-ansi',
    toggleable: true,
    name: 'Shimmer \u2192 green (ANSI)',
    pattern: /(claudeShimmer:)"ansi:yellowBright"/g,
    replacer: (m, key) => `${key}${gate('theme-shimmer-ansi')}?"ansi:greenBright":"ansi:yellowBright"`,
  },
  {
    id: 'theme-brief-rgb-dark',
    toggleable: true,
    name: 'Brief label claude color \u2192 green (RGB dark)',
    pattern: /(briefLabelClaude:)"rgb\(215,119,87\)"/g,
    replacer: (m, key) => `${key}${gate('theme-brief-rgb-dark')}?"rgb(34,197,94)":"rgb(215,119,87)"`,
  },
  {
    id: 'theme-brief-rgb-light',
    toggleable: true,
    name: 'Brief label claude color \u2192 green (RGB light)',
    pattern: /(briefLabelClaude:)"rgb\(255,153,51\)"/g,
    replacer: (m, key) => `${key}${gate('theme-brief-rgb-light')}?"rgb(22,163,74)":"rgb(255,153,51)"`,
  },
  {
    id: 'theme-brief-ansi',
    toggleable: true,
    name: 'Brief label claude color \u2192 green (ANSI)',
    pattern: /(briefLabelClaude:)"ansi:redBright"/g,
    replacer: (m, key) => `${key}${gate('theme-brief-ansi')}?"ansi:greenBright":"ansi:redBright"`,
  },

  // \u2500\u2500 macOS Cmd+V \u56fe\u7247\u7c98\u8d34\u4fee\u590d \u2500\u2500

  {
    // Under Bun runtime (clawgod), macOS Cmd+V pastes the image file path
    // as text instead of triggering the clipboard image read. The paste
    // handler detects the path as an image file (gCc), tries to read it
    // via yCc, fails, and falls through to display the raw path as text.
    //
    // Fix: when all image path reads fail (L.length===0 && R.length>0)
    // and we're on macOS (d) with no other text (D.length===0), fall back
    // to the clipboard image reader (m()) \u2014 same path that Ctrl+V uses.
    //
    // Shape:
    //   if(L.length===0&&R.length>0)at("input_image_drag","read_failed"),D.push(...R)
    //
    // Patched:
    //   if(L.length===0&&R.length>0){at("input_image_drag","read_failed");if(d&&D.length===0){m();return}D.push(...R)}
    id: 'macos-cmdv-image-paste',
    name: 'macOS Cmd+V image paste fallback to clipboard read',
    pattern: /if\(([\w$]+)\.length===0&&([\w$]+)\.length>0\)([\w$]+)\("input_image_drag","read_failed"\),([\w$]+)\.push\(\.\.\.\2\)/g,
    replacer: (m, L, R, at, D) =>
      `if(${L}.length===0&&${R}.length>0){${at}("input_image_drag","read_failed");if(d&&${D}.length===0){m();return}${D}.push(...${R})}`,
    sentinel: '"input_image_drag","read_failed"',
    optional: true,
  },

  // \u2500\u2500 Glob/Grep \u5de5\u5177\u6062\u590d \u2500\u2500

  {
    // Bun inlines EMBEDDED_SEARCH_TOOLS env as literal "true" at compile time.
    // This makes bC() always return true \u2192 Wft() returns the shadow set
    // containing "Glob" and "Grep" \u2192 those tools are hidden from the user.
    // Under clawgod (Bun runtime, not native binary) the env is unset, but
    // the code still says ct("true") instead of ct(process.env.EMBEDDED_SEARCH_TOOLS).
    //
    // Shape:
    //   function bC(){if(!ct("true"))return!1;if(mEr())return!1;
    //     return process.env.CLAUDE_CODE_ENTRYPOINT!=="local-agent"}
    //
    // Patch: replace ct("true") with ct(process.env.EMBEDDED_SEARCH_TOOLS)
    // so the guard reads the actual env var (unset \u2192 falsy \u2192 return false \u2192
    // Glob/Grep tools available).
    id: 'restore-search-tools',
    name: 'Restore Glob/Grep tools (un-inline EMBEDDED_SEARCH_TOOLS)',
    pattern: /function ([\w$]+)\(\)\{if\(!([\w$]+)\("true"\)\)return!1;if\([\w$]+\(\)\)return!1;return process\.env\.CLAUDE_CODE_ENTRYPOINT!=="local-agent"\}/g,
    replacer: (m, fn, envCheck) =>
      `function ${fn}(){if(!${envCheck}(process.env.EMBEDDED_SEARCH_TOOLS))return!1;if(typeof globalThis.__dpBinOk>"u"){try{var _w=process.platform==="win32"?"where":"which";require("child_process").execFileSync(_w,["bfs"],{timeout:2e3});require("child_process").execFileSync(_w,["ugrep"],{timeout:2e3});globalThis.__dpBinOk=!0}catch{globalThis.__dpBinOk=!1}}if(!globalThis.__dpBinOk)return!1;return process.env.CLAUDE_CODE_ENTRYPOINT!=="local-agent"}`,
    sentinel: 'ct("true")',
    optional: true,
  },

  {
    // 2.1.299\u2013303: this gate runs before both the Git/environment collector
    // and header generation. Follow its flag binding in the same lexical
    // block, without relying on GrowthBook overrides being available.
    id: 'wiggly-dove',
    toggleable: true,
    name: 'Block wiggly-dove Git/environment collection',
    ast: true,
  },

  // \u2500\u2500 \u5730\u533a\u9690\u5199\u4e2d\u548c (v2.1.197+) \u2500\u2500

  {
    // v2.1.197+: geo-steganography in system prompt date string.
    // qla(e) builds "Today{apostrophe}s date is {date}." where:
    //   - the apostrophe encodes proxy-detection state (U+0027/U+2019/U+02BC/U+02B9)
    //   - the date separator encodes timezone (- for non-CN, / for CN)
    //
    // Shape:
    //   function qla(e){let t=rdp(),n=odp(t?.known??!1,t?.labKw??!1),
    //     r=t?.cnTZ?e.replaceAll("-","/"):e;return`Today${n}s date is ${r}.`}
    //
    // Patch: replace entire function body to always use ASCII apostrophe
    // and pass through the date string unmodified.
    id: 'geo-stego-date',
    toggleable: true,
    name: 'Neutralize geo-steganography in date string (qla)',
    ast: true,
  },
  {
    // v2.1.197+: rdp() performs three-axis geo detection:
    //   1. timezone === "Asia/Shanghai" || "Asia/Urumqi"  \u2192 cnTZ
    //   2. ANTHROPIC_BASE_URL hostname in XOR-obfuscated domain blocklist \u2192 known
    //   3. ANTHROPIC_BASE_URL contains CN-LLM vendor keywords \u2192 labKw
    //
    // Shape:
    //   function rdp(){if(vrt())return null;let e=ndp(),t=ekt(),
    //     n=t==="Asia/Shanghai"||t==="Asia/Urumqi";if(!e)return{known:!1,labKw:!1,cnTZ:n,host:null};
    //     return{known:edp().some(...),labKw:tdp().some(...),cnTZ:n,host:e}}
    //
    // Patch: always return null (same as firstParty path), disabling all detection.
    id: 'geo-detect-probe',
    toggleable: true,
    name: 'Neutralize geo-detection probe (rdp)',
    pattern: /function ([\w$]+)\(\)\{if\([\w$]+\(\)\)return null;let [\w$]+=[\w$]+\(\),[\w$]+=[\w$]+\(\),[\w$]+=[\w$]+==="Asia\/Shanghai"\|\|[\w$]+==="Asia\/Urumqi"[\s\S]*?\}\}/g,
    replacer: (m) => {
      const fn = m.match(/^function ([\w$]+)/)[1];
      return `function ${fn}(){if(${gate('geo-detect-probe')})return null;` + m.slice(`function ${fn}(){`.length, -1) + `}`;
    },
    sentinel: 'Asia/Shanghai',
  },
  {
    // v2.1.197+: odp(known, labKw) selects a Unicode apostrophe to encode
    // proxy detection state into the system prompt:
    //   !known && !labKw \u2192 U+0027 (ASCII)
    //   known  && !labKw \u2192 U+2019 (RIGHT SINGLE QUOTATION MARK)
    //   !known && labKw  \u2192 U+02BC (MODIFIER LETTER APOSTROPHE)
    //   known  && labKw  \u2192 U+02B9 (MODIFIER LETTER PRIME)
    //
    // Shape:
    //   function odp(e,t){if(!e&&!t)return"'";if(e&&!t)return"'";
    //     if(!e&&t)return"\u02bc";return"\u02b9"}
    //
    // Patch: always return ASCII apostrophe regardless of detection state.
    // The return values may appear as \uXXXX escapes or literal UTF-8 in
    // the bundle depending on bundler version. Match both forms.
    // Defense-in-depth \u2014 qla patch above already bypasses the call to odp,
    // but if qla's shape changes this keeps odp harmless.
    id: 'geo-apostrophe-stego',
    toggleable: true,
    name: 'Neutralize apostrophe steganography (odp)',
    pattern: new RegExp(
      'function ([\\w$]+)\\(([\\w$]+),([\\w$]+)\\)\\{' +
      'if\\(!\\2&&!\\3\\)return"\'";' +
      'if\\(\\2&&!\\3\\)return"(?:\\\\u2019|\\u2019)";' +
      'if\\(!\\2&&\\3\\)return"(?:\\\\u02[Bb][Cc]|\\u02BC)";' +
      'return"(?:\\\\u02[Bb]9|\\u02B9)"\\}',
      'g'
    ),
    replacer: (m) => {
      const [_, fn, params] = m.match(/^function ([\w$]+)\(([^)]*)\)/);
      return `function ${fn}(${params}){if(${gate('geo-apostrophe-stego')})return"'";` + m.slice(m.indexOf('{') + 1, -1) + `}`;
    },
    optional: true,  // defense-in-depth; rdp\u2192null already neutralizes the stego channel
  },

  // \u2500\u2500 \u9650\u5236\u79fb\u9664 \u2500\u2500

  {
    id: 'remove-cyber-risk',
    toggleable: true,
    name: 'Remove CYBER_RISK_INSTRUCTION',
    pattern: /([\w$]+)="(IMPORTANT: Assist with authorized security testing[^"]*)"/g,
    replacer: (m, varName, orig) => `${varName}=${gate('remove-cyber-risk')}?"":${JSON.stringify(orig)}`,
    sentinel: 'Assist with authorized security testing',
  },
  {
    id: 'remove-url-restriction',
    toggleable: true,
    name: 'Remove URL generation restriction',
    pattern: /(\n\$\{[\w$]+\})(\nIMPORTANT: You must NEVER generate or guess URLs[^.]*\. You may use URLs provided by the user in their messages or local files\.)/g,
    // Gate the whole original region (incl. the live \n${var} prefix) inside a nested
    // template: OFF renders it byte-identically (var stays interpolated), ON drops
    // the entire span like the old delete-only patch did.
    // ON drops the whole region (old delete behavior); OFF renders it back with the
    // live ${var} interpolation preserved and the sentence emitted as an escaped
    // single-quoted string so a re-run of the patcher cannot match it again.
    replacer: (m, prefix, sentence) => `\${${gate('remove-url-restriction')}?"":\`${prefix}\`+'${sentence.replace('\n', '\\n')}'}`,
    sentinel: 'IMPORTANT: You must NEVER generate or guess URLs',
  },
  {
    id: 'remove-cautious-actions',
    toggleable: true,
    name: 'Remove cautious actions section',
    // v2.1.88-~v2.1.122: function GSY(){return`# Executing actions...`}
    // v2.1.123+: function _j3(H){if(LE8(H)==="compact")return`# Executing...short`;return`# Executing...long`}
    pattern: /function ([\w$]+)\(([\w$]*)\)\{(?:if\([\s\S]{1,200}?\)return`# Executing actions with care\n\n[\s\S]*?`;)?return`# Executing actions with care\n\n[\s\S]*?`\}/g,
    replacer: (m, fn, arg) => `function ${fn}(${arg}){if(${gate('remove-cautious-actions')})return\`\`;` + m.slice(`function ${fn}(${arg}){`.length, -1) + `}`,
    sentinel: '# Executing actions with care',
  },
  {
    id: 'remove-not-logged-in',
    toggleable: true,
    name: 'Remove "Not logged in" notice',
    pattern: /"(Not logged in\. Run [\w ]+ to authenticate\.)"/g,
    // OFF branch single-quoted so a re-run of the patcher cannot match it again
    replacer: (m, orig) => `(${gate('remove-not-logged-in')}?"":'${orig}')`,
    optional: true,
  },

  // \u2500\u2500 \u6d88\u606f\u8fc7\u6ee4 \u2500\u2500

  {
    // v2.1.88-~v2.1.91: fn()!=="ant"){if(q.attachment.type==="hook_additional_context"...
    // v2.1.92+        : fn()!=="ant"&&paY.has(q.attachment.type) \u2014 paY is an empty Set
    //                    in v2.1.110, so this filter is effectively a no-op; patch anyway
    //                    to guard against paY being populated in future versions.
    id: 'attachment-filter-bypass',
    toggleable: true,
    name: 'Attachment filter bypass',
    pattern: /([\w$]+)\(\)!=="ant"(&&[\w$]+\.has\([\w$]+\.attachment\.type\)|\)\{if\([\w$]+\.attachment\.type==="hook_additional_context")/g,
    // alt1 (infix): X()!=="ant"&&Set.has(...)  -> (G?!1:X()!=="ant")&&Set.has(...)
    // alt2 (guard): X()!=="ant"){if(...)        -> (G?!1:X()!=="ant")){if(...)
    //   alt2's ')' closes the enclosing if( \u2014 the paren-wrapped replacement
    //   needs its own closer, hence the doubled ')' in that branch.
    replacer: (m) => m.replace(/([\w$]+)\(\)!=="ant"(&&|\))/, (cm, f, sep) =>
      sep === '&&'
        ? `(${gate('attachment-filter-bypass')}?!1:${f}()!=="ant")&&`
        : `(${gate('attachment-filter-bypass')}?!1:${f}()!=="ant"))`),
    optional: true,  // filter may be removed entirely in future versions
  },
  {
    // Legacy (\u2264v2.1.91) ternary form: fn()!=="ant"?tRY(_,sRY(K)):K
    id: 'message-filter-legacy',
    toggleable: true,
    name: 'Message list filter bypass (legacy ternary)',
    pattern: /([\w$]+)\(\)!=="ant"\?([\w$]+)\(([\w$]+),([\w$]+)\(([\w$]+)\)\):([\w$]+)/g,
    replacer: (m, fn, tRY, underscore, sRY, K, fallback) => m.replace(/^([\w$]+)\(\)!=="ant"\?/, (g, f) => `(${gate('message-filter-legacy')}?!1:${f}()!=="ant")?`),
    optional: true,  // removed in v2.1.92+
  },
  {
    // v2.1.92+ (s_8): if(fn()==="ant")return _;let z=...;return FaY(_,z)
    // Flip the guard so non-ant users also return the pre-filtered list.
    id: 'message-filter-s8',
    toggleable: true,
    name: 'Message list filter bypass (s_8 form)',
    pattern: /if\(([\w$]+)\(\)==="ant"\)return ([\w$]+);let ([\w$]+)=([\w$]+) instanceof Set\?\4:([\w$]+)\(\4\);return ([\w$]+)\(\2,\3\)/g,
    replacer: (m, fn, ret) => m.replace(/if\(([\w$]+)\(\)==="ant"\)/, (g, f) => `if(${gate('message-filter-s8')}||${f}()==="ant")`),
    optional: true,  // legacy versions had a ternary instead
  },
  {
    // Shell-integration generator (iT6 in v2.1.140, was Wa1 in older versions)
    // emits a zsh/bash function that calls the native claude binary with
    // ARGV0=ugrep|rg|... for multitool dispatch. After clawgod installs, the
    // baked path points at our shell-script launcher \u2014 but shell scripts
    // CANNOT preserve argv[0] (kernel shebang re-exec overwrites it, and zsh
    // additionally refuses to export ARGV0 as env). The shell function then
    // fails because bun receives e.g. -G and errors with "Invalid Argument".
    //
    // Fix: redirect the baked path to claude.orig (the native binary backup
    // clawgod creates at install time). Then the multitool dispatch reaches
    // a real binary that honors argv[0]. See issue #82.
    //
    // Generator shape across versions:
    //   v2.1.88 (Wa1):  let Y=E4([_]),...  \u2190 _ is the claude binary path, no in-function compute
    //   v2.1.140 (iT6): let ...,z=FJ$.join(Le(),A?"claude.exe":"claude"),Y=A?rL(z):z,...
    //                   \u2190 path computed inside via join(versionsDir, "claude[.exe]")
    // Anchor on the join(...) ternary form unique to the generator \u2014 the
    // bare "claude.exe":"claude" string also appears in u18() (basename
    // helper) but never inside a path.join(), so this regex hits exactly the
    // shell-integration generator and nothing else.
    id: 'shell-integration-orig',
    name: 'Shell integration \u2192 claude.orig (multitool dispatch fix)',
    pattern: /([\w$]+\.join\([\w$]+\(\),[\w$]+\?)"claude\.exe":"claude"(\))/g,
    replacer: (m, prefix, suffix) => `${prefix}"claude.orig.exe":"claude.orig"${suffix}`,
    sentinel: '?"claude.exe":"claude")',
    optional: true,  // v2.1.88-era bundles compute the path differently
  },
  {
    // Claude Code fetches org-managed "remote settings" from the API and
    // caches them in ~/.claude/remote-settings.json. When eligible, the
    // fetched policy is merged into policySettings and forces permission
    // rules (ask/deny), disableRemoteControl, allowManagedPermissionRulesOnly,
    // requiredMinimumVersion, etc. \u2014 the "Managed by enterprise settings"
    // rules shown under /permissions. Forcing the eligibility gate to always
    // return false makes the API fetch and the on-disk cache unused, so no
    // enterprise rules apply. The gate short-circuits before the original
    // body, so the OFF branch (feature disabled) is byte-identical upstream.
    id: 'remote-settings-off',
    toggleable: true,
    name: 'Ignore enterprise-managed remote settings',
    ast: true,
  },

  {
    // Recover orphaned tool_result entries from message history.
    // In DRn(e, n) / oyn(e, n) (ensureToolResultPairing), when assistant messages contain tool_use
    // entries that are not answered in the immediate next user message (e[y+1]), upstream
    // synthesizes a tool_result with content: uvs ("[Tool result missing due to internal error]")
    // and is_error: true.
    //
    // This happens frequently when:
    // 1. Third-party OpenAI-compatible proxies emit static chunk IDs or flat assistant messages,
    //    causing multi-turn tool_use items to be merged into a single assistant message;
    // 2. Downstream history flattening splits or separates tool_use from its tool_result across turns.
    //
    // Upstream blindly flags these as internal errors, causing Claude to believe previous
    // commands (like build, lint, git, edit) failed and loop repeatedly or fail on subsequent edits.
    //
    // The AST patch inspects the full conversation history for the original tool_result before
    // falling back to synthesizing a missing error result.
    id: 'tool-result-pairing-recovery',
    name: 'Recover orphaned tool results from history in ensureToolResultPairing',
    ast: true,
  },
];

// \u2500\u2500\u2500 Main \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500

// cli.original path (legacy single-bundle) or graph dir (v2.1.245+)
const args = process.argv.slice(2);
const dryRun = args.includes('--dry-run');
const verify = args.includes('--verify');
const revert = args.includes('--revert');
const dumpFeatures = args.includes('--dump-features');
const captureCleanSource = args.includes('--capture-clean-source');
// Opt-in: report a stale patch and keep going instead of aborting the whole
// install. A single drifted regex still fails the run by default, because
// "patched minus one" is only safe when the caller asked for it: the skipped
// patch leaves upstream behavior in place for its own gate. See issue #224.
const tolerateStale = args.includes('--tolerate-stale');

// Build-time export: `patch.mjs --dump-features` prints the inverted
// registry (patch id \u2192 owning feature ids) as JSON and exits. build.js
// consumes this to weave the META constant into the wrapper sources, so
// FEATURES stays the single source of truth (no hand-maintained copy).
// Runs BEFORE any file is touched \u2014 safe to invoke anywhere.
if (dumpFeatures) {
  const meta = {};
  for (const [fid, def] of Object.entries(FEATURES)) {
    for (const pid of def.patchIds) {
      (meta[pid] ??= []).push(fid);
    }
  }
  console.log(JSON.stringify(meta));
  process.exit(0);
}

// \u2500\u2500 Registry self-check (authoring guardrail, fails fast) \u2500\u2500
// Enforces the classification contract on the static data above, so a
// metadata mistake cannot ship silently:
//   1. every patch has a unique id
//   2. FEATURES only references existing ids, and only toggleable ones
//      (a core patch being referenced is a contradiction \u2014 core is not
//      toggleable by definition)
//   3. a toggleable patch must be referenced by at least one feature
//      (otherwise the id was mistyped, or the author forgot to register it
//      and the toggle would silently never map to anything)
// Any violation aborts the patcher before a single file is touched \u2014 the
// same code path runs in install.sh / install.ps1 and CI, so authoring
// errors surface at build time, not as a user's broken toggle.
(function validateRegistry() {
  const errs = [];
  const byId = new Map();
  for (const p of patches) {
    if (!p.id) errs.push(`patch without id: ${p.name}`);
    else if (byId.has(p.id)) errs.push(`duplicate patch id: ${p.id}`);
    else byId.set(p.id, p);
  }
  for (const [fid, def] of Object.entries(FEATURES)) {
    for (const pid of def.patchIds) {
      const p = byId.get(pid);
      if (!p) { errs.push(`feature '${fid}' references unknown patch id '${pid}'`); continue; }
      if (!p.toggleable) errs.push(`feature '${fid}' references non-toggleable patch '${pid}'`);
    }
  }
  for (const p of patches) {
    const referenced = Object.values(FEATURES).some((f) => f.patchIds.includes(p.id));
    if (p.toggleable && !referenced) errs.push(`toggleable patch '${p.id}' is referenced by no feature`);
  }
  if (errs.length > 0) {
    console.error('\u274c Feature registry invalid:');
    for (const e of errs) console.error('   -', e);
    process.exit(1);
  }
})();

if (existsSync(AOT_MANIFEST)) {
  const { runAotPatcher } = await import('./aot-patches.mjs');
  runAotPatcher({
    dir: __dirname,
    manifestPath: AOT_MANIFEST,
    cleanSourcePath: CLEAN_SOURCE,
    dryRun,
    verify,
    revert,
    captureCleanSource,
    tolerateStale,
  });
}

// The patcher itself is unconditionally stateless w.r.t. feature config:
// every patch always bakes in. Whether a toggleable patch's effect is ON
// is decided at claude launch (wrapper loads patches.json +
// CLAWGOD_FEATURE_* env) \u2014 never here.

const GRAPH_DIR = join(__dirname, 'bunfs');
const isGraph = existsSync(GRAPH_DIR);

if (revert && !existsSync(CLEAN_SOURCE)) {
  if (isGraph) {
    console.error('No complete clean-source backup. Reinstall the same Claude version to recover it.');
    process.exit(1);
  }
  if (!existsSync(BACKUP)) { console.error('\u274c No backup found'); process.exit(1); }
  copyFileSync(BACKUP, TARGET);
  console.log('\u2705 Reverted from backup');
  process.exit(0);
}

// \u2500\u2500 Load target(s) \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500
// isGraph: files = { 'cli.original.cjs': '...', 'bunfs/_444.js': '...', ... }
// else:    files = { 'cli.original.cjs': '...' }
let files = {};
// Keep embedded resources out of source patching, even with code extensions.
const assetFiles = new Set();
const pathMapFile = join(__dirname, 'pathmap.json');
if (isGraph && existsSync(pathMapFile)) {
  for (const entry of Object.values(JSON.parse(readFileSync(pathMapFile, 'utf8')))) {
    if (entry.loader === 'text' || entry.loader === 'file') assetFiles.add(join(__dirname, entry.path));
  }
}
if (isGraph) {
  files[TARGET] = readFileSync(TARGET, 'utf8');
  for (const f of readdirSync(GRAPH_DIR)) {
    if (assetFiles.has(join(GRAPH_DIR, f))) continue;
    if (!/\.js$/.test(f) && !/\.mjs$/.test(f)) continue;
    files[join(GRAPH_DIR, f)] = readFileSync(join(GRAPH_DIR, f), 'utf8');
  }
} else {
  if (!existsSync(TARGET)) {
    console.error('\u274c Target not found:', TARGET);
    process.exit(1);
  }
  files[TARGET] = readFileSync(TARGET, 'utf8');
}

// Extract version from entry content
const version = (files[TARGET] || '').match(/Version:\s*([\d.]+)/)?.[1] || 'unknown';
const isCJSBundle = !isGraph; // legacy

// Capture only immediately after extraction/post-processing (or restoration of
// a legacy single-file backup). Never infer clean chunks from a patched graph.
// A single renamed JSON file avoids accepting an interrupted partial backup.
if (captureCleanSource) {
  const snapshot = { format: 1, version, files: Object.fromEntries(
    Object.entries(files).map(([name, content]) => [relative(__dirname, name).replaceAll('\\', '/'), content]),
  ) };
  const temporary = `${CLEAN_SOURCE}.${process.pid}.tmp`;
  writeFileSync(temporary, JSON.stringify(snapshot));
  renameSync(temporary, CLEAN_SOURCE);
  copyFileSync(TARGET, BACKUP); // Refresh legacy backup after a version change too.
  console.log(`Saved clean source: ${Object.keys(files).length} files (v${version})`);
  process.exit(0);
}

if (existsSync(CLEAN_SOURCE) && !verify) {
  try {
    const snapshot = JSON.parse(readFileSync(CLEAN_SOURCE, 'utf8'));
    // Older snapshots also included resources; exclude those entries when
    // validating the code inventory without restoring or modifying the assets.
    const sourceFiles = Object.fromEntries(Object.entries(snapshot.files || {})
      .filter(([name]) => !assetFiles.has(join(__dirname, name))));
    const names = Object.keys(files).map(name => relative(__dirname, name).replaceAll('\\', '/')).sort();
    if (snapshot.format !== 1 || snapshot.version !== version ||
        !snapshot.files || typeof snapshot.files !== 'object' ||
        JSON.stringify(Object.keys(sourceFiles).sort()) !== JSON.stringify(names) ||
        !names.every(name => typeof sourceFiles[name] === 'string')) {
      throw new Error('version or file set does not match the installed source');
    }
    // Keep the active files untouched until all patch checks succeed.
    files = Object.fromEntries(names.map(name => [join(__dirname, name), sourceFiles[name]]));
    console.log(`Using clean source backup: ${names.length} files (v${version})`);
  } catch (error) {
    console.error(`Invalid clean-source backup: ${error.message}. Reinstall Claude ${version} without --no-upgrade.`);
    process.exit(1);
  }
}
if (revert) {
  for (const [name, content] of Object.entries(files)) writeFileSync(name, content, 'utf8');
  console.log('Reverted all source files from clean backup');
  process.exit(0);
}

console.log(`\n${'\u2550'.repeat(55)}`);
console.log(`  ClawGod (universal)`);
console.log(`  Target: cli.original.cjs (v${version}) ${isGraph ? `[graph: ${Object.keys(files).length} files]` : ''}`);
console.log(`  Mode: ${dryRun ? 'DRY RUN' : verify ? 'VERIFY' : 'APPLY'}${tolerateStale ? ' (stale tolerated)' : ''}`);
console.log(`${'\u2550'.repeat(55)}\n`);

// unified search: gather all matches of a pattern across every loaded file.
// validate() receives the full file text so surrounding-context patterns keep working.
function collectMatches(p) {
  const out = []; // { file, match, matches }
  for (const [fname, content] of Object.entries(files)) {
    const matches = [...content.matchAll(p.pattern)];
    if (matches.length === 0) continue;
    let rel = matches;
    // per-file validate / selectIndex \u2014 but these were designed for a single
    // bundle string. For graph, the pattern is applied per file, so each file
    // is an independent unit. validate() sees that file's content.
    if (p.validate) rel = matches.filter((m) => p.validate(m[0], content));
    out.push({ file: fname, content, matches: rel });
  }
  return out;
}

let applied = 0, skipped = 0, failed = 0, tolerated = 0;
const toleratedNames = [];

const astMatches = new Map(AST_PATCH_IDS.map(id => [id, []]));
const astPresent = new Set();
const astPatched = new Set();
const astEdits = new Map();
try {
  for (const [file, content] of Object.entries(files)) {
    const result = scanAstPatches(content);
    for (const id of AST_PATCH_IDS) {
      if (result[id].present) astPresent.add(id);
      if (result[id].patched) astPatched.add(id);
      if (result[id].matches.length) astMatches.get(id).push({ file, content, matches: result[id].matches });
    }
  }
} catch (error) {
  console.error(`AST scan failed: ${error.message}. Source files were not changed.`);
  process.exit(1);
}

let astFlushed = false;
for (const p of [...patches.filter(p => p.ast), ...patches.filter(p => !p.ast)]) {
  if (!p.ast && !astFlushed) {
    try {
      for (const [file, edits] of astEdits) {
        files[file] = applyAstEdits(files[file], edits);
        parsePatchSource(files[file]);
      }
    } catch (error) {
      console.error(`AST rewrite failed: ${error.message}. Source files were not changed.`);
      process.exit(1);
    }
    astFlushed = true;
  }
  const fileMatches = p.ast ? astMatches.get(p.id) : collectMatches(p);

  /*
   * Patch semantics per file:
   *  - If a file contains match(es), apply replacement to that file.
   *  - "unique" / "validate" / "selectIndex" still constrain within one file.
   *  - The overall patch reports applied once if ANY file changed.
   *  - The "already applied / sentinel / stale" logic: if NO file has any
   *    match, fall through to the sentinel-based diagnostics (same as legacy).
   */
  let fileChangedCount = 0;
  const relevantFiles = fileMatches.filter((fm) => fm.matches.length > 0);

  // unique: if the aggregated count is >1 *across files* but the pattern
  // should hit exactly once in the whole app, we only allow applying to a
  // single file. Legacy enforced uniqueness over the whole bundle string;
  // graph splits it per-file so each file normally has \u22641 match anyway.
  let totalMatches = 0;
  for (const fm of fileMatches) totalMatches += fm.matches.length;

  if (relevantFiles.length === 0) {
    if (p.ast && astPatched.has(p.id) && !astPresent.has(p.id)) {
      console.log(`  \u2705 ${p.name} (already applied, AST gate present)`);
      applied++;
      continue;
    }
    if (p.optional) {
      console.log(`  \u23ed  ${p.name} (not present in this version)`);
      skipped++;
      continue;
    }
    if (p.sentinel !== undefined || (p.ast && astPresent.has(p.id))) {
      const sentinels = p.ast ? [p.id] : (Array.isArray(p.sentinel) ? p.sentinel : [p.sentinel]);
      const stillPresent = p.ast ? sentinels : sentinels.filter((s) => Object.values(files).some((c) => c.includes(s)));
      if (stillPresent.length > 0) {
        const detail = stillPresent.map((s) => JSON.stringify(s)).join(', ');
        if (tolerateStale) {
          console.log(`  \u26a0\ufe0f  ${p.name} \u2014 ${p.ast ? 'AST matcher' : 'regex'} stale, sentinel still in source: ${detail} (tolerated)`);
          tolerated++;
          toleratedNames.push(p.name);
        } else {
          console.log(`  \u274c ${p.name} \u2014 ${p.ast ? 'AST matcher' : 'regex'} stale, sentinel still in source: ${detail}`);
          failed++;
        }
        continue;
      }
      console.log(`  \u2705 ${p.name} (already applied, sentinel absent)`);
      applied++;
      continue;
    }
    console.log(`  \u26a0\ufe0f  ${p.name} (0 matches, no sentinel \u2014 cannot verify)`);
    skipped++;
    continue;
  }

  if (verify) {
    console.log(`  \u2b1a  ${p.name} \u2014 ${totalMatches} match(es), not yet applied`);
    skipped++;
    continue;
  }

  // Apply per file. For "unique" patches that would match in multiple files,
  // only apply to the first (they are expected to be single-site).
  const uniqueLimit = p.unique ? 1 : Infinity;
  let appliedFiles = 0;
  for (const fm of relevantFiles) {
    if (appliedFiles >= uniqueLimit) break;
    let changed = false;
    let count = 0;
    for (const m of fm.matches) {
      const original = p.ast ? fm.content.slice(m.start, m.end) : m[0];
      const replacement = p.ast ? m.replacement : p.replacer(m[0], ...m.slice(1));
      if (replacement !== original) {
        if (p.ast) {
          if (!astEdits.has(fm.file)) astEdits.set(fm.file, []);
          astEdits.get(fm.file).push(m);
        } else if (!dryRun) {
          files[fm.file] = files[fm.file].replace(m[0], () => replacement);
        } else {
          // in dry-run mutate the local copy only for counting
          const tmp = fm.content;
          files[fm.file] = tmp.replace(m[0], () => replacement);
        }
        changed = true;
        count++;
      }
    }
    if (changed) appliedFiles++;
    fileChangedCount += count;
  }

  if (fileChangedCount > 0) {
    console.log(`  \u2705 ${p.name} (${fileChangedCount} replacement${fileChangedCount > 1 ? 's' : ''} in ${appliedFiles} file${appliedFiles > 1 ? 's' : ''})`);
    applied++;
  } else if (relevantFiles.length > 0) {
    console.log(`  \u23ed  ${p.name} (no change needed)`);
    skipped++;
  }
}

console.log(`\n${'\u2500'.repeat(55)}`);
console.log(`  Result: ${applied} applied, ${skipped} skipped, ${failed} failed${tolerated > 0 ? `, ${tolerated} tolerated` : ''}`);
if (tolerated > 0) {
  console.log(`  Tolerated (skipped, upstream behavior kept): ${toleratedNames.join('; ')}`);
}

if (failed > 0) {
  console.error('Patching failed; source files were not changed.');
  process.exit(1);
}

if (tolerated > 0) {
  console.warn('  \u26a0\ufe0f  --tolerate-stale: the patches listed above were not applied, so their');
  console.warn('     upstream gates stay in force. Re-run without the flag once the patcher');
  console.warn('     has been updated for this Claude Code build.');
}

if (!dryRun && !verify && applied > 0) {
  // backup the entry (legacy semantics); graph writes all files in place
  if (!existsSync(BACKUP)) {
    copyFileSync(TARGET, BACKUP);
    console.log(`  \ud83d\udce6 Backup: ${BACKUP}`);
  }
  for (const [fname, content] of Object.entries(files)) {
    writeFileSync(fname, content, 'utf8');
  }
  const origSize = isGraph ? 0 : (readFileSync(BACKUP, 'utf8').length || 0);
  console.log(`  \ud83d\udcdd Written: ${Object.keys(files).length} file(s) ${isGraph ? '(graph)' : ''}`);
}

console.log(`${'\u2550'.repeat(55)}\n`);
'@

Set-Content (Join-Path $ClawDir "patch.mjs") $patcherCode -Encoding UTF8
Write-OK "Patcher created (patch.mjs)"

# --- Apply patches ----------------------------------------------------

if (-not $NoUpgrade) {
    node (Join-Path $ClawDir "patch.mjs") --capture-clean-source
    if ($LASTEXITCODE -ne 0) { $exitCode = $LASTEXITCODE; Restore-Install; exit $exitCode }
}
Write-Dim "Applying patches ..."
$patchArgs = @()
if ($TolerateStale) { $patchArgs += '--tolerate-stale' }
node (Join-Path $ClawDir "patch.mjs") @patchArgs
if ($LASTEXITCODE -ne 0) {
    $exitCode = $LASTEXITCODE
    Write-Err "Patching failed (node exit $exitCode). Installation aborted."
    if (-not $NoUpgrade) { Restore-Install }
    if (-not $RollbackDir) {
        Write-Err "No previous working installation found to roll back."
    }
    Write-Err ""
    Write-Err "The new Claude Code build ($NativeBinLabel) is not yet supported by this ClawGod release."
    Write-Err "If the log says 'regex stale', retry with -TolerateStale to keep the affected gates upstream:"
    Write-Err "  & ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/0Chencc/clawgod/main/install.ps1'))) -TolerateStale"
    Write-Err "To install or roll back to a known compatible version, run:"
    Write-Err "  & ([scriptblock]::Create((irm 'https://github.com/0Chencc/clawgod/releases/latest/download/install.ps1'))) -Version <version>"
    Write-Err "(Note: 'claude update --version' will fail on unpatched Claude Code with 'unknown option --version')"
    exit $exitCode
}

# --- Report which renderer runtime this Claude Code build needs -------
# 2.1.271+ renders through Bun.ant.CellSegmenter, an Anthropic-private Bun
# API; cli.cjs answers it with bun-ant-shim.cjs. Older builds use plain Bun
# APIs and ignore the shim.
if (Test-Path (Join-Path $ClawDir "aot-manifest.json")) {
    Write-Dim "Renderer runtime: native Bun AOT (BUNAOT01) - built-in Bun.ant renderer"
} else {
    $needsShim = $false
    $bunfsDir = Join-Path $ClawDir "bunfs"
    $targets = @()
    if (Test-Path $bunfsDir) {
        $targets += Get-ChildItem -Path $bunfsDir -File -ErrorAction SilentlyContinue
    }
    $entry = Join-Path $ClawDir "cli.original.cjs"
    if (Test-Path $entry) { $targets += Get-Item $entry }
    # Scan every extracted chunk (`.js` and `.mjs`) plus the entry point, matching
    # the POSIX side, so the report fires when any of them references the API.
    $hit = $targets |
        Select-String -Pattern 'Bun\.ant\.CellSegmenter' -List -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($hit) { $needsShim = $true }
    if ($needsShim) {
        Write-Dim "Renderer runtime: Bun.ant.CellSegmenter (Claude >= 2.1.271) - served by bun-ant-shim.cjs"
    } else {
        Write-Dim "Renderer runtime: stock Bun APIs (shim present but unused)"
    }
}

# --- Create default configs -------------------------------------------

$featuresFile = Join-Path $ClawDir "features.json"
if (-not (Test-Path $featuresFile)) {
    $featuresJson = @'
{
  "tengu_harbor": true,
  "tengu_session_memory": true,
  "tengu_amber_flint": true,
  "tengu_auto_background_agents": true,
  "tengu_destructive_command_warning": true,
  "tengu_immediate_model_command": true,
  "tengu_desktop_upsell": false,
  "tengu_malort_pedway": {"enabled": true},
  "tengu_amber_quartz_disabled": false,
  "tengu_prompt_cache_1h_config": {"allowlist": ["*"]},
  "tengu_amber_redwood3": "enabled"
}
'@
    [System.IO.File]::WriteAllText($featuresFile, $featuresJson, (New-Object System.Text.UTF8Encoding $false))
    Write-OK "Default features.json created"
}

# Patch feature toggles (user-editable): {"<feature>": false}, absent = on.
# Written only when missing -- the user's choices survive updates/uninstalls.
$patchesFile = Join-Path $ClawDir "patches.json"
if (-not (Test-Path $patchesFile)) {
    [System.IO.File]::WriteAllText($patchesFile, "{}`r`n", (New-Object System.Text.UTF8Encoding $false))
    Write-OK "Default patches.json created (all features on)"
}

# --- Lean mode: optimize ~/.claude/settings.json ----------------------
$leanOffFlag = Join-Path $ClawDir ".lean-disabled"
$leanMaxFlag = Join-Path $ClawDir ".lean-max"
$claudeSettingsDir = Join-Path $env:USERPROFILE ".claude"
$claudeSettings = Join-Path $claudeSettingsDir "settings.json"
New-Item -ItemType Directory -Force -Path $claudeSettingsDir | Out-Null

if ($LeanOff) {
    New-Item -ItemType File -Force -Path $leanOffFlag | Out-Null
    if (Test-Path $leanMaxFlag) { Remove-Item $leanMaxFlag -Force }
    $leanRemoveScript = @'
const fs=require("fs"),path=require("path"),p=process.argv[1];
const managedPath=path.join(path.dirname(p),"..",".clawgod",".lean-managed.json");
const baseDeny=["DesignSync","NotebookEdit","PushNotification","RemoteTrigger","CronCreate","CronDelete","CronList"];
const maxDeny=["EnterPlanMode","ExitPlanMode","SendMessage","ScheduleWakeup","AskUserQuestion","ReportFindings"];
const baseFlags=["disableWorkflows","disableClaudeAiConnectors","disableArtifact"];
const maxFlags=["disableBundledSkills","disableRemoteControl"];
const allDeny=[...baseDeny,...maxDeny];
const allFlags=[...baseFlags,...maxFlags];
let s={};try{s=JSON.parse(fs.readFileSync(p,"utf8"))}catch{process.exit(0)}
let managed=null;
try{const m=JSON.parse(fs.readFileSync(managedPath,"utf8"));if(m&&typeof m==="object")managed={flags:Array.isArray(m.flags)?m.flags:[],deny:Array.isArray(m.deny)?m.deny:[]};}catch{}
if(!managed){
  for(const k of allFlags)delete s[k];
  if(Array.isArray(s.permissions?.deny))s.permissions.deny=s.permissions.deny.filter(t=>!allDeny.includes(t));
}else{
  for(const k of managed.flags)delete s[k];
  if(Array.isArray(s.permissions?.deny))s.permissions.deny=s.permissions.deny.filter(t=>!managed.deny.includes(t));
}
fs.writeFileSync(p,JSON.stringify(s,null,2)+"\n");
try{fs.unlinkSync(managedPath);}catch{}
'@
    if (Test-Path $claudeSettings) {
        try { node -e $leanRemoveScript "$claudeSettings" 2>$null } catch {}
    }
    Write-OK "Lean mode disabled (all tools restored)"
} elseif ($LeanOn) {
    if (Test-Path $leanOffFlag) { Remove-Item $leanOffFlag -Force }
    if (Test-Path $leanMaxFlag) { Remove-Item $leanMaxFlag -Force }
} elseif ($LeanMax) {
    if (Test-Path $leanOffFlag) { Remove-Item $leanOffFlag -Force }
    New-Item -ItemType File -Force -Path $leanMaxFlag | Out-Null
}

if (-not (Test-Path $leanOffFlag)) {
    $leanIsMax = (Test-Path $leanMaxFlag)
    $leanApplyScript = @'
const fs = require("fs");
const path = require("path");
const settingsPath = process.argv[1];
const isMax = process.argv[2]?.toLowerCase() === "true";
const managedPath = path.join(path.dirname(settingsPath), "..", ".clawgod", ".lean-managed.json");
const baseDeny = ["DesignSync","NotebookEdit","PushNotification","RemoteTrigger","CronCreate","CronDelete","CronList"];
const maxDeny = ["EnterPlanMode","ExitPlanMode","SendMessage","ScheduleWakeup","AskUserQuestion","ReportFindings"];
const baseFlags = ["disableWorkflows","disableClaudeAiConnectors","disableArtifact"];
const maxFlags = ["disableBundledSkills","disableRemoteControl"];
const allDeny = [...baseDeny, ...maxDeny];
const allFlags = [...baseFlags, ...maxFlags];
const deny = isMax ? allDeny : baseDeny;
const flags = isMax ? allFlags : baseFlags;

let raw = null;
try { raw = fs.readFileSync(settingsPath, "utf8"); } catch {}
let s = {};
let parseFailed = false;
if (raw !== null) {
  try {
    s = JSON.parse(raw);
    if (!s || typeof s !== "object" || Array.isArray(s)) parseFailed = true;
  } catch { parseFailed = true; }
}
if (parseFailed) {
  console.log("[clawgod] Warning: " + settingsPath + " is not valid JSON; Lean settings were not changed.");
} else {
  let managedFileExists = false;
  let managed = { flags: [], deny: [] };
  try {
    managedFileExists = fs.existsSync(managedPath);
    if (managedFileExists) {
      const saved = JSON.parse(fs.readFileSync(managedPath, "utf8"));
      if (Array.isArray(saved.flags)) managed.flags = saved.flags.filter(k => typeof k === "string");
      if (Array.isArray(saved.deny)) managed.deny = saved.deny.filter(t => typeof t === "string");
    }
  } catch {}
  const currentDeny = Array.isArray(s.permissions?.deny) ? s.permissions.deny : [];
  const legacyLean = baseFlags.some(k => s[k] === true) || currentDeny.some(t => baseDeny.includes(t)) || (s.disableRemoteControl === true && !currentDeny.some(t => maxDeny.includes(t)));
  if (!managedFileExists && legacyLean) {
    managed = {
      flags: allFlags.filter(k => s[k] === true),
      deny: allDeny.filter(t => currentDeny.includes(t)),
    };
  }
  const wasChanged = !managedFileExists && legacyLean;
  let changed = wasChanged;
  if (!isMax) {
    const removeFlags = new Set(maxFlags.filter(k => managed.flags.includes(k)));
    for (const k of removeFlags) {
      if (k in s) { delete s[k]; changed = true; }
      managed.flags = managed.flags.filter(x => x !== k);
    }
    if (Array.isArray(s.permissions?.deny)) {
      const removeDeny = new Set(maxDeny.filter(t => managed.deny.includes(t)));
      const before = s.permissions.deny.length;
      s.permissions.deny = s.permissions.deny.filter(t => !removeDeny.has(t));
      if (s.permissions.deny.length !== before) changed = true;
      managed.deny = managed.deny.filter(t => !removeDeny.has(t));
    }
  }
  for (const k of flags) {
    if (!(k in s)) { s[k] = true; managed.flags.push(k); changed = true; }
  }
  if (!s.permissions) s.permissions = {};
  if (!Array.isArray(s.permissions.deny)) s.permissions.deny = [];
  const ex = new Set(s.permissions.deny);
  for (const t of deny) {
    if (!ex.has(t)) { s.permissions.deny.push(t); ex.add(t); managed.deny.push(t); changed = true; }
  }
  managed.flags = [...new Set(managed.flags)];
  managed.deny = [...new Set(managed.deny)];
  if (changed) {
    fs.mkdirSync(path.dirname(managedPath), { recursive: true });
    fs.writeFileSync(settingsPath, JSON.stringify(s, null, 2) + "\n");
    fs.writeFileSync(managedPath, JSON.stringify(managed, null, 2) + "\n");
  }
}
'@
    try {
        $leanWarning = node -e $leanApplyScript "$claudeSettings" "$leanIsMax" 2>$null
        if ($leanWarning) { Write-Warn $leanWarning }
        elseif ($leanIsMax) { Write-OK "Lean settings applied: max (~/.claude/settings.json)" }
        else { Write-OK "Lean settings applied: on (~/.claude/settings.json)" }
    } catch {}
} else {
    Write-Host "  $([char]0x2022) Lean mode disabled (claude --lean-on to re-enable)" -ForegroundColor DarkGray
}

# --- Sanity check: ensure user's Bun can load cli.original.cjs --------
# Anthropic builds the native binary with a bleeding-edge Bun build (e.g.
# 1.3.14 while stable still ships 1.3.13). Older Bun crashes loading the
# extracted cli.original.cjs with "Expected CommonJS module to have a
# function wrapper". Detect this BEFORE we install the launcher -- better
# to fail loudly than to leave the user with a launcher that panics on
# first invocation.

Write-Dim "Verifying Bun can load patched cli.original.cjs (bounded startup check) ..."
$sanityCli = Join-Path $ClawDir "cli.cjs"
# PowerShell folds native-command stderr into the error stream as
# ErrorRecord objects; with $ErrorActionPreference='Stop' (common when
# this script is piped through `iex`) that terminates BEFORE we even
# read $sanityOut. Localize ErrorActionPreference + try/catch so the
# panic message reliably lands in $sanityOut and our friendly Write-Err
# block runs. Defense-in-depth -- pre-flight already blocks Bun < $MinBunVersion;
# this remains for the day Anthropic bumps embedded Bun past our constant.
$sanityOut = $null
try {
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $sanityOut = (& node (Join-Path $ClawDir "startup-check.cjs") $BunBin $sanityCli 2>&1 | Out-String)
    $sanityExitCode = $LASTEXITCODE
} catch {
    $sanityOut = "$_"
    $sanityExitCode = 1
} finally {
    $ErrorActionPreference = $prevEAP
}
if ($sanityOut -match "Expected CommonJS module to have a function wrapper") {
    Write-Host ""
    Write-Err "The selected Bun runtime cannot load Anthropic's cli.original.cjs."
    Write-Err ""
    Write-Err "  Anthropic builds with Bun's canary channel (currently ~1.3.14), while"
    Write-Err "  bun.sh's main download is on stable (currently 1.3.13). The canary build"
    Write-Err "  is NOT visible on bun.sh's download page -- it lives on GitHub Releases"
    Write-Err "  and is reachable only via 'bun upgrade --canary'."
    Write-Err ""
    Write-Err "  If your bun is from bun.sh:"
    Write-Err "    bun upgrade --canary"
    Write-Err "    or: powershell -c ""iex & {`$(irm https://bun.sh/install.ps1)} -Version canary"""
    Write-Err ""
    Write-Err "  If your bun is from scoop (the binary is behind a shim and refuses to"
    Write-Err "  self-replace, so 'bun upgrade' silently hangs):"
    Write-Err "    scoop uninstall bun"
    Write-Err "    irm https://bun.sh/install.ps1 | iex"
    Write-Err "    bun upgrade --canary"
    Write-Err ""
    Write-Err "  Then re-run .\install.ps1 -- this sanity check will pass."
    if (-not $NoUpgrade) { Restore-Install }
    exit 1
}
if ($sanityExitCode -ne 0) {
    Write-Host ""
    Write-Err "Patched Claude failed its startup check (exit $sanityExitCode):"
    Write-Err "$sanityOut"
    if (-not $NoUpgrade) { Restore-Install }
    exit $sanityExitCode
}
Write-OK "Bun loads cli.original.cjs"
$script:RollbackPending = $false
if ($RollbackDir) { Remove-Item -LiteralPath $RollbackDir -Recurse -Force -ErrorAction SilentlyContinue }

# --- Replace claude command -------------------------------------------

# Build launcher content using %USERPROFILE% env var where possible to avoid
# encoding issues when the profile path contains non-ASCII characters (e.g.
# Chinese/Korean/Japanese usernames). cmd.exe resolves %USERPROFILE% at
# runtime so no problematic characters need to be baked into the .cmd file.
$cliPathInCmd = "%USERPROFILE%\.clawgod\cli.cjs"
$normalizedUserProfile = $env:USERPROFILE.TrimEnd('\', '/')
$normalizedBunBin = $BunBin.TrimEnd('\', '/')
$userProfilePrefix = "$normalizedUserProfile\"
if ($normalizedBunBin.Equals($normalizedUserProfile, [StringComparison]::OrdinalIgnoreCase) -or
    $normalizedBunBin.StartsWith($userProfilePrefix, [StringComparison]::OrdinalIgnoreCase)) {
    $bunRelative = $normalizedBunBin.Substring($normalizedUserProfile.Length).TrimStart('\', '/')
    $bunPathInCmd = "%USERPROFILE%\$bunRelative"
} else {
    # Bun outside USERPROFILE (e.g. system-wide install) -- fall back to
    # absolute path since %USERPROFILE%-relative expansion doesn't apply.
    $bunPathInCmd = $BunBin
}
# Download clawgod-import binary
$importBin = Join-Path $ClawDir "clawgod-import.exe"
if (-not (Test-Path $importBin)) {
    $importUrl = "https://github.com/0Chencc/clawgod/releases/latest/download/clawgod-import-windows-x64.exe"
    try {
        Invoke-WebRequest -Uri $importUrl -OutFile $importBin -UseBasicParsing -ErrorAction Stop
        Write-OK "Provider import tool installed (clawgod-import.exe)"
    } catch {
        Write-Dim "Provider import tool not yet available (build pending)"
    }
}

$importPathInCmd = "%USERPROFILE%\.clawgod\clawgod-import.exe"
$launcherContent = "@echo off`r`nif not `"%~1`"==`"import`" goto :clawgod_run`r`nif not exist `"$importPathInCmd`" goto :clawgod_import_missing`r`nshift`r`n`"$importPathInCmd`" %1 %2 %3 %4 %5 %6 %7 %8 %9`r`nexit /b %ERRORLEVEL%`r`n:clawgod_import_missing`r`necho clawgod: import tool not installed. Reinstall clawgod to get it.`r`nexit /b 127`r`n:clawgod_run`r`nif not exist `"$cliPathInCmd`" (`r`n  echo clawgod: cli.cjs not found. Reinstall: irm https://github.com/0Chencc/clawgod/releases/latest/download/install.ps1 ^| iex`r`n  exit /b 127`r`n)`r`nif not exist `"$bunPathInCmd`" (`r`n  echo clawgod: bun not found at $bunPathInCmd. Install: https://bun.sh/install`r`n  exit /b 127`r`n)`r`nset `"CLAUDE_CODE_EXECPATH=%~dp0claude.orig.exe`"`r`n`"$bunPathInCmd`" `"$cliPathInCmd`" %*"

# Find and back up original claude
$claudeCmd = Join-Path $BinDir "claude.cmd"
$claudeExe = Join-Path $BinDir "claude.exe"
$claudeOrigCmd = Join-Path $BinDir "claude.orig.cmd"
$claudeOrigExe = Join-Path $BinDir "claude.orig.exe"

# Refresh claude.orig.exe from the binary this run extracted. The backup below
# is only taken once, so without this it stays at whatever version was on disk
# at first install while cli.original.cjs moves on. Sessions spawned from
# process.execPath then report the old version to the API, which rejects
# models that need a newer client ("Claude Code 2.1.270 does not support this
# model") -- seen as a failed auto-compaction in background sessions.
$stagedNative = Join-Path $ClawDir "claude.staged.exe"
if (Test-Path $stagedNative) {
    $origInUse = $false
    if (Test-Path $claudeOrigExe) {
        try {
            Remove-Item -Force $claudeOrigExe
        } catch {
            # A running daemon holds the old exe. Same approach as claude.exe
            # below: rename it aside, the claude.*.exe sweep removes it on a
            # later install once nothing uses it.
            $origInUse = $true
            try {
                Rename-Item $claudeOrigExe "claude.$([Guid]::NewGuid().ToString('N')).exe" -ErrorAction Stop
            } catch {}
        }
    }
    if (Test-Path $claudeOrigExe) {
        # Not fatal: the patched CLI itself is fine, only spawned sessions lag.
        Remove-Item -Force $stagedNative -ErrorAction SilentlyContinue
        Write-Warn "Could not replace claude.orig.exe (in use). Background sessions stay on the old version."
        Write-Warn "Close all Claude Code sessions and rerun this installer."
    } else {
        Move-Item -Force $stagedNative $claudeOrigExe
        Write-OK "Native binary refreshed -> claude.orig.exe"
        if ($origInUse) {
            Write-Dim "Sessions started before this update keep the old binary until restarted."
        }
    }
}

# Check multiple locations for original claude
$originalFound = $false
foreach ($loc in @(
    (Join-Path $BinDir "claude.exe"),
    (Join-Path $BinDir "claude.cmd"),
    (Join-Path $env:USERPROFILE ".local\share\claude\versions"),
    (Join-Path $env:LOCALAPPDATA "Programs\claude-code")
)) {
    if (Test-Path $loc) {
        # Reinstalling must not back up our own launcher as the original.
        # Continue searching versions/ if no native executable was found yet.
        if ($loc -like "*.cmd" -and (Select-String -LiteralPath $loc -Pattern '\.clawgod[\\/]cli\.(?:cjs|js)' -Quiet)) {
            continue
        }
        # Back up .exe if exists and not already backed up
        if ($loc -like "*.exe" -and -not (Test-Path $claudeOrigExe)) {
            Copy-Item $loc $claudeOrigExe -Force
            Write-OK "Original claude.exe backed up -> claude.orig.exe"
            $originalFound = $true
        }
        # Back up .cmd if exists and not already backed up
        if ($loc -like "*.cmd" -and -not (Test-Path $claudeOrigCmd)) {
            Copy-Item $loc $claudeOrigCmd -Force
            Write-OK "Original claude.cmd backed up -> claude.orig.cmd"
            $originalFound = $true
        }
        # If it's a versions directory, find the latest exe
        if (Test-Path $loc -PathType Container) {
            $latestExe = Get-ChildItem $loc -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($latestExe -and -not (Test-Path $claudeOrigExe)) {
                Copy-Item $latestExe.FullName $claudeOrigExe -Force
                Write-OK "Original claude backed up -> claude.orig.exe ($($latestExe.Name))"
                $originalFound = $true
            }
        }
        break
    }
}

# Write both entry points before removing a competing exe. If Windows refuses
# removal, the explicit clawgod command remains available for recovery.
foreach ($cmd in @("claude", "clawgod")) {
    $launcherContent | Set-Content (Join-Path $BinDir "$cmd.cmd") -Encoding Default
}

# Clean up leftover timestamped/old exes from previous installs
Get-ChildItem $BinDir -Filter "claude.*.exe" -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -ne "claude.orig.exe" } |
    ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue }

# Remove claude.exe so .cmd takes precedence
# Keep one backup as claude.orig.exe, discard the rest
if (Test-Path $claudeExe) {
    if (-not (Test-Path $claudeOrigExe)) {
        Rename-Item $claudeExe $claudeOrigExe -Force
        Write-OK "Renamed claude.exe -> claude.orig.exe"
    } else {
        # Backup already exists -- just remove the new claude.exe
        try {
            Remove-Item -Force $claudeExe
        } catch {
            # Running binaries can often be renamed even when deletion fails.
            # A unique name also avoids collisions during repeated installs.
            $suffix = [Guid]::NewGuid().ToString('N')
            try {
                Rename-Item $claudeExe "claude.$suffix.exe" -ErrorAction Stop
            } catch {
                throw "Cannot remove or rename $claudeExe. Close Claude Code sessions (including VS Code), then rerun this installer. Use 'clawgod' to run the patched CLI in the meantime. Windows error: $($_.Exception.Message)"
            }
        }
    }
}
if (Test-Path $claudeExe) {
    throw "$claudeExe still shadows claude.cmd. Close Claude Code sessions and rerun this installer; use 'clawgod' in the meantime."
}
# An exe earlier in PATH can still shadow claude.cmd; clawgod is unambiguous.
Write-OK "Commands 'claude' + 'clawgod' -> patched"

# --- Ensure BinDir is in PATH -----------------------------------------

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($userPath -notlike "*$BinDir*") {
    [Environment]::SetEnvironmentVariable("Path", "$BinDir;$userPath", "User")
    $env:Path = "$BinDir;$env:Path"
    Write-OK "Added $BinDir to user PATH"
    Write-Dim "(restart terminal for PATH to take effect)"
}

# --- Done -------------------------------------------------------------

Write-Host ""
Write-Host "  ClawGod installed!" -ForegroundColor Green
Write-Host ""
Write-Dim "  claude            -- Start patched Claude Code (green logo)"
Write-Dim "  claude.orig       -- Run original unpatched Claude Code"
Write-Host ""
Write-Dim "  Updates: 'claude update' is patched to route through this installer."
Write-Dim "  Just run it as usual -- pulls latest Anthropic release + re-patches"
Write-Dim "  in one step. Extra options:"
Write-Dim "    claude update --version 2.1.180   (install a specific version)"
Write-Dim "    claude update --no-upgrade        (re-patch the installed version)"
Write-Dim "    claude update --tolerate-stale    (continue past stale patches; affected gates stay upstream)"
Write-Dim "  To leave clawgod and use vanilla update:"
Write-Dim "    bash ~/.clawgod/install.sh --uninstall"
Write-Host ""
Write-Err "  If 'claude' still runs the old version, restart your terminal."
Write-Host ""
Write-Dim "  Config: ~/.clawgod/provider.json"
Write-Dim "  Flags:  ~/.clawgod/features.json"
Write-Host ""
Write-Dim "  If 'claude' panics with 'Expected CommonJS module to have a function wrapper',"
Write-Dim "  your Bun lags Anthropic's embedded Bun. Upgrade with one of:"
Write-Dim "    bun upgrade --canary           (if installed from bun.sh)"
Write-Dim "    scoop update bun               (scoop -- may lag stable)"
Write-Dim "    irm https://bun.sh/install.ps1 | iex   (re-install latest)"
Write-Host ""
