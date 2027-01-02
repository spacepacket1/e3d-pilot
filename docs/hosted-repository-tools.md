# Repository tools: trust boundaries and deployment guidance

The MCP server has two kinds of tools. Debate, chat and account tools work on text the caller sends. Repository tools (`e3d_ideas_list`, `e3d_provenance_trace` and every `e3d_pilot_*` tool) take a `repo` path and read or run things on the disk of the machine hosting the server. This page says who may use them and how the server decides.

## Two trust modes

**Local (stdio).** One person runs the server on their own machine, from their own editor. The person is trusted with their own disk. A `repo` is accepted when it is the top level of a git repository that lies inside one of:

1. the `:`-separated list in `E3D_MCP_REPOS`;
2. the workspace folders the editor offers (MCP roots);
3. when neither exists, the git repository the server was started in.

Paths are resolved through symbolic links before the check, so a link cannot lead outside the allowed set. All repository tools, including the older ideas and provenance tools, use this one check.

**Hosted (HTTP, `--http`).** The server serves callers the operator does not control. Repository tools are operator-enforced:

- They are not in the default tool set. They are offered only when `E3D_MCP_HTTP_TOOLS` names them (or is `*`) **and** `E3D_MCP_REPOS` is set. With `*` and no `E3D_MCP_REPOS`, they are neither listed nor callable.
- The allowed set is exactly `E3D_MCP_REPOS`. Workspace roots from a client and the working-directory fallback are never used, and hosted connections do not take part in roots negotiation.
- A key's or token's tool scope can only narrow what the operator lists, never widen it.

## Tenant boundaries

`E3D_MCP_REPOS` is one list for the whole server process. It is not per account. The server has no notion of "this tenant may use this repository". A deployment that serves more than one customer must therefore not list repository tools unless every connection that can reach them is allowed to use every listed repository. Leave them out of `E3D_MCP_HTTP_TOOLS` on shared hosted servers (this is the default).

## What repository tools may read

Run artifacts, manifests, phase summaries, job records and job logs are read from `<repo>/.e3d-pilot/` only. Each read checks that the path stays inside the repository after resolving links, opens the file without following a final link, requires a regular file with one hard link, and reads at most the configured number of bytes. Limits (environment, with defaults): `E3D_MCP_MAX_ARTIFACT_BYTES` 100000, `E3D_MCP_MAX_MANIFEST_BYTES` 1048576, `E3D_MCP_MAX_MANIFEST_ROWS` 2000, `E3D_MCP_MAX_LOG_TAIL_BYTES` 262144, `E3D_MCP_MAX_RECORD_BYTES` 262144, `E3D_MCP_MAX_JOB_RECORDS` 200.

## Assumptions and known limits

- The repository and its `.e3d-pilot` directory are written by the operator's own user. A party that can rewrite directories there while a read is in progress is already in control of the repository; the read narrows but does not eliminate that window.
- A `.e3d-pilot` directory that is itself a link to another location is refused.
- Jobs run `bin/e3d-pilot` with the operator's privileges. Do not expose `e3d_pilot_start`, `e3d_pilot_implement` or `e3d_pilot_execute` to callers who should not be able to spend model credits or change a repository.

Tests: `tests/mcp-repo-authz.sh`, `tests/mcp-artifact-confinement.sh`.
