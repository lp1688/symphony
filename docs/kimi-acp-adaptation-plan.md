# Kimi Code ACP Adaptation Plan

Status: Draft v1
Scope: first working version ("v1") of running Symphony with [Kimi Code CLI](https://www.kimi.com/code/docs/en/) as the coding agent instead of OpenAI Codex.

## Background

Symphony's Elixir reference implementation talks to Codex through a single module,
`lib/symphony_elixir/codex/app_server.ex` — a JSON-RPC 2.0 client over stdio against
`codex app-server`. The only caller is `AgentRunner` (`lib/symphony_elixir/agent_runner.ex`),
through exactly three functions:

- `AppServer.start_session(workspace, worker_host: host)`
- `AppServer.run_turn(session, prompt, issue, on_message: fn)`
- `AppServer.stop_session(session)`

Kimi Code CLI ships an equivalent long-lived protocol mode:
[`kimi acp`](https://www.kimi.com/code/docs/en/kimi-code-cli/reference/kimi-acp.html) —
JSON-RPC over stdin/stdout implementing the open
[Agent Client Protocol](https://agentclientprotocol.com) (the Zed-led standard). ACP covers
the full agent flow Symphony needs: `initialize` → `session/new` (with `cwd` and `mcpServers`)
→ `session/prompt` (streaming `session/update` notifications) → `session/cancel`, plus
`session/request_permission` for approvals.

Because ACP is an open standard with public SDKs and docs, this adaptation replaces a
vendor-private protocol with a documented one, and the same client should later work with
other ACP-compatible agents.

## Goals (v1)

1. `agent.kind: kimi` in `WORKFLOW.md` runs the full orchestration loop (poll → workspace →
   agent turns → continuation/retry) with `kimi acp` as the agent runtime.
2. No behavior change for `agent.kind: codex` (the default).
3. Per-turn events keep flowing to the orchestrator/dashboard so stall detection, token
   display (best effort), and logs keep working.
4. Workspace isolation, hooks, SSH worker hosts, and tracker adapters work unchanged.

## Non-Goals (v1)

- **Symphony-hosted tracker tools** (`linear_graphql`, `github_api`, ...). Today these are
  injected via Codex's proprietary `dynamicTools` extension. ACP has no dynamic tools;
  the v2 plan is to host them as a local MCP server and pass it via `session/new`'s
  `mcpServers`. In v1, workflows that need tracker access must configure their own MCP
  servers or use CLI tools (`gh`, etc.) inside the agent environment.
- Exact Codex sandbox semantics. ACP/Kimi has no `SandboxPolicy` concept; isolation is the
  per-issue workspace plus OS permissions, and approval behavior is governed by Kimi's
  permission mode (see below).
- Token/rate-limit parity. ACP usage events differ; v1 forwards what exists and leaves
  dashboard fields empty otherwise.

## Design

### Configuration

New optional config keys (validated in `Config.Schema`):

```yaml
agent:
  kind: kimi            # codex (default) | kimi
  max_concurrent_agents: 10
  max_turns: 20

kimi:
  command: "kimi acp"   # launched via bash -lc, same as codex.command
  mode: auto            # Kimi permission mode: default | plan | auto | yolo.
                        # "auto" = fully autonomous, never asks; "yolo" = auto-approves
                        # tool calls but may still ask questions. Mapped to
                        # session/set_config_option {configId: "mode"} after session/new
                        # (session/set_mode kept as fallback).
  mcp_servers: []       # optional list passed verbatim to session/new as mcpServers
                        # (http/sse/stdio entries, per ACP spec)
```

`agent.kind` selects the runtime module in `AgentRunner`. The `codex:` section remains
required only when `agent.kind: codex`.

### New module: `SymphonyElixir.Kimi.AcpClient`

`lib/symphony_elixir/kimi/acp_client.ex`, mirroring the `Codex.AppServer` public interface
so `AgentRunner` needs only a dispatch on `agent.kind`:

| Codex app-server           | ACP (`kimi acp`)                                             |
| -------------------------- | ------------------------------------------------------------ |
| `initialize`/`initialized` | `initialize` (protocol version negotiation, capabilities; ACP has no `initialized` follow-up notification) |
| `thread/start` (cwd, sandbox, approvalPolicy, dynamicTools) | `session/new` (`cwd`, `mcpServers`) |
| `turn/start` + stream      | `session/prompt` (content blocks); response arrives at end of turn |
| `turn/completed|failed|cancelled` | `session/prompt` JSON-RPC response (`stopReason`) + error responses |
| `item/*/requestApproval`, `execCommandApproval`, ... | `session/request_permission` (reverse RPC) |
| `item/tool/call` (dynamic tools) | *not available in v1* — see Non-Goals |
| token usage notifications  | `session/update` usage-shaped payloads, best effort |

Client mechanics (same pattern as `Codex.AppServer`):

- Erlang `Port` running `bash -lc "<unset declared secrets> && exec kimi acp"`, `cd` to the
  per-issue workspace, line-based framing, `stderr_to_stdout`.
- SSH worker hosts reuse the existing `SSH.start_port/3` wrapper unchanged.
- Request/response correlation by JSON-RPC `id`; notifications dispatched to the caller's
  `on_message` callback in the same plain-map shape (`%{event: ..., ...}`) the orchestrator
  already consumes.
- Reverse RPCs (`session/request_permission`, `fs/read_text_file`, `fs/write_text_file`)
  must be answered or the agent stalls: v1 answers permissions according to `kimi.mode`
  (allow in `auto`/`yolo`, deny otherwise) and answers `fs/*` from the local filesystem,
  scoped to the workspace.

### `AgentRunner` dispatch

```elixir
runtime = case Config.settings!().agent.kind do
  :kimi -> SymphonyElixir.Kimi.AcpClient
  _     -> SymphonyElixir.Codex.AppServer
end
```

The turn loop, continuation prompts, `max_turns`, and issue-state refresh logic are
runtime-agnostic and stay as-is. Naming (`run_codex_turns`, `:codex_worker_update`) is left
untouched in v1 to keep the diff small; a rename pass is v2 cleanup.

### Orchestrator / dashboard

- Stall detection already keys off "last agent event timestamp"; ACP `session/update`
  traffic feeds it the same way.
- Token usage extraction (`Orchestrator.extract_token_usage/1`) is Codex-shaped; v1 adds a
  tolerant clause for ACP shapes and otherwise reports none.
- `mcpServer/elicitation/request` blocker detection is Codex-specific and simply never
  fires under Kimi.

## Testing

1. **Unit tests** for `Kimi.AcpClient` using the same fake-port/`tool_executor` injection
   style as the existing `AppServer` tests: initialize handshake, session/new params
   (cwd, mcpServers), prompt → streamed updates → stopReason, permission auto-answer,
   best-effort `session/cancel` notification on stop_session (not awaited).
2. **Config tests** for `agent.kind` / `kimi.*` parsing and defaults.
3. **Live smoke check** (manual, requires `kimi` on PATH and a logged-in account):
   drive `kimi acp` over stdio with a raw JSON-RPC script — `initialize`, `session/new`,
   `session/prompt` with "Reply with OK" — and record the actual event shapes; adjust the
   client to match reality.
4. Existing Codex tests must pass unchanged (`mix test`).

## Rollout

1. Land config schema + `Kimi.AcpClient` + `AgentRunner` dispatch behind `agent.kind`.
2. Run the live smoke check; fix event-shape mismatches.
3. Dogfood on a scratch GitHub repo with a Kimi-flavored `WORKFLOW.md` (no tracker tools,
   `gh` CLI for PR/comment flows instead).
4. v2 candidates: internal MCP server hosting tracker tools; rename `codex_*` internals to
   agent-neutral names; usage/rate-limit parity; `SPEC.md` addendum describing the ACP
   runner profile.

## Risks / Open Questions

- ACP surface coverage in `kimi acp` is documented as stable 10/12 + reverse-RPC 4/9;
  `terminal/*` reverse RPCs are not connected, so shell commands always run locally — fine
  for Symphony's trust model, but worth documenting.
- `session/set_config_option {configId: "mode", value}` is confirmed working on
  kimi 0.31.0 (live smoke check); `session/set_mode` is kept only as a fallback path.
- Kimi CLI must be installed and logged in on every worker host (same requirement class as
  `codex` today).
