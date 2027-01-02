# Live sites progress (`progress_sites_v1`)

While a hosted web debate runs, `GET /internal/runs/{debate_id}` (the run listener, `lib/mcp/run-server.js`) can say which websites the models have opened so far.

## What it is, honestly

Each seat searches for itself, and its citations are known only when its call returns. So the granularity is one report per seat, per round, as that seat's call finishes. It is not token-level streaming, and a seat that is still searching shows nothing yet. Seats on providers without native search (OpenRouter seats) never report.

## Data flow

1. `bin/e3d-debate` runs with `E3D_DEBATE_SITES_PROGRESS=1` (set by `bin/e3d-mcp` for a run with web search and a listener watching). When a seat's search call finishes without falling back, it runs `node lib/debate/websearch.mjs hosts <sidecar> <provider> <round>` and writes one stderr line: `@sites <provider> <host> <host> ...`. This is a local file read: no model call, no prompt text, no new prompt bytes.
2. `lib/mcp/sites.js` reads those lines from the debate's stderr (chunks may split a line) into a bounded per-run structure.
3. `lib/mcp/runs.js` keeps it in the run's in-memory `progress`, next to `{ step, message }`. A later step does not drop it.
4. `GET /internal/runs/{debate_id}` (run token required, as before) returns `run.progress = { step, message, sites: [{ provider, hosts: [...] }] }` while the run is going. It is in memory only and is gone with the run.

## Limits and privacy

- Hostnames only. Lowercase, a leading `www.` removed, ASCII labels (punycode for other scripts), no IP addresses, no scheme, port, path, query, title, excerpt or page text. The same domain allow and deny lists and the citation cap as the final result apply.
- At most 10 hosts per call line; at most 20 hosts per provider and 16 providers per run; a host at most 100 characters; a line at most 2048 characters. Anything else is ignored.
- Nothing here logs a question, a URL or a host.

## Switch and capability

- `E3D_MCP_SITES_PROGRESS=1` turns it on (default off). Then the listener advertises the capability `progress_sites_v1` next to the others in the health answer.
- A caller that does not see the capability must not expect `progress.sites`. An older listener simply has no such field.

## Failure behavior

If anything goes wrong (no sidecar, a fallback call, malformed lines), no line is written or the line is ignored; the debate, its result and its charge are unchanged. The final result's `web_search` citations are still the record of the sources.

Tests: `tests/sites-progress.sh`, and the `progress_sites_v1` block in `tests/fixtures/runserver-test.mjs` (run by `tests/mcp-runserver.sh`).
