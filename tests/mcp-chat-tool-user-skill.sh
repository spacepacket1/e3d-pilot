#!/usr/bin/env bash
set -euo pipefail

# `user_skill` on e3d_chat_quote and e3d_chat (cloud docs/skills-mcp-spec.md M3; E3D_MCP_SKILLS_CHAT_HOSTED=1): the switch and what it needs, the surface (byte-identical
# without the switch and for a connection without the read tools), argument checks, the relay, the quote's fail-closed echo, billing's refusals, and that no log line
# carries the skill's name. Billing is the reference stub. No network beyond 127.0.0.1, no real keys, no model.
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
  env STUB_SERVICE_TOKEN="$SVC" STUB_SEED="$TMP/seed.json" STUB_URL_FILE="$TMP/$name.url" STUB_FEATURES="finalize,fetch,authorize-run" STUB_PRICING=1 STUB_AGENT=1 STUB_AGENT_SKILLS=1 STUB_AGENT_CHAT=1 STUB_AGENT_USER_SKILLS=1 "$@" node "$STUB" > "$TMP/$name.out" 2> "$TMP/$name.stub.log" &
  PIDS+=("$!")
  for _ in $(seq 1 100); do [[ -s "$TMP/$name.url" ]] && break; sleep 0.05; done
  URL="$(cat "$TMP/$name.url")"
}
ledger() { curl -fsS -H "authorization: Bearer $SVC" "$URL/_stub/state"; }
inject() { curl -fsS -X POST -H "authorization: Bearer $SVC" -H 'content-type: application/json' -d "$1" "$URL/_stub/agent-inject" > /dev/null; }
bodies() { curl -fsS -H "authorization: Bearer $SVC" "$URL/_stub/chat-bodies"; }
n_agent() { ledger | jq --arg r "$1" '.received["agent_" + $r] // 0'; }

DEBATE="$TMP/stub-debate"
printf '#!/usr/bin/env bash\nexit 0\n' > "$DEBATE"; chmod +x "$DEBATE"
OPTOOLS="e3d_debate,e3d_usage,e3d_list_providers,e3d_list_skills,e3d_get_skill"
start_server() { # start_server <name> [VAR=value ...]   (uses the current $URL)
  local name="$1"; shift
  : > "$TMP/$name.port"
  env E3D_MCP_AUTH_URL="$URL" E3D_MCP_AUTH_SERVICE_TOKEN="$SVC" E3D_MCP_DEBATE_BIN="$DEBATE" TYPESAFE_API_KEY="" E3D_MCP_PRINCIPAL="" E3D_MCP_AUTH_CACHE_SEC=1 E3D_MCP_TIMEOUT_SEC=20 \
    E3D_MCP_AUTH_HEALTH_SEC=1 E3D_MCP_RATE_PER_MIN=100000 E3D_MCP_PRICING=per_token E3D_MCP_CUSTOMER_LIMITS='rounds=2,max_words=300,providers=3' \
    E3D_MCP_STATE_DIR="$TMP/state-$name" E3D_MCP_PORT_FILE="$TMP/$name.port" E3D_MCP_HTTP_TOOLS="$OPTOOLS" E3D_MCP_CHAT_TOOL=1 "$@" "$SERVER" --http --port 0 2>> "$TMP/$name.log" &
  PIDS+=("$!")
  for _ in $(seq 1 100); do [[ -s "$TMP/$name.port" ]] && break; sleep 0.1; done
  [[ -s "$TMP/$name.port" ]] || { cat "$TMP/$name.log" >&2; fail "server $name did not start"; }
}
J=(-H 'content-type: application/json' -H 'accept: application/json')
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"chat-user-skill-test","version":"0"}}}'
mcp() { curl -s -m 60 -X POST "${J[@]}" -H "Authorization: Bearer ${TOK:-$TOK_A}" ${3:+-H "mcp-session-id: $3"} -d "$2" "http://127.0.0.1:$(cat "$TMP/$1.port")/mcp"; }
sid_of() { curl -s -D "$TMP/h" -o "$TMP/init.body" -X POST "${J[@]}" -H "Authorization: Bearer ${TOK:-$TOK_A}" -d "$INIT" "http://127.0.0.1:$(cat "$TMP/$1.port")/mcp"; grep -i '^mcp-session-id:' "$TMP/h" | sed -E 's/^[^:]+: *//' | tr -d '\r'; }
tool() { mcp "$1" "$(jq -nc --arg n "$3" --argjson a "$4" '{jsonrpc:"2.0",id:7,method:"tools/call",params:{name:$n,arguments:$a}}')" "$2"; }
list() { mcp "$1" '{"jsonrpc":"2.0","id":3,"method":"tools/list"}' "$2"; }
code() { jq -r '.result.structuredContent.error.code // "none"' <<< "$1"; }
chat() { jq -nc --arg m "$MSG" --argjson o "$1" '{message:$m,model:"anthropic-api"} + $o'; }
MSG="CHATMARK which one?"
ON=(E3D_MCP_SKILLS_HOSTED=1 E3D_MCP_SKILLS_CHAT_HOSTED=1)

# ---------------------------------------------------------------- refusals to start
out="$(env E3D_MCP_SKILLS_CHAT_HOSTED=yes "$SERVER" --http --port 0 2>&1 </dev/null)" && fail "junk must be refused" || true
assert_contains "$out" "E3D_MCP_SKILLS_CHAT_HOSTED must be unset, 0 or 1"
out="$(env E3D_MCP_SKILLS_CHAT_HOSTED=1 "$SERVER" --http --port 0 2>&1 </dev/null)" && fail "it needs the read tools and the chat tool" || true
assert_contains "$out" "needs E3D_MCP_SKILLS_HOSTED=1 and E3D_MCP_CHAT_TOOL=1"
echo "ok - the switch refuses junk and needs the hosted read tools and the chat tool"

# ---------------------------------------------------------------- who sees the argument
start_stub s1
start_server off E3D_MCP_SKILLS_HOSTED=1
start_server on "${ON[@]}"
SID0="$(sid_of off)"; tl0="$(list off "$SID0")"; init0="$(jq -r .result.instructions "$TMP/init.body")"
SID="$(sid_of on)"; tl="$(list on "$SID")"; init1="$(jq -r .result.instructions "$TMP/init.body")"
assert_not_contains "$tl0" "user_skill" "switch off: no argument"
assert_not_contains "$init0" "user_skill" "switch off: no instruction"
assert_eq "$(jq -c '[.result.tools[] | select(.name | startswith("e3d_chat")) | .inputSchema.properties | has("user_skill")]' <<< "$tl")" "[true,true]" "both chat tools take it"
assert_contains "$init1" "user_skill" "the instruction paragraph"
strip='.result.tools | map(del(.inputSchema.properties.user_skill, .outputSchema.properties.user_skill) | if .name == "e3d_chat_quote" then del(.description) else . end)'
assert_eq "$(jq -c "$strip" <<< "$tl")" "$(jq -c "$strip" <<< "$tl0")" "nothing else changed"
SIDB="$(TOK="$TOK_B" sid_of on)"; initB="$(cat "$TMP/init.body")"; tlB="$(TOK="$TOK_B" list on "$SIDB")"
SIDB0="$(TOK="$TOK_B" sid_of off)"; initB0="$(cat "$TMP/init.body")"
assert_eq "$tlB" "$(TOK="$TOK_B" list off "$SIDB0")" "a connection without the read tools: byte-identical list"
assert_eq "$initB" "$initB0" "and byte-identical initialize"
A='{"user_skill":{"skill":"astronaut"}}'
res="$(TOK="$TOK_B" tool on "$SIDB" e3d_chat_quote "$(chat "$A")")"
assert_eq "$(code "$res")" "invalid_request"; assert_contains "$res" "unknown argument: user_skill"
res="$(tool off "$SID0" e3d_chat_quote "$(chat "$A")")"; assert_contains "$res" "unknown argument: user_skill"
assert_eq "$(n_agent chat/quote)" "0" "nothing reached billing"
echo "ok - only a connection that may read its own skills sees the argument; for others and with the switch off, byte-identical and unknown"

# ---------------------------------------------------------------- arguments
for bad in 'null' '"astronaut"' '[]' '{}' '{"skill":"Bad Name"}' '{"skill":"astronaut","version":"1"}' '{"skill":"astronaut","text":"x"}' '{"id":"astronaut"}'; do
  assert_eq "$(code "$(tool on "$SID" e3d_chat_quote "$(chat "{\"user_skill\":$bad}")")")" "invalid_request" "user_skill $bad"
done
res="$(tool on "$SID" e3d_chat_quote "$(chat '{"user_skill":{"skill":"astronaut"},"skills":["skeptic"]}')")"
assert_eq "$(jq -c '.result.structuredContent.error | [.code,.reason]' <<< "$res")" '["invalid_user_skill","with_builtin"]'
assert_eq "$(n_agent chat/quote)" "0" "nothing invalid reached billing"
echo "ok - malformed references and a mix with built-in skills are refused here"

# ---------------------------------------------------------------- quote, send, retry
q="$(tool on "$SID" e3d_chat_quote "$(chat "$A")")"
assert_eq "$(jq -c .result.structuredContent.user_skill <<< "$q")" '{"name":"astronaut","version":"1.0.0","credits_without":2}' "the quote names the skill: $q"
assert_contains "$(jq -r '.result.content[0].text' <<< "$q")" "With your user's skill astronaut version 1.0.0; 2 credits without it."
QID="$(jq -r .result.structuredContent.quote_id <<< "$q")"
SEND="$(chat "$(jq -nc --arg q "$QID" '{user_skill:{skill:"astronaut"},quote_id:$q,idempotency_key:"key-user-skill-1"}')")"
r1="$(tool on "$SID" e3d_chat "$SEND")"
assert_eq "$(jq -r '.result.isError // false' <<< "$r1")" "false" "send: $r1"
assert_eq "$(tool on "$SID" e3d_chat "$SEND")" "$r1" "a retry returns the stored answer"
assert_eq "$(jq -c '[.[] | .user_skill]' <<< "$(bodies)")" '[{"skill":"astronaut"},{"skill":"astronaut"},{"skill":"astronaut"}]' "billing got the reference as asked"
assert_eq "$(jq -c '[.[] | .principal] | unique' <<< "$(bodies)")" '["acct_a"]' "for the connection's own account"
res="$(tool on "$SID" e3d_chat "$(chat '{"idempotency_key":"key-user-skill-1"}')")"; assert_eq "$(code "$res")" "idempotency_conflict" "the same key without the skill"
q="$(tool on "$SID" e3d_chat_quote "$(chat '{}')")"; assert_eq "$(jq -c '.result.structuredContent | has("user_skill")' <<< "$q")" "false" "a plain quote is as before"
res="$(tool on "$SID" e3d_chat_quote "$(chat '{"user_skill":{"skill":"barista"}}')")"; assert_eq "$(code "$res")" "skill_not_found" "another account's skill"
inject '{"route":"chat/quote","count":1,"status":400,"error":{"code":"invalid_user_skill","message":"x","retryable":false,"reason":"deprecated"}}'
res="$(tool on "$SID" e3d_chat_quote "$(chat "$A")")"; assert_eq "$(jq -c '.result.structuredContent.error | [.code,.reason,.retryable]' <<< "$res")" '["invalid_user_skill","deprecated",false]'
echo "ok - quote, send, idempotent retry, refusals relayed with their reason"

# ---------------------------------------------------------------- a billing that does not confirm the skill, and an older one
start_stub s2 STUB_AGENT_USER_SKILLS=ignore
start_server blind "${ON[@]}"
SIDX="$(sid_of blind)"
res="$(tool blind "$SIDX" e3d_chat_quote "$(chat "$A")")"; assert_eq "$(jq -c '.result.structuredContent.error | [.code, .reason, .retryable]' <<< "$res")" '["invalid_user_skill","not_confirmed",false]' "no echo: refused, not retryable"
start_stub s3 STUB_AGENT_USER_SKILLS=
start_server older "${ON[@]}"
SIDX="$(sid_of older)"
res="$(tool older "$SIDX" e3d_chat_quote "$(chat "$A")")"; assert_eq "$(code "$res")" "invalid_request" "an older billing refuses the field"
grep -l "astronaut\|CHATMARK" "$TMP"/*.log && fail "a log line names the skill or the message" || true
echo "ok - fails closed when billing does not confirm the skill; no skill name in the logs"
echo "mcp-chat-tool-user-skill: ok"
