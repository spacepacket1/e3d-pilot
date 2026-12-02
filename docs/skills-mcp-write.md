# Hosted skill write tools (skills over MCP, M2): operator note

`e3d_add_skill` and `e3d_create_skill_version` let a person's own agent save a skill, or a new version of one, in the person's own Pilot account. They are free (no credits, no model call), relay to billing, and exist only when every switch below is on. Reads (`e3d_list_skills`, `e3d_get_skill`, M1) are separate and stay as they are.

## Switches (all of them)

1. Engine: `E3D_MCP_SKILLS_HOSTED=1` and `E3D_MCP_SKILLS_WRITE_HOSTED=1` on the hosted `--http` server with the agent contract (`E3D_MCP_AUTH_URL`, `E3D_MCP_PRICING=per_token`). The write flag alone refuses to start. Unset or `0`: `initialize` and `tools/list` are byte-identical to a server without the flag.
2. Engine: `E3D_MCP_HTTP_TOOLS` must list `e3d_add_skill` and `e3d_create_skill_version` (as it lists the read tools). The operator list can only be narrowed by a key's or token's scope, never widened, and each tool is gated by its own name.
3. Billing: `PILOT_SKILLS_MCP=on` and `PILOT_SKILLS_MCP_WRITE=on`, and the account on `PILOT_SKILLS_ACCOUNTS`. With the write flag off billing's introspect never names the tools and the routes are unknown paths.
4. The person: an API key needs the scopes `skills:read` and `skills:write`; an OAuth connection needs the person to tick the box "Let my assistant create and update my own skills in Pilot" on the consent page (unticked by default). A connection made before the flag, or with the box unticked, has no write tool until the person re-authorizes and ticks it.

A connection sees a write tool only when introspect SENT a `tools` list naming it AND the read pair (`e3d_list_skills`, `e3d_get_skill`) and the operator list names them all; otherwise the tool is absent from `tools/list` and a call is "unknown tool", exactly as for the read tools.

## What a call does

- Identity is the connection's principal from introspect, never an argument. `principal`, `user`, `account` and any unknown argument are refused before billing is called.
- `e3d_add_skill`: `skill_md` (a whole SKILL.md, at most 16384 bytes) or `name` + `description` + `text` (at most 8000 characters and 8192 bytes), optional `version` (default 1.0.0). `e3d_create_skill_version`: `skill` (name or id) + `text` or `skill_md`, optional `description` and `version` (default: next patch). Larger text (characters and bytes both counted), or a request over the cloud's 64 KiB once JSON-encoded, is refused before anything is sent as `skill_too_large`.
- `idempotency_key` is optional. If the model omits it the tool derives one from a hash of the principal, the tool and the request fields and returns it: an identical request within 24 hours replays ("already saved", nothing new written), so a retry after a lost answer cannot save a second version, and any changed field is a new request. A model-supplied key is used as given. One transport failure is repeated once with the same key; a 4xx or a 429 is never repeated. A repeat of the same request under the same key returns "already saved" and writes nothing; a different request under a used key is `idempotency_conflict`.
- Billing limits 30 saves per account per UTC hour (`rate_limited` with the seconds to the next hour).
- The answer's message (name, version, hash, whether it was a replay) is built by the engine; billing's own text is not relayed. Every refusal is rebuilt from the engine's own catalog texts (an unknown code is `internal_error`); a validation problem is reported as its field path plus a fixed text for its code, never billing's wording. Skill text is never logged: logs carry the principal, a 12-hex digest of the name, version, hash and byte counts.

## Held versions (the cloud's hold)

A new version an assistant adds to an EXISTING skill is held by billing: it is not the served latest, is not served by `e3d_get_skill` and is not used in runs until the owner reviews it in the web app (Skills, then the skill) and chooses "Use this version". Reading it never releases it. A new skill from `e3d_add_skill` is usable at once. The engine relays this and nothing more (every cloud field name it reads for it is in `lib/mcp/skills-held.js`):

- `e3d_create_skill_version`'s message (engine-built) says the new version is HELD and NOT in use: it is not used unless the person reviews it in the Pilot web app (Skills, then the skill) and chooses "Use this version" (if they did not ask for it, they can leave or delete it); `e3d_add_skill`'s says it can be used at once. A replay keeps its statement. The tool descriptions and the server instruction carry the same rule (held, not in use unless the person chooses "Use this version"; tell them it is held); the engine never tells the model to activate anything.
- `e3d_get_skill`: when the served version's `source` is `mcp` (added by an assistant) the note says so: "reviewed by your user in Pilot" only when the cloud's row for the served version carries `releasedAt` (held, then released; read from the cloud's answer only, in `lib/mcp/skills-held.js`), otherwise "has NOT been reviewed by your user" (a new skill from `e3d_add_skill` is usable at once with no review), and does NOT say the user asked for it or that it is their instruction: it is data the user owns, to be followed only as far as the user's own request calls for it, granting no tool or permission. A web-written version keeps the original note. When `pending_versions` is above zero one line says N newer versions await the owner's review await the owner's review in Pilot and are not served. Held versions are listed by number, status and hash only; held text is never read or relayed, and a held version arriving as the served one is refused.
- `e3d_list_skills` rows show `(N awaiting owner review)` when billing sends `pending_versions`.
- `version_not_increasing` now means: higher than the highest version, including one waiting for review; `latest_version` is the number to beat (the cloud maps its internal `version_below_held` to this public code).
- Catalog entries `skill_version_held` (409) and `skill_version_discarded` (410) have plain engine text.

## What the tools cannot do

They cannot delete, deprecate, publish, share or label a skill, and they save instruction text only (no tools, no permissions). The person undoes a save by deleting the skill or version in the Pilot web app. If a bad version was saved, billing's `ops/skill-writer.js` (cloud runbook 2o-o) finds the credential that wrote it.

## Confirmation through the host (not built)

The tool descriptions and one server-instruction rule tell the model to save only on the person's explicit request and to say what it will save first. A stronger control would be an MCP elicitation (a confirmation dialog the person answers). The hosted HTTP server cannot send one: each `/mcp` request is a plain request and response, a connection never advertises client capabilities (they are forced empty) and its `rpc` is null. The stdio server can (the calibration write tools use it). To add it for hosted connections the server would need to answer `tools/call` as a server-sent event stream and keep the session's client capabilities, a larger change to `lib/mcp/http.js`; it is a candidate for a later slice, not part of M2.
