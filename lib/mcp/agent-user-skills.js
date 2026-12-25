// Naming the person's OWN saved Pilot skills in the paid hosted tools (cloud docs/skills-mcp-spec.md, phases M3 and M4). Zero dependencies.
//
//   userSkillsHostedFrom(env, { hostedOn, chatOn })   E3D_MCP_SKILLS_CHAT_HOSTED: unset, empty or 0 off, 1 on (needs E3D_MCP_SKILLS_HOSTED=1 and E3D_MCP_CHAT_TOOL=1)
//                                                     E3D_MCP_SKILLS_DEBATE_HOSTED: the same values, for e3d_quote and e3d_debate (needs E3D_MCP_SKILLS_HOSTED=1 and the seats of E3D_MCP_SKILLS_RUN=1)
//   parseSkillRef(v)                                  { skill, version? }: a skill's id or name, and optionally an exact version
//   checkUserSkills(v, providers)                     the debate argument: 1 to 4 of { skill, version?, provider }, each for the seat of one provider of the panel
//   chatSkillEcho(asked, echoed)                      billing's statement of the skill it priced, checked against what was asked
//
//   seatSkillsEcho, seatSkillsRun                     the same for a debate's quote, and for begin's answer, which also carries the pinned definitions the run needs
//
// Nothing here prices, pins or reads a skill: billing resolves the reference for the connection's own account, checks its own flags, the allowlist and the skills:read
// scope on every call, and refuses a held, deprecated, missing or foreign skill before anything is held. The argument is listed, and accepted, ONLY on a connection that may
// use e3d_list_skills and e3d_get_skill; anywhere else the tool schemas are byte-identical to a server without the switch and the argument is an unknown argument.
// A skill's text never passes through the chat tools; a debate's definitions come with begin's answer, go to the run as a web run's do (skillsPlan in bin/e3d-mcp) and never
// into a result. No log line or error here carries a skill's name or text.

const NAME_RE = /^[a-z0-9]+(-[a-z0-9]+)*$/;
const SKILL_ID_RE = /^skill\.[a-z0-9_]{2,40}\.[a-z0-9]+(?:-[a-z0-9]+)*$/;
const SEMVER_RE = /^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$/;
const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

export function userSkillsHostedFrom(env = process.env, { hostedOn = false, chatOn = false, seatsOn = false } = {}) {
  const errors = [];
  const bit = (name, met, needs) => {
    const raw = env[name];
    if (raw === undefined || raw === '' || raw === '0') return false;
    if (raw !== '1') { errors.push(`${name} must be unset, 0 or 1`); return false; }
    if (!met) errors.push(`${name}=1 needs ${needs}`);
    return met;
  };
  const chat = bit('E3D_MCP_SKILLS_CHAT_HOSTED', hostedOn && chatOn, 'E3D_MCP_SKILLS_HOSTED=1 and E3D_MCP_CHAT_TOOL=1');
  const debate = bit('E3D_MCP_SKILLS_DEBATE_HOSTED', hostedOn && seatsOn, 'E3D_MCP_SKILLS_HOSTED=1 and hosted skill seats (E3D_MCP_SKILLS_RUN=1, E3D_SKILLS_V1=1, E3D_SKILLS_HOSTED=1, E3D_SKILLS_SEATS=1)');
  return errors.length ? { ok: false, errors, chat: false, debate: false } : { ok: true, errors, chat, debate };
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

// ---- debates (M4): seats only, one skill per provider ----
const PROVIDER_RE = /^[a-z0-9][a-z0-9_-]{0,63}$/;
const MAX_SEATS = 4;
const SKILL_BYTES_MAX = 32768; // SKILLS_LIMITS in run-server.js
export const USER_SKILLS_ARG = {
  type: 'array', minItems: 1, maxItems: MAX_SEATS,
  items: { type: 'object', properties: { ...REF_PROPS, provider: { type: 'string', description: 'The model provider of this debate\'s panel that follows the skill, from e3d_list_providers.' } }, required: ['skill', 'provider'], additionalProperties: false },
  description: 'Optional: your user\'s own saved Pilot skills, each followed by ONE provider of the panel; only when your user asked for it. One skill per provider and one provider per skill. It adds cost; the quote shows it. Send the SAME value on e3d_quote and e3d_debate (which then needs the quote_id and an idempotency_key). Not together with `experts`, not for e3d_investigate.',
};
export const USER_SKILLS_OUT = { type: 'array', description: 'Your user\'s own skills in this debate: name, version and the provider that followed it.', items: { type: 'object', properties: { name: { type: 'string' }, version: { type: 'string' }, provider: { type: 'string' } }, required: ['name', 'version', 'provider'] } };
export const DEBATE_USER_SKILLS_INSTRUCTION = 'To have a debate use your user\'s own skills, pass `user_skills` ([{ skill: its name, provider: a provider of the panel }]) on both e3d_quote and e3d_debate, only when your user asked for them. They are priced in the quote.';

// { ok, list } or { ok: false, reason }: type | target_not_in_panel | duplicate_target | duplicate_seat_skill (billing's own reasons, answered before it is asked anything).
export function checkUserSkills(v, providers) {
  const no = (reason) => ({ ok: false, reason });
  if (!Array.isArray(v) || v.length < 1 || v.length > MAX_SEATS) return no('type');
  const list = [];
  for (const x of v) {
    const r = parseSkillRef(x, ['provider']);
    if (!r || typeof x.provider !== 'string' || !PROVIDER_RE.test(x.provider)) return no('type');
    if (!providers.includes(x.provider)) return no('target_not_in_panel');
    if (list.some((y) => y.provider === x.provider)) return no('duplicate_target');
    if (list.some((y) => y.skill === r.skill)) return no('duplicate_seat_skill');
    list.push({ ...r, provider: x.provider });
  }
  return { ok: true, list };
}

// The seats of an answer as a result shows them.
export const seatSkillsResult = (seats) => (Array.isArray(seats) ? seats : []).slice(0, MAX_SEATS)
  .filter((x) => refMatches({ skill: x?.id }, x) && typeof x.provider === 'string' && PROVIDER_RE.test(x.provider)).map((x) => ({ name: x.name, version: x.version, provider: x.provider }));

// Whether billing's seats are exactly the skills asked for: one per reference, on the same provider.
export const seatsMatch = (asked, seats) => Array.isArray(seats) && seats.length === asked.length && asked.every((a) => seats.filter((s) => isObj(s) && s.provider === a.provider && refMatches(a, s)).length === 1);

// The quote's { seats, credits_without }, or null when billing did not say it priced exactly these skills (then the quote is not passed on and nothing runs).
export function seatSkillsEcho(asked, e) {
  if (!isObj(e) || !seatsMatch(asked, e.seats) || !Number.isSafeInteger(e.credits_without) || e.credits_without < 0) return null;
  return { seats: seatSkillsResult(e.seats), credits_without: e.credits_without };
}

// Begin's { seats, skill_bytes, principal, attachments } in the shape skillsPlan takes, or null: the seats are the ones asked for and there is exactly one pinned definition per seat.
export function seatSkillsRun(asked, e) {
  if (!isObj(e) || !seatsMatch(asked, e.seats) || !Number.isSafeInteger(e.skill_bytes) || e.skill_bytes < 1 || e.skill_bytes > SKILL_BYTES_MAX || typeof e.principal !== 'string') return null;
  if (!Array.isArray(e.attachments) || e.attachments.length !== e.seats.length) return null;
  const ok = e.seats.every((s) => e.attachments.filter((a) => isObj(a) && a.hook === 'seat' && a.target === s.provider && isObj(a.definition) && a.definition.id === s.id && a.definition.version === s.version).length === 1);
  if (!ok) return null;
  return { attachments: e.attachments.map((a) => ({ hook: 'seat', target: a.target, definition: a.definition })), principal: e.principal, skill_bytes: e.skill_bytes };
}
