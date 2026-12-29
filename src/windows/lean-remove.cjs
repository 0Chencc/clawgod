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
