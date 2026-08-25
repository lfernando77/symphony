defmodule SymphonyElixir.Tracker.AutonomousEligibility do
  @moduledoc """
  Fail-closed eligibility policy for guarded autonomous development dispatch.

  The policy is deliberately explicit: an issue must opt in with `Agent
  Eligible`, carry exactly one risk label, satisfy the owner authorization
  rule for that risk, be Ready/in scope, and have no unresolved blockers.

  R1/R2 retain the normal `None` owner-gate requirement. R3/R4 require the
  explicit `Owner Authorized` control-plane label; that label is never
  synthesized by Symphony and may coexist with historical owner-gate labels.
  """

  alias SymphonyElixir.Tracker.Issue

  @development_automation_project "development-automation-725d5477b053"
  @nembra_team_id "f63d6703-f022-4a7b-951f-4ad88aa93714"

  @type eligibility_error :: {:eligibility_unconfirmed, term()}

  @doc """
  Returns the canonical Linear project identity used by the guarded Nembra
  scope. Linear may return the project's short `slugId` while configuration
  uses the full Development Automation slug.

  Unknown project identifiers are normalized but are not mapped to the
  guarded project, so scope checks remain fail-closed.
  """
  @spec canonical_project_slug(term()) :: String.t() | nil
  def canonical_project_slug(project_slug) when is_binary(project_slug) do
    case normalize(project_slug) do
      "725d5477b053" -> @development_automation_project
      @development_automation_project -> @development_automation_project
      normalized when normalized != "" -> normalized
      _ -> nil
    end
  end

  def canonical_project_slug(_project_slug), do: nil

  @spec enforced?(map()) :: boolean()
  def enforced?(tracker_settings) when is_map(tracker_settings) do
    normalize(Map.get(tracker_settings, :kind)) == "linear" and
      (Map.get(tracker_settings, :project_slug) == @development_automation_project or
         Map.get(tracker_settings, :team_id) == @nembra_team_id)
  end

  def enforced?(_tracker_settings), do: false

  @doc """
  Identifies Linear configurations that opt into the guarded autonomous
  protocol. A malformed or out-of-scope configuration remains guarded so it
  fails closed instead of falling through to unrestricted execution.
  """
  @spec guarded?(map()) :: boolean()
  def guarded?(tracker_settings) when is_map(tracker_settings) do
    enforced?(tracker_settings) or
      (normalize(Map.get(tracker_settings, :kind)) == "linear" and
         label_configured?(Map.get(tracker_settings, :required_labels)))
  end

  def guarded?(_tracker_settings), do: false

  @spec dispatchable?(Issue.t(), map()) :: boolean()
  def dispatchable?(%Issue{} = issue, tracker_settings) when is_map(tracker_settings) do
    Issue.routable?(issue, Map.get(tracker_settings, :required_labels, [])) and
      (not guarded?(tracker_settings) or allowed?(issue, tracker_settings))
  end

  def dispatchable?(_issue, _tracker_settings), do: false

  @doc """
  Applies the complete autonomous predicate at the last safe point before a
  worker task is created. Non-guarded tracker configurations retain their
  provider routing behavior; the guarded Nembra Linear scope is fail-closed.
  """
  @spec authoritative_dispatchable?(Issue.t(), map()) :: boolean()
  def authoritative_dispatchable?(%Issue{} = issue, tracker_settings) when is_map(tracker_settings) do
    if guarded?(tracker_settings) do
      allowed?(issue, tracker_settings)
    else
      Issue.routable?(issue, Map.get(tracker_settings, :required_labels, []))
    end
  end

  def authoritative_dispatchable?(_issue, _tracker_settings), do: false

  @doc """
  Fetches and validates the current tracker representation before autonomous
  execution. The response must contain exactly one issue with the requested
  identity; every other response shape fails closed.
  """
  @spec confirm_current(Issue.t(), map(), ([String.t()] -> term())) ::
          {:ok, Issue.t()} | {:error, term()}
  def confirm_current(%Issue{id: issue_id} = _issue, tracker_settings, issue_fetcher)
      when is_binary(issue_id) and is_map(tracker_settings) and is_function(issue_fetcher, 1) do
    case safe_fetch(issue_fetcher, [issue_id]) do
      {:ok, [%Issue{id: ^issue_id} = refreshed_issue]} ->
        confirm_issue_shape_and_eligibility(refreshed_issue, tracker_settings)

      {:ok, _unexpected} ->
        {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def confirm_current(_issue, _tracker_settings, _issue_fetcher),
    do: {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}

  @spec fetch_current(String.t(), ([String.t()] -> term())) ::
          {:ok, Issue.t()} | {:error, term()}
  def fetch_current(issue_id, issue_fetcher)
      when is_binary(issue_id) and is_function(issue_fetcher, 1) do
    case safe_fetch(issue_fetcher, [issue_id]) do
      {:ok, [%Issue{id: ^issue_id} = issue]} ->
        case execution_shape(issue) do
          :ok -> {:ok, issue}
          {:error, reason} -> {:error, {:eligibility_unconfirmed, {:malformed_issue, reason}}}
        end

      {:ok, []} ->
        {:error, {:eligibility_unconfirmed, :issue_not_found}}

      {:ok, _unexpected} ->
        {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def fetch_current(_issue_id, _issue_fetcher),
    do: {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}

  @doc false
  @spec safe_fetch(([String.t()] -> term()), [String.t()]) ::
          {:ok, [Issue.t()]} | {:error, eligibility_error()}
  def safe_fetch(issue_fetcher, issue_ids) when is_function(issue_fetcher, 1) and is_list(issue_ids) do
    case issue_fetcher.(issue_ids) do
      {:ok, issues} when is_list(issues) -> {:ok, issues}
      {:error, reason} -> {:error, {:eligibility_unconfirmed, {:tracker_lookup_failed, reason}}}
      _unexpected -> {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}
    end
  rescue
    exception ->
      {:error, {:eligibility_unconfirmed, {:tracker_exception, exception}}}
  catch
    kind, reason ->
      {:error, {:eligibility_unconfirmed, {:tracker_throw, kind, reason}}}
  end

  def safe_fetch(_issue_fetcher, _issue_ids),
    do: {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}

  @doc false
  @spec valid_issue_shape?(term()) :: boolean()
  def valid_issue_shape?(issue), do: complete_issue_shape?(issue)

  defp confirm_issue_shape_and_eligibility(issue, tracker_settings) do
    case execution_shape(issue) do
      :ok ->
        if authoritative_dispatchable?(issue, tracker_settings) do
          {:ok, issue}
        else
          {:error, :ineligible_for_autonomous_dispatch}
        end

      {:error, reason} ->
        {:error, {:eligibility_unconfirmed, {:malformed_issue, reason}}}
    end
  end

  @spec allowed?(Issue.t(), map()) :: boolean()
  def allowed?(%Issue{} = issue, tracker_settings) when is_map(tracker_settings) do
    case execution_shape(issue) do
      :ok ->
        with true <- state_allowed?(issue.state, Map.get(tracker_settings, :active_states)),
             true <- scope_allowed?(issue, tracker_settings),
             true <- label_present?(issue.labels, Map.get(tracker_settings, :agent_eligible_label)),
             true <- risk_authorization_clear?(issue.labels, tracker_settings),
             true <- unblocked?(issue.blocked_by, Map.get(tracker_settings, :terminal_states)) do
          true
        else
          _ -> false
        end

      {:error, _reason} ->
        false
    end
  end

  def allowed?(_issue, _tracker_settings), do: false

  @doc """
  Returns whether an otherwise dispatchable issue has the narrowly-scoped
  owner authorization required to edit Symphony's own runtime.

  Runtime maintenance is intentionally a separate capability from ordinary
  autonomous dispatch. It requires the guarded Nembra contract, an explicit
  owner-authorized R3/R4 signal, and description text that names the
  Symphony control-plane/runtime change. Ambiguous or incomplete descriptions
  fail closed.
  """
  @spec runtime_maintenance_authorized?(Issue.t(), map()) :: boolean()
  def runtime_maintenance_authorized?(%Issue{} = issue, tracker_settings)
      when is_map(tracker_settings) do
    allowed?(issue, tracker_settings) and
      owner_authorized_high_risk?(issue.labels, tracker_settings) and
      explicit_runtime_scope?(issue.description)
  end

  def runtime_maintenance_authorized?(_issue, _tracker_settings), do: false

  defp state_allowed?(state, active_states) when is_binary(state) and is_list(active_states) do
    normalize(state) == "ready" and "ready" in Enum.map(active_states, &normalize/1)
  end

  defp state_allowed?(_state, _active_states), do: false

  defp scope_allowed?(%Issue{project_slug: project_slug, team_id: team_id}, tracker_settings) do
    configured_project = canonical_project_slug(Map.get(tracker_settings, :project_slug))
    configured_team = Map.get(tracker_settings, :team_id)
    project_allowed? = canonical_project_slug(project_slug) == configured_project and not is_nil(configured_project)
    team_allowed? = team_id == @nembra_team_id and configured_team == @nembra_team_id
    project_allowed? and team_allowed?
  end

  defp label_present?(labels, expected) when is_list(labels) and is_binary(expected) do
    normalized_expected = normalize(expected)
    Enum.any?(labels, &(normalize(&1) == normalized_expected))
  end

  defp label_present?(_labels, _expected), do: false

  defp label_configured?(labels) when is_list(labels) do
    Enum.any?(labels, &(normalize(&1) == "agent eligible"))
  end

  defp label_configured?(_labels), do: false

  defp risk_authorization_clear?(labels, tracker_settings) when is_list(labels) and is_map(tracker_settings) do
    risk_labels = Enum.filter(labels, &risk_label?/1)

    case risk_labels do
      [risk_label] ->
        normalized_risk = normalize(risk_label)
        autonomous_risks = Map.get(tracker_settings, :autonomous_risk_labels)

        cond do
          Regex.match?(~r/^r[34](?:\s|[-—]|$)/u, normalized_risk) ->
            owner_authorized?(labels, tracker_settings)

          is_list(autonomous_risks) and normalized_risk in Enum.map(autonomous_risks, &normalize/1) ->
            owner_gate_clear?(labels, tracker_settings)

          true ->
            false
        end

      _ ->
        false
    end
  end

  defp risk_authorization_clear?(_labels, _tracker_settings), do: false

  defp owner_authorized_high_risk?(labels, tracker_settings) when is_list(labels) do
    risk_labels = Enum.filter(labels, &risk_label?/1)

    case risk_labels do
      [risk_label] ->
        Regex.match?(~r/^r[34](?:\s|[-—]|$)/u, normalize(risk_label)) and
          owner_authorized?(labels, tracker_settings)

      _ ->
        false
    end
  end

  defp owner_authorized_high_risk?(_labels, _tracker_settings), do: false

  defp explicit_runtime_scope?(description) when is_binary(description) do
    normalized = description |> String.downcase() |> String.replace("—", "-")

    owner_authorization_named? =
      String.contains?(normalized, "owner") and
        String.contains?(normalized, "authoriz")

    control_plane_named? =
      String.contains?(normalized, "control-plane") or
        String.contains?(normalized, "control plane")

    symphony_runtime_named? =
      String.contains?(normalized, "symphony") and
        (String.contains?(normalized, "runtime") or
           String.contains?(normalized, "orchestration"))

    bounded_runtime_scope_named? =
      Enum.any?(
        [
          "runtime infrastructure",
          "runtime/config/source/launchagent/workflow",
          "launchagent",
          "workflow.md",
          "max_concurrent_agents",
          "orchestration runtime"
        ],
        &String.contains?(normalized, &1)
      )

    bounded_action_named? =
      Regex.match?(~r/\b(change|modify|update|enable|raise|replace|install|configure|bootstrap)\b/u, normalized)

    owner_authorization_named? and control_plane_named? and symphony_runtime_named? and
      bounded_runtime_scope_named? and bounded_action_named?
  end

  defp explicit_runtime_scope?(_description), do: false

  defp risk_label?(label) when is_binary(label) do
    Regex.match?(~r/^r[0-4](?:\s|[-—]|$)/u, normalize(label))
  end

  defp risk_label?(_label), do: false

  defp owner_gate_clear?(labels, tracker_settings) when is_list(labels) do
    blocking_labels = Map.get(tracker_settings, :owner_gate_blocking_labels)

    is_list(blocking_labels) and
      label_present?(labels, Map.get(tracker_settings, :owner_gate_none_label)) and
      not Enum.any?(labels, fn label ->
        normalized = normalize(label)

        normalized in Enum.map(blocking_labels, &normalize/1)
      end)
  end

  defp owner_gate_clear?(_labels, _tracker_settings), do: false

  defp owner_authorized?(labels, tracker_settings) when is_list(labels) and is_map(tracker_settings) do
    label_present?(labels, Map.get(tracker_settings, :owner_authorized_label))
  end

  defp owner_authorized?(_labels, _tracker_settings), do: false

  defp unblocked?(blockers, terminal_states) when is_list(blockers) and is_list(terminal_states) do
    Enum.all?(blockers, fn
      %{state: state} when is_binary(state) -> normalize(state) in Enum.map(terminal_states, &normalize/1)
      _ -> false
    end)
  end

  defp unblocked?(_blockers, _terminal_states), do: false

  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize(_value), do: ""

  defp complete_issue_shape?(issue), do: execution_shape(issue) == :ok

  defp execution_shape(%Issue{
         id: issue_id,
         identifier: identifier,
         title: title,
         state: state,
         project_slug: project_slug,
         team_id: team_id,
         labels: labels,
         blocked_by: blocked_by,
         dispatchable: dispatchable
       }) do
    with :ok <- present_required_string(:id, issue_id),
         :ok <- present_required_string(:identifier, identifier),
         :ok <- present_required_string(:title, title),
         :ok <- present_required_string(:state, state),
         :ok <- present_required_string(:project_slug, project_slug),
         :ok <- present_required_string(:team_id, team_id),
         :ok <- valid_labels(labels),
         :ok <- valid_blockers(blocked_by) do
      valid_boolean(:dispatchable, dispatchable)
    end
  end

  defp execution_shape(_issue), do: {:error, :not_an_issue}

  defp present_required_string(field, value) when is_binary(value) do
    if String.trim(value) == "" do
      {:error, {:empty_required_field, field}}
    else
      :ok
    end
  end

  defp present_required_string(field, _value), do: {:error, {:missing_required_field, field}}

  defp valid_labels(labels) when is_list(labels) do
    if Enum.all?(labels, &(is_binary(&1) and String.trim(&1) != "")) do
      :ok
    else
      {:error, :invalid_labels}
    end
  end

  defp valid_labels(_labels), do: {:error, :invalid_labels}

  defp valid_blockers(blocked_by) when is_list(blocked_by) do
    if Enum.all?(blocked_by, &valid_blocker?/1) do
      :ok
    else
      {:error, :invalid_blockers}
    end
  end

  defp valid_blockers(_blocked_by), do: {:error, :invalid_blockers}

  defp valid_blocker?(%{state: state}) when is_binary(state), do: String.trim(state) != ""
  defp valid_blocker?(_blocker), do: false

  defp valid_boolean(_field, value) when is_boolean(value), do: :ok
  defp valid_boolean(field, _value), do: {:error, {:invalid_required_field, field}}
end
