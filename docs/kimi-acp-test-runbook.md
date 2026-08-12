# Kimi ACP Adapter — Test Runbook

How to compile and test the v1 Kimi ACP adapter (`agent.kind: kimi`) on a machine that has
a Linux/macOS environment. Target: verify the new `Kimi.AcpClient`, the config changes, and
that the Codex path is untouched.

## 1. Prerequisites

- Linux or macOS (on Windows: WSL2 — `wsl --install` from an elevated PowerShell, then
  reboot, then continue inside the Ubuntu shell).
- `git`.
- [mise](https://mise.jdx.dev/) (recommended; it reads pinned tool versions from
  `elixir/mise.toml`: Erlang/OTP 28, Elixir 1.19.5-otp-28):

```bash
curl https://mise.run | sh
# restart your shell or: eval "$(~/.local/bin/mise activate bash)"
```

Alternative without mise: install Erlang/OTP 28 and Elixir 1.19 via your package manager
or `asdf`; versions must roughly match `elixir/mise.toml`.

## 2. Build

```bash
cd symphony/elixir
mise trust
mise install                 # installs Erlang 28 + Elixir 1.19.5 (first run is slow)
mise exec -- mix setup       # deps + compile
mise exec -- mix build
```

## 3. Run tests

Full suite (must be green, including all pre-existing Codex tests):

```bash
mise exec -- mix test
```

Just the new adapter tests:

```bash
mise exec -- mix test test/symphony_elixir/kimi_acp_client_test.exs
```

Full CI-equivalent checks (format, lint, coverage, dialyzer — dialyzer's first run builds
a PLT and can take a long time):

```bash
mise exec -- make ci
```

## 4. What to check

- `kimi_acp_client_test.exs`: 10 tests — ACP handshake, `session/new` params
  (cwd + mcpServers), prompt content blocks + streamed `session/update` events, mode
  selection via `session/set_config_option` (with `session/set_mode` fallback), permission
  auto-approve (`auto`/`yolo`) vs deny (`default`), workspace-scoped fs reverse-RPCs,
  `session/cancel` on stop, and `kimi:`/`agent.kind` config parsing (4 config tests).
- All pre-existing tests unchanged: the `codex` path must behave byte-identically
  (`agent.kind` defaults to `:codex`).
- `mix format --check-formatted` may flag style nits — run `mix format` and re-test.

## 5. Optional: live dogfood run

Requires `kimi` CLI installed and logged in on the same machine
(`kimi login` once), plus a scratch GitHub repo.

```bash
export GITHUB_TOKEN=...   # Symphony tracker reads
export GH_TOKEN=...       # agent-side gh CLI credential
# follow docs/WORKFLOW.kimi.example.md, then:
./bin/symphony /path/to/your/WORKFLOW.md --port 4000
# dashboard: http://localhost:4000, state API: /api/v1/state
```

Do NOT run `make e2e` — it is the Codex+Linear live test and needs `LINEAR_API_KEY`.

## 6. Reporting issues back

If anything fails, capture:

```bash
mise exec -- mix test 2>&1 | tee mix-test.log
```

and share `mix-test.log` (or just the failing test names + excerpts) — the adapter code can
then be fixed without needing the full environment again.
