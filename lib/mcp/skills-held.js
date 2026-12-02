// The cloud's "held version" contract (cloud docs/skills-mcp-spec.md section 13 "The hold", runbook 2o-o; PILOT_SKILLS_MCP_WRITE): a version an assistant adds to an EXISTING skill is
// stored held, not served and not used in runs until the owner reviews it in the web app and chooses "Use this version" (reading never releases it); a NEW skill is usable at once. EVERY field name the engine reads for this lives here, so a
// change in the cloud's names is a change in this one file. Zero dependencies. Billing's free text is never read: only booleans, counts, versions, statuses and sources.
//
//   heldOf(body)           whether a write answer says the saved version is held (any of `held`, `created.held`, `created.status === 'held'`: if any says so, it is held)
//   pendingOf(skill)       the skill's pending_versions (assistant-added versions awaiting review) as a safe count, or 0
//   servedSourceOf(body)   'mcp' or 'web' for the version a get served (from versions[].source), or null when the cloud did not say
//   releasedOf(b)          true only when the cloud's row for the served version carries a `releasedAt` ISO string (held, then released by the owner); read from the cloud's answer only
//   isHeldRow(v)           a version row that is held (status 'held'): never has text relayed
//   HELD_CODES             the two refusals a get can answer for a held or discarded version

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const SEMVER_RE = /^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$/;

export function releasedOf(b) {
  if (!isObj(b) || !isObj(b.version) || !Array.isArray(b.versions)) return false;
  const row = b.versions.find((x) => isObj(x) && typeof x.version === 'string' && SEMVER_RE.test(x.version) && x.version === b.version.version);
  return !!row && typeof row.releasedAt === 'string' && row.releasedAt.length <= 40 && !Number.isNaN(Date.parse(row.releasedAt));
}
export const HELD_CODES = Object.freeze(['skill_version_held', 'skill_version_discarded']);
export const isHeldRow = (v) => isObj(v) && v.status === 'held';
export const heldOf = (b) => isObj(b) && (b.held === true || (isObj(b.created) && (b.created.held === true || b.created.status === 'held')));
export const pendingOf = (skill) => (isObj(skill) && Number.isSafeInteger(skill.pending_versions) && skill.pending_versions > 0 && skill.pending_versions <= 1e6 ? skill.pending_versions : 0);
export const hasPendingField = (skill) => isObj(skill) && Number.isSafeInteger(skill.pending_versions) && skill.pending_versions >= 0;
export function servedSourceOf(b) {
  if (!isObj(b) || !isObj(b.version) || !Array.isArray(b.versions)) return null;
  const row = b.versions.find((x) => isObj(x) && typeof x.version === 'string' && SEMVER_RE.test(x.version) && x.version === b.version.version);
  return row && (row.source === 'mcp' || row.source === 'web') ? row.source : null;
}
