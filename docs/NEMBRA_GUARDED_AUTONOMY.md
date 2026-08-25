# Nembra guarded autonomous Symphony dispatch

Nembra's autonomous development lane is an explicit opt-in policy layered on
the Linear adapter. An issue is dispatchable only when every condition below is
true:

The NEMBRA workflow should set the policy explicitly (the team ID is the
Nembra team scope):

```yaml
tracker:
  project_slug: development-automation-725d5477b053
  team_id: f63d6703-f022-4a7b-951f-4ad88aa93714
  required_labels:
    - Agent Eligible
  agent_eligible_label: Agent Eligible
  autonomous_risk_labels:
    - R1 — Low Risk
    - R2 — Bounded Development
  owner_gate_none_label: None
  owner_gate_blocking_labels:
    - needs-owner
    - Owner Review
    - Owner Staging Approval
    - Owner Production
    - Owner Destructive Action
  active_states:
    - Ready
agent:
  max_concurrent_agents: 1
```

- Linear state is `Ready` (the Nembra workflow sets `tracker.active_states` to
  `Ready`).
- The issue has the team-scoped `Agent Eligible` label.
- Exactly one risk label is present, and it is `R1 — Low Risk` or
  `R2 — Bounded Development`.
- The issue has the owner-gate label `None` and none of the blocking owner-gate
  labels (`needs-owner`, `Owner Review`, `Owner Staging Approval`, `Owner
  Production`, or `Owner Destructive Action`).
- All blockers are absent or terminal. Missing or malformed blocker state is
  treated as blocked.
- The issue is in the configured Development Automation project and Nembra
  team scope.
- The configured assignee routing accepts the issue.

The workflow keeps `agent.max_concurrent_agents: 1`, isolated workspace
creation, normal GitHub branch/PR flow, and no merge or deployment authority.
R0 is never an autonomous dispatch candidate. R3/R4 product work remains
non-dispatchable unless it carries `Owner Authorized`; even then, a runtime
control-plane exception is granted only when the issue description explicitly
authorizes a bounded Symphony runtime/config/source/LaunchAgent/WORKFLOW change.
Removing `Agent Eligible`, changing the risk/owner labels, adding a blocker, or
moving the issue out of `Ready` causes dispatch revalidation to skip it.

## Execution-boundary contract

Linear does not provide a conditional `updatedAt` mutation, compare-and-swap,
lease, or atomic claim. A controller can therefore observe an issue and the
issue can change before or during a later tracker read; a zero-width TOCTOU
guarantee is not possible. The enforceable contract is narrower and explicit:

- The orchestrator may create only a harmless internal eligibility-gate task
  from the tracker prefilter. That gate re-fetches the exact issue and validates
  the complete autonomous predicate before registering an active run or calling
  `AgentRunner`.
- `AgentRunner` repeats the exact current eligibility confirmation immediately
  before workspace creation, hooks, repository work, or Codex/app-server
  startup. An ineligible, malformed, missing, or failed lookup is a typed
  non-retryable result and creates no worker side effect or retry.
- Retry scheduling and retry dispatch re-fetch and revalidate current tracker
  state. An issue that becomes ineligible is released without another worker or
  backoff entry.
- An autonomous worker that cannot be refreshed fails closed after three
  consecutive malformed or unavailable eligibility refreshes. On the third
  failure Symphony stops that worker, releases its claim, and schedules no
  retry. Non-autonomous tracker work is unaffected by this bounded stop rule.

Malformed responses, non-issue values, ambiguous risk labels, missing owner-gate
`None`, owner-gated issues, blockers, out-of-scope issues, R0 labels, and
unauthorized or ambiguously-scoped R3/R4 issues all fail closed at the gate and
runner boundaries. An authorized runtime exception is revalidated between turns
and terminates non-retryably if its explicit scope is lost.

## Rollback

Stop the Symphony process and restore the prior workflow/configuration. Remove
`Agent Eligible` from any test issue and restore the previous `WORKFLOW.md`.
The code rollback is the normal reviewed Git revert or PR close; no database,
staging, Production, Auth0/IAM, Cloudflare/DNS, secret, tester-access, or
merge operation is part of this change.
