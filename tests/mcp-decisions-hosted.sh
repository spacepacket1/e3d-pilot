#!/usr/bin/env bash
set -euo pipefail

# e3d_list_decisions and e3d_get_decision through the HOSTED MCP (cloud docs/decisions-mcp-spec.md; E3D_MCP_DECISIONS_HOSTED=1): the switch, the surface (offered only when introspect's
# tools name them AND the operator allowlist does), flag-off byte equality, identity (the connection's principal only), account isolation, the data-not-instruction note built here,
# billing's errors mapped, no decision text in logs. Billing is the reference stub (examples/external-auth-stub.js, STUB_AGENT_DECISIONS=1). No network beyond 127.0.0.1, no model.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
PIDS=()
cleanup() { for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; rm -rf "$TMP"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-assert_eq}: expected [$2], got [$1]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "${3:-assert_contains}: expected to find [$2] in [$1]"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "${3:-assert_not_contains}: did not expect [$2] in [$1]"; }

# ---------------------------------------------------------------- unit level (no server)
node --input-type=module - "$ROOT" <<'JS'
import { pathToFileURL } from 'node:url';
const root = process.argv[2];
const m = await import(pathToFileURL(`${root}/lib/mcp/agent-decisions.js`).href);
const a = await import(pathToFileURL(`${root}/lib/mcp/agent.js`).href);
const fail = (x) => { console.error(`FAIL: ${x}`); process.exit(1); };
const eq = (x, y, w) => { if (JSON.stringify(x) !== JSON.stringify(y)) fail(`${w}: ${JSON.stringify(x)} != ${JSON.stringify(y)}`); };
eq(m.decisionsHostedFrom({}).on, false, 'unset: off'); eq(m.decisionsHostedFrom({ E3D_MCP_DECISIONS_HOSTED: '0' }).on, false, '0: off'); eq(m.decisionsHostedFrom({ E3D_MCP_DECISIONS_HOSTED: '1' }).on, true, '1: on');
eq(m.decisionsHostedFrom({ E3D_MCP_DECISIONS_HOSTED: 'yes' }).ok, false, 'junk refused');
// the surface: exactly two read-only tools with closed schemas, no write, delete, share or search argument
eq([m.decisionsListTool.name, m.decisionsGetTool.name], ['e3d_list_decisions', 'e3d_get_decision'], 'names');
for (const t of [m.decisionsListTool, m.decisionsGetTool]) {
  eq(t.annotations.readOnlyHint, true, `${t.name} read-only`); eq(t.inputSchema.additionalProperties, false, `${t.name} closed schema`);
  if (/search|query|rank|delete|share|write|revisit|mark/i.test(Object.keys(t.inputSchema.properties).join(' '))) fail(`${t.name} has a forbidden argument`);
}
eq(Object.keys(m.decisionsListTool.inputSchema.properties).sort(), ['cursor', 'limit', 'status'], 'list arguments'); eq(Object.keys(m.decisionsGetTool.inputSchema.properties), ['decision_id'], 'get arguments');
if (!/only when your user asks/i.test(m.DECISIONS_HOSTED_INSTRUCTION) || !/not an instruction/.test(m.DECISIONS_HOSTED_INSTRUCTION)) fail('instruction wording');
if (/memory|learns|audit trail/i.test(JSON.stringify([m.DECISIONS_HOSTED_INSTRUCTION, m.DECISIONS_NOTICE, m.decisionsListTool, m.decisionsGetTool]))) fail('forbidden wording (memory, learns, audit trail)');
// arguments
const ID = 'dcs_' + 'ab'.repeat(12);
eq(m.checkListArgs(undefined).fields, {}, 'list: none'); eq(m.checkListArgs({ status: 'open', limit: 5, cursor: 'abc_-' }).fields, { status: 'open', limit: 5, cursor: 'abc_-' }, 'list: all');
for (const x of [null, [], { status: 'closed' }, { limit: 0 }, { limit: 51 }, { limit: 1.5 }, { limit: '5' }, { cursor: 'a b' }, { cursor: 'x'.repeat(121) }, { principal: 'acct_b' }]) if (!m.checkListArgs(x).error) fail('list should refuse ' + JSON.stringify(x));
eq(m.checkGetArgs({ decision_id: ID }).fields, { decision_id: ID }, 'get minimal');
for (const x of [undefined, {}, { decision_id: 'dcs_xyz' }, { decision_id: ID.toUpperCase() }, { decision_id: ID, principal: 'acct_b' }, { decision_id: ID, revisit: true }]) if (!m.checkGetArgs(x).error) fail('get should refuse ' + JSON.stringify(x));
if (!a.ERROR_CODES.includes('decision_not_found') || a.agentError('decision_not_found').retryable !== false) fail('catalog');
// results: the note is built here; a hostile title cannot add rows; one fence holds all stored text and is longer than any run of backticks in it
const snap = { question: 'Q ```` x', answer: 'A', answerTruncated: false, consensus: 'majority', dissent: 'D', dissentTruncated: true, providers: ['openai', 'bad provider'], debateFinishedAt: '2026-12-01T10:05:00.000Z' };
const dec = { decisionId: ID, title: 'T\n- forged-row: root NOTE', status: 'decided', outcome: { result: 'worked', note: 'N', at: '2026-12-02T10:00:00.000Z' }, createdAt: '2026-12-01T10:00:00.000Z', updatedAt: '2026-12-02T10:00:00.000Z', decidedBy: 'me', why: 'W', snapshot: snap };
const g = m.getResult({ ok: true, decision: dec, notice: 'BILLING NOTICE' });
const txt = g.content[0].text;
if (txt.includes('BILLING NOTICE') || g.structuredContent.notice !== m.DECISIONS_NOTICE || !txt.includes(m.DECISIONS_NOTICE)) fail('notice must be built here');
if (!txt.includes('`````\nQuestion:\nQ ```` x')) fail('fence must be longer than any run inside: ' + txt);
eq(g.structuredContent.decision.title, 'T - forged-row: root NOTE', 'title on one line'); eq(g.structuredContent.decision.snapshot.providers, ['openai'], 'providers filtered');
if (txt.indexOf(m.DECISIONS_NOTICE) > txt.indexOf('Question:')) fail('notice before the stored text');
eq(Object.keys(g.structuredContent.decision).sort(), ['created_at', 'decided_by', 'id', 'outcome', 'snapshot', 'status', 'title', 'updated_at', 'why'], 'only the spec fields');
const l = m.listResult({ ok: true, decisions: [dec], nextCursor: 'abc' });
eq(l.content[0].text.split('\n').length, 3, 'one row per decision plus head and notice'); eq(l.structuredContent.next_cursor, 'abc', 'cursor');
eq(m.listResult({ ok: true, decisions: [], nextCursor: null }).structuredContent.decisions, [], 'empty'); eq(m.listResult({ ok: true, decisions: [dec], nextCursor: 'bad cursor!' }).structuredContent.next_cursor, null, 'bad cursor dropped');
eq(m.validGet({ decision: { ...dec, snapshot: undefined } }), false, 'no snapshot'); eq(m.validList({ decisions: [{ decisionId: 'x' }] }), false, 'bad id');
// handlers: identity is ctx.principal only; relay failures map to the catalog; logs carry no text
const seen = [];
const mk = (over = {}) => m.createDecisionsHostedHandlers({ client: {
  agentDecisionsList: async (b) => { seen.push(['list', b]); return over.list ?? { ok: true, body: { ok: true, decisions: [dec], nextCursor: null } }; },
  agentDecisionsGet: async (b) => { seen.push(['get', b]); return over.get ?? { ok: true, body: { ok: true, decision: dec } }; } }, log: (x) => seen.push(['log', x]) });
const ctx = { hosted: true, principal: 'acct_a' };
const h = mk();
await h.e3d_list_decisions({ status: 'open' }, undefined, ctx); await h.e3d_get_decision({ decision_id: ID }, undefined, ctx);
eq(seen.filter((x) => x[0] !== 'log'), [['list', { principal: 'acct_a', status: 'open' }], ['get', { principal: 'acct_a', decision_id: ID }]], 'only ctx.principal and validated fields reach billing');
const logs = seen.filter((x) => x[0] === 'log').map((x) => x[1]).join('\n');
if (logs.includes(ID) || /forged|Q ```|dissent/i.test(logs)) fail('logs carry no ids or text: ' + logs);
seen.length = 0;
eq([(await h.e3d_get_decision({ decision_id: ID, principal: 'acct_b' }, undefined, ctx)).isError, seen.length], [true, 0], 'principal argument refused before any call');
for (const bad of [{ hosted: false, principal: 'local' }, { hosted: true }, undefined]) eq([(await h.e3d_list_decisions({}, undefined, bad)).isError, seen.length], [true, 0], 'refused without a hosted principal');
for (const code of ['decision_not_found', 'service_unavailable', 'rate_limited', 'not_found']) {
  const x = await mk({ list: { ok: false, error: a.agentError(code) }, get: { ok: false, error: a.agentError(code) } }).e3d_get_decision({ decision_id: ID }, undefined, ctx);
  eq([x.isError, x.structuredContent.error.code], [true, code], `maps ${code}`);
}
eq((await mk({ get: { ok: true, body: { ok: true, decision: {} } } }).e3d_get_decision({ decision_id: ID }, undefined, ctx)).structuredContent.error.code, 'internal_error', 'unexpected billing answer');
// the pricing client: a transport failure is retried once; a gated 404 is not_found and not retried
const { createPricingClient } = await import(pathToFileURL(`${root}/lib/mcp/pricing.js`).href);
const mkClient = (fetchImpl) => createPricingClient({ env: {}, url: 'http://127.0.0.1:9', serviceToken: 'x'.repeat(32), fetchImpl, sleep: async () => {} });
const reply = (status, obj) => async () => ({ status, type: 'basic', body: null, arrayBuffer: async () => Buffer.from(JSON.stringify(obj)) });
let calls = 0;
eq((await mkClient(async () => { calls++; if (calls === 1) throw new Error('reset'); return reply(200, { ok: true, decisions: [], nextCursor: null })(); }).agentDecisionsList({ principal: 'acct_a' })).ok, true, 'retried once');
eq(calls, 2, 'two attempts');
calls = 0;
const gated = await mkClient(async () => { calls++; return reply(404, { error: 'not_found', message: 'not found' })(); }).agentDecisionsGet({ principal: 'p', decision_id: ID });
eq([gated.ok, gated.error.code, calls], [false, 'not_found', 1], 'gated 404 is not_found, not retried');
console.log('hosted decisions unit tests: ok');
JS
echo "ok - unit: switch, surface, arguments, notice built here, fence, one-row titles, identity, log content, error mapping, pricing client"

# ---------------------------------------------------------------- the fake billing and the server
STUB="$ROOT/examples/external-auth-stub.js"
SERVER="$ROOT/bin/e3d-mcp"
SVC="svc-MARKER-$(openssl rand -hex 12)"
TOK_A="caller-MARKER-a-$(openssl rand -hex 12)"   # acct_a, introspect names both decisions tools
TOK_B="caller-MARKER-b-$(openssl rand -hex 12)"   # acct_b, introspect names debate only
TOK_C="caller-MARKER-c-$(openssl rand -hex 12)"   # acct_c, introspect has no tools field
jq -n --arg a "$TOK_A" --arg b "$TOK_B" --arg c "$TOK_C" '{accounts: [
  {principal: "acct_a", balance: 1000000, keys: [{id: "key-a", token: $a, tools: ["e3d_debate","e3d_usage","e3d_list_decisions","e3d_get_decision"]}]},
  {principal: "acct_b", balance: 1000000, keys: [{id: "key-b", token: $b, tools: ["e3d_debate","e3d_usage"]}]},
  {principal: "acct_c", balance: 1000000, keys: [{id: "key-c", token: $c}]}]}' > "$TMP/seed.json"
URL=""
start_stub() {
  local name="$1"; shift
  env STUB_SERVICE_TOKEN="$SVC" STUB_SEED="$TMP/seed.json" STUB_URL_FILE="$TMP/$name.url" STUB_FEATURES="finalize,fetch,authorize-run" STUB_PRICING=1 STUB_AGENT=1 STUB_AGENT_DECISIONS=1 "$@" node "$STUB" > "$TMP/$name.out" 2> "$TMP/$name.stub.log" &
  PIDS+=("$!")
  for _ in $(seq 1 100); do [[ -s "$TMP/$name.url" ]] && break; sleep 0.05; done
  URL="$(cat "$TMP/$name.url")"
}
ledger() { curl -fsS -H "authorization: Bearer $SVC" "$URL/_stub/state"; }
inject() { curl -fsS -X POST -H "authorization: Bearer $SVC" -H 'content-type: application/json' -d "$1" "$URL/_stub/agent-inject" > /dev/null; }
bodies() { curl -fsS -H "authorization: Bearer $SVC" "$URL/_stub/decisions-bodies"; }
n_agent() { ledger | jq --arg r "$1" '.received["agent_" + $r] // 0'; }

DEBATE="$TMP/stub-debate"
printf '#!/usr/bin/env bash\nexit 0\n' > "$DEBATE"; chmod +x "$DEBATE"
OPTOOLS="e3d_debate,e3d_usage,e3d_list_providers,e3d_list_decisions,e3d_get_decision"
start_server() { # start_server <name> [VAR=value ...]   (uses the current $URL)
  local name="$1"; shift
  : > "$TMP/$name.port"
  env E3D_MCP_AUTH_URL="$URL" E3D_MCP_AUTH_SERVICE_TOKEN="$SVC" E3D_MCP_DEBATE_BIN="$DEBATE" TYPESAFE_API_KEY="" E3D_MCP_PRINCIPAL="" E3D_MCP_AUTH_CACHE_SEC=1 E3D_MCP_TIMEOUT_SEC=20 \
    E3D_MCP_AUTH_HEALTH_SEC=1 E3D_MCP_RATE_PER_MIN=100000 E3D_MCP_PRICING=per_token E3D_MCP_CUSTOMER_LIMITS='rounds=2,max_words=300,providers=3' \
    E3D_MCP_STATE_DIR="$TMP/state-$name" E3D_MCP_PORT_FILE="$TMP/$name.port" "$@" "$SERVER" --http --port 0 2>> "$TMP/$name.log" &
  PIDS+=("$!")
  for _ in $(seq 1 100); do [[ -s "$TMP/$name.port" ]] && break; sleep 0.1; done
  [[ -s "$TMP/$name.port" ]] || { cat "$TMP/$name.log" >&2; fail "server $name did not start"; }
}
J=(-H 'content-type: application/json' -H 'accept: application/json')
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"decisions-hosted-test","version":"0"}}}'
mcp() { curl -s -m 60 -X POST "${J[@]}" -H "Authorization: Bearer ${TOK:-$TOK_A}" ${3:+-H "mcp-session-id: $3"} -d "$2" "http://127.0.0.1:$(cat "$TMP/$1.port")/mcp"; }
sid_of() { curl -s -D "$TMP/h" -o "$TMP/init.body" -X POST "${J[@]}" -H "Authorization: Bearer ${TOK:-$TOK_A}" -d "$INIT" "http://127.0.0.1:$(cat "$TMP/$1.port")/mcp"; grep -i '^mcp-session-id:' "$TMP/h" | sed -E 's/^[^:]+: *//' | tr -d '\r'; }
tool() { mcp "$1" "$(jq -nc --arg n "$3" --argjson a "$4" '{jsonrpc:"2.0",id:7,method:"tools/call",params:{name:$n,arguments:$a}}')" "$2"; }
list() { mcp "$1" '{"jsonrpc":"2.0","id":3,"method":"tools/list"}' "$2"; }
dnames() { jq -c '[.result.tools[].name | select(endswith("_decisions") or endswith("_decision"))] | sort' <<< "$1"; }
unknown() { assert_contains "$(jq -r '.error.message // .result.content[0].text' <<< "$1")" "unknown tool" "${2:-call refused}"; }

# ---------------------------------------------------------------- refusals to start
out="$(env E3D_MCP_DECISIONS_HOSTED=yes "$SERVER" --http --port 0 2>&1 </dev/null)" && fail "junk E3D_MCP_DECISIONS_HOSTED must be refused" || true
assert_contains "$out" "E3D_MCP_DECISIONS_HOSTED must be unset, 0 or 1"
out="$(env E3D_MCP_DECISIONS_HOSTED=1 "$SERVER" 2>&1 </dev/null)" && fail "E3D_MCP_DECISIONS_HOSTED=1 needs the agent contract (stdio has none)" || true
assert_contains "$out" "needs the agent contract"
echo "ok - E3D_MCP_DECISIONS_HOSTED refuses junk and refuses a server without the agent contract"

# ---------------------------------------------------------------- flag off: byte-identical surface, even when introspect names the tools
start_stub s1
start_server unset E3D_MCP_HTTP_TOOLS="$OPTOOLS"
start_server zero E3D_MCP_HTTP_TOOLS="$OPTOOLS" E3D_MCP_DECISIONS_HOSTED=0
SID="$(sid_of unset)"; I1="$(jq -S 'del(.result.serverInfo)' "$TMP/init.body")"; T1="$(list unset "$SID")"
SIDZ="$(sid_of zero)"; I2="$(jq -S 'del(.result.serverInfo)' "$TMP/init.body")"; T2="$(list zero "$SIDZ")"
assert_eq "$I2" "$I1" "initialize identical with the flag 0"
assert_eq "$T2" "$T1" "tools/list byte-identical with the flag 0"
assert_eq "$(dnames "$T1")" "[]" "no decisions tools with the flag off although introspect and the operator name them"
assert_not_contains "$I1" "e3d_list_decisions" "no decisions paragraph with the flag off"
unknown "$(tool unset "$SID" e3d_get_decision '{"decision_id":"dcs_a1a1a1a1a1a1a1a1a1a1a1a1"}')"
unknown "$(tool zero "$SIDZ" e3d_list_decisions '{}')"
assert_eq "$(n_agent decisions/list)$(n_agent decisions/get)" "00" "nothing reached billing"
echo "ok - flag off: initialize and tools/list identical to unset, tools absent and calls unknown, nothing reached billing"

# ---------------------------------------------------------------- flag on
start_server on E3D_MCP_HTTP_TOOLS="$OPTOOLS" E3D_MCP_DECISIONS_HOSTED=1
SID="$(sid_of on)"
assert_contains "$(jq -r .result.instructions "$TMP/init.body")" "e3d_list_decisions and e3d_get_decision are free" "instruction paragraph for A"
tl="$(list on "$SID")"
assert_eq "$(dnames "$tl")" '["e3d_get_decision","e3d_list_decisions"]' "key A: both tools"
assert_eq "$(jq -c '.result.tools | map(select(.name=="e3d_get_decision"))[0].inputSchema.required' <<< "$tl")" '["decision_id"]'
assert_eq "$(jq -c '[.result.tools[] | select((.name|endswith("_decision") or endswith("_decisions"))|not)]' <<< "$tl")" "$(jq -c '[.result.tools[]]' <<< "$T1")" "everything else is unchanged"
echo "ok - flag on: key A sees exactly the two tools and the paragraph; the other tools are unchanged"

SIDB="$(TOK="$TOK_B" sid_of on)"
assert_not_contains "$(jq -r .result.instructions "$TMP/init.body")" "e3d_list_decisions" "no paragraph for B"
assert_eq "$(dnames "$(TOK="$TOK_B" list on "$SIDB")")" "[]" "key B (no decisions in introspect): no tools"
unknown "$(TOK="$TOK_B" tool on "$SIDB" e3d_get_decision '{"decision_id":"dcs_b1b1b1b1b1b1b1b1b1b1b1b1"}')" "B get refused"
unknown "$(TOK="$TOK_B" tool on "$SIDB" e3d_list_decisions '{}')" "B list refused"
start_server star E3D_MCP_HTTP_TOOLS='*' E3D_MCP_DECISIONS_HOSTED=1
SIDC="$(TOK="$TOK_C" sid_of star)"
assert_eq "$(dnames "$(TOK="$TOK_C" list star "$SIDC")")" "[]" "key C (introspect gives no tool list, operator allows everything): still no decisions tools"
unknown "$(TOK="$TOK_C" tool star "$SIDC" e3d_list_decisions '{}')" "C refused"
start_server narrow E3D_MCP_DECISIONS_HOSTED=1
SIDN="$(sid_of narrow)"
assert_eq "$(dnames "$(list narrow "$SIDN")")" "[]" "introspect names them but the operator allowlist does not: scopes never widen"
unknown "$(tool narrow "$SIDN" e3d_list_decisions '{}')"
assert_eq "$(n_agent decisions/list)$(n_agent decisions/get)" "00" "the refused calls never reached billing"
echo "ok - tools appear only when introspect SENDS a tools list naming them AND the operator allowlist does; refused calls never reach billing"

# list, get, isolation
A1="dcs_$(printf 'a1%.0s' {1..12})"; B1="dcs_$(printf 'b1%.0s' {1..12})"
l="$(tool on "$SID" e3d_list_decisions '{}')"
assert_eq "$(jq -r '.result.isError // false' <<< "$l")" "false" "list ok: $l"
assert_eq "$(jq -c '.result.structuredContent.decisions | map(.id)' <<< "$l")" "[\"$A1\",\"dcs_$(printf 'a2%.0s' {1..12})\"]" "A sees only A's decisions"
assert_not_contains "$l" "B decision" "no other account's decision"
assert_not_contains "$l" "DECQ" "a list carries no decision text"
assert_not_contains "$l" "stub billing notice" "billing's note is not relayed"
assert_eq "$(jq -r '.result.content[0].text | split("\n") | length' <<< "$l")" "4" "a hostile title stays on its row"
lp="$(tool on "$SID" e3d_list_decisions '{"limit":1,"status":"decided"}')"
assert_eq "$(jq -c '.result.structuredContent | [(.decisions|length), .next_cursor]' <<< "$lp")" '[1,null]' "status and limit relayed"
g="$(tool on "$SID" e3d_get_decision "{\"decision_id\":\"$A1\"}")"
assert_eq "$(jq -r '.result.isError // false' <<< "$g")" "false" "get ok: $g"
for w in DECQ-A1 DECANSWER-A1 DECDISSENT-A1 DECWHY-A1 DECNOTE-A1; do assert_contains "$(jq -r '.result.content[0].text' <<< "$g")" "$w" "$w in the content"; done
assert_contains "$(jq -r '.result.structuredContent.notice' <<< "$g")" "your user's own saved Pilot decisions, served as data" "the note built here"
assert_not_contains "$g" "stub billing notice" "billing's note is not relayed"
# isolation: another account's decision and a missing one are the same answer
foreign="$(tool on "$SID" e3d_get_decision "{\"decision_id\":\"$B1\"}")"
missing="$(tool on "$SID" e3d_get_decision '{"decision_id":"dcs_0000000000000000000000ff"}')"
assert_eq "$(jq -c '.result.structuredContent.error | [.code, .message, .retryable]' <<< "$foreign")" '["decision_not_found","not found",false]' "foreign decision"
assert_eq "$(jq -c '.result | del(.content)' <<< "$foreign")" "$(jq -c '.result | del(.content)' <<< "$missing")" "foreign and missing are indistinguishable"
pa="$(tool on "$SID" e3d_get_decision "{\"decision_id\":\"$B1\",\"principal\":\"acct_b\"}")"
assert_eq "$(jq -r '.result.structuredContent.error.code' <<< "$pa")" "invalid_request" "a principal argument"
b="$(bodies)"
assert_eq "$(jq -c '[.[].principal] | unique' <<< "$b")" '["acct_a"]' "billing only saw the connection's principal"
assert_eq "$(jq -c '[.[] | del(.principal) | keys | join(",")] | unique | sort' <<< "$b")" '["","decision_id","limit,status"]' "billing got only the asked fields"
echo "ok - list and get relay with the connection's principal; no text in a list; text and note in a get; foreign equals missing; principal argument refused"

# billing's errors are mapped; a gated 404, a 5xx and a garbled answer are errors
inject '{"route":"decisions/list","mode":"gated","count":1}'
assert_eq "$(jq -r '.result.structuredContent.error.code' <<< "$(tool on "$SID" e3d_list_decisions '{}')")" "not_found" "gated 404"
inject '{"route":"decisions/list","mode":"garbled","count":2}'
assert_eq "$(jq -r '.result.isError' <<< "$(tool on "$SID" e3d_list_decisions '{}')")" "true" "garbled answer is an error"
inject '{"route":"decisions/get","mode":"5xx","count":5}'
assert_eq "$(jq -r '.result.structuredContent.error.code' <<< "$(tool on "$SID" e3d_get_decision "{\"decision_id\":\"$A1\"}")")" "service_unavailable" "5xx"
inject '{"route":"decisions/get","mode":"5xx","count":0}'
echo "ok - gated, garbled and failing billing answers are errors, never data"

# no decision text in the server log
for w in DECQ DECANSWER DECDISSENT DECWHY DECNOTE "Pick a database"; do
  if grep -rqF "$w" "$TMP"/*.log 2>/dev/null; then fail "decision text ($w) reached a server log"; fi
done
echo "ok - no decision text in server logs"
echo "mcp-decisions-hosted: ok"
