#!/usr/bin/env bash
set -euo pipefail

# Confined, bounded reads of run artifacts, manifests, phase summaries and job state (lib/mcp/confined-fs.js).
# Synthetic repositories and files only; limits are set low through the environment so nothing large is created.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export E3D_MCP_STATE_DIR="$(mktemp -d)"
SERVER="$ROOT/bin/e3d-mcp"
CLIENT="$ROOT/tests/fixtures/mcp-test-client.mjs"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-assert_eq}: expected [$2], got [$1]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "${3:-assert_contains}: expected to find [$2] in [$1]"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "${3:-assert_not_contains}: unexpected [$2] in [$1]"; }

REPO="$TMP/repo"; mkdir -p "$REPO"; git init -q "$REPO"; REPO="$(cd "$REPO" && pwd -P)"
git -C "$REPO" config user.email t@example.com; git -C "$REPO" config user.name Test
printf '# f\n' > "$REPO/README.md"; git -C "$REPO" add README.md; git -C "$REPO" commit -q -m init
mkdir -p "$REPO/.e3d-pilot/runs/run-ok" "$REPO/.e3d-pilot/mcp-jobs"
OUT="$TMP/outside"; mkdir -p "$OUT"; printf 'OUTSIDE-MARKER\n' > "$OUT/secret.txt"
ENVJ="$(jq -nc --arg r "$REPO" '{E3D_MCP_REPOS:$r, E3D_MCP_MAX_MANIFEST_BYTES:"300", E3D_MCP_MAX_MANIFEST_ROWS:"3", E3D_MCP_MAX_LOG_TAIL_BYTES:"2048", E3D_MCP_MAX_ARTIFACT_BYTES:"4000"}')"
call_tool() { node "$CLIENT" "$(jq -nc --arg s "$SERVER" --argjson env "$ENVJ" --arg n "$1" --argjson a "$2" '{server:$s, env:$env, calls:[{name:$n, arguments:$a}]}')"; }
is_error() { jq -r '.results[0].isError // false'; }
text_of() { jq -r '.results[0].content[0].text'; }
art() { call_tool e3d_pilot_artifact "$(jq -nc --arg r "$REPO" --arg run "$1" --arg n "$2" --argjson x "${3:-{\}}" '{repo:$r, run_id:$run, name:$n} + $x')"; }

RUN="$REPO/.e3d-pilot/runs/run-ok"
# ---- positive: a regular file is read, with the existing truncation semantics ----
printf 'hello findings\n' > "$RUN/findings.md"
out="$(art run-ok findings)"
assert_eq "$(is_error <<< "$out")" "false" "regular artifact readable"
assert_eq "$(jq -r '.results[0].structuredContent.content' <<< "$out")" "$(printf 'hello findings\n')" "content"
assert_eq "$(jq -r '.results[0].structuredContent.truncated' <<< "$out")" "false" "not truncated"
head -c 9000 /dev/zero | tr '\0' 'a' > "$RUN/candidates.md"
out="$(art run-ok candidates '{"max_bytes":1500}')"
assert_eq "$(jq -r '.results[0].structuredContent.bytes_total' <<< "$out")" "9000" "bytes_total is the file size"
assert_eq "$(jq -r '.results[0].structuredContent.truncated' <<< "$out")" "true" "truncated flag"
assert_eq "$(jq -r '.results[0].structuredContent.content | length' <<< "$out")" "1500" "returned bytes honour max_bytes"
out="$(art run-ok candidates '{"max_bytes":100000}')"
assert_eq "$(jq -r '.results[0].structuredContent.content | length' <<< "$out")" "4000" "the operator cap still applies"
out="$(art run-ok list)"; assert_contains "$(text_of <<< "$out")" "findings" "listed"

# ---- negative: links, special files, hard links ----
ln -s "$OUT/secret.txt" "$RUN/spec-draft.md"
out="$(art run-ok spec-draft)"
assert_eq "$(is_error <<< "$out")" "true" "symlink leaving the run is refused"; assert_not_contains "$out" "OUTSIDE-MARKER" "no outside content"
ln -s "$RUN/findings.md" "$RUN/spec-final.md"   # a link that stays inside the repository is also not followed for a final component
out="$(art run-ok list)"; assert_not_contains "$(text_of <<< "$out")" "spec-draft" "an escaping link is not listed"
ln "$OUT/secret.txt" "$RUN/negotiation-log.md"
out="$(art run-ok negotiation-log)"; assert_eq "$(is_error <<< "$out")" "true" "hard-linked file refused"; assert_not_contains "$out" "OUTSIDE-MARKER" "no hard-link content"
mkfifo "$RUN/review-comment.md"
out="$(perl -e 'alarm 20; exec @ARGV' bash -c "$(declare -f art call_tool); ENVJ='$ENVJ' REPO='$REPO' SERVER='$SERVER' CLIENT='$CLIENT'; art run-ok review")"
assert_eq "$(is_error <<< "$out")" "true" "a named pipe is refused without blocking"
# run directory that is a link out of the repository
mkdir -p "$OUT/runs-target"; printf 'OUTSIDE-MARKER\n' > "$OUT/runs-target/findings.md"; ln -s "$OUT/runs-target" "$REPO/.e3d-pilot/runs/run-link"
out="$(art run-link findings)"; assert_eq "$(is_error <<< "$out")" "true" "a run directory that is a link out is refused"; assert_not_contains "$out" "OUTSIDE-MARKER"
# invalid ids
out="$(art '../x' findings)"; assert_eq "$(is_error <<< "$out")" "true" "bad run id"

# ---- manifest and phase summaries ----
mkdir -p "$RUN/e3d-code-state/summaries"
for i in 1 2 3 4 5 6; do printf '2026-01-01T00:00:00Z\tspec.md\t%s\tTitle %s\tprov\tmodel\tx\t0\t0\n' "$i" "$i"; done > "$RUN/e3d-code-state/manifest.tsv"
out="$(art run-ok manifest)"
assert_eq "$(is_error <<< "$out")" "false" "manifest readable"
n="$(jq -r '.results[0].structuredContent.phases | length' <<< "$out")"; [[ "$n" -le 3 ]] || fail "manifest rows are bounded ($n)"
printf 'summary one\n' > "$RUN/e3d-code-state/summaries/phase-1.md"
out="$(art run-ok phase-summary '{"phase":1}')"; assert_contains "$(text_of <<< "$out")" "summary one" "phase summary readable"
ln -s "$OUT/secret.txt" "$RUN/e3d-code-state/summaries/phase-2.md"
out="$(art run-ok phase-summary '{"phase":2}')"; assert_eq "$(is_error <<< "$out")" "true" "phase summary link refused"; assert_not_contains "$out" "OUTSIDE-MARKER"
mkdir -p "$REPO/.e3d-pilot/runs/run-m/e3d-code-state"; ln -s "$OUT/secret.txt" "$REPO/.e3d-pilot/runs/run-m/e3d-code-state/manifest.tsv"
out="$(art run-m manifest)"; assert_not_contains "$out" "OUTSIDE-MARKER" "manifest link refused"

# ---- job records and logs ----
JOBS="$REPO/.e3d-pilot/mcp-jobs"
mkjob() { # mkjob <id> <log_file_in_record>
  jq -nc --arg id "$1" --arg repo "$REPO" --arg log "$2" '{job_id:$id, repo:$repo, kind:"stage", label:"x", args:[], run_id:"run-ok", idea_id:null, state:"succeeded", started_at:"2026-01-01T00:00:00.000Z", finished_at:"2026-01-01T00:00:01.000Z", timeout_ms:1000, log_file:$log, exit_file:($log+".exit"), pid:null, exit_code:0}' > "$JOBS/$1.json"
}
status() { call_tool e3d_pilot_job_status "$(jq -nc --arg r "$REPO" --arg j "$1" '{repo:$r, job_id:$j, tail_lines:50}')"; }
mkjob job-aaa-111111 "$OUT/secret.txt"   # the record names a file outside the jobs directory
printf 'inside log line\n' > "$JOBS/job-aaa-111111.log"
out="$(status job-aaa-111111)"; assert_contains "$out" "inside log line" "the log is the one derived for the job"; assert_not_contains "$out" "OUTSIDE-MARKER" "a path in a stored record is not trusted"
mkjob job-bbb-222222 "$JOBS/job-bbb-222222.log"; ln -s "$OUT/secret.txt" "$JOBS/job-bbb-222222.log"
out="$(status job-bbb-222222)"; assert_not_contains "$out" "OUTSIDE-MARKER" "a log that is a link out is refused"
mkjob job-ccc-333333 "$JOBS/job-ccc-333333.log"
{ for i in $(seq 1 400); do echo "line-$i padding padding padding padding"; done; } > "$JOBS/job-ccc-333333.log"   # ~16 KB, tail limit 2 KB
out="$(status job-ccc-333333)"; assert_contains "$out" "line-400" "the end of a long log is returned"; assert_not_contains "$out" "line-1 " "the start of a long log is not read"
# an oversized job record is not parsed
mkjob job-ddd-444444 "x"; { head -c 400000 /dev/zero | tr '\0' ' '; cat "$JOBS/job-ddd-444444.json"; } > "$TMP/big.json"; mv "$TMP/big.json" "$JOBS/job-ddd-444444.json"
out="$(status job-ddd-444444)"; assert_eq "$(is_error <<< "$out")" "true" "an oversized record is ignored"

# ---- bounded allocation, measured directly on a sparse file (no data is written) ----
node --input-type=module -e "
import { readConfined } from '$ROOT/lib/mcp/confined-fs.js';
import { mkdtempSync, writeFileSync, truncateSync } from 'node:fs';
import { join } from 'node:path';
const d = mkdtempSync(join('$TMP', 'big-'));
writeFileSync(join(d, 'f'), ''); truncateSync(join(d, 'f'), 256 * 1024 * 1024);
const before = process.memoryUsage().arrayBuffers;
const r = await readConfined(d, ['f'], { maxBytes: 4096 });
const grew = process.memoryUsage().arrayBuffers - before;
if (r.buf.length !== 4096 || r.size !== 256 * 1024 * 1024 || !r.truncated) { console.error('bad result'); process.exit(1); }
if (grew > 1024 * 1024) { console.error('allocated ' + grew); process.exit(1); }
" || fail "a read must allocate at most the requested bytes"
echo "mcp-artifact-confinement.sh: ok"
