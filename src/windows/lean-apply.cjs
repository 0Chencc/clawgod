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
