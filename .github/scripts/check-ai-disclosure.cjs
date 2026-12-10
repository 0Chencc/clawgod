'use strict';

const YES_VALUES = new Set(['yes', 'y', 'true', '是']);
const NO_VALUES = new Set(['no', 'n', 'false', '否']);

const PLACEHOLDER_VALUES = new Set([
  'n/a',
  'na',
  'none',
  'null',
  'nil',
  'tbd',
  'todo',
  'unknown',
  'unspecified',
  'unavailable',
  'yes',
  'no',
  'true',
  'false',
  'model',
  'models',
  'various',
  'multiple',
  'other',
  'default',
  'auto',
  'latest',
  'same',
  'see above',
  'not sure',
  'unsure',
  'forgot',
  '无',
  '未知',
  '暂无',
  '不清楚',
  '忘了',
  '待定',
]);

// Tool, client, or vendor names alone do not identify a concrete model.
const NON_MODEL_NAMES = new Set([
  'ai',
  'llm',
  'agent',
  'assistant',
  'coding assistant',
  'aider',
  'antigravity',
  'amp',
  'chatgpt',
  'claude code',
  'cline',
  'codex',
  'codex cli',
  'copilot',
  'cursor',
  'devin',
  'gemini cli',
  'github copilot',
  'kiro',
  'opencode',
  'roo',
  'roo code',
  'trae',
  'windsurf',
  'openai',
  'anthropic',
  'google',
  'meta',
  'xai',
]);

const USED_FIELD_RE = /^ai\s+assistance(?:\s+used)?\s*[:：]\s*(.*)$/i;
const MODEL_FIELD_RE = /^model(?:\(s\)|s)?(?:\s+and\s+version(?:\(s\)|s)?)?\s*[:：]\s*(.*)$/i;

function stripNonContent(body) {
  return String(body || '')
    .replace(/<!--[\s\S]*?-->/g, '')
    .replace(/^(`{3,}|~{3,})[^\n]*\n[\s\S]*?^\1[ \t]*$/gm, '');
}

function cleanLine(line) {
  return line
    .trim()
    .replace(/^[-*+]\s+/, '')
    .replace(/[*_`]/g, '')
    .trim();
}

function normalizeToken(value) {
  return value.trim().toLowerCase().replace(/\s+/g, ' ');
}

function isOnlyNonModelNames(value) {
  const parts = value
    .split(/[,;/+&|]|\band\b/i)
    .map((part) => normalizeToken(part.replace(/[()[\]]/g, '')))
    .filter(Boolean);
  return parts.length > 0 && parts.every((part) => NON_MODEL_NAMES.has(part) || PLACEHOLDER_VALUES.has(part));
}

function isMissingModelValue(value) {
  const trimmed = value.trim();
  if (!trimmed) return true;
  if (/^[-—–_.?/\\]+$/.test(trimmed)) return true;
  const compact = trimmed.replace(/[^a-z0-9\u4e00-\u9fff]/gi, '');
  if (compact.length < 2 || !/[a-z\u4e00-\u9fff]/i.test(compact)) return true;
  return PLACEHOLDER_VALUES.has(normalizeToken(trimmed));
}

function validateAiDisclosure(body) {
  const text = stripNonContent(body);
  const usedMatches = [];
  const modelMatches = [];

  const lines = text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const line = cleanLine(lines[i]);
    if (!line) continue;

    const usedMatch = line.match(USED_FIELD_RE);
    if (usedMatch) {
      usedMatches.push(usedMatch[1].trim());
      continue;
    }

    const modelMatch = line.match(MODEL_FIELD_RE);
    if (modelMatch) {
      let value = modelMatch[1].trim();
      if (!value) {
        const items = [];
        while (i + 1 < lines.length && /^\s+[-*+]\s+/.test(lines[i + 1])) {
          const item = cleanLine(lines[++i]);
          if (item) items.push(item);
        }
        value = items.join('; ');
      }
      modelMatches.push(value);
    }
  }

  if (usedMatches.length === 0) {
    return {
      ok: false,
      reason: 'Missing "AI assistance used: Yes / No" disclosure in the PR description.',
    };
  }

  if (usedMatches.length > 1) {
    return {
      ok: false,
      reason: 'Multiple "AI assistance used" entries found; keep exactly one clear answer.',
    };
  }

  const usedRaw = normalizeToken(usedMatches[0]);
  if (NO_VALUES.has(usedRaw)) {
    return { ok: true, used: 'No', models: modelMatches[0] || 'N/A' };
  }

  if (!YES_VALUES.has(usedRaw)) {
    return {
      ok: false,
      reason: `Invalid "AI assistance used" value "${usedMatches[0]}". Keep only "Yes" or "No".`,
    };
  }

  if (modelMatches.length === 0) {
    return {
      ok: false,
      reason: 'AI assistance is "Yes", but the "Model(s) and version(s):" field is missing.',
    };
  }

  const models = modelMatches.join('; ').trim();
  if (isMissingModelValue(models)) {
    return {
      ok: false,
      reason: 'AI assistance is "Yes", but "Model(s) and version(s)" is empty or a placeholder.',
    };
  }

  if (isOnlyNonModelNames(models)) {
    return {
      ok: false,
      reason: `Tool or vendor name "${models}" cannot replace the model name. List the actual model name(s) and version(s).`,
    };
  }

  return { ok: true, used: 'Yes', models };
}

const TEMPLATE_HINT = [
  'Please complete the AI assistance disclosure in your PR description (see CONTRIBUTING.md):',
  '',
  '## AI assistance disclosure (required)',
  '',
  '- AI assistance used: Yes',
  '- Model(s) and version(s): <model name and version>',
  '',
  'If no AI assistance was used, set `AI assistance used: No` and `Model(s) and version(s): N/A`.',
].join('\n');

module.exports = async function checkAiDisclosure({ context, core }) {
  const pr = context.payload.pull_request;
  if (!pr) {
    core.setFailed('No pull_request payload found in event context.');
    return { ok: false };
  }

  const result = validateAiDisclosure(pr.body);
  if (result.ok) {
    core.info(`AI disclosure verified: used=${result.used}, models=${result.models}`);
    await core.summary
      .addHeading('AI assistance disclosure')
      .addRaw(`Verified on PR #${pr.number}.\n\n- **AI assistance used**: ${result.used}\n- **Model(s) and version(s)**: ${result.models}\n`)
      .write();
    return result;
  }

  core.error(`${result.reason}\n\n${TEMPLATE_HINT}`);
  await core.summary
    .addHeading('AI assistance disclosure check failed')
    .addRaw(`${result.reason}\n\n\`\`\`markdown\n## AI assistance disclosure (required)\n\n- AI assistance used: Yes\n- Model(s) and version(s): <model name and version>\n\`\`\`\n`)
    .write();
  core.setFailed(result.reason);
  return result;
};

module.exports.validateAiDisclosure = validateAiDisclosure;
