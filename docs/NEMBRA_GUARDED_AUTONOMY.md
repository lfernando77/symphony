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
R0, R3, and R4 are never autonomous dispatch candidates. Removing
`Agent Eligible`, changing the risk/owner labels, adding a blocker, or moving
the issue out of `Ready` causes dispatch revalidation to skip it.

## Rollback

Stop the Symphony process and restore the prior workflow/configuration. Remove
`Agent Eligible` from any test issue and restore the previous `WORKFLOW.md`.
The code rollback is the normal reviewed Git revert or PR close; no database,
staging, Production, Auth0/IAM, Cloudflare/DNS, secret, tester-access, or
merge operation is part of this change.
