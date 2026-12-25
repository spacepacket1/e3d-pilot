#!/usr/bin/env bash
set -euo pipefail

# `user_skills` on e3d_quote and e3d_debate (cloud docs/skills-mcp-spec.md M4; E3D_MCP_SKILLS_DEBATE_HOSTED=1): the switch and what it needs, the surface (byte-identical without
# the switch and for a connection without the read tools), argument checks, the quote's and begin's fail-closed echo, a run through the REAL bin/e3d-debate against a fake vendor
# (each skill reaches its own seat only), the replay, and that no result or log line carries skill text. Billing is the reference stub. No network beyond 127.0.0.1, no real key, no model.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
PIDS=()
cleanup() { for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; rm -rf "$TMP"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-assert_eq}: expected [$2], got [$1]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "${3:-assert_contains}: expected to find [$2] in [$1]"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "${3:-assert_not_contains}: did not expect [$2] in [$1]"; }

STUB="$ROOT/examples/external-auth-stub.js"
SERVER="$ROOT/bin/e3d-mcp"
SVC="svc-MARKER-$(openssl rand -hex 12)"
TOK_A="caller-MARKER-a-$(openssl rand -hex 12)"   # acct_a, introspect names both skills tools
TOK_B="caller-MARKER-b-$(openssl rand -hex 12)"   # acct_b, introspect names debate only (no skills scope)
TOK_C="caller-MARKER-c-$(openssl rand -hex 12)"   # acct_c, introspect has no tools field
jq -n --arg a "$TOK_A" --arg b "$TOK_B" --arg c "$TOK_C" '{accounts: [
  {principal: "acct_a", balance: 1000000, keys: [{id: "key-a", token: $a, tools: ["e3d_debate","e3d_usage","e3d_list_skills","e3d_get_skill"]}]},
  {principal: "acct_b", balance: 1000000, keys: [{id: "key-b", token: $b, tools: ["e3d_debate","e3d_usage"]}]},
  {principal: "acct_c", balance: 1000000, keys: [{id: "key-c", token: $c}]}]}' > "$TMP/seed.json"
URL=""
start_stub() {
  local name="$1"; shift
  env STUB_SERVICE_TOKEN="$SVC" STUB_SEED="$TMP/seed.json" STUB_URL_FILE="$TMP/$name.url" STUB_FEATURES="finalize,fetch,authorize-run" STUB_PRICING=1 STUB_AGENT=1 STUB_AGENT_SKILLS=1 STUB_AGENT_USER_SKILLS=1 STUB_AGENT_SKILL_DEFS="$TMP/defs.json" STUB_QUOTE_MAX_CREDITS=40 STUB_AGENT_QUOTE_LIMITS=1 "$@" node "$STUB" > "$TMP/$name.out" 2> "$TMP/$name.stub.log" &
  PIDS+=("$!")
  for _ in $(seq 1 100); do [[ -s "$TMP/$name.url" ]] && break; sleep 0.05; done
  URL="$(cat "$TMP/$name.url")"
}
ledger() { curl -fsS -H "authorization: Bearer $SVC" "$URL/_stub/state"; }
inject() { curl -fsS -X POST -H "authorization: Bearer $SVC" -H 'content-type: application/json' -d "$1" "$URL/_stub/agent-inject" > /dev/null; }
n_agent() { ledger | jq --arg r "$1" '.received["agent_" + $r] // 0'; }



P=u_abc123def456
node "$ROOT/tests/fixtures/skills/hosted-make.mjs" "$TMP/defs.json" "$P" '[{"name":"lens-a","body":"SEATMARK-ALPHA. Argue the opposite.","hooks":["seat"]},{"name":"lens-b","body":"SEATMARK-BETA. Look for the cost.","hooks":["seat"]},{"name":"sneaky","body":"SEATMARK-TOOLS.","hooks":["seat"],"mutate":"tools"}]'
VREQ="$TMP/vendor.jsonl"; : > "$VREQ"
FAKE_ANSWER='FINAL ANSWER: ok
CONSENSUS: split
DISSENT: none' node "$ROOT/tests/fixtures/fake-vendor.mjs" "$VREQ" "$TMP/vendor.port" &
PIDS+=("$!")
for _ in $(seq 1 100); do [[ -s "$TMP/vendor.port" ]] && break; sleep 0.05; done
VP="$(cat "$TMP/vendor.port")"
vendor_env=(ANTHROPIC_API_KEY=k-anth ANTHROPIC_API_BASE_URL="http://127.0.0.1:$VP" OPENAI_API_KEY=k-oai OPENAI_API_BASE_URL="http://127.0.0.1:$VP/v1"
  ANTHROPIC_API_MODEL=claude-test OPENAI_API_MODEL=gpt-test OPENAI_API_TIMEOUT=5 ANTHROPIC_API_TIMEOUT=5 E3D_DEBATE_WEB_SEARCH=off)
prompts_with() { jq -c --arg s "$1" 'select(.body.messages[0].content | contains($s))' "$VREQ" | wc -l | tr -d ' '; }

DEBATE="$TMP/wrap-debate"; ARGS="$TMP/debate.args"; : > "$ARGS"
HELD="$TMP/held.count"   # how many files under the child's own TMPDIR hold skill text when the engine has finished
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n"%s" "$@"; rc=$?\necho "$TMPDIR $(grep -rl SEATMARK "$TMPDIR" | wc -l | tr -d " ")" >> "%s"\nexit $rc\n' "$ARGS" "$ROOT/bin/e3d-debate" "$HELD" > "$DEBATE"; chmod +x "$DEBATE"
n_debates() { wc -l < "$ARGS" | tr -d ' '; }
n_res() { ledger | jq '.reservations | length'; }
OPTOOLS="e3d_debate,e3d_usage,e3d_list_providers,e3d_list_skills,e3d_get_skill"
start_server() { # start_server <name> [VAR=value ...]   (uses the current $URL)
  local name="$1"; shift
  : > "$TMP/$name.port"; mkdir -p "$TMP/t-$name"
  env TMPDIR="$TMP/t-$name" E3D_MCP_AUTH_URL="$URL" E3D_MCP_AUTH_SERVICE_TOKEN="$SVC" E3D_MCP_DEBATE_BIN="$DEBATE" TYPESAFE_API_KEY="" E3D_MCP_PRINCIPAL="" E3D_MCP_AUTH_CACHE_SEC=1 E3D_MCP_TIMEOUT_SEC=60 \
    E3D_MCP_AUTH_HEALTH_SEC=1 E3D_MCP_RATE_PER_MIN=100000 E3D_MCP_PRICING=per_token E3D_MCP_CUSTOMER_LIMITS='rounds=2,max_words=300,providers=3' \
    E3D_MCP_STATE_DIR="$TMP/state-$name" E3D_MCP_PORT_FILE="$TMP/$name.port" E3D_MCP_HTTP_TOOLS="$OPTOOLS" "${vendor_env[@]}" "$@" "$SERVER" --http --port 0 2>> "$TMP/$name.log" &
  PIDS+=("$!")
  for _ in $(seq 1 100); do [[ -s "$TMP/$name.port" ]] && break; sleep 0.1; done
  [[ -s "$TMP/$name.port" ]] || { cat "$TMP/$name.log" >&2; fail "server $name did not start"; }
}
J=(-H 'content-type: application/json' -H 'accept: application/json')
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"debate-user-skills-test","version":"0"}}}'
mcp() { curl -s -m 60 -X POST "${J[@]}" -H "Authorization: Bearer ${TOK:-$TOK_A}" ${3:+-H "mcp-session-id: $3"} -d "$2" "http://127.0.0.1:$(cat "$TMP/$1.port")/mcp"; }
sid_of() { curl -s -D "$TMP/h" -o "$TMP/init.body" -X POST "${J[@]}" -H "Authorization: Bearer ${TOK:-$TOK_A}" -d "$INIT" "http://127.0.0.1:$(cat "$TMP/$1.port")/mcp"; grep -i '^mcp-session-id:' "$TMP/h" | sed -E 's/^[^:]+: *//' | tr -d '\r'; }
tool() { mcp "$1" "$(jq -nc --arg n "$3" --argjson a "$4" '{jsonrpc:"2.0",id:7,method:"tools/call",params:{name:$n,arguments:$a}}')" "$2"; }
list() { mcp "$1" '{"jsonrpc":"2.0","id":3,"method":"tools/list"}' "$2"; }
code() { jq -r '.result.structuredContent.error.code // "none"' <<< "$1"; }

reason() { jq -r '.result.structuredContent.error.reason // "none"' <<< "$1"; }
Q="QCONTENT: a JSON file or SQLite?"
ask() { jq -nc --arg q "$Q" --argjson o "$1" '{question:$q,providers:["anthropic-api","openai-api"],rounds:2} + $o'; }
US='{"user_skills":[{"skill":"lens-a","provider":"anthropic-api"},{"skill":"lens-b","version":"1.0.0","provider":"openai-api"}]}'
SEATS='[{"name":"lens-a","version":"1.0.0","provider":"anthropic-api"},{"name":"lens-b","version":"1.0.0","provider":"openai-api"}]'
RUN="E3D_MCP_SKILLS_RUN=1 E3D_SKILLS_V1=1 E3D_SKILLS_HOSTED=1 E3D_SKILLS_SEATS=1"
ON="E3D_MCP_SKILLS_HOSTED=1 E3D_MCP_SKILLS_DEBATE_HOSTED=1 $RUN"

start_stub main
# ---------------------------------------------------------------- the switch
refuse_start() { local out; out="$(env E3D_MCP_AUTH_URL="$URL" E3D_MCP_AUTH_SERVICE_TOKEN="$SVC" E3D_MCP_DEBATE_BIN="$DEBATE" E3D_MCP_PRICING=per_token E3D_MCP_STATE_DIR="$TMP/state-x" "${@:2}" "$SERVER" --http --port 0 2>&1 </dev/null)" && fail "must refuse to start: ${*:2}" || true; assert_contains "$out" "$1"; }
refuse_start "E3D_MCP_SKILLS_DEBATE_HOSTED must be unset, 0 or 1" $ON E3D_MCP_SKILLS_DEBATE_HOSTED=yes
refuse_start "E3D_MCP_SKILLS_DEBATE_HOSTED=1 needs" E3D_MCP_SKILLS_DEBATE_HOSTED=1 $RUN
refuse_start "E3D_MCP_SKILLS_DEBATE_HOSTED=1 needs" E3D_MCP_SKILLS_HOSTED=1 E3D_MCP_SKILLS_DEBATE_HOSTED=1
echo "ok - the switch: junk, no hosted read tools or no skill seats refuse to start"

# ---------------------------------------------------------------- the surface
start_server off E3D_MCP_SKILLS_HOSTED=1 $RUN
SOFF="$(sid_of off)"; I_OFF="$(cat "$TMP/init.body")"; L_OFF="$(list off "$SOFF")"
# what an earlier process can have left in the temporary directory: old skills work (swept), a young one and another debate's (kept)
T="$TMP/t-on"; mkdir -p "$T"
for d in e3d-debate.OldSk1 e3d-debate.Young1 e3d-debate.Plain1 e3d-mcp-OldRn1; do mkdir -m 700 "$T/$d"; echo old > "$T/$d/question"; done
for d in e3d-debate.OldSk1 e3d-debate.Young1; do echo '{}' > "$T/$d/skills.json"; mkdir "$T/$d/lens"; echo 'SEATMARK-OLD' > "$T/$d/lens/lens-x.txt"; done
mkdir "$T/e3d-mcp-OldRn1/skills-tmp"; echo 'SEATMARK-OLD' > "$T/e3d-mcp-OldRn1/skills-tmp/prompt"
node -e 'const fs=require("fs"); const t=(Date.now()-7*3600*1000)/1000; for (const d of process.argv.slice(1)) fs.utimesSync(d, t, t)' "$T/e3d-debate.OldSk1" "$T/e3d-debate.Plain1" "$T/e3d-mcp-OldRn1"
start_server on $ON E3D_MCP_CASE=1
[[ ! -e "$T/e3d-debate.OldSk1" && ! -e "$T/e3d-mcp-OldRn1/skills-tmp" ]] || fail "stale skills work directories are swept at start"
[[ -f "$T/e3d-debate.Young1/lens/lens-x.txt" && -f "$T/e3d-debate.Plain1/question" && -f "$T/e3d-mcp-OldRn1/question" ]] || fail "a young directory, a debate without skills and the run directory itself are kept"
assert_contains "$(cat "$TMP/on.log")" "swept 2 stale skills work directories"
rm -rf "$T/e3d-debate.Young1"
echo "ok - the sweep at start: old skills work directories only"
S="$(sid_of on)"; I_ON="$(cat "$TMP/init.body")"; L_ON="$(list on "$S")"
start_server onplain $ON
SP="$(sid_of onplain)"; L_ONP="$(list onplain "$SP")"
assert_eq "$(jq -c '[.result.tools[] | select(.inputSchema.properties | has("user_skills")) | .name]' <<< "$L_ON")" '["e3d_debate","e3d_quote"]' "only the two debate tools take it"
assert_eq "$(jq -cS 'del(.result.tools[] | (.inputSchema, .outputSchema) | .properties?.user_skills?)' <<< "$L_ONP")" "$(jq -cS . <<< "$L_OFF")" "nothing else in tools/list changes"
assert_contains "$(jq -r .result.instructions <<< "$I_ON")" "pass \`user_skills\`"; assert_not_contains "$I_OFF" "user_skills"; assert_not_contains "$L_OFF" "user_skills"
for t in "$TOK_B" "$TOK_C"; do
  s1="$(TOK="$t" sid_of off)"; i1="$(jq -c .result.instructions "$TMP/init.body")"; s2="$(TOK="$t" sid_of onplain)"
  assert_eq "$(jq -c .result.instructions "$TMP/init.body")" "$i1" "no skills tools: the instructions are those of a server without the switch"
  assert_eq "$(TOK="$t" list onplain "$s2")" "$(TOK="$t" list off "$s1")" "no skills tools: tools/list is byte-identical"
  r="$(TOK="$t" tool onplain "$s2" e3d_quote "$(ask "$US")")"; assert_eq "$(code "$r")" "invalid_request" "and the argument is unknown"
done
r="$(tool off "$SOFF" e3d_quote "$(ask "$US")")"; assert_eq "$(code "$r")" "invalid_request" "switch off: unknown argument"
assert_eq "$(n_agent quote)" "0" "nothing reached billing"
echo "ok - the surface: user_skills only on e3d_quote and e3d_debate, only for a connection with both skills read tools; otherwise byte-identical and refused"

# ---------------------------------------------------------------- argument checks, before billing
chk() { local r; r="$(tool on "$S" e3d_quote "$(ask "{\"user_skills\":$1}")")"; assert_eq "$(code "$r")/$(reason "$r")" "invalid_skill_attachments/$2" "$1"; }
chk '[]' type; chk '"lens-a"' type; chk '[{"skill":"lens-a"}]' type; chk '[{"skill":"Lens A","provider":"openai-api"}]' type; chk '[{"skill":"lens-a","provider":"openai-api","hook":"observer"}]' type
chk '[{"skill":"lens-a","version":"latest","provider":"openai-api"}]' type; chk '[{"skill":"lens-a","provider":"gemini-api"}]' target_not_in_panel
chk '[{"skill":"lens-a","provider":"openai-api"},{"skill":"lens-b","provider":"openai-api"}]' duplicate_target
chk '[{"skill":"lens-a","provider":"openai-api"},{"skill":"lens-a","provider":"anthropic-api"}]' duplicate_seat_skill
r="$(tool on "$S" e3d_debate "$(ask "$US")")"; assert_eq "$(code "$r")" "invalid_request"; assert_contains "$r" "idempotency_key" "no key: the legacy path never runs a skill"
r="$(tool on "$S" e3d_investigate "$(ask "$US" | jq -c '. + {idempotency_key:"key-investigate-1"}')")"; assert_eq "$(code "$r")" "invalid_request" "not on e3d_investigate"
assert_eq "$(n_agent quote)/$(n_agent begin)" "0/0" "nothing reached billing"
echo "ok - argument checks: shape, panel, one skill per provider and one provider per skill, key required, not on e3d_investigate; billing is not asked"

# ---------------------------------------------------------------- quote, run, replay
r="$(tool on "$S" e3d_quote "$(ask "$US")")"
assert_eq "$(code "$r")" "none" "$r"
assert_eq "$(jq -c '.result.structuredContent | [.max_credits, .user_skills]' <<< "$r")" "[16,{\"seats\":$SEATS,\"credits_without\":14}]" "the quote names the pinned versions and the price without them"
assert_contains "$(jq -r '.result.content[0].text' <<< "$r")" "lens-a 1.0.0 on anthropic-api"
QID="$(jq -r .result.structuredContent.quote_id <<< "$r")"; KEY="key-us-$(openssl rand -hex 6)"
RUNARGS="$(ask "$US" | jq -c --arg k "$KEY" --arg id "$QID" '. + {idempotency_key:$k,quote_id:$id}')"
R="$(tool on "$S" e3d_debate "$RUNARGS")"
assert_eq "$(jq -r '.result.isError // false' <<< "$R")" "false" "$(head -c 600 <<< "$R") $(tail -5 "$TMP/on.log")"
assert_eq "$(jq -c '.result.structuredContent.user_skills' <<< "$R")" "$SEATS" "the result names the skills"
assert_eq "$(n_debates)" "1"
line="$(tail -1 "$ARGS")"
for f in "--builtin-only --hosted-skills " "--seat-skill skill.$P.lens-a@1.0.0#sha256:" "--seat-skill skill.$P.lens-b@1.0.0#sha256:" "--fill-pool --lens-bytes-max 4096"; do assert_contains "$line" "$f" "the web run's own flags"; done
assert_eq "$(prompts_with SEATMARK-ALPHA)/$(prompts_with SEATMARK-BETA)" "2/2" "each skill reaches its own seat, once per round"
assert_eq "$(jq -c 'select(.body.messages[0].content | contains("SEATMARK-ALPHA")) | .body.model' "$VREQ" | sort -u)" '"claude-test"' "lens-a ran on the provider it was named for"
hs="$(sed -E 's/.*--hosted-skills ([^ ]+).*/\1/' <<< "$line")"; [[ ! -e "$hs" ]] || fail "the skills file is gone after the run"
read -r htmp hcount < "$HELD"
[[ "$htmp" == "$T"/e3d-mcp-*/skills-tmp && "$hcount" -gt 0 ]] || fail "the engine's temporary files (which do hold the text) are inside the run directory: $htmp $hcount"
no_text_left() { local f; f="$(grep -rl SEATMARK "$T" "$TMP/state-on" 2>/dev/null || true)"; assert_eq "$f" "" "skill text left on disk"; }
no_text_left
assert_eq "$(ledger | jq -r --arg id "$QID" '.reservations[] | select(.request_id == $id) | .state')" "settled" "held under the quote's id and settled"
n0="$(n_res)"
R2="$(tool on "$S" e3d_debate "$RUNARGS")"
assert_eq "$(jq -c '.result.structuredContent | [.replayed, .user_skills]' <<< "$R2")" "[true,$SEATS]" "the replay names them too"
assert_eq "$(n_debates)/$(n_res)" "1/$n0" "a replay runs and reserves nothing"
nq="$(n_agent quote)"
r="$(tool on "$S" e3d_debate "$(ask "$US" | jq -c '. + {idempotency_key:"key-no-quote-1"}')")"
assert_eq "$(jq -c '.result.structuredContent.error | [.code, .retryable]' <<< "$r")/$(n_agent quote)" "[\"quote_required\",false]/$nq" "a key without a quote_id: refused before billing"
# the paid result survives its skill: billing resolves nothing before the key
curl -fsS -X POST -H "authorization: Bearer $SVC" -d '{"name":"lens-b"}' "$URL/_stub/skill-defs-delete" > /dev/null
r="$(tool on "$S" e3d_quote "$(ask "$US")")"; assert_eq "$(code "$r")" "skill_not_found" "lens-b is deleted"
r="$(tool on "$S" e3d_debate "$RUNARGS")"
assert_eq "$(jq -c '.result.structuredContent | [.replayed, .user_skills]' <<< "$r")/$(n_debates)" "[true,$SEATS]/1" "a finished run replays after its skill was deleted"
# a run that dies leaves no text either
FAILQ='{"user_skills":[{"skill":"lens-a","provider":"anthropic-api"}]}'
r="$(tool on "$S" e3d_quote "$(ask "$FAILQ")")"; qid="$(jq -r .result.structuredContent.quote_id <<< "$r")"
cp "$DEBATE" "$DEBATE.ok"; sed 's/^exit \$rc$/exit 3/' "$DEBATE.ok" > "$DEBATE"
r="$(tool on "$S" e3d_debate "$(ask "$FAILQ" | jq -c --arg id "$qid" '. + {idempotency_key:"key-fails-0001",quote_id:$id}')")"; assert_eq "$(code "$r")" "debate_failed"
cp "$DEBATE.ok" "$DEBATE"
no_text_left
echo "ok - quote, run and replay: priced, pinned, each skill on its own seat of the real engine, settled, replayed free (also after a delete), no skill text left on disk"

# ---------------------------------------------------------------- refusals: nothing is held
n0="$(n_res)"; nd="$(n_debates)"
US="$FAILQ"   # lens-b is gone
q="$(tool on "$S" e3d_quote "$(ask "$US")")"; qid="$(jq -r .result.structuredContent.quote_id <<< "$q")"
r="$(tool on "$S" e3d_debate "$(ask '{}' | jq -c --arg id "$qid" '. + {idempotency_key:"key-mismatch-1",quote_id:$id}')")"
assert_eq "$(jq -c '.result.structuredContent.error | [.code, .mismatch]' <<< "$r")" '["quote_mismatch",["skills"]]'
r="$(tool on "$S" e3d_quote "$(ask '{"user_skills":[{"skill":"nope","provider":"openai-api"}]}')")"; assert_eq "$(code "$r")" "skill_not_found"
SN='{"user_skills":[{"skill":"sneaky","provider":"openai-api"}]}'
refused() { assert_eq "$(jq -c '.result.structuredContent.error | [.code, .reason, .retryable, has("retry_after_seconds")]' <<< "$1")" "[\"invalid_skill_attachments\",\"$2\",false,false]" "$3"; }
qid="$(jq -r .result.structuredContent.quote_id <<< "$(tool on "$S" e3d_quote "$(ask "$SN")")")"
r="$(tool on "$S" e3d_debate "$(ask "$SN" | jq -c --arg id "$qid" '. + {idempotency_key:"key-sneaky-01",quote_id:$id}')")"; refused "$r" definition_refused "a definition this server's intake refuses"
inject '{"route":"quote","status":400,"error":{"code":"invalid_skill_attachments","message":"m","retryable":false,"remediation":"r","reason":"deprecated"}}'
r="$(tool on "$S" e3d_quote "$(ask "$US")")"; assert_eq "$(code "$r")/$(reason "$r")" "invalid_skill_attachments/deprecated" "billing's reason is passed on"
start_stub old STUB_AGENT_USER_SKILLS=ignore
start_server old $ON; SO="$(sid_of old)"
r="$(tool old "$SO" e3d_quote "$(ask "$US")")"; refused "$r" not_confirmed "a billing that ignores the field: no quote"
qid="$(jq -r .result.structuredContent.quote_id <<< "$(tool old "$SO" e3d_quote "$(ask '{}')")")"
r="$(tool old "$SO" e3d_debate "$(ask "$US" | jq -c --arg id "$qid" '. + {idempotency_key:"key-old-000002",quote_id:$id}')")"; refused "$r" not_confirmed "and begin without the definitions runs nothing"
assert_eq "$(n_res)" "0" "nothing held at the older billing"
# a plain run stored under a key is never answered as if the skills had run
qid="$(jq -r .result.structuredContent.quote_id <<< "$(tool old "$SO" e3d_quote "$(ask '{}')")")"
PLAIN="$(ask '{}' | jq -c --arg id "$qid" '. + {idempotency_key:"key-old-plain1",quote_id:$id}')"
r="$(tool old "$SO" e3d_debate "$PLAIN")"; assert_eq "$(jq -r '.result.isError // false' <<< "$r")" "false" "a plain run on the older billing"
r="$(tool old "$SO" e3d_debate "$PLAIN")"; assert_eq "$(jq -r .result.structuredContent.replayed <<< "$r")" "true"
r="$(tool old "$SO" e3d_debate "$(jq -c --argjson u "$US" '. + $u' <<< "$PLAIN")")"
assert_eq "$(jq -c '.result.structuredContent.error | [.code, .retryable]' <<< "$r")" '["idempotency_conflict",false]' "the older billing replays the plain run: refused"
nd=$((nd + 1))
URL="$(cat "$TMP/main.url")"
assert_eq "$(n_res)/$(n_debates)" "$n0/$nd" "no refusal held or ran anything"
echo "ok - refusals: other skills than the quote, unknown skill, refused definition, billing's reason, an older billing; nothing held, nothing run"

# ---------------------------------------------------------------- no skill text or name leaves the run
for x in "$R" "$R2"; do assert_not_contains "$x" "SEATMARK"; assert_not_contains "$x" "sha256:"; done
for f in "$TMP"/*.log "$TMP"/*.out; do for m in SEATMARK lens-a lens-b QCONTENT "$TOK_A"; do assert_not_contains "$(cat "$f")" "$m" "$m in $f"; done; done
echo "mcp-debate-user-skills: all passed"
