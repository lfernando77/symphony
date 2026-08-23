defmodule SymphonyElixir.Tracker.AutonomousEligibility do
  @moduledoc """
  Fail-closed eligibility policy for guarded autonomous development dispatch.

  The policy is deliberately explicit: an issue must opt in with `Agent
  Eligible`, carry exactly one permitted R1/R2 risk label, carry the `None`
  owner-gate label without another owner-gate marker, be Ready/in scope, and
  have no unresolved blockers.
  """

  alias SymphonyElixir.Tracker.Issue

  @development_automation_project "development-automation-725d5477b053"
  @nembra_team_id "f63d6703-f022-4a7b-951f-4ad88aa93714"

  @type eligibility_error :: {:eligibility_unconfirmed, term()}

  @spec enforced?(map()) :: boolean()
  def enforced?(tracker_settings) when is_map(tracker_settings) do
    normalize(Map.get(tracker_settings, :kind)) == "linear" and
      (Map.get(tracker_settings, :project_slug) == @development_automation_project or
         Map.get(tracker_settings, :team_id) == @nembra_team_id)
  end

  def enforced?(_tracker_settings), do: false

  @spec dispatchable?(Issue.t(), map()) :: boolean()
  def dispatchable?(%Issue{} = issue, tracker_settings) when is_map(tracker_settings) do
    Issue.routable?(issue, Map.get(tracker_settings, :required_labels, [])) and
      (not enforced?(tracker_settings) or allowed?(issue, tracker_settings))
  end

  def dispatchable?(_issue, _tracker_settings), do: false

  @doc """
  Applies the complete autonomous predicate at the last safe point before a
  worker task is created. Non-guarded tracker configurations retain their
  provider routing behavior; the guarded Nembra Linear scope is fail-closed.
  """
  @spec authoritative_dispatchable?(Issue.t(), map()) :: boolean()
  def authoritative_dispatchable?(%Issue{} = issue, tracker_settings) when is_map(tracker_settings) do
    if enforced?(tracker_settings) do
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
        if complete_issue_shape?(issue) do
          {:ok, issue}
        else
          {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}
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
    if complete_issue_shape?(issue) do
      if authoritative_dispatchable?(issue, tracker_settings) do
        {:ok, issue}
      else
        {:error, :ineligible_for_autonomous_dispatch}
      end
    else
      {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}
    end
  end

  @spec allowed?(Issue.t(), map()) :: boolean()
  def allowed?(%Issue{} = issue, tracker_settings) when is_map(tracker_settings) do
    with true <- state_allowed?(issue.state, Map.get(tracker_settings, :active_states)),
         true <- scope_allowed?(issue, tracker_settings),
         true <- label_present?(issue.labels, Map.get(tracker_settings, :agent_eligible_label)),
         true <- permitted_risk?(issue.labels, Map.get(tracker_settings, :autonomous_risk_labels)),
         true <- owner_gate_clear?(issue.labels, tracker_settings),
         true <- unblocked?(issue.blocked_by, Map.get(tracker_settings, :terminal_states)) do
      true
    else
      _ -> false
    end
  end

  def allowed?(_issue, _tracker_settings), do: false

  defp state_allowed?(state, active_states) when is_binary(state) and is_list(active_states) do
    normalize(state) == "ready" and "ready" in Enum.map(active_states, &normalize/1)
  end

  defp state_allowed?(_state, _active_states), do: false

  defp scope_allowed?(%Issue{project_slug: project_slug, team_id: team_id}, tracker_settings) do
    configured_project = Map.get(tracker_settings, :project_slug)
    configured_team = Map.get(tracker_settings, :team_id)
    project_allowed? = is_binary(project_slug) and project_slug == configured_project
    team_allowed? = is_binary(configured_team) and team_id == configured_team
    project_allowed? and team_allowed?
  end

  defp label_present?(labels, expected) when is_list(labels) and is_binary(expected) do
    normalized_expected = normalize(expected)
    Enum.any?(labels, &(normalize(&1) == normalized_expected))
  end

  defp label_present?(_labels, _expected), do: false

  defp permitted_risk?(labels, allowed_labels)
       when is_list(labels) and is_list(allowed_labels) do
    risk_labels = Enum.filter(labels, &risk_label?/1)
    length(risk_labels) == 1 and normalize(hd(risk_labels)) in Enum.map(allowed_labels, &normalize/1)
  end

  defp permitted_risk?(_labels, _allowed_labels), do: false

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

  defp unblocked?(blockers, terminal_states) when is_list(blockers) and is_list(terminal_states) do
    Enum.all?(blockers, fn
      %{state: state} when is_binary(state) -> normalize(state) in Enum.map(terminal_states, &normalize/1)
      _ -> false
    end)
  end

  defp unblocked?(_blockers, _terminal_states), do: false

  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize(_value), do: ""

  defp complete_issue_shape?(%Issue{
         id: issue_id,
         state: state,
         project_slug: project_slug,
         team_id: team_id,
         labels: labels,
         blocked_by: blocked_by,
         dispatchable: dispatchable
       }) do
    is_binary(issue_id) and is_binary(state) and is_binary(project_slug) and
      is_binary(team_id) and is_list(labels) and is_list(blocked_by) and
      is_boolean(dispatchable)
  end

  defp complete_issue_shape?(_issue), do: false
end
