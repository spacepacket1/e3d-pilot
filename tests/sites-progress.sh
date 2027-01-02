#!/usr/bin/env bash
set -euo pipefail

# Live sites progress (docs/live-sites-progress.md): the hostnames each seat's finished web search cited, while a hosted run goes.
# `websearch.mjs hosts`, the stderr tracker (lib/mcp/sites.js), and the real bin/e3d-debate against the fake vendor server
# (tests/fixtures/web-search-fake.mjs). No network, no real keys, no spend. The run listener side is in tests/fixtures/runserver-test.mjs.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
SERVER_PID=""
trap '[[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null || true; rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; }
eq() { [[ "$1" == "$2" ]] || fail "${3:-eq}: expected [$2], got [$1]"; }

# ---- 1. hosts: bare hostnames only ----
cat > "$T/raw.json" <<'JSON'
{"ok":true,"searches":2,"citations":[
 {"url":"https://www.Reuters.com/world/x?token=SECRETQ#frag","title":"TITLE-ONE","excerpt":"PAGETEXT-ONE"},
 {"url":"https://reuters.com/other","title":"dup host","excerpt":"e"},
 {"url":"https://sec.gov/a","title":"T2","excerpt":"e"},
 {"url":"http://192.168.0.1/admin","title":"ip","excerpt":"e"},
 {"url":"javascript:alert(1)","title":"bad","excerpt":"e"},
 {"url":"https://user:pw@news.example.co.uk:8443/p","title":"T3","excerpt":"e"}
]}
JSON
out="$(node "$ROOT/lib/debate/websearch.mjs" hosts "$T/raw.json" anthropic-api 1)"
eq "$out" "@sites anthropic-api reuters.com sec.gov news.example.co.uk" "hosts line"
for bad in SECRETQ TITLE PAGETEXT token pw: 8443 /world; do [[ "$out" != *"$bad"* ]] || fail "the line carries [$bad]"; done
eq "$(node "$ROOT/lib/debate/websearch.mjs" hosts "$T/missing.json" anthropic-api 1)" "" "no sidecar, no line"
echo '{"ok":false,"error":"x","citations":[]}' > "$T/none.json"
eq "$(node "$ROOT/lib/debate/websearch.mjs" hosts "$T/none.json" anthropic-api 1)" "" "no citations, no line"
node -e "const c=Array.from({length:30},(_,i)=>({url:'https://h'+i+'.example/p',title:'t'}));process.stdout.write(JSON.stringify({ok:true,citations:c}))" > "$T/many.json"
n="$(E3D_DEBATE_SEARCH_MAX_CITATIONS=20 node "$ROOT/lib/debate/websearch.mjs" hosts "$T/many.json" xai-api 2 | wc -w | tr -d " ")"
eq "$n" "12" "at most 10 hosts (plus the marker and the provider)"
ok "hosts: bare lowercase hostnames, www stripped, deduplicated, no IPs, no paths, queries, titles or excerpts, at most 10"

# ---- 2. the tracker ----
node --input-type=module -e "
import assert from 'node:assert/strict';
import { createSitesTracker, SITES_LIMITS, sitesEnabled } from '$ROOT/lib/mcp/sites.js';
const t = createSitesTracker();
assert.equal(t.feed('=== Round 1 ===\n@sites anthropic-api reuters.com sec.'), false, 'a split line waits');
assert.equal(t.feed('gov\n@sites openai-api ft.com\n'), true);
assert.deepEqual(t.snapshot(), [{ provider: 'anthropic-api', hosts: ['reuters.com', 'sec.gov'] }, { provider: 'openai-api', hosts: ['ft.com'] }]);
assert.equal(t.feed('@sites anthropic-api reuters.com\n'), false, 'no change');
assert.equal(t.feed('@sites anthropic-api WWW.BBC.co.uk\n'), true);
for (const bad of ['@sites Bad_Name x.com', '@sites anthropic-api http://x.com/p', '@sites anthropic-api 10.0.0.1', '@sites anthropic-api localhost', '@sites anthropic-api a..com', 'sites anthropic-api y.com', '@sites anthropic-api ' + 'a'.repeat(101) + '.com', '@sites ' + 'p'.repeat(65) + ' z.com']) assert.equal(t.feed(bad + '\n'), false, bad);
const u = createSitesTracker();
for (let i = 0; i < 40; i++) u.feed('@sites p' + i + ' a' + i + '.example\n');
assert.equal(u.snapshot().length, SITES_LIMITS.providers, 'providers are bounded');
const v = createSitesTracker();
for (let i = 0; i < 50; i++) v.feed('@sites anthropic-api h' + i + '.example\n');
assert.equal(v.snapshot()[0].hosts.length, SITES_LIMITS.hostsPerProvider, 'hosts per provider are bounded');
const w = createSitesTracker(); w.feed('x'.repeat(10000)); assert.equal(w.feed('@sites a-b c.com\n'), true, 'an unterminated flood is dropped, not kept');
assert.equal(sitesEnabled({}), false); assert.equal(sitesEnabled({ E3D_MCP_SITES_PROGRESS: '1' }), true);
" || fail "tracker"
ok "tracker: split chunks, duplicates, garbage lines, bounds, default off"

# ---- 3. the real e3d-debate: a line per finished searching seat, only with the switch ----
: > "$T/api.log"
node "$ROOT/tests/fixtures/web-search-fake.mjs" "$T/api.log" > "$T/port" &
SERVER_PID=$!
for _ in $(seq 1 50); do [[ -s "$T/port" ]] && break; sleep 0.1; done
PORT="$(cat "$T/port")"; [[ -n "$PORT" ]] || fail "fake server did not start"
BASE="http://127.0.0.1:$PORT"
mkdir -p "$T/tmp"
unset ANTHROPIC_API_KEY_FILE OPENAI_API_KEY_FILE XAI_API_KEY_FILE GEMINI_API_KEY_FILE TYPESAFE_API_KEY E3D_DEBATE_WEB_SEARCH E3D_DEBATE_WEB_SEARCH_PROVIDERS \
  E3D_DEBATE_SEARCH_ALLOW_DOMAINS E3D_DEBATE_SEARCH_DENY_DOMAINS E3D_DEBATE_SEARCH_MAX_PER_CALL E3D_DEBATE_SEARCH_MAX_CITATIONS E3D_DEBATE_DECISION_LOG E3D_MCP_AUTH_URL
export E3D_DEBATE_PROVIDER_RETRY_DELAY=0 E3D_DEBATE_PROVIDER_RETRIES=2
E() {
  env TMPDIR="$T/tmp" ANTHROPIC_API_KEY="sk-ant-SECRETKEY-1234567890" ANTHROPIC_API_BASE_URL="$BASE" ANTHROPIC_API_MODEL=ws-ok \
    OPENAI_API_KEY="sk-oai-SECRETKEY-1234567890" OPENAI_API_BASE_URL="$BASE/v1" OPENAI_API_MODEL=ws-ok "$@"
}
run() { # <out> <extra env...>
  local out="$1"; shift
  E "$@" "$ROOT/bin/e3d-debate" "Which version is current?" --rounds 2 --providers anthropic-api,openai-api --synthesizer anthropic-api --out-dir "$out" > "$out.stdout" 2> "$out.stderr" || { cat "$out.stderr" >&2; fail "debate failed"; }
}
run "$T/on" E3D_DEBATE_SITES_PROGRESS=1
lines="$(grep '^@sites ' "$T/on.stderr" || true)"
[[ -n "$lines" ]] || { cat "$T/on.stderr" >&2; fail "no @sites line"; }
grep -q '^@sites anthropic-api .*good.example' <<< "$lines" || fail "anthropic-api hosts: $lines"
grep -q '^@sites openai-api ' <<< "$lines" || fail "openai-api hosts: $lines"
eq "$(grep -c '^@sites anthropic-api ' <<< "$lines")" "2" "one line per seat per round"
for bad in QUERYSECRET utm token=abc "https://" "/a" "Good page" ENCRYPTEDPAGETEXT SECRETKEY; do [[ "$lines" != *"$bad"* ]] || fail "a @sites line carries [$bad]"; done
run "$T/off"
grep -q '^@sites ' "$T/off.stderr" && fail "without the switch no @sites line is written"
eq "$(cat "$T/on.stdout")" "$(cat "$T/off.stdout")" "the verdict is the same with and without the switch"
ok "e3d-debate: one @sites line per finished searching seat and round, hostnames only, only with E3D_DEBATE_SITES_PROGRESS=1"
echo "sites-progress: all passed"
