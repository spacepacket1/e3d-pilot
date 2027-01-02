// Who sides with the verdict (docs/debate-stance.md). Pure, no model call, no prompt change: it reads what the synthesizer already wrote.
//
// deriveStance({ consensus, dissent, seats, rounds, seatsLost }) -> { version: 1, with: [provider], differs: [provider], basis } or null.
//   consensus  the verdict's level ('full' | 'majority' | 'split' | 'unknown')
//   dissent    the verdict's dissent: { present: true|false|null, summary } (lib/mcp/verdict.js)
//   seats      [{ provider, model? }] the seats that answered the LAST round (the same list as result.positions)
//   rounds     optional normalized rounds (lib/debate/recap.mjs), used only to refuse a contradiction
//   seatsLost  true when any seat failed during the run
// It NEVER guesses. It returns null (and the app shows no tally) unless every line of the dissent begins with a name that matches exactly one
// seat. A name that appears only inside a line's body ("... because GLM said ...") is not a dissenter: only the leading names count.
const PROVIDER = /^[a-z0-9][a-z0-9_.-]{0,63}$/;
// A friendly name a model may be called by, per provider family. Only what the provider id or its model id already implies, plus these few well-known families.
const FAMILY_ALIASES = { anthropic: ['claude'], openai: ['gpt', 'chatgpt'], gemini: ['google'], xai: ['grok'], glm: ['zhipu'] };

const esc = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

function aliasesOf({ provider, model }) {
  const out = new Set();
  const base = provider.replace(/^or-/, '').replace(/-(api|cli)$/, '');
  out.add(provider.toLowerCase()); out.add(base.toLowerCase());
  for (const a of FAMILY_ALIASES[base] ?? []) out.add(a);
  const m = typeof model === 'string' && model !== 'unspecified' ? model.toLowerCase().split('/').pop() : '';
  const head = /^([a-z]+)/.exec(m)?.[1];
  if (head && head.length >= 3) out.add(head);
  return [...out].filter((a) => a.length >= 3 || a === base);
}

// Split a dissent into entries and pull the leading names off each. Returns a Set of providers, or null when any entry cannot be read.
function leadingNames(summary, seats) {
  const owner = new Map();   // alias -> provider, or null when two seats share it
  for (const s of seats) for (const a of aliasesOf(s)) owner.set(a, owner.has(a) && owner.get(a) !== s.provider ? null : s.provider);
  const aliases = [...owner.keys()].sort((a, b) => b.length - a.length);
  if (!aliases.length) return null;
  const nameRe = new RegExp(`^(${aliases.map(esc).join('|')})(?![a-z0-9])(?:['\u2019]s)?`, 'i');
  // stop at the first following section line (a v3 reply has POSITIONS / CLAIMS CHECKED after the dissent)
  const kept = [];
  for (const l of String(summary ?? '').split('\n')) { if (/^\s*(POSITIONS|CLAIMS CHECKED|OPEN QUESTIONS|CONSENSUS|FINAL ANSWER):/.test(l)) break; kept.push(l); }
  const entries = kept.join('\n').split(/\n|;\s+/).map((e) => e.split(/\s+\|\s+/)[0].trim()).filter(Boolean);
  if (!entries.length) return null;
  const anyRe = new RegExp(`(?<![a-z0-9])(${aliases.map(esc).join('|')})(?![a-z0-9])`, 'i');
  const found = new Set();
  for (const raw of entries) {
    let rest = raw.replace(/^(?:[-*\u2022]|\d+[.)])\s*/, '').replace(/^[*_`"'\s]+/, '').replace(/^only\s+/i, '');
    let n = 0;
    for (;;) {
      const m = nameRe.exec(rest);
      if (!m) break;
      const p = owner.get(m[1].toLowerCase());
      if (!p) return null;          // an alias two seats share: cannot tell which
      found.add(p); n += 1;
      rest = rest.slice(m[0].length).replace(/^[*_`\s]+/, '');
      const sep = /^(?:,\s*(?:and\s+)?|and\s+|&\s*|\+\s*|\/\s*)/i.exec(rest);
      if (!sep) break;
      rest = rest.slice(sep[0].length).replace(/^[*_`\s]+/, '');
    }
    if (n === 0) return null;        // a line that does not start with a known model: unreadable
    // another model named later in the same line ("Gemini keeps JSON, and GLM drops it", "... unlike Claude"): who differs is no longer clear
    if (anyRe.test(rest)) return null;
  }
  return found;
}

export function deriveStance({ consensus, dissent, seats, rounds, seatsLost } = {}) {
  if (seatsLost) return null;
  const list = (Array.isArray(seats) ? seats : []).filter((s) => s && typeof s.provider === 'string' && PROVIDER.test(s.provider));
  const providers = [...new Set(list.map((s) => s.provider))];
  if (providers.length < 2 || providers.length !== list.length) return null;
  // a seat that spoke in an earlier round but is missing from the last one failed: no tally
  if (rounds?.providers?.some((p) => !providers.includes(p))) return null;
  if (!dissent || !['full', 'majority', 'split'].includes(consensus)) return null;
  if (dissent.present === false) {
    return consensus === 'full' ? { version: 1, with: providers, differs: [], basis: 'unanimous' } : null;
  }
  if (dissent.present !== true || consensus === 'full' || /\[cut off\]\s*$/.test(String(dissent.summary ?? ''))) return null;
  const named = leadingNames(dissent.summary, list);
  if (!named || named.size === 0 || named.size >= providers.length) return null;
  const last = Math.max(0, ...(rounds?.rounds ?? []).map((r) => r.round));
  // a model that says it would do what the others do (status: approved) cannot also be the one that differs
  for (const r of rounds?.rounds ?? []) if (r.round === last && named.has(r.provider) && r.status === 'approved') return null;
  return { version: 1, with: providers.filter((p) => !named.has(p)), differs: providers.filter((p) => named.has(p)), basis: 'dissent' };
}

// Rebuild a stance (for a copy that crossed a boundary) from scratch; null unless it is well formed.
export function normalizeStance(s) {
  if (!s || typeof s !== 'object' || Array.isArray(s)) return null;
  const ok = (a) => Array.isArray(a) && a.length <= 16 && a.every((p) => typeof p === 'string' && PROVIDER.test(p));
  if (!ok(s.with) || !ok(s.differs) || s.with.length === 0) return null;
  const all = [...s.with, ...s.differs];
  if (new Set(all).size !== all.length || all.length < 2) return null;
  return { version: 1, with: [...s.with], differs: [...s.differs], basis: s.basis === 'unanimous' ? 'unanimous' : 'dissent' };
}
