# Debate stance: who sides with the verdict

`result.stance` on a finished debate, so a front end can say "3 of 4 models back this answer; GLM differs". Additive and optional: absent when it cannot be read reliably.

```json
{ "version": 1, "with": ["anthropic-api", "openai-api", "gemini-api"], "differs": ["or-glm"], "basis": "dissent" }
```

## Source

`lib/debate/stance.mjs` (`deriveStance`), called from `bin/e3d-mcp` when the result is stored. It reads only what the run already produced: the verdict's `consensus` and `dissent` (`lib/mcp/verdict.js`), the seats that answered the last round, and (when `E3D_MCP_RESULT_ROUNDS=1`) the rounds. No model call, no prompt change, no price change.

- `basis: "unanimous"`: consensus `full` and dissent `none`; everyone is in `with`.
- `basis: "dissent"`: consensus `majority` or `split` and a dissent in which every entry (lines, `;`, bullets) begins with the name of the seats that differ ("GLM would ...", "Claude, GPT and GLM would ..."). Names match the provider id, its family name (Claude, GPT, Gemini, Grok, GLM) and the model id; a name two seats answer to counts for neither. Everyone else is `with`.

## When there is no stance (never guessed)

A seat failed in the run or is missing from the last round; fewer than two seats; the consensus is `unknown` or contradicts the dissent (`full` with a dissent, `majority` with none); the dissent is cut off, absent, or has an entry that does not begin with a known name; another model is named later in the same entry (who differs is no longer clear); every seat is named as differing; a named dissenter's last status is `approved`. Names inside a verbatim quote (after ` | `) are never read.

## Why not the others

- `status: approved|revise` (last round) means "a person would act the same on the others' answers", a self-report that is not the verdict and is missing in round 1 and v3 runs; it is used only to refuse a contradiction.
- `AGREES_WITH` / lib/debate/agreement exist only in the v3 prompt formats, not the hosted default (v2).
- Camps ("Pause: 2 / Keep a small test: 2") need a short stable label per model. The engine has none (free-text positions), and adding one means a prompt change, which is priced. Not derived.

Tests: `tests/debate-stance.sh`, and the finished-run check in `tests/mcp-runserver.sh`.
