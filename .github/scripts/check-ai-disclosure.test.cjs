'use strict';

const assert = require('node:assert/strict');
const checkAiDisclosure = require('./check-ai-disclosure.cjs');
const { validateAiDisclosure } = checkAiDisclosure;

// Standard template with Yes + model name (matches PR #246 style)
{
  const result = validateAiDisclosure(`
## Summary
Fix launcher quoting.

## AI assistance disclosure (required)
<!-- Keep one answer. -->
- AI assistance used: Yes
- Model(s) and version(s): GPT-6.1-sol; an earlier assistant contributed prior local work, exact version unavailable.
`);
  assert.equal(result.ok, true);
  assert.equal(result.used, 'Yes');
  assert.match(result.models, /GPT-6\.1-sol/);
}

// Alternate markdown emphasis style (matches PR #230 style)
{
  const result = validateAiDisclosure(`
### AI Assistance Disclosure
- **AI Assistance**: Yes
- **Model**: Gemini 4 Argon
`);
  assert.equal(result.ok, true);
  assert.equal(result.used, 'Yes');
  assert.equal(result.models, 'Gemini 4 Argon');
}

// Tool name accompanied by concrete model name is allowed
{
  const result = validateAiDisclosure(`
- AI assistance used: Yes
- Model(s) and version(s): Claude Code (Claude Opus 4.6)
`);
  assert.equal(result.ok, true);
}

// Indented multi-line model list is allowed
{
  const result = validateAiDisclosure(`
- AI assistance used: Yes
- Model(s) and version(s):
  - Claude Opus 4.6
  - GPT-5.4
`);
  assert.equal(result.ok, true);
  assert.equal(result.models, 'Claude Opus 4.6; GPT-5.4');
}

// Explicit No passes with N/A or omitted model field
{
  const withNa = validateAiDisclosure(`
- AI assistance used: No
- Model(s) and version(s): N/A
`);
  assert.equal(withNa.ok, true);
  assert.equal(withNa.used, 'No');

  const withoutModel = validateAiDisclosure(`
- AI assistance used: No
- Model(s) and version(s): <!-- Required if Yes; write N/A if No. -->
`);
  assert.equal(withoutModel.ok, true);
}

// Missing section altogether (matches PR #245 / #243 / #234)
{
  const result = validateAiDisclosure('## 背景\n重构 AST 补丁引擎。');
  assert.equal(result.ok, false);
  assert.match(result.reason, /Missing/);
}

// Unedited PR template fails
{
  const result = validateAiDisclosure(`
## AI assistance disclosure (required)
- AI assistance used: Yes / No
- Model(s) and version(s): <!-- Required if Yes; write N/A if No. -->
`);
  assert.equal(result.ok, false);
  assert.match(result.reason, /Invalid/);
}

// Yes with empty/comment-only/placeholder/trivial model fails
for (const badModel of [
  '<!-- Required if Yes; write N/A if No. -->',
  'N/A',
  'none',
  'unknown',
  'TBD',
  '---',
  'various',
  'auto',
  'x',
  '123',
]) {
  const result = validateAiDisclosure(`
- AI assistance used: Yes
- Model(s) and version(s): ${badModel}
`);
  assert.equal(result.ok, false, `expected failure for model "${badModel}"`);
}

// Yes with tool or vendor name only fails
for (const toolOnly of ['Cursor', 'Claude Code', 'Codex', 'GitHub Copilot', 'Cursor + Claude Code', 'OpenAI', 'Anthropic']) {
  const result = validateAiDisclosure(`
- AI assistance used: Yes
- Model(s) and version(s): ${toolOnly}
`);
  assert.equal(result.ok, false, `expected failure for tool/vendor-only "${toolOnly}"`);
  assert.match(result.reason, /Tool or vendor name/);
}

// Disclosure inside fenced code blocks is ignored
{
  const result = validateAiDisclosure(`
\`\`\`markdown
- AI assistance used: Yes
- Model(s) and version(s): GPT-5
\`\`\`
`);
  assert.equal(result.ok, false);
}

// Duplicate answers fail
{
  const result = validateAiDisclosure(`
- AI assistance used: Yes
- AI assistance used: No
- Model(s) and version(s): Claude Sonnet 4.6
`);
  assert.equal(result.ok, false);
  assert.match(result.reason, /Multiple/);
}

// Runner integration: pass and fail paths
(async () => {
  const makeCore = () => {
    const logs = { info: [], error: [], failed: [] };
    const summary = { addHeading() { return this; }, addRaw() { return this; }, async write() {} };
    return {
      logs,
      core: {
        info: (m) => logs.info.push(m),
        error: (m) => logs.error.push(m),
        setFailed: (m) => logs.failed.push(m),
        summary,
      },
    };
  };

  const pass = makeCore();
  await checkAiDisclosure({
    context: { payload: { pull_request: { number: 246, body: '- AI assistance used: Yes\n- Model(s) and version(s): GPT-6.1-sol' } } },
    core: pass.core,
  });
  assert.equal(pass.logs.failed.length, 0);
  assert.equal(pass.logs.info.length, 1);

  const fail = makeCore();
  await checkAiDisclosure({
    context: { payload: { pull_request: { number: 245, body: 'No disclosure here' } } },
    core: fail.core,
  });
  assert.equal(fail.logs.failed.length, 1);
  assert.equal(fail.logs.error.length, 1);

  console.log('AI disclosure check: template, variants, placeholders, tool-only, code-fences and runner passed');
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
