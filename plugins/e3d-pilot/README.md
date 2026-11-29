# E3D Pilot

Connects Antigravity to the [E3D Pilot](https://pilot.e3d.ai) Streamable HTTP MCP server (`https://pilot.e3d.ai/mcp`) for multi-model debates, peer critique, and consensus building.

## Included Components

- **MCP Server** (`mcp_config.json`): Connects to `https://pilot.e3d.ai/mcp` (`e3d_gallery`, `e3d_list_providers`, `e3d_list_experts`, `e3d_get_expert`, `e3d_quote`, `e3d_debate`, `e3d_investigate`, `e3d_chat_quote`, `e3d_chat`, `e3d_usage`).
- **Skill** (`skills/e3d-pilot-council/SKILL.md`): Step-by-step workflow for running gallery lookups, quotes, expert-lensed debates, and consensus/dissent reporting.
- **Rules** (`rules/AGENTS.md`): Always-on guidelines reserving council runs for decision gates (architecture tradeoffs, security-sensitive diffs, migrations, or stuck loops) while keeping routine edits single-agent.

## Authentication

- **OAuth (recommended)**: Authenticate via **Customizations → Installed → MCP Servers** using your browser.
- **API Key**: Create a capped `e3d_pilot_...` key at <https://pilot.e3d.ai/app/keys> and add `"headers": { "Authorization": "Bearer <your-key>" }` to `mcp_config.json`.
