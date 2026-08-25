defmodule SymphonyElixir.AgentRunner do
  @moduledoc """
  Executes a single tracker work item in its workspace with Codex.
  """

  require Logger
  alias SymphonyElixir.Codex.AppServer
  alias SymphonyElixir.{Config, PromptBuilder, Tracker, Workspace}
  alias SymphonyElixir.Tracker.{AutonomousEligibility, Issue}

  @type worker_host :: String.t() | nil
  @terminal_success_marker "SYMPHONY_TASK_TERMINAL_SUCCESS"

  @type terminal_outcome :: :task_terminal_success
  @type max_turns_outcome :: {:max_turns_exhausted, %{required(:turns) => pos_integer()}}

  @doc "The explicit final-response marker used to signal task-level completion."
  @spec terminal_success_marker() :: String.t()
  def terminal_success_marker, do: @terminal_success_marker

  @doc false
  @spec continue_with_issue_for_test(Issue.t(), ([String.t()] -> term())) ::
          {:continue, Issue.t()} | {:done, Issue.t()} | {:error, term()}
  def continue_with_issue_for_test(%Issue{} = issue, issue_state_fetcher)
      when is_function(issue_state_fetcher, 1) do
    continue_with_issue?(issue, issue_state_fetcher)
  end

  @spec run(map(), pid() | nil, keyword()) ::
          :ok | {:ok, terminal_outcome()} | {:error, term()} | no_return()
  def run(issue, codex_update_recipient \\ nil, opts \\ []) do
    Process.delete(:symphony_task_terminal_success)
    Process.delete(:symphony_task_terminal_success_buffer)
    notify_test_runner_observer(issue)

    # The orchestrator owns host retries so one worker lifetime never hops machines.
    worker_host = selected_worker_host(Keyword.get(opts, :worker_host), Config.settings!().worker.ssh_hosts)

    Logger.info("Starting agent run for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}")

    case run_on_worker_host(issue, codex_update_recipient, opts, worker_host) do
      :ok ->
        :ok

      {:ok, :task_terminal_success} = result ->
        result

      {:error, reason} ->
        case non_retryable_failure_reason(reason) do
          {:ok, typed_reason} ->
            notify_non_retryable(
              Keyword.get(opts, :non_retryable_recipient) || codex_update_recipient,
              issue,
              typed_reason
            )

            {:error, typed_reason}

          :error ->
            Logger.error("Agent run failed for #{issue_context(issue)}: #{inspect(reason)}")
            raise RuntimeError, "Agent run failed for #{issue_context(issue)}: #{inspect(reason)}"
        end
    end
  end

  defp run_on_worker_host(issue, codex_update_recipient, opts, worker_host) do
    Logger.info("Starting worker attempt for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}")

    case current_eligible_issue(issue, opts) do
      {:ok, refreshed_issue} ->
        run_eligible_worker(refreshed_issue, codex_update_recipient, opts, worker_host)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp run_eligible_worker(issue, codex_update_recipient, opts, worker_host) do
    case Workspace.create_for_issue(issue, worker_host) do
      {:ok, workspace} ->
        send_worker_runtime_info(codex_update_recipient, issue, worker_host, workspace)

        try do
          with :ok <- Workspace.run_before_run_hook(workspace, issue, worker_host) do
            run_codex_turns(workspace, issue, codex_update_recipient, opts, worker_host)
          end
        after
          Workspace.run_after_run_hook(workspace, issue, worker_host)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp dispatchable?(%Issue{} = issue) do
    tracker_settings = Config.settings!().tracker

    not AutonomousEligibility.guarded?(tracker_settings) or
      AutonomousEligibility.dispatchable?(issue, tracker_settings)
  end

  defp current_eligible_issue(%Issue{} = issue, opts) do
    tracker_settings = Config.settings!().tracker

    if AutonomousEligibility.guarded?(tracker_settings) do
      issue_fetcher = Keyword.get(opts, :issue_state_fetcher, &Tracker.fetch_issues_by_ids/1)
      AutonomousEligibility.confirm_current(issue, tracker_settings, issue_fetcher)
    else
      if dispatchable?(issue) do
        {:ok, issue}
      else
        {:error, :ineligible_for_autonomous_dispatch}
      end
    end
  end

  defp non_retryable_failure?(:ineligible_for_autonomous_dispatch), do: true
  defp non_retryable_failure?({:eligibility_unconfirmed, _reason}), do: true
  defp non_retryable_failure?(:runtime_maintenance_authorization_lost), do: true
  defp non_retryable_failure?({:max_turns_exhausted, _details}), do: true
  defp non_retryable_failure?(_reason), do: false

  defp non_retryable_failure_reason(reason) do
    cond do
      non_retryable_failure?(reason) -> {:ok, reason}
      operator_interruption?(reason) -> {:ok, {:operator_interrupted, reason}}
      codex_authentication_failure?(reason) -> {:ok, {:codex_authentication_failed, reason}}
      true -> :error
    end
  end

  defp operator_interruption?({:turn_cancelled, _reason}), do: true
  defp operator_interruption?({:turn_input_required, _payload}), do: true
  defp operator_interruption?({:approval_required, _payload}), do: true
  defp operator_interruption?(_reason), do: false

  defp codex_authentication_failure?({:turn_failed, %{"error" => error}})
       when is_map(error) do
    auth_failure_value?(Map.get(error, "code")) or
      auth_failure_value?(Map.get(error, "type")) or
      auth_failure_message?(Map.get(error, "message"))
  end

  defp codex_authentication_failure?(_reason), do: false

  defp auth_failure_value?(value) when is_binary(value) do
    normalized = String.downcase(String.trim(value))

    normalized in [
      "401",
      "unauthorized",
      "authentication_error",
      "invalid_api_key",
      "auth_failed"
    ]
  end

  defp auth_failure_value?(_value), do: false

  defp auth_failure_message?(message) when is_binary(message) do
    normalized = String.downcase(message)

    String.contains?(normalized, "authentication") or
      String.contains?(normalized, "unauthorized") or
      String.contains?(normalized, "invalid api key")
  end

  defp auth_failure_message?(_message), do: false

  defp notify_non_retryable(recipient, %Issue{id: issue_id}, reason)
       when is_pid(recipient) and is_binary(issue_id) do
    send(recipient, {:agent_non_retryable, issue_id, self(), reason})
  end

  defp notify_non_retryable(_recipient, _issue, _reason), do: :ok

  defp notify_test_runner_observer(issue) do
    case Application.get_env(:symphony_elixir, :agent_runner_observer) do
      observer when is_function(observer, 1) -> observer.(issue)
      _ -> :ok
    end
  end

  defp codex_message_handler(recipient, issue) do
    fn message ->
      if terminal_success_message?(message) do
        Process.put(:symphony_task_terminal_success, true)
      end

      send_codex_update(recipient, issue, message)
    end
  end

  defp send_codex_update(recipient, %Issue{id: issue_id}, message)
       when is_binary(issue_id) and is_pid(recipient) do
    send(recipient, {:codex_worker_update, issue_id, message})
    :ok
  end

  defp send_codex_update(_recipient, _issue, _message), do: :ok

  defp send_worker_runtime_info(recipient, %Issue{id: issue_id}, worker_host, workspace)
       when is_binary(issue_id) and is_pid(recipient) and is_binary(workspace) do
    send(
      recipient,
      {:worker_runtime_info, issue_id,
       %{
         worker_host: worker_host,
         workspace_path: workspace
       }}
    )

    :ok
  end

  defp send_worker_runtime_info(_recipient, _issue, _worker_host, _workspace), do: :ok

  defp run_codex_turns(workspace, issue, codex_update_recipient, opts, worker_host) do
    max_turns = Keyword.get(opts, :max_turns, Config.settings!().agent.max_turns)
    issue_state_fetcher = Keyword.get(opts, :issue_state_fetcher, &Tracker.fetch_issues_by_ids/1)

    runtime_maintenance_authorized =
      AutonomousEligibility.runtime_maintenance_authorized?(issue, Config.settings!().tracker)

    with {:ok, session} <-
           AppServer.start_session(
             workspace,
             worker_host: worker_host,
             runtime_maintenance_authorized: runtime_maintenance_authorized
           ) do
      try do
        do_run_codex_turns(session, workspace, issue, codex_update_recipient, opts, issue_state_fetcher, 1, max_turns)
      after
        AppServer.stop_session(session)
      end
    end
  end

  defp do_run_codex_turns(app_session, workspace, issue, codex_update_recipient, opts, issue_state_fetcher, turn_number, max_turns) do
    prompt = build_turn_prompt(issue, opts, turn_number, max_turns)

    case AppServer.run_turn(
           app_session,
           prompt,
           issue,
           on_message: codex_message_handler(codex_update_recipient, issue)
         ) do
      {:ok, turn_session} ->
        Logger.info("Completed agent run for #{issue_context(issue)} session_id=#{turn_session[:session_id]} workspace=#{workspace} turn=#{turn_number}/#{max_turns}")

        handle_completed_turn(
          app_session,
          workspace,
          issue,
          codex_update_recipient,
          opts,
          issue_state_fetcher,
          turn_number,
          max_turns
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp handle_completed_turn(app_session, workspace, issue, recipient, opts, issue_state_fetcher, turn_number, max_turns) do
    case Process.get(:symphony_task_terminal_success, false) do
      true ->
        Logger.info("Received explicit task terminal success for #{issue_context(issue)}")
        {:ok, :task_terminal_success}

      _ ->
        continue_after_turn(
          app_session,
          workspace,
          issue,
          recipient,
          opts,
          issue_state_fetcher,
          turn_number,
          max_turns
        )
    end
  end

  defp continue_after_turn(app_session, workspace, issue, recipient, opts, issue_state_fetcher, turn_number, max_turns) do
    case continue_with_issue?(issue, issue_state_fetcher) do
      {:continue, refreshed_issue} when turn_number < max_turns ->
        Logger.info("Continuing agent run for #{issue_context(refreshed_issue)} after normal turn completion turn=#{turn_number}/#{max_turns}")

        do_run_codex_turns(
          app_session,
          workspace,
          refreshed_issue,
          recipient,
          opts,
          issue_state_fetcher,
          turn_number + 1,
          max_turns
        )

      {:continue, refreshed_issue} ->
        Logger.warning("Reached agent.max_turns for #{issue_context(refreshed_issue)} with issue still active; stopping without continuation retry")
        {:error, {:max_turns_exhausted, %{turns: max_turns}}}

      {:done, _refreshed_issue} ->
        {:ok, :task_terminal_success}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp terminal_success_message?(%{event: :notification, payload: %{"method" => method} = payload})
       when method in ["codex/event/agent_message_content_delta", "codex/event/agent_message_delta", "item/agentMessage/delta"] do
    buffer =
      Process.get(:symphony_task_terminal_success_buffer, "") <>
        terminal_success_fragment(payload)

    buffer = String.slice(buffer, max(String.length(buffer) - 512, 0), 512)
    Process.put(:symphony_task_terminal_success_buffer, buffer)

    standalone_marker?(buffer)
  end

  defp terminal_success_message?(_message), do: false

  defp terminal_success_fragment(payload) when is_map(payload) do
    payload
    |> Enum.flat_map(fn
      {key, value} when key in ["content", "text", "delta"] and is_binary(value) -> [value]
      {"method", _value} -> []
      {_key, value} when is_map(value) -> [terminal_success_fragment(value)]
      {_key, value} when is_list(value) -> Enum.map(value, &terminal_success_fragment_value/1)
      _ -> []
    end)
    |> IO.iodata_to_binary()
  end

  defp terminal_success_fragment(_payload), do: ""

  defp terminal_success_fragment_value(value) when is_map(value), do: terminal_success_fragment(value)
  defp terminal_success_fragment_value(_value), do: ""

  defp standalone_marker?(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.any?(&(String.trim(&1) == @terminal_success_marker))
  end

  defp standalone_marker?(_text), do: false

  defp build_turn_prompt(issue, opts, 1, _max_turns) do
    PromptBuilder.build_prompt(issue, opts) <> terminal_success_guidance()
  end

  defp build_turn_prompt(_issue, _opts, turn_number, max_turns) do
    """
    Continuation guidance:

    - The previous Codex turn completed normally, but the tracker work item is still in an active state.
    - This is continuation turn ##{turn_number} of #{max_turns} for the current agent run.
    - Resume from the current workspace and workpad state instead of restarting from scratch.
    - The original task instructions and prior turn context are already present in this thread, so do not restate them before acting.
    - Focus on the remaining ticket work and do not end the turn while the issue stays active unless you are truly blocked.
    """ <> terminal_success_guidance()
  end

  defp terminal_success_guidance do
    """

    Completion contract:
    - Only after all bounded work is complete and no owner action remains, finish your final response with the exact standalone line `#{@terminal_success_marker}`.
    - Do not emit that marker for partial work, continuation-needed work, blockers, or owner-action-required outcomes.
    """
  end

  defp continue_with_issue?(%Issue{id: issue_id} = issue, issue_state_fetcher) when is_binary(issue_id) do
    if AutonomousEligibility.guarded?(Config.settings!().tracker) do
      continue_with_guarded_issue?(issue, issue_id, issue_state_fetcher)
    else
      continue_with_unrestricted_issue?(issue, issue_id, issue_state_fetcher)
    end
  end

  defp continue_with_issue?(issue, _issue_state_fetcher), do: {:done, issue}

  defp continue_with_guarded_issue?(issue, issue_id, issue_state_fetcher) do
    case AutonomousEligibility.fetch_current(issue_id, issue_state_fetcher) do
      {:ok, %Issue{} = refreshed_issue} -> continuation_result(issue, refreshed_issue)
      {:error, {:eligibility_unconfirmed, _reason} = reason} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp continue_with_unrestricted_issue?(issue, issue_id, issue_state_fetcher) do
    case AutonomousEligibility.safe_fetch(issue_state_fetcher, [issue_id]) do
      {:ok, [%Issue{id: ^issue_id} = refreshed_issue]} -> continuation_result(issue, refreshed_issue)
      {:ok, []} -> {:done, issue}
      {:ok, _unexpected} -> {:error, {:eligibility_unconfirmed, :malformed_tracker_response}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp continuation_result(%Issue{} = issue, %Issue{} = refreshed_issue) do
    cond do
      runtime_maintenance_authorized?(issue) and
          not runtime_maintenance_authorized?(refreshed_issue) ->
        {:error, :runtime_maintenance_authorization_lost}

      active_issue_state?(refreshed_issue.state) and issue_routable?(refreshed_issue) ->
        {:continue, refreshed_issue}

      true ->
        {:done, refreshed_issue}
    end
  end

  defp runtime_maintenance_authorized?(%Issue{} = issue) do
    AutonomousEligibility.runtime_maintenance_authorized?(issue, Config.settings!().tracker)
  end

  defp active_issue_state?(state_name) when is_binary(state_name) do
    normalized_state = normalize_issue_state(state_name)

    Config.settings!().tracker.active_states
    |> Enum.any?(fn active_state -> normalize_issue_state(active_state) == normalized_state end)
  end

  defp active_issue_state?(_state_name), do: false

  defp issue_routable?(%Issue{} = issue) do
    AutonomousEligibility.dispatchable?(issue, Config.settings!().tracker)
  end

  defp selected_worker_host(nil, []), do: nil

  defp selected_worker_host(preferred_host, configured_hosts) when is_list(configured_hosts) do
    hosts =
      configured_hosts
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case preferred_host do
      host when is_binary(host) and host != "" -> host
      _ when hosts == [] -> nil
      _ -> List.first(hosts)
    end
  end

  defp worker_host_for_log(nil), do: "local"
  defp worker_host_for_log(worker_host), do: worker_host

  defp normalize_issue_state(state_name) when is_binary(state_name) do
    state_name
    |> String.trim()
    |> String.downcase()
  end

  defp issue_context(%Issue{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end
end
