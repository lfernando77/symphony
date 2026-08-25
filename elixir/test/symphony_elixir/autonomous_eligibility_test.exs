defmodule SymphonyElixir.AutonomousEligibilityTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Tracker.{AutonomousEligibility, Issue}

  @tracker %{
    active_states: ["Ready"],
    project_slug: "development-automation-725d5477b053",
    team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
    agent_eligible_label: "Agent Eligible",
    autonomous_risk_labels: ["R1 — Low Risk", "R2 — Bounded Development"],
    owner_authorized_label: "Owner Authorized",
    owner_gate_none_label: "None",
    owner_gate_blocking_labels: [
      "needs-owner",
      "Owner Review",
      "Owner Staging Approval",
      "Owner Production",
      "Owner Destructive Action"
    ],
    terminal_states: ["Done", "Canceled", "Duplicate"]
  }

  test "requires the complete explicit R1/R2 eligibility contract" do
    assert allowed?(base_issue())

    refute allowed?(%{base_issue() | labels: without(base_issue().labels, "Agent Eligible")})
    refute allowed?(%{base_issue() | state: "In Progress"})

    refute AutonomousEligibility.allowed?(
             %{base_issue() | state: "In Progress"},
             %{@tracker | active_states: ["Ready", "In Progress"]}
           )

    refute allowed?(%{base_issue() | project_slug: "other-project"})
    refute allowed?(%{base_issue() | team_id: "other-team"})
    refute AutonomousEligibility.allowed?(base_issue(), Map.delete(@tracker, :team_id))
  end

  for risk_label <- ["R3 — Sensitive", "R4 — Owner Only"] do
    test "allows #{risk_label} only with explicit Owner Authorized" do
      issue = %{base_issue() | labels: ["Agent Eligible", unquote(risk_label), "Owner Authorized", "Owner Review"]}

      assert allowed?(issue)
      refute allowed?(%{issue | labels: List.delete(issue.labels, "Owner Authorized")})
    end
  end

  test "never downgrades R3/R4 to the normal owner-gate path" do
    tracker = %{@tracker | autonomous_risk_labels: ["R1 — Low Risk", "R3 — Sensitive"]}

    issue = %{
      base_issue()
      | labels: ["Agent Eligible", "R3 — Sensitive", "None"]
    }

    refute AutonomousEligibility.allowed?(issue, tracker)

    assert AutonomousEligibility.allowed?(
             %{issue | labels: issue.labels ++ ["Owner Authorized"]},
             tracker
           )
  end

  test "authorizes only an explicit owner-authorized Symphony runtime objective" do
    issue = %{
      base_issue()
      | labels: ["Agent Eligible", "R3 — Sensitive", "Owner Authorized"],
        description: "Owner explicitly authorized this bounded Symphony control-plane runtime infrastructure change."
    }

    assert AutonomousEligibility.runtime_maintenance_authorized?(issue, @tracker)

    refute AutonomousEligibility.runtime_maintenance_authorized?(
             %{
               issue
               | description: "Owner authorized a product API change; do not edit runtime infrastructure."
             },
             @tracker
           )

    refute AutonomousEligibility.runtime_maintenance_authorized?(
             %{
               issue
               | labels: ["Agent Eligible", "R2 — Bounded Development", "None"]
             },
             @tracker
           )
  end

  test "runtime maintenance fails closed for missing, malformed, or ambiguous descriptions" do
    issue = %{base_issue() | labels: ["Agent Eligible", "R4 — Owner Only", "Owner Authorized"]}

    for description <- [nil, "", "Owner authorized a Symphony change", 123] do
      refute AutonomousEligibility.runtime_maintenance_authorized?(%{issue | description: description}, @tracker)
    end
  end

  test "canonicalizes the configured and Linear short Development Automation project identities" do
    assert AutonomousEligibility.canonical_project_slug("development-automation-725d5477b053") ==
             "development-automation-725d5477b053"

    assert AutonomousEligibility.canonical_project_slug("725d5477b053") ==
             "development-automation-725d5477b053"

    assert allowed?(%{base_issue() | project_slug: "725d5477b053"})
    refute allowed?(%{base_issue() | project_slug: "different-project"})
  end

  for risk_label <- ["R0 — Observation", "R3 — Sensitive", "R4 — Owner Only"] do
    test "rejects #{risk_label} autonomous dispatch" do
      assert not allowed?(%{base_issue() | labels: replace_risk(base_issue().labels, unquote(risk_label))})
    end
  end

  test "rejects ambiguous or missing risk signals" do
    assert not allowed?(%{base_issue() | labels: replace_risk(base_issue().labels, nil)})

    assert not allowed?(%{
             base_issue()
             | labels: base_issue().labels ++ ["R1 — Low Risk"]
           })
  end

  test "rejects every owner-gated form and requires None" do
    for owner_label <- [
          "Owner Review",
          "Owner Staging Approval",
          "Owner Production",
          "Owner Destructive Action",
          "needs-owner"
        ] do
      labels = without(base_issue().labels, "None") ++ [owner_label]
      assert not allowed?(%{base_issue() | labels: labels})
    end

    assert not allowed?(%{base_issue() | labels: without(base_issue().labels, "None")})
  end

  test "rejects unresolved, unknown, and non-terminal blockers" do
    for blocker <- [
          %{id: "blocker-1", identifier: "NEM-BLOCKED", state: "In Progress"},
          %{id: "blocker-2", identifier: "NEM-UNKNOWN", state: nil},
          %{id: "blocker-3", identifier: "NEM-MALFORMED"}
        ] do
      assert not allowed?(%{base_issue() | blocked_by: [blocker]})
    end

    assert allowed?(%{
             base_issue()
             | blocked_by: [%{id: "blocker-done", identifier: "NEM-DONE", state: "Done"}]
           })
  end

  test "safe_fetch wraps tracker exceptions as eligibility-unconfirmed" do
    assert {:error, {:eligibility_unconfirmed, {:tracker_exception, %RuntimeError{}}}} =
             AutonomousEligibility.safe_fetch(fn _issue_ids -> raise "tracker unavailable" end, ["issue-1"])
  end

  test "safe_fetch wraps malformed tracker responses as eligibility-unconfirmed" do
    assert {:error, {:eligibility_unconfirmed, :malformed_tracker_response}} =
             AutonomousEligibility.safe_fetch(fn _issue_ids -> %{unexpected: true} end, ["issue-1"])
  end

  for {field, value} <- [
        {:id, nil},
        {:identifier, nil},
        {:title, nil},
        {:state, nil},
        {:project_slug, nil},
        {:team_id, nil},
        {:labels, nil},
        {:blocked_by, nil},
        {:dispatchable, nil}
      ] do
    test "rejects an issue missing #{field} before autonomous execution" do
      issue = %{base_issue() | unquote(field) => unquote(value)}

      assert {:error, {:eligibility_unconfirmed, _reason}} =
               AutonomousEligibility.confirm_current(
                 base_issue(),
                 @tracker,
                 fn ["issue-1"] -> {:ok, [issue]} end
               )

      refute AutonomousEligibility.allowed?(issue, @tracker)
    end
  end

  for {field, value} <- [
        {:identifier, "   "},
        {:title, ""},
        {:state, "  "},
        {:project_slug, ""},
        {:team_id, "   "}
      ] do
    test "rejects an issue with an empty #{field} before autonomous execution" do
      issue = %{base_issue() | unquote(field) => unquote(value)}

      assert {:error, {:eligibility_unconfirmed, {:malformed_issue, reason}}} =
               AutonomousEligibility.confirm_current(
                 base_issue(),
                 @tracker,
                 fn ["issue-1"] -> {:ok, [issue]} end
               )

      assert reason in [
               {:empty_required_field, unquote(field)},
               {:missing_required_field, unquote(field)}
             ]
    end
  end

  defp allowed?(issue), do: AutonomousEligibility.allowed?(issue, @tracker)

  defp base_issue do
    %Issue{
      id: "issue-1",
      identifier: "NEM-TEST",
      title: "Bounded development test",
      state: "Ready",
      labels: ["Agent Eligible", "R2 — Bounded Development", "None"],
      blocked_by: [],
      project_slug: "development-automation-725d5477b053",
      team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714"
    }
  end

  defp without(labels, target), do: Enum.reject(labels, &(&1 == target))

  defp replace_risk(labels, nil), do: without(labels, "R2 — Bounded Development")

  defp replace_risk(labels, replacement) do
    without(labels, "R2 — Bounded Development") ++ [replacement]
  end
end
