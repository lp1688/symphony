# Kimi WORKFLOW.md example (dogfooding)

A Kimi-flavored workflow for the ACP adapter (`agent.kind: kimi`). Unlike
`elixir/WORKFLOW.md` (Linear + Codex dynamic tools), this example targets **GitHub Issues**
and assumes the v1 ACP limitations:

- No Symphony-hosted tracker tools (`github_api` etc.) — the agent uses the `gh` CLI
  instead. Symphony strips the tracker token (`GITHUB_TOKEN`) from the agent child env, so
  give the agent its own credential via `GH_TOKEN` on the host (read by `gh` automatically).
- GitHub Issues only has `open`/`closed` states, so workflow stages are expressed with
  labels: `symphony:in-progress`, `symphony:human-review`, `symphony:rework`.
- `symphony:human-review` is wired as a `tracker.pause_labels` entry: paused issues are
  not dispatched for new work, and a running agent stops when the label appears.

Copy the `WORKFLOW.md` below into your target repo, adjust the marked values, and start
Symphony with it:

```bash
export GITHUB_TOKEN=...   # Symphony tracker reads (stripped from the agent)
export GH_TOKEN=...       # agent-side gh CLI credential (visible to the agent)
./bin/symphony /path/to/WORKFLOW.md --port 4000
```

---

## WORKFLOW.md

````md
---
tracker:
  kind: github
  provider:
    repo: "YOUR-NAME/YOUR-SCRATCH-REPO"   # <-- change me
    token: $GITHUB_TOKEN
  required_labels:
    - symphony                             # only dispatch issues you opt in
  pause_labels:
    - symphony:human-review                # paused: not dispatched; running agent stops
  active_states: [open]
  terminal_states: [closed]
polling:
  interval_ms: 15000
workspace:
  root: ~/symphony-workspaces
hooks:
  after_create: |
    git clone --depth 1 https://github.com/YOUR-NAME/YOUR-SCRATCH-REPO.git .
agent:
  kind: kimi
  max_concurrent_agents: 3
  max_turns: 20
kimi:
  command: kimi acp
  mode: auto
# NOTE: turn/read timeouts are currently shared from the `codex:` section
# (codex.turn_timeout_ms, codex.read_timeout_ms); defaults apply when omitted.
---

You are working on GitHub issue {{ issue.identifier }} in an unattended orchestration
session driven by Symphony + Kimi Code (ACP).

{% if attempt %}
Follow-up context:
- This is follow-up attempt #{{ attempt }}. Resume from the current workspace state
  instead of restarting from scratch.
{% endif %}

Issue context:
Identifier: {{ issue.identifier }}
Title: {{ issue.title }}
State: {{ issue.state }}
Labels: {{ issue.labels }}
URL: {{ issue.url }}

Description:
{% if issue.description %}
{{ issue.description }}
{% else %}
No description provided.
{% endif %}

## Ground rules

1. This session is unattended. Never ask a human for follow-up actions; your final
   message reports completed work and blockers only.
2. Work only inside this workspace directory. Do not touch any other path.
3. Use the `gh` CLI for all GitHub operations (issue comments, labels, PRs). `gh` is
   authenticated via the environment; do not print or exfiltrate tokens.
4. Stop early only for a true external blocker (missing tool, auth, or permission).
   Record the blocker in the workpad and apply the `symphony:human-review` label with a
   short blocker brief.

## Workflow stages (labels, since GitHub has only open/closed)

- (no stage label) -> queued: add `symphony:in-progress` before starting work.
- `symphony:in-progress` -> implementation underway.
- `symphony:human-review` -> PR attached and validated; waiting on human approval.
- `symphony:rework` -> reviewer requested changes; reset approach and redo.
- Issue closed -> terminal; do nothing and shut down.

## Step 1: Kickoff

1. Add the `symphony:in-progress` label to the issue.
2. Find or create exactly one persistent workpad comment on the issue, headed
   `## Workpad` (use `gh issue view --comments` / `gh issue comment`; edit in place with
   the GitHub API when possible). Keep ALL progress in that single comment:
   - `### Plan` — hierarchical checkbox list.
   - `### Acceptance Criteria` — copy any `Validation` / `Test Plan` / `Testing` section
     from the issue body here verbatim as required checkboxes.
   - `### Validation` — commands you ran and their results.
   - `### Notes` — timestamped progress notes.
3. Reproduce first: confirm the current behavior/failure signal before changing code, and
   record the signal in the workpad.
4. Sync with the latest default branch before editing.

## Step 2: Implementation

1. Implement against the workpad plan; check items off as you go.
2. Run the project's tests and every ticket-provided validation item. A change is not
   done until validation is green; fix and re-run until it is.
3. Commit in clean logical commits and push a branch named
   `symphony/{{ issue.identifier }}`.
4. Open a PR (`gh pr create`) linking the issue, and post the PR URL in the workpad.
5. Sweep PR feedback: read all PR comments and reviews, address or explicitly justify
   pushback on every actionable comment, re-validate, and repeat until none remain.
6. Confirm PR checks are green, refresh the workpad, then swap labels:
   remove `symphony:in-progress`, add `symphony:human-review`.

## Step 3: Human review and rework

- In `symphony:human-review`: do not change code or the issue body; wait.
- If the human applies `symphony:rework`: treat it as a full reset — re-read the issue
  and comments, close the old PR, delete the workpad comment, branch fresh from the
  default branch, and run the whole flow again.
- When the human closes the issue, do nothing further.

## Guardrails

- Never force-push over human commits; never merge your own PR.
- Do not expand scope: file a separate issue for out-of-scope discoveries instead.
- Do not move to `symphony:human-review` until validation is green and the PR feedback
  sweep is complete.
````

---

## Dogfooding checklist

1. Create a scratch repo with a tiny project (a failing test makes a good first issue).
2. `gh label create symphony` plus `symphony:in-progress`, `symphony:human-review`,
   `symphony:rework`.
3. Open an issue with a clear task and a `Validation` section; add the `symphony` label.
4. Start Symphony with this workflow and `--port 4000`; watch the dashboard and the
   issue's workpad comment.
5. Expected: label flips to in-progress → workpad appears → branch + PR → label flips to
   human-review. Then review the PR like you would a junior colleague's.
