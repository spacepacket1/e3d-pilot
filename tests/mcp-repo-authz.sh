#!/usr/bin/env bash
set -euo pipefail

# Repository authorization for every repository-scoped MCP tool (legacy ideas/provenance tools included), in both trust
# modes: local stdio (operator list + the client's workspace roots) and hosted HTTP (operator list only). Synthetic repos only.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export E3D_MCP_STATE_DIR="$(mktemp -d)"
SERVER="$ROOT/bin/e3d-mcp"
CLIENT="$ROOT/tests/fixtures/mcp-test-client.mjs"
TMP="$(mktemp -d)"; PIDS=()
trap 'for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-assert_eq}: expected [$2], got [$1]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "${3:-assert_contains}: expected to find [$2] in [$1]"; }

mk_repo() {
  local repo="$TMP/$1"; mkdir -p "$repo"; git init -q "$repo"
  git -C "$repo" config user.email t@example.com; git -C "$repo" config user.name Test
  printf '# fixture\n' > "$repo/README.md"; git -C "$repo" add README.md; git -C "$repo" commit -q -m init
  mkdir -p "$repo/.e3d-pilot"; cp "$ROOT/examples/sample-config.json" "$repo/.e3d-pilot/config.json"
  (cd "$repo" && pwd -P)
}
REPO_A="$(mk_repo allowed)"; REPO_B="$(mk_repo other)"
mkdir -p "$TMP/links"; ln -s "$REPO_B" "$TMP/links/to-other"; ln -s "$REPO_A" "$TMP/links/to-allowed"

call_tool() { # call_tool <env-json> <tool> <args-json> [plan-extra-json]
  node "$CLIENT" "$(jq -nc --arg s "$SERVER" --argjson env "$1" --arg n "$2" --argjson a "$3" --argjson x "${4:-{\}}" '{server:$s, env:$env, calls:[{name:$n, arguments:$a}]} + $x')"
}
is_error() { jq -r '.results[0].isError // false'; }
text_of() { jq -r '.results[0].content[0].text'; }
ENV_A="$(jq -nc --arg r "$REPO_A" '{E3D_MCP_REPOS:$r}')"

# ---- local: every repository-scoped tool applies the operator allowlist ----
LEGACY='e3d_ideas_list e3d_provenance_trace'
for tool in $LEGACY e3d_pilot_config_check e3d_pilot_job_status; do
  args="$(jq -nc --arg r "$REPO_B" '{repo:$r, idea_id:"idea-abc123"}')"
  [[ "$tool" == e3d_pilot_config_check || "$tool" == e3d_pilot_job_status ]] && args="$(jq -nc --arg r "$REPO_B" '{repo:$r}')"
  out="$(call_tool "$ENV_A" "$tool" "$args")"
  assert_eq "$(is_error <<< "$out")" "true" "$tool refuses a repo outside E3D_MCP_REPOS"
  assert_contains "$(text_of <<< "$out")" "outside the allowed" "$tool says why"
  out="$(call_tool "$ENV_A" "$tool" "$(jq -nc --arg r "$TMP/links/to-other" '{repo:$r, idea_id:"idea-abc123"}')")"
  assert_eq "$(is_error <<< "$out")" "true" "$tool refuses a symlink that leads to an unlisted repo"
done
# allowed repo still works, also through a link that resolves inside the allowed root
out="$(call_tool "$ENV_A" e3d_ideas_list "$(jq -nc --arg r "$REPO_A" '{repo:$r}')")"
assert_eq "$(is_error <<< "$out")" "false" "legacy ideas tool works on an allowed repo"
out="$(call_tool "$ENV_A" e3d_ideas_list "$(jq -nc --arg r "$TMP/links/to-allowed" '{repo:$r}')")"
assert_eq "$(is_error <<< "$out")" "false" "a link that resolves to an allowed repo is accepted"
# relative paths and subdirectories are refused (repo must be the top level)
out="$(call_tool "$ENV_A" e3d_ideas_list '{"repo":"relative/path"}')"; assert_eq "$(is_error <<< "$out")" "true" "relative path refused"
mkdir -p "$REPO_A/sub"
out="$(call_tool "$ENV_A" e3d_ideas_list "$(jq -nc --arg r "$REPO_A/sub" '{repo:$r}')")"; assert_eq "$(is_error <<< "$out")" "true" "a subdirectory is not a repository top level"

# ---- local trusted workspace: the client's own roots and the server's working directory still work ----
out="$(call_tool '{}' e3d_ideas_list "$(jq -nc --arg r "$REPO_B" '{repo:$r}')" "$(jq -nc --arg r "$REPO_B" '{capabilities:{roots:{}}, roots:[$r]}')")"
assert_eq "$(is_error <<< "$out")" "false" "a workspace root offered by a local client is trusted"
out="$(call_tool '{}' e3d_ideas_list "$(jq -nc --arg r "$REPO_B" '{repo:$r}')" "$(jq -nc --arg r "$REPO_B" '{cwd:$r}')")"
assert_eq "$(is_error <<< "$out")" "false" "with no list and no roots, the server's own repository is allowed"
out="$(call_tool '{}' e3d_ideas_list "$(jq -nc --arg r "$REPO_A" '{repo:$r}')" "$(jq -nc --arg r "$REPO_B" '{cwd:$r}')")"
assert_eq "$(is_error <<< "$out")" "true" "...and no other repository is"

# ---- hosted: operator list only ----
start() { # start <name> [VAR=value ...]
  local name="$1"; shift
  env E3D_MCP_PORT_FILE="$TMP/$name.port" E3D_MCP_STATE_DIR="$TMP/state-$name" E3D_MCP_HTTP_TOOLS='*' E3D_MCP_AUTH_TOKENS="" "$@" "$SERVER" --http --port 0 2> "$TMP/$name.err" &
  PIDS+=($!)
  for _ in $(seq 1 80); do [[ -s "$TMP/$name.port" ]] && break; sleep 0.1; done
  [[ -s "$TMP/$name.port" ]] || fail "server $name did not start"
}
J=(-H 'content-type: application/json' -H 'accept: application/json')
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"roots":{}},"clientInfo":{"name":"t","version":"0"}}}'
rpc() { # rpc <name> <sid> <json>
  curl -s -m 30 -X POST "${J[@]}" -H "mcp-session-id: $2" -d "$3" "http://127.0.0.1:$(cat "$TMP/$1.port")/mcp"
}
session() { curl -s -m 30 -D "$TMP/h" -o /dev/null -X POST "${J[@]}" -d "$INIT" "http://127.0.0.1:$(cat "$TMP/$1.port")/mcp"; grep -i '^mcp-session-id:' "$TMP/h" | sed -E 's/^[^:]+: *//' | tr -d '\r'; }
names() { jq -r '[.result.tools[].name] | join(",")'; }
tcall() { rpc "$1" "$2" "$(jq -nc --arg n "$3" --argjson a "$4" '{jsonrpc:"2.0",id:9,method:"tools/call",params:{name:$n,arguments:$a}}')"; }

start H0   # every tool listed, but no repositories named by the operator
S0="$(session H0)"
listed="$(rpc H0 "$S0" '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | names)"
[[ "$listed" != *e3d_pilot_* && "$listed" != *e3d_ideas_list* && "$listed" != *e3d_provenance_trace* ]] || fail "hosted without E3D_MCP_REPOS must not list repository tools: $listed"
assert_contains "$listed" "e3d_usage" "other tools stay listed"
for tool in e3d_ideas_list e3d_provenance_trace e3d_pilot_config_check; do
  r="$(tcall H0 "$S0" "$tool" "$(jq -nc --arg r "$REPO_A" '{repo:$r, idea_id:"idea-abc123"}')")"
  assert_contains "$(jq -r '.error.message // .result.content[0].text' <<< "$r")" "unknown tool" "hosted $tool without an operator list is refused as unknown"
done

start H1 E3D_MCP_REPOS="$REPO_A"
S1="$(session H1)"
listed="$(rpc H1 "$S1" '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | names)"
assert_contains "$listed" "e3d_ideas_list" "hosted with an operator list offers the tools"
r="$(tcall H1 "$S1" e3d_ideas_list "$(jq -nc --arg r "$REPO_A" '{repo:$r}')")"
assert_eq "$(jq -r '.result.isError // false' <<< "$r")" "false" "hosted: operator-listed repo allowed"
for tool in e3d_ideas_list e3d_provenance_trace e3d_pilot_job_status; do
  r="$(tcall H1 "$S1" "$tool" "$(jq -nc --arg r "$REPO_B" '{repo:$r, idea_id:"idea-abc123"}')")"
  assert_eq "$(jq -r '.result.isError // false' <<< "$r")" "true" "hosted $tool refuses an unlisted repo"
  assert_contains "$(jq -r '.result.content[0].text' <<< "$r")" "not one of the repositories" "hosted $tool message"
done
# the client declared a roots capability at initialize; a hosted connection ignores it and there is no way to supply roots
r="$(tcall H1 "$S1" e3d_ideas_list "$(jq -nc --arg r "$TMP/links/to-other" '{repo:$r}')")"
assert_eq "$(jq -r '.result.isError // false' <<< "$r")" "true" "hosted: a link to an unlisted repo is refused"
echo "mcp-repo-authz.sh: ok"
