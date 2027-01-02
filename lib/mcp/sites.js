// progress_sites_v1 (docs/live-sites-progress.md): which websites the models have opened so far, for GET /internal/runs/{debate_id} while a run is going.
//
// bin/e3d-debate, run with E3D_DEBATE_SITES_PROGRESS=1, writes one stderr line per seat whose web-search call has finished and cited something:
//     @sites <provider> <host> <host> ...
// This tracker reads those lines (chunks may split a line), keeps at most the bounds below and never anything but bare hostnames: no URL, path, query,
// title, excerpt, question or page text, and it logs nothing. Memory is bounded by MAX_PROVIDERS x MAX_HOSTS_PER_PROVIDER short strings per run.
export const SITES_CAPABILITY = 'progress_sites_v1';
export const SITES_LIMITS = Object.freeze({ providers: 16, hostsPerProvider: 20, hostChars: 100, lineChars: 2048, pendingChars: 4096 });
const PROVIDER_RE = /^[a-z0-9][a-z0-9_-]{0,63}$/;
const HOST_RE = /^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?)+$/;

export const sitesEnabled = (env = process.env) => env.E3D_MCP_SITES_PROGRESS === '1';

export function createSitesTracker() {
  const byProvider = new Map(); // provider -> Set(host), insertion order
  let pending = '';
  function line(l) {
    if (l.length > SITES_LIMITS.lineChars || !l.startsWith('@sites ')) return false;
    const [, provider, ...hosts] = l.split(' ');
    if (!PROVIDER_RE.test(provider ?? '')) return false;
    if (!byProvider.has(provider) && byProvider.size >= SITES_LIMITS.providers) return false;
    const set = byProvider.get(provider) ?? new Set();
    let changed = false;
    for (const raw of hosts) {
      const h = raw.toLowerCase().replace(/^www\./, '');
      if (h.length > SITES_LIMITS.hostChars || !HOST_RE.test(h) || /^\d+(\.\d+)+$/.test(h) || set.has(h) || set.size >= SITES_LIMITS.hostsPerProvider) continue;
      set.add(h); changed = true;
    }
    if (set.size) byProvider.set(provider, set);
    return changed;
  }
  return {
    // Feed a stderr chunk; true when the list changed.
    feed(chunk) {
      pending += String(chunk);
      let changed = false;
      let i;
      while ((i = pending.indexOf('\n')) >= 0) { if (line(pending.slice(0, i).replace(/\r$/, ''))) changed = true; pending = pending.slice(i + 1); }
      if (pending.length > SITES_LIMITS.pendingChars) pending = '';
      return changed;
    },
    // [{ provider, hosts: [...] }] in the order the seats first reported.
    snapshot: () => [...byProvider].map(([provider, set]) => ({ provider, hosts: [...set] })),
  };
}
