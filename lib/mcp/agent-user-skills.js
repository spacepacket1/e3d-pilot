// Naming the person's OWN saved Pilot skills in the paid hosted tools (cloud docs/skills-mcp-spec.md, phases M3 and M4). Zero dependencies.
//
//   userSkillsHostedFrom(env, { hostedOn, chatOn })   E3D_MCP_SKILLS_CHAT_HOSTED: unset, empty or 0 off, 1 on (needs E3D_MCP_SKILLS_HOSTED=1 and E3D_MCP_CHAT_TOOL=1)
//   parseSkillRef(v)                                  { skill, version? }: a skill's id or name, and optionally an exact version
//   chatSkillEcho(asked, echoed)                      billing's statement of the skill it priced, checked against what was asked
//
// Nothing here prices, pins or reads a skill: billing resolves the reference for the connection's own account, checks its own flags, the allowlist and the skills:read
// scope on every call, and refuses a held, deprecated, missing or foreign skill before anything is held. The argument is listed, and accepted, ONLY on a connection that may
// use e3d_list_skills and e3d_get_skill; anywhere else the tool schemas are byte-identical to a server without the switch and the argument is an unknown argument.
// A skill's text never passes through the chat tools, and no log line or error here carries a skill's name or text.

const NAME_RE = /^[a-z0-9]+(-[a-z0-9]+)*$/;
const SKILL_ID_RE = /^skill\.[a-z0-9_]{2,40}\.[a-z0-9]+(?:-[a-z0-9]+)*$/;
const SEMVER_RE = /^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$/;
const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

export function userSkillsHostedFrom(env = process.env, { hostedOn = false, chatOn = false } = {}) {
  const raw = env.E3D_MCP_SKILLS_CHAT_HOSTED;
  if (raw === undefined || raw === '' || raw === '0') return { ok: true, errors: [], chat: false };
  if (raw !== '1') return { ok: false, errors: ['E3D_MCP_SKILLS_CHAT_HOSTED must be unset, 0 or 1'], chat: false };
  if (!hostedOn || !chatOn) return { ok: false, errors: ['E3D_MCP_SKILLS_CHAT_HOSTED=1 needs E3D_MCP_SKILLS_HOSTED=1 and E3D_MCP_CHAT_TOOL=1'], chat: false };
  return { ok: true, errors: [], chat: true };
}

const REF_PROPS = {
  skill: { type: 'string', minLength: 1, maxLength: 128, description: 'The skill\'s name or id, from e3d_list_skills.' },
  version: { type: 'string', pattern: SEMVER_RE.source, description: 'Optional exact version, for example 1.2.0. Omit for the latest version in use.' },
};
export const USER_SKILL_ARG = {
  type: 'object', properties: REF_PROPS, required: ['skill'], additionalProperties: false,
  description: 'Optional: ONE of your user\'s own saved Pilot skills for this message, and only when your user asked for it. The model that answers follows it. It adds cost; the quote shows it. Send the SAME value on e3d_chat_quote and e3d_chat. Not together with `skills`.',
};
export const CHAT_USER_SKILL_INSTRUCTION = 'To have the model Pilot asks follow one of your user\'s own skills, pass `user_skill` ({ skill: its name }) on both e3d_chat_quote and e3d_chat, only when your user asked for that skill. It is priced in the quote.';

// { skill, version? } when `v` is a valid reference, else null. Unknown fields are refused.
export function parseSkillRef(v, extra = []) {
  if (!isObj(v) || Object.keys(v).some((k) => k !== 'skill' && k !== 'version' && !extra.includes(k))) return null;
  if (typeof v.skill !== 'string' || !(SKILL_ID_RE.test(v.skill) || (v.skill.length <= 40 && NAME_RE.test(v.skill)))) return null;
  if (v.version !== undefined && (typeof v.version !== 'string' || !SEMVER_RE.test(v.version))) return null;
  return { skill: v.skill, ...(v.version !== undefined ? { version: v.version } : {}) };
}

// Whether billing's { id, name, version } is the skill that was asked for (by id or name, and the version when one was named).
export const refMatches = (asked, e) => isObj(e) && typeof e.id === 'string' && SKILL_ID_RE.test(e.id) && e.name === e.id.split('.').pop() && typeof e.version === 'string' && SEMVER_RE.test(e.version)
  && (asked.skill === e.id || asked.skill === e.name) && (asked.version === undefined || asked.version === e.version);

// { name, version, credits_without } of the quote, or null when billing did not say it priced exactly this skill (then the quote is not passed on).
export function chatSkillEcho(asked, e) {
  if (!refMatches(asked, e) || !Number.isSafeInteger(e.credits_without) || e.credits_without < 0) return null;
  return { name: e.name, version: e.version, credits_without: e.credits_without };
}
