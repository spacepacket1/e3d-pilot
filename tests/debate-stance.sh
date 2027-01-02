#!/usr/bin/env bash
# Who sides with the verdict (lib/debate/stance.mjs, docs/debate-stance.md). Pure function, no model calls, no network.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
node --input-type=module - "$ROOT" <<'EOF2'
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import { join } from 'node:path';
const root = process.argv[2];
const { deriveStance, normalizeStance } = await import(pathToFileURL(join(root, 'lib/debate/stance.mjs')).href);
const { parseVerdict } = await import(pathToFileURL(join(root, 'lib/mcp/verdict.js')).href);
const ok = (m) => console.log(`ok - ${m}`);

const four = [
  { provider: 'anthropic-api', model: 'claude-sonnet-4-5' }, { provider: 'openai-api', model: 'gpt-5' },
  { provider: 'gemini-api', model: 'gemini-2.5-pro' }, { provider: 'or-glm', model: 'z-ai/glm-4.6' },
];
const run = (reply, extra = {}) => { const v = parseVerdict(reply); return deriveStance({ consensus: v.consensus, dissent: v.dissent, seats: four, ...extra }); };
const head = 'FINAL ANSWER: Pause the launch.\nCONSENSUS: majority\n';

// real-shaped synthesizer replies (v2 one-line DISSENT, friendly names)
let s = run(`${head}DISSENT: GLM would ship a small test now because the delay costs more.\n\n## Each model\n- anthropic-api | Pause\nEND`);
assert.deepEqual(s, { version: 1, with: ['anthropic-api', 'openai-api', 'gemini-api'], differs: ['or-glm'], basis: 'dissent' }); ok('one friendly name: GLM differs, three are with');
s = run(`${head}DISSENT: Gemini and GLM would keep a small test.`);
assert.deepEqual(s.differs, ['gemini-api', 'or-glm']); assert.deepEqual(s.with, ['anthropic-api', 'openai-api']); ok('two names joined by "and"');
s = run(`${head}DISSENT: Claude, GPT & GLM would test.`);
assert.deepEqual(s.differs, ['anthropic-api', 'openai-api', 'or-glm']); assert.deepEqual(s.with, ['gemini-api']); ok('comma list and ampersand');
s = run(`${head}DISSENT: Claude would wait a week; GLM would test now.`);
assert.deepEqual(s.differs, ['anthropic-api', 'or-glm']); ok('two ";" entries');
s = run(`${head}DISSENT: anthropic-api: wait a week | "pause first" \n- or-glm: test now | "ship a small test."`);
assert.deepEqual(s.differs, ['anthropic-api', 'or-glm']); ok('provider ids, bullets and quotes after "|"');
s = run(`${head}DISSENT: **GPT**'s plan is to ship now.`);
assert.deepEqual(s.differs, ['openai-api']); ok('bold name with a possessive');

// messy cases: never invent
assert.equal(run(`${head}DISSENT: Grok would test; OpenAI would wait.`), null); ok('an entry that starts with a name no seat answers to: no tally');
assert.equal(run(`${head}DISSENT: The cost of delay worries some models.`), null); ok('dissent with no leading name: no tally');
assert.equal(run(`${head}DISSENT: GLM would test, and Claude would pause.`), null); ok('a second model named in the body of the same entry: no tally');
assert.equal(run(`${head}DISSENT: Gemini disagrees, unlike GPT.`), null); ok('another seat mentioned in the body: no tally');
s = run(`${head}DISSENT: GLM would test | "I agree with Claude that the risk is real."`);
assert.deepEqual(s.differs, ['or-glm']); ok('a name only inside the verbatim quote is not a dissenter');
assert.equal(run(`${head}DISSENT: GLM would test because the delay costs more and the team is`), null); ok('cut-off dissent ([cut off]): no tally');
assert.equal(run(`${head}DISSENT: Claude, GPT, Gemini and GLM would all test.`), null); ok('every seat named as differing: no tally');
assert.equal(run('FINAL ANSWER: Pause.\nCONSENSUS: majority\n'), null); ok('no DISSENT line (cut reply): no tally');
assert.equal(run('FINAL ANSWER: Pause.\nCONSENSUS: majority\nDISSENT: none'), null); ok('majority with no dissent is contradictory: no tally');
assert.equal(run('FINAL ANSWER: Pause.\nCONSENSUS: full\nDISSENT: GLM would test.'), null); ok('full consensus with a dissent is contradictory: no tally');
assert.equal(run('FINAL ANSWER: Pause.\nCONSENSUS: unknown\nDISSENT: GLM would test.'), null); ok('unknown consensus: no tally');
// a v3 dissent swallows the lines after it; only the dissent entries count
s = run(`${head}DISSENT: Gemini: ship now | "ship"\nPOSITIONS: Claude: pause | "wait"\nGPT: pause | "wait"`);
assert.deepEqual(s.differs, ['gemini-api']); ok('v3: POSITIONS lines after the dissent are not read as dissent');

// unanimous
s = run('FINAL ANSWER: Pause.\nCONSENSUS: full\nDISSENT: none');
assert.deepEqual(s, { version: 1, with: four.map((x) => x.provider), differs: [], basis: 'unanimous' }); ok('full consensus and no dissent: everyone is with');

// seats
assert.equal(run(`${head}DISSENT: GLM would test.`, { seatsLost: true }), null); ok('a seat failed in the run: no tally');
assert.equal(run(`${head}DISSENT: GLM would test.`, { seats: four.slice(0, 3) }), null); ok('GLM did not answer the last round, so "GLM differs" names no seat: no tally');
assert.equal(run(`${head}DISSENT: Claude would test.`, { seats: four.slice(0, 3), rounds: { providers: four.map((x) => x.provider), rounds: [] } }), null); ok('a seat that spoke earlier is missing from the last round: no tally');
assert.equal(run(`${head}DISSENT: Claude would test.`, { seats: four.slice(0, 1) }), null); ok('one seat: no tally');
assert.equal(run(`${head}DISSENT: Claude would test.`, { seats: [...four.slice(0, 2), four[1]] }), null); ok('duplicate seat: no tally');
const twoGemini = [...four, { provider: 'gemini', model: 'gemini-2.5-flash' }];
assert.equal(run(`${head}DISSENT: Gemini would test.`, { seats: twoGemini }), null); ok('two seats answer to "Gemini": no tally');
s = run(`${head}DISSENT: GLM would test.`, { seats: twoGemini });
assert.deepEqual(s.differs, ['or-glm']); ok('an unrelated name still works beside an ambiguous alias');

// status cross-check: a model that approved the common outcome cannot be the one that differs
const rounds = (st) => ({ version: 1, roundsRan: 2, providers: four.map((x) => x.provider), rounds: four.map((x) => ({ round: 2, provider: x.provider, position: 'p', source: 'position_line', status: x.provider === 'or-glm' ? st : 'approved' })) });
assert.deepEqual(run(`${head}DISSENT: GLM would test.`, { rounds: rounds('revise') }).differs, ['or-glm']); ok('dissenter also said "revise": consistent');
assert.equal(run(`${head}DISSENT: GLM would test.`, { rounds: rounds('approved') }), null); ok('dissenter said "approved": contradiction, no tally');

// normalizeStance: rebuilt from scratch
assert.deepEqual(normalizeStance({ version: 1, with: ['a1', 'b1'], differs: ['c1'], basis: 'dissent', extra: 1 }), { version: 1, with: ['a1', 'b1'], differs: ['c1'], basis: 'dissent' }); ok('normalize drops unknown keys');
for (const bad of [null, [], { with: [], differs: ['a1'] }, { with: ['a1'], differs: ['a1'] }, { with: ['A b'], differs: ['c1'] }, { with: ['a1'], differs: [] }]) assert.equal(normalizeStance(bad), null);
ok('normalize refuses malformed, overlapping or single-seat copies');
console.log('stance: all ok');
EOF2
