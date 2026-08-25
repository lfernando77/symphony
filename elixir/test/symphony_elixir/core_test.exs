defmodule SymphonyElixir.CoreTest.FakeLinearClient do
  def fetch_issues_by_states(states), do: dispatch(:states, states)
  def fetch_issues_by_ids(issue_ids), do: dispatch(:ids, issue_ids)

  defp dispatch(kind, value) do
    case Application.get_env(:symphony_elixir, :core_test_linear_fetcher) do
      fetcher when is_function(fetcher, 2) -> fetcher.(kind, value)
      _ -> {:error, :missing_core_test_linear_fetcher}
    end
  end
end

defmodule SymphonyElixir.CoreTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Tracker.AutonomousEligibility

  test "config defaults and validation checks" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "memory",
      tracker_api_token: nil,
      tracker_project_slug: nil,
      poll_interval_ms: nil,
      tracker_active_states: nil,
      tracker_terminal_states: nil,
      codex_command: nil
    )

    config = Config.settings!()
    assert config.polling.interval_ms == 30_000
    assert config.tracker.active_states == ["Todo", "In Progress"]
    assert config.tracker.terminal_states == ["Closed", "Cancelled", "Canceled", "Duplicate", "Done"]
    assert config.tracker.assignee == nil
    assert config.agent.max_turns == 20

    write_workflow_file!(Workflow.workflow_file_path(), poll_interval_ms: "invalid")

    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "polling.interval_ms"

    write_workflow_file!(Workflow.workflow_file_path(), poll_interval_ms: 45_000)
    assert Config.settings!().polling.interval_ms == 45_000

    write_workflow_file!(Workflow.workflow_file_path(), max_turns: 0)
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "agent.max_turns"

    write_workflow_file!(Workflow.workflow_file_path(), max_turns: 5)
    assert Config.settings!().agent.max_turns == 5

    write_workflow_file!(Workflow.workflow_file_path(), tracker_active_states: "Todo,  Review,")
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "tracker.active_states"

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: "token",
      tracker_project_slug: nil
    )

    assert {:error, :missing_linear_project_slug} = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: "   ",
      tracker_project_slug: "project"
    )

    assert {:error, :missing_linear_api_token} = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: "token",
      tracker_project_slug: ""
    )

    assert {:error, :missing_linear_project_slug} = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_project_slug: "project",
      codex_command: ""
    )

    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "codex.command"
    assert message =~ "can't be blank"

    write_workflow_file!(Workflow.workflow_file_path(), codex_command: "   ")
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "codex.command"
    assert message =~ "can't be blank"

    write_workflow_file!(Workflow.workflow_file_path(), codex_command: "/bin/sh app-server")
    assert :ok = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(), codex_approval_policy: "definitely-not-valid")
    assert :ok = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(), codex_thread_sandbox: "unsafe-ish")
    assert :ok = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(),
      codex_turn_sandbox_policy: %{type: "workspaceWrite", writableRoots: ["relative/path"]}
    )

    assert :ok = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(), codex_approval_policy: 123)
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "codex.approval_policy"

    write_workflow_file!(Workflow.workflow_file_path(), codex_thread_sandbox: 123)
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "codex.thread_sandbox"

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "123")
    assert {:error, {:unsupported_tracker_kind, "123"}} = Config.validate!()
  end

  test "current WORKFLOW.md file is valid and complete" do
    original_workflow_path = Workflow.workflow_file_path()
    previous_linear_api_key = System.get_env("LINEAR_API_KEY")

    on_exit(fn -> Workflow.set_workflow_file_path(original_workflow_path) end)
    on_exit(fn -> restore_env("LINEAR_API_KEY", previous_linear_api_key) end)

    System.put_env("LINEAR_API_KEY", "test-linear-api-key")
    Workflow.clear_workflow_file_path()

    assert {:ok, %{config: config, prompt: prompt}} = Workflow.load()
    assert is_map(config)

    tracker = Map.get(config, "tracker", %{})
    assert is_map(tracker)
    assert Map.get(tracker, "kind") == "linear"
    assert is_binary(get_in(tracker, ["provider", "project_slug"]))
    assert is_list(Map.get(tracker, "active_states"))
    assert is_list(Map.get(tracker, "terminal_states"))

    hooks = Map.get(config, "hooks", %{})
    assert is_map(hooks)
    assert Map.get(hooks, "after_create") =~ "git clone --depth 1 https://github.com/openai/symphony ."
    assert Map.get(hooks, "after_create") =~ "cd elixir && mise trust"
    assert Map.get(hooks, "after_create") =~ "mise exec -- mix deps.get"
    assert Map.get(hooks, "before_remove") =~ "cd elixir && mise exec -- mix workspace.before_remove"

    assert String.trim(prompt) != ""
    assert is_binary(Config.workflow_prompt())
    assert Config.workflow_prompt() == prompt
  end

  test "linear api token resolves from LINEAR_API_KEY env var" do
    previous_linear_api_key = System.get_env("LINEAR_API_KEY")
    env_api_key = "test-linear-api-key"

    on_exit(fn -> restore_env("LINEAR_API_KEY", previous_linear_api_key) end)
    System.put_env("LINEAR_API_KEY", env_api_key)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: nil,
      tracker_project_slug: "project",
      codex_command: "/bin/sh app-server"
    )

    assert Config.settings!().tracker.api_key == env_api_key
    assert Config.settings!().tracker.project_slug == "project"
    assert :ok = Config.validate!()
  end

  test "linear assignee resolves from LINEAR_ASSIGNEE env var" do
    previous_linear_assignee = System.get_env("LINEAR_ASSIGNEE")
    env_assignee = "dev@example.com"

    on_exit(fn -> restore_env("LINEAR_ASSIGNEE", previous_linear_assignee) end)
    System.put_env("LINEAR_ASSIGNEE", env_assignee)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_assignee: nil,
      tracker_project_slug: "project",
      codex_command: "/bin/sh app-server"
    )

    assert Config.settings!().tracker.assignee == env_assignee
  end

  test "workflow file path defaults to WORKFLOW.md in the current working directory when app env is unset" do
    original_workflow_path = Workflow.workflow_file_path()

    on_exit(fn ->
      Workflow.set_workflow_file_path(original_workflow_path)
    end)

    Workflow.clear_workflow_file_path()

    assert Workflow.workflow_file_path() == Path.join(File.cwd!(), "WORKFLOW.md")
  end

  test "workflow file path resolves from app env when set" do
    app_workflow_path = "/tmp/app/WORKFLOW.md"

    on_exit(fn ->
      Workflow.clear_workflow_file_path()
    end)

    Workflow.set_workflow_file_path(app_workflow_path)

    assert Workflow.workflow_file_path() == app_workflow_path
  end

  test "workflow load accepts prompt-only files without front matter" do
    workflow_path = Path.join(Path.dirname(Workflow.workflow_file_path()), "PROMPT_ONLY_WORKFLOW.md")
    File.write!(workflow_path, "Prompt only\n")

    assert {:ok, %{config: %{}, prompt: "Prompt only", prompt_template: "Prompt only"}} =
             Workflow.load(workflow_path)
  end

  test "workflow load accepts unterminated front matter with an empty prompt" do
    workflow_path = Path.join(Path.dirname(Workflow.workflow_file_path()), "UNTERMINATED_WORKFLOW.md")
    File.write!(workflow_path, "---\ntracker:\n  kind: linear\n")

    assert {:ok, %{config: %{"tracker" => %{"kind" => "linear"}}, prompt: "", prompt_template: ""}} =
             Workflow.load(workflow_path)
  end

  test "workflow load rejects non-map front matter" do
    workflow_path = Path.join(Path.dirname(Workflow.workflow_file_path()), "INVALID_FRONT_MATTER_WORKFLOW.md")
    File.write!(workflow_path, "---\n- not-a-map\n---\nPrompt body\n")

    assert {:error, :workflow_front_matter_not_a_map} = Workflow.load(workflow_path)
  end

  test "SymphonyElixir.start_link starts the agent runtime" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])
    runtime_pid = Process.whereis(SymphonyElixir.AgentRuntimeSupervisor)

    on_exit(fn ->
      if is_nil(Process.whereis(SymphonyElixir.AgentRuntimeSupervisor)) do
        case Supervisor.restart_child(
               SymphonyElixir.Supervisor,
               SymphonyElixir.AgentRuntimeSupervisor
             ) do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
        end
      end
    end)

    if is_pid(runtime_pid) do
      assert :ok =
               Supervisor.terminate_child(
                 SymphonyElixir.Supervisor,
                 SymphonyElixir.AgentRuntimeSupervisor
               )
    end

    assert {:ok, pid} = SymphonyElixir.start_link()
    assert Process.whereis(SymphonyElixir.AgentRuntimeSupervisor) == pid
    assert is_pid(Process.whereis(SymphonyElixir.TaskSupervisor))
    assert is_pid(Process.whereis(SymphonyElixir.Orchestrator))

    GenServer.stop(pid)
  end

  test "orchestrator fails startup when semantic preflight fails" do
    issue_suffix = System.unique_integer([:positive])
    orchestrator_name = Module.concat(__MODULE__, "InvalidOrchestrator#{issue_suffix}")
    workflow_path = Workflow.workflow_file_path()

    on_exit(fn ->
      if pid = Process.whereis(orchestrator_name) do
        GenServer.stop(pid)
      end

      write_workflow_file!(workflow_path, tracker_kind: "memory")

      if is_nil(Process.whereis(WorkflowStore)) do
        assert {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, WorkflowStore)
      end

      if is_nil(Process.whereis(SymphonyElixir.AgentRuntimeSupervisor)) do
        assert {:ok, _pid} =
                 Supervisor.restart_child(
                   SymphonyElixir.Supervisor,
                   SymphonyElixir.AgentRuntimeSupervisor
                 )
      end
    end)

    assert :ok =
             Supervisor.terminate_child(
               SymphonyElixir.Supervisor,
               SymphonyElixir.AgentRuntimeSupervisor
             )

    assert :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, WorkflowStore)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: "token",
      tracker_project_slug: nil
    )

    previous_trap_exit = Process.flag(:trap_exit, true)

    assert {:error, :missing_linear_project_slug} =
             Orchestrator.start_link(name: orchestrator_name)

    Process.flag(:trap_exit, previous_trap_exit)

    refute Process.whereis(orchestrator_name)
  end

  test "runtime restart keeps last good settings after an invalid reload" do
    issue_suffix = System.unique_integer([:positive])
    runtime_supervisor_name = Module.concat(__MODULE__, "ReloadRuntime#{issue_suffix}")
    task_supervisor_name = Module.concat(__MODULE__, "ReloadTaskSupervisor#{issue_suffix}")
    orchestrator_name = Module.concat(__MODULE__, "ReloadOrchestrator#{issue_suffix}")

    on_exit(fn ->
      for name <- [runtime_supervisor_name, orchestrator_name, task_supervisor_name] do
        case Process.whereis(name) do
          pid when is_pid(pid) ->
            Process.unlink(pid)
            Process.exit(pid, :kill)

          _ ->
            :ok
        end
      end
    end)

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory")

    assert {:ok, runtime_pid} =
             SymphonyElixir.AgentRuntimeSupervisor.start_link(
               name: runtime_supervisor_name,
               task_supervisor_name: task_supervisor_name,
               orchestrator_name: orchestrator_name
             )

    Process.unlink(runtime_pid)
    original_orchestrator_pid = Process.whereis(orchestrator_name)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "linear",
      tracker_api_token: "token",
      tracker_project_slug: nil
    )

    assert {:error, :missing_linear_project_slug} = Config.validate!()
    assert Config.settings!().tracker.kind == "memory"

    Process.exit(original_orchestrator_pid, :kill)

    restarted_orchestrator_pid =
      eventually_value(fn ->
        case Process.whereis(orchestrator_name) do
          pid when is_pid(pid) and pid != original_orchestrator_pid ->
            case Orchestrator.snapshot(orchestrator_name, 100) do
              %{} -> pid
              _ -> nil
            end

          _ ->
            nil
        end
      end)

    assert is_pid(restarted_orchestrator_pid)
    assert Process.whereis(orchestrator_name) == restarted_orchestrator_pid
    assert Process.alive?(runtime_pid)
  end

  test "restarting the orchestrator does not overlap redispatched work" do
    issue_suffix = System.unique_integer([:positive])

    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-orchestrator-restart-#{issue_suffix}"
      )

    hook_marker = Path.join(test_root, "before-run-started")
    hook_fifo = Path.join(test_root, "before-run-blocker")
    runtime_supervisor_name = Module.concat(__MODULE__, "AgentRuntimeSupervisor#{issue_suffix}")
    task_supervisor_name = Module.concat(__MODULE__, "TaskSupervisor#{issue_suffix}")
    orchestrator_name = Module.concat(__MODULE__, "RestartOrchestrator#{issue_suffix}")

    previous_memory_issues = Application.get_env(:symphony_elixir, :memory_tracker_issues)

    issue = %Issue{
      id: "issue-restart-#{issue_suffix}",
      identifier: "MT-#{issue_suffix}",
      title: "Restart an in-flight worker",
      description: "Keep one worker active while the orchestrator restarts",
      state: "In Progress",
      url: "https://example.org/issues/MT-#{issue_suffix}",
      labels: [],
      dispatchable: true
    }

    on_exit(fn ->
      if pid = Process.whereis(runtime_supervisor_name) do
        GenServer.stop(pid)
      end

      restore_app_env(:memory_tracker_issues, previous_memory_issues)
      restart_default_runtime!()
      File.rm_rf(test_root)
    end)

    if Process.whereis(SymphonyElixir.AgentRuntimeSupervisor) do
      assert :ok =
               Supervisor.terminate_child(
                 SymphonyElixir.Supervisor,
                 SymphonyElixir.AgentRuntimeSupervisor
               )
    end

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "memory",
      workspace_root: test_root,
      poll_interval_ms: 10,
      hook_before_run: "mkfifo \"#{hook_fifo}\"; : > \"#{hook_marker}\"; read _ < \"#{hook_fifo}\"",
      hook_timeout_ms: 60_000
    )

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])

    assert {:ok, runtime_supervisor_pid} =
             SymphonyElixir.AgentRuntimeSupervisor.start_link(
               name: runtime_supervisor_name,
               task_supervisor_name: task_supervisor_name,
               orchestrator_name: orchestrator_name
             )

    Process.unlink(runtime_supervisor_pid)

    orchestrator_pid = Process.whereis(orchestrator_name)
    task_supervisor_pid = Process.whereis(task_supervisor_name)

    assert is_pid(orchestrator_pid)
    assert is_pid(task_supervisor_pid)

    first_worker_pid =
      eventually_value(fn ->
        case Task.Supervisor.children(task_supervisor_name) do
          [pid] -> pid
          _ -> nil
        end
      end)

    assert is_pid(first_worker_pid)
    assert Process.alive?(first_worker_pid)
    assert eventually_value(fn -> if File.exists?(hook_marker), do: true end)

    monitor_ref = Process.monitor(orchestrator_pid)
    Process.exit(orchestrator_pid, :kill)
    assert_receive {:DOWN, ^monitor_ref, :process, ^orchestrator_pid, :killed}, 1_000

    restarted_pid =
      eventually_value(fn ->
        case Process.whereis(orchestrator_name) do
          pid when is_pid(pid) and pid != orchestrator_pid -> pid
          _ -> nil
        end
      end)

    restarted_task_supervisor_pid =
      eventually_value(fn ->
        case Process.whereis(task_supervisor_name) do
          pid when is_pid(pid) and pid != task_supervisor_pid -> pid
          _ -> nil
        end
      end)

    assert is_pid(restarted_pid)
    assert is_pid(restarted_task_supervisor_pid)
    assert is_map(GenServer.call(restarted_pid, :snapshot))
    refute Process.alive?(first_worker_pid)

    second_worker_pid =
      eventually_value(fn ->
        children = Task.Supervisor.children(task_supervisor_name)
        assert length(children) <= 1

        case children do
          [pid] when pid != first_worker_pid -> pid
          _ -> nil
        end
      end)

    assert is_pid(second_worker_pid)
    assert Process.alive?(second_worker_pid)
  end

  test "linear issue state reconciliation fetch with no running issues is a no-op" do
    assert {:ok, []} = Client.fetch_issues_by_ids([])
  end

  test "non-active issue state stops running agent without cleaning workspace" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-nonactive-reconcile-#{System.unique_integer([:positive])}"
      )

    issue_id = "issue-1"
    issue_identifier = "MT-555"
    workspace = Path.join(test_root, issue_identifier)

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: test_root,
        tracker_active_states: ["Todo", "In Progress", "In Review"],
        tracker_terminal_states: ["Closed", "Cancelled", "Canceled", "Duplicate"]
      )

      File.mkdir_p!(test_root)
      File.mkdir_p!(workspace)

      agent_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      state = %Orchestrator.State{
        running: %{
          issue_id => %{
            pid: agent_pid,
            ref: nil,
            identifier: issue_identifier,
            issue: %Issue{id: issue_id, state: "Todo", identifier: issue_identifier},
            started_at: DateTime.utc_now()
          }
        },
        claimed: MapSet.new([issue_id]),
        codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
        retry_attempts: %{}
      }

      issue = %Issue{
        id: issue_id,
        identifier: issue_identifier,
        state: "Backlog",
        title: "Queued",
        description: "Not started",
        labels: []
      }

      updated_state = Orchestrator.reconcile_issue_states_for_test([issue], state)

      refute Map.has_key?(updated_state.running, issue_id)
      refute MapSet.member?(updated_state.claimed, issue_id)
      refute Process.alive?(agent_pid)
      assert File.exists?(workspace)
    after
      File.rm_rf(test_root)
    end
  end

  test "terminal issue state stops running agent before cleaning workspace" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-terminal-reconcile-#{System.unique_integer([:positive])}"
      )

    issue_id = "issue-2"
    issue_identifier = "MT-556"
    workspace = Path.join(test_root, issue_identifier)
    worker_alive_marker = Path.join(test_root, "worker-alive")
    cleanup_marker = Path.join(test_root, "cleanup-order")

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: test_root,
        tracker_active_states: ["Todo", "In Progress", "In Review"],
        tracker_terminal_states: ["Closed", "Cancelled", "Canceled", "Duplicate"],
        hook_before_remove: "if [ -f \"#{worker_alive_marker}\" ]; then printf alive > \"#{cleanup_marker}\"; else printf stopped > \"#{cleanup_marker}\"; fi"
      )

      File.mkdir_p!(workspace)
      {:ok, task_supervisor} = Task.Supervisor.start_link()

      {:ok, agent_pid} =
        Task.Supervisor.start_child(task_supervisor, fn ->
          Process.flag(:trap_exit, true)
          File.write!(worker_alive_marker, "alive")

          try do
            receive do
              {:EXIT, _from, :shutdown} -> :ok
            end
          after
            File.rm(worker_alive_marker)
          end
        end)

      assert eventually_value(fn -> if File.exists?(worker_alive_marker), do: true end)

      state = %Orchestrator.State{
        task_supervisor: task_supervisor,
        running: %{
          issue_id => %{
            pid: agent_pid,
            ref: nil,
            identifier: issue_identifier,
            issue: %Issue{id: issue_id, state: "In Progress", identifier: issue_identifier},
            started_at: DateTime.utc_now()
          }
        },
        claimed: MapSet.new([issue_id]),
        codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
        retry_attempts: %{}
      }

      issue = %Issue{
        id: issue_id,
        identifier: issue_identifier,
        state: "Closed",
        title: "Done",
        description: "Completed",
        labels: []
      }

      updated_state = Orchestrator.reconcile_issue_states_for_test([issue], state)

      refute Map.has_key?(updated_state.running, issue_id)
      refute MapSet.member?(updated_state.claimed, issue_id)
      refute Process.alive?(agent_pid)
      assert File.read!(cleanup_marker) == "stopped"
      refute File.exists?(workspace)
    after
      File.rm_rf(test_root)
    end
  end

  test "terminal cleanup uses the workspace recorded for the running issue" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-terminal-recorded-workspace-#{System.unique_integer([:positive])}"
      )

    old_root = Path.join(test_root, "old-root")
    new_root = Path.join(test_root, "new-root")
    issue_id = "issue-recorded-workspace"
    issue_identifier = "MT-557"
    old_workspace = Path.join(old_root, issue_identifier)
    new_workspace = Path.join(new_root, issue_identifier)

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: old_root,
        tracker_active_states: ["Todo", "In Progress", "In Review"],
        tracker_terminal_states: ["Closed", "Cancelled", "Canceled", "Duplicate"]
      )

      File.mkdir_p!(old_workspace)
      File.mkdir_p!(new_workspace)

      agent_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      state = %Orchestrator.State{
        running: %{
          issue_id => %{
            pid: agent_pid,
            ref: nil,
            identifier: issue_identifier,
            issue: %Issue{id: issue_id, state: "In Progress", identifier: issue_identifier},
            workspace_path: old_workspace,
            started_at: DateTime.utc_now()
          }
        },
        claimed: MapSet.new([issue_id]),
        codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
        retry_attempts: %{}
      }

      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: new_root)

      issue = %Issue{
        id: issue_id,
        identifier: issue_identifier,
        state: "Closed",
        title: "Done",
        description: "Completed",
        labels: []
      }

      _updated_state = Orchestrator.reconcile_issue_states_for_test([issue], state)

      refute File.exists?(old_workspace)
      assert File.exists?(new_workspace)
    after
      File.rm_rf(test_root)
    end
  end

  test "missing running issues stop active agents without cleaning the workspace" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-missing-running-reconcile-#{System.unique_integer([:positive])}"
      )

    previous_memory_issues = Application.get_env(:symphony_elixir, :memory_tracker_issues)
    issue_id = "issue-missing"
    issue_identifier = "MT-557"

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        tracker_kind: "memory",
        workspace_root: test_root,
        tracker_active_states: ["Todo", "In Progress", "In Review"],
        tracker_terminal_states: ["Closed", "Cancelled", "Canceled", "Duplicate"],
        poll_interval_ms: 30_000
      )

      Application.put_env(:symphony_elixir, :memory_tracker_issues, [])

      orchestrator_name = Module.concat(__MODULE__, :MissingRunningIssueOrchestrator)
      {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

      on_exit(fn ->
        restore_app_env(:memory_tracker_issues, previous_memory_issues)

        if Process.alive?(pid) do
          Process.exit(pid, :normal)
        end
      end)

      Process.sleep(50)

      assert {:ok, workspace} =
               SymphonyElixir.PathSafety.canonicalize(Path.join(test_root, issue_identifier))

      File.mkdir_p!(workspace)

      agent_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      initial_state = :sys.get_state(pid)

      running_entry = %{
        pid: agent_pid,
        ref: nil,
        identifier: issue_identifier,
        issue: %Issue{id: issue_id, state: "In Progress", identifier: issue_identifier},
        started_at: DateTime.utc_now()
      }

      :sys.replace_state(pid, fn _ ->
        initial_state
        |> Map.put(:running, %{issue_id => running_entry})
        |> Map.put(:claimed, MapSet.new([issue_id]))
        |> Map.put(:retry_attempts, %{})
      end)

      send(pid, :tick)
      Process.sleep(100)
      state = :sys.get_state(pid)

      refute Map.has_key?(state.running, issue_id)
      refute MapSet.member?(state.claimed, issue_id)
      refute Process.alive?(agent_pid)
      assert File.exists?(workspace)
    after
      restore_app_env(:memory_tracker_issues, previous_memory_issues)
      File.rm_rf(test_root)
    end
  end

  test "reconcile updates running issue state for active issues" do
    issue_id = "issue-3"

    state = %Orchestrator.State{
      running: %{
        issue_id => %{
          pid: self(),
          ref: nil,
          identifier: "MT-557",
          issue: %Issue{
            id: issue_id,
            identifier: "MT-557",
            state: "Todo"
          },
          started_at: DateTime.utc_now()
        }
      },
      claimed: MapSet.new([issue_id]),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    issue = %Issue{
      id: issue_id,
      identifier: "MT-557",
      state: "In Progress",
      title: "Active state refresh",
      description: "State should be refreshed",
      labels: [],
      dispatchable: true
    }

    updated_state = Orchestrator.reconcile_issue_states_for_test([issue], state)
    updated_entry = updated_state.running[issue_id]

    assert Map.has_key?(updated_state.running, issue_id)
    assert MapSet.member?(updated_state.claimed, issue_id)
    assert updated_entry.issue.state == "In Progress"
  end

  test "reconcile stops running issue when it is reassigned away from this worker" do
    issue_id = "issue-reassigned"

    agent_pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    state = %Orchestrator.State{
      running: %{
        issue_id => %{
          pid: agent_pid,
          ref: nil,
          identifier: "MT-561",
          issue: %Issue{
            id: issue_id,
            identifier: "MT-561",
            state: "In Progress",
            dispatchable: true
          },
          started_at: DateTime.utc_now()
        }
      },
      claimed: MapSet.new([issue_id]),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    issue = %Issue{
      id: issue_id,
      identifier: "MT-561",
      state: "In Progress",
      title: "Reassigned active issue",
      description: "Worker should stop",
      labels: [],
      dispatchable: false
    }

    updated_state = Orchestrator.reconcile_issue_states_for_test([issue], state)

    refute Map.has_key?(updated_state.running, issue_id)
    refute MapSet.member?(updated_state.claimed, issue_id)
    refute Process.alive?(agent_pid)
  end

  test "reconcile stops running issue when a required label is removed" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_required_labels: ["symphony"])

    issue_id = "issue-unlabeled"

    agent_pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    state = %Orchestrator.State{
      running: %{
        issue_id => %{
          pid: agent_pid,
          ref: nil,
          identifier: "MT-562",
          issue: %Issue{
            id: issue_id,
            identifier: "MT-562",
            state: "In Progress",
            labels: ["symphony"]
          },
          started_at: DateTime.utc_now()
        }
      },
      claimed: MapSet.new([issue_id]),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    issue = %Issue{
      id: issue_id,
      identifier: "MT-562",
      state: "In Progress",
      title: "Opted out active issue",
      labels: []
    }

    updated_state = Orchestrator.reconcile_issue_states_for_test([issue], state)

    refute Map.has_key?(updated_state.running, issue_id)
    refute MapSet.member?(updated_state.claimed, issue_id)
    refute Process.alive?(agent_pid)
  end

  test "reconcile releases a blocked issue when a required label is removed" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_required_labels: ["symphony"])

    issue_id = "blocked-unlabeled"

    state = %Orchestrator.State{
      blocked: %{
        issue_id => %{
          identifier: "MT-564",
          error: "operator input required",
          worker_host: nil
        }
      },
      claimed: MapSet.new([issue_id]),
      retry_attempts: %{}
    }

    issue = %Issue{
      id: issue_id,
      identifier: "MT-564",
      title: "Blocked but opted out",
      state: "In Progress",
      labels: []
    }

    updated_state = Orchestrator.reconcile_blocked_issue_states_for_test([issue], state)

    refute Map.has_key?(updated_state.blocked, issue_id)
    refute MapSet.member?(updated_state.claimed, issue_id)
  end

  test "retry releases its claim when a required label is removed" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_required_labels: ["symphony"])

    issue_id = "retry-unlabeled"

    state = %Orchestrator.State{
      claimed: MapSet.new([issue_id]),
      retry_attempts: %{}
    }

    issue = %Issue{
      id: issue_id,
      identifier: "MT-565",
      title: "Retry opted out",
      state: "In Progress",
      labels: []
    }

    updated_state =
      Orchestrator.handle_retry_issue_lookup_for_test(issue, state, issue_id, 1, %{
        identifier: issue.identifier,
        error: "agent exited"
      })

    refute MapSet.member?(updated_state.claimed, issue_id)
    refute Map.has_key?(updated_state.retry_attempts, issue_id)
  end

  test "authoritative dispatch gate rejects an Agent Eligible R3 issue before dispatch state" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "linear",
      tracker_project_slug: "development-automation-725d5477b053",
      tracker_team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
      tracker_required_labels: ["Agent Eligible"],
      tracker_active_states: ["Ready"],
      max_concurrent_agents: 1
    )

    issue = %Issue{
      id: "r3-dispatch-blocked",
      identifier: "NEM-R3",
      title: "R3 must never dispatch",
      state: "Ready",
      labels: ["Agent Eligible", "R3 — Sensitive", "None"],
      project_slug: "development-automation-725d5477b053",
      team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
      dispatchable: true
    }

    state = %Orchestrator.State{
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{}
    }

    refute Orchestrator.should_dispatch_issue_for_test(issue, state)
    refute AutonomousEligibility.authoritative_dispatchable?(issue, Config.settings!().tracker)

    updated_state =
      Orchestrator.choose_issues_for_test([issue], state, fn ["r3-dispatch-blocked"] -> {:ok, [issue]} end)

    assert updated_state.gates == %{}
    assert updated_state.running == %{}
    assert updated_state.claimed == MapSet.new()
    assert updated_state.retry_attempts == %{}
  end

  test "top-level guarded task path rejects a mis-scoped R3 issue without retry or side effects" do
    test_root = Path.join(System.tmp_dir!(), "symphony-elixir-top-level-r3")
    hook_marker = Path.join(test_root, "after-create-ran")
    test_pid = self()
    File.rm_rf!(test_root)

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        tracker_kind: "linear",
        tracker_project_slug: "configured-project",
        tracker_team_id: "configured-team",
        tracker_required_labels: ["Agent Eligible"],
        tracker_active_states: ["Ready"],
        workspace_root: test_root,
        hook_after_create: "touch #{hook_marker}",
        max_concurrent_agents: 1
      )

      Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
        send(test_pid, {:top_level_agent_runner_started, issue.id})
      end)

      on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

      issue = %Issue{
        id: "top-level-r3",
        identifier: "NEM-TOP-R3",
        title: "Out-of-scope R3 must fail closed",
        state: "Ready",
        labels: ["Agent Eligible", "R3 — Sensitive", "None"],
        project_slug: "other-project",
        team_id: "other-team",
        blocked_by: [],
        dispatchable: true
      }

      {:ok, task_supervisor} = Task.Supervisor.start_link()

      state = %Orchestrator.State{
        task_supervisor: task_supervisor,
        max_concurrent_agents: 1,
        running: %{},
        claimed: MapSet.new(),
        blocked: %{},
        retry_attempts: %{}
      }

      state =
        Orchestrator.choose_issues_for_test(
          [issue],
          state,
          sequenced_fetcher([{:ok, [issue]}, {:ok, [issue]}])
        )

      refute_receive {:top_level_agent_runner_started, _}, 100
      refute File.exists?(hook_marker)
      refute File.exists?(Path.join(test_root, issue.identifier))

      assert state.gates == %{}
      assert state.running == %{}
      assert state.claimed == MapSet.new()
      assert state.retry_attempts == %{}
    after
      File.rm_rf(test_root)
    end
  end

  test "retry revalidation drops an issue that became ineligible after failure" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "linear",
      tracker_project_slug: "development-automation-725d5477b053",
      tracker_team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
      tracker_required_labels: ["Agent Eligible"],
      tracker_active_states: ["Ready"],
      max_concurrent_agents: 1
    )

    issue_id = "retry-became-r3"

    stale_issue = %Issue{
      id: issue_id,
      identifier: "NEM-R3-RETRY",
      title: "Retry becomes ineligible",
      state: "Ready",
      labels: ["Agent Eligible", "R2 — Bounded Development", "None"],
      project_slug: "development-automation-725d5477b053",
      team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
      dispatchable: true
    }

    ineligible_issue = %{
      stale_issue
      | labels: ["Agent Eligible", "R3 — Sensitive", "None"]
    }

    assert {:skip, ^ineligible_issue} =
             Orchestrator.revalidate_issue_for_dispatch_for_test(stale_issue, fn [^issue_id] ->
               {:ok, [ineligible_issue]}
             end)

    state = %Orchestrator.State{
      claimed: MapSet.new([issue_id]),
      retry_attempts: %{issue_id => %{attempt: 1, timer_ref: nil}}
    }

    updated_state =
      Orchestrator.handle_retry_issue_lookup_for_test(
        ineligible_issue,
        state,
        issue_id,
        1,
        %{identifier: ineligible_issue.identifier, error: "agent exited"}
      )

    refute MapSet.member?(updated_state.claimed, issue_id)
    refute Map.has_key?(updated_state.retry_attempts, issue_id)
    refute Map.has_key?(updated_state.running, issue_id)
  end

  test "runner refuses an ineligible issue before workspace creation" do
    test_root = Path.join(System.tmp_dir!(), "symphony-elixir-ineligible-runner")
    File.rm_rf!(test_root)

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        tracker_kind: "linear",
        tracker_project_slug: "development-automation-725d5477b053",
        tracker_team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
        tracker_required_labels: ["Agent Eligible"],
        tracker_active_states: ["Ready"],
        workspace_root: test_root,
        max_concurrent_agents: 1
      )

      issue = %Issue{
        id: "runner-r4",
        identifier: "NEM-R4",
        title: "R4 must not create a workspace",
        state: "Ready",
        labels: ["Agent Eligible", "R4 — Owner Only", "None"],
        project_slug: "development-automation-725d5477b053",
        team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
        dispatchable: true
      }

      assert {:error, :ineligible_for_autonomous_dispatch} =
               AgentRunner.run(issue, nil, issue_state_fetcher: fn ["runner-r4"] -> {:ok, [issue]} end)

      refute File.exists?(Path.join(test_root, issue.identifier))
    after
      File.rm_rf(test_root)
    end
  end

  test "runner tracker exception is typed fail-closed before workspace creation" do
    test_root = Path.join(System.tmp_dir!(), "symphony-elixir-exception-runner")
    File.rm_rf!(test_root)

    try do
      guarded_orchestrator_workflow!(workspace_root: test_root, max_concurrent_agents: 1)
      issue = guarded_integration_issue("runner-lookup-exception", "R1 — Low Risk")

      assert {:error, {:eligibility_unconfirmed, {:tracker_exception, %RuntimeError{}}}} =
               AgentRunner.run(issue, nil, issue_state_fetcher: fn _issue_ids -> raise "tracker unavailable" end)

      refute File.exists?(Path.join(test_root, issue.identifier))
    after
      File.rm_rf(test_root)
    end
  end

  test "orchestrator rejects a refreshed R3 issue before active state or retry state" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:agent_runner_started, issue.id})
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    initially_seen_as_eligible = guarded_integration_issue("orchestrator-r3", "R1 — Low Risk")
    refreshed_as_ineligible = %{initially_seen_as_eligible | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}

    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    updated_state =
      Orchestrator.choose_issues_for_test(
        [initially_seen_as_eligible],
        state,
        fn ["orchestrator-r3"] -> {:ok, [refreshed_as_ineligible]} end
      )

    assert updated_state.gates == %{}
    assert updated_state.running == %{}
    assert updated_state.claimed == MapSet.new()
    assert updated_state.retry_attempts == %{}
    assert Task.Supervisor.children(task_supervisor) == []
    refute_receive {:agent_runner_started, _}, 100
  end

  test "Agent Eligible R3 issue is rejected before any eligibility gate or side effect" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:agent_runner_started, issue.id})
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    issue = guarded_integration_issue("gate-r3", "R3 — Sensitive")
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    updated_state =
      Orchestrator.choose_issues_for_test([issue], state, fn ["gate-r3"] -> {:ok, [issue]} end)

    assert updated_state.gates == %{}
    assert updated_state.running == %{}
    assert updated_state.claimed == MapSet.new()
    assert updated_state.retry_attempts == %{}
    assert Task.Supervisor.children(task_supervisor) == []
    refute_receive {:agent_runner_started, _}, 100
  end

  test "owner-authorized R3 reaches exactly one guarded dispatch gate" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)

    issue = %{
      guarded_integration_issue("authorized-r3", "R3 — Sensitive")
      | labels: ["Agent Eligible", "R3 — Sensitive", "Owner Authorized", "Owner Review"]
    }

    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    updated_state =
      Orchestrator.choose_issues_for_test(
        [issue],
        state,
        fn ["authorized-r3"] -> {:ok, [issue]} end
      )

    assert map_size(updated_state.gates) == 1
    assert Map.has_key?(updated_state.gates, issue.id)
    assert updated_state.running == %{}
    assert updated_state.retry_attempts == %{}

    Task.Supervisor.terminate_child(task_supervisor, updated_state.gates[issue.id].pid)
  end

  test "gate revalidation rejects an R1 issue changed to R3 before AgentRunner" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:agent_runner_started, issue.id})
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    eligible_issue = guarded_integration_issue("gate-mutated-r3", "R1 — Low Risk")
    ineligible_issue = %{eligible_issue | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}

    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    updated_state =
      Orchestrator.choose_issues_for_test(
        [eligible_issue],
        state,
        sequenced_fetcher([{:ok, [eligible_issue]}, {:ok, [ineligible_issue]}])
      )

    assert_receive {:autonomous_gate_rejected, "gate-mutated-r3", gate_pid, :ineligible_for_autonomous_dispatch},
                   1_000

    updated_state =
      Orchestrator.handle_autonomous_gate_rejected_for_test(
        updated_state,
        eligible_issue.id,
        gate_pid,
        :ineligible_for_autonomous_dispatch
      )

    assert updated_state.gates == %{}
    assert updated_state.running == %{}
    assert updated_state.claimed == MapSet.new()
    assert updated_state.retry_attempts == %{}
    assert Task.Supervisor.children(task_supervisor) == []
    refute_receive {:agent_runner_started, _}, 100
  end

  test "AgentRunner revalidates immediately before side effects after a risk mutation" do
    test_root = Path.join(System.tmp_dir!(), "symphony-elixir-runner-boundary")
    hook_marker = Path.join(test_root, "hook-ran")
    File.rm_rf!(test_root)
    test_pid = self()

    try do
      guarded_orchestrator_workflow!(
        max_concurrent_agents: 1,
        workspace_root: test_root,
        hook_before_run: "touch #{hook_marker}"
      )

      Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
        send(test_pid, {:agent_runner_started, self(), issue.id})
      end)

      on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

      eligible_issue = guarded_integration_issue("runner-mutated-r3", "R1 — Low Risk")
      ineligible_issue = %{eligible_issue | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}
      {:ok, task_supervisor} = Task.Supervisor.start_link()

      state = %Orchestrator.State{
        task_supervisor: task_supervisor,
        max_concurrent_agents: 1,
        running: %{},
        claimed: MapSet.new(),
        blocked: %{},
        retry_attempts: %{}
      }

      updated_state =
        Orchestrator.choose_issues_for_test(
          [eligible_issue],
          state,
          sequenced_fetcher([
            {:ok, [eligible_issue]},
            {:ok, [eligible_issue]},
            {:ok, [ineligible_issue]}
          ])
        )

      assert_receive {:autonomous_gate_passed, "runner-mutated-r3", gate_pid, ^eligible_issue, nil, nil},
                     1_000

      updated_state =
        Orchestrator.handle_autonomous_gate_passed_for_test(
          updated_state,
          eligible_issue.id,
          gate_pid,
          eligible_issue,
          nil,
          nil
        )

      assert_receive {:agent_runner_started, agent_pid, "runner-mutated-r3"}, 1_000

      assert_receive {:agent_non_retryable, "runner-mutated-r3", ^agent_pid, :ineligible_for_autonomous_dispatch},
                     1_000

      updated_state =
        Orchestrator.handle_agent_non_retryable_for_test(
          updated_state,
          eligible_issue.id,
          agent_pid,
          :ineligible_for_autonomous_dispatch
        )

      assert updated_state.running == %{}
      assert updated_state.claimed == MapSet.new()
      assert updated_state.retry_attempts == %{}
      refute File.exists?(Path.join(test_root, eligible_issue.identifier))
      refute File.exists?(hook_marker)
    after
      File.rm_rf(test_root)
    end
  end

  test "authorization rejection survives the monitored gate task without auxiliary ordering" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)

    eligible_issue = guarded_integration_issue("monitored-r3", "R1 — Low Risk")
    ineligible_issue = %{eligible_issue | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    state =
      Orchestrator.choose_issues_for_test(
        [eligible_issue],
        state,
        sequenced_fetcher([
          {:ok, [eligible_issue]},
          {:ok, [eligible_issue]},
          {:ok, [ineligible_issue]}
        ])
      )

    assert_receive {:autonomous_gate_passed, "monitored-r3", gate_pid, ^eligible_issue, nil, nil}, 1_000
    gate_ref = state.gates[eligible_issue.id].ref

    state =
      Orchestrator.handle_autonomous_gate_passed_for_test(
        state,
        eligible_issue.id,
        gate_pid,
        eligible_issue,
        nil,
        nil
      )

    non_retryable_reason = {:shutdown, {:non_retryable, :ineligible_for_autonomous_dispatch}}
    assert_receive {:DOWN, ^gate_ref, :process, ^gate_pid, ^non_retryable_reason}, 1_000

    {:noreply, state} =
      Orchestrator.handle_info(
        {:DOWN, gate_ref, :process, gate_pid, non_retryable_reason},
        state
      )

    assert state.gates == %{}
    assert state.running == %{}
    assert state.claimed == MapSet.new()
    assert state.retry_attempts == %{}
    assert Task.Supervisor.children(task_supervisor) == []
  end

  test "malformed gate lookup fails closed without a worker or retry" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:agent_runner_started, issue.id})
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    issue = guarded_integration_issue("gate-malformed", "R1 — Low Risk")
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    updated_state =
      Orchestrator.choose_issues_for_test(
        [issue],
        state,
        sequenced_fetcher([{:ok, [issue]}, {:ok, [%{id: issue.id, state: "Ready"}]}])
      )

    assert_receive {:autonomous_gate_rejected, "gate-malformed", gate_pid, {:eligibility_unconfirmed, :malformed_tracker_response}},
                   1_000

    updated_state =
      Orchestrator.handle_autonomous_gate_rejected_for_test(
        updated_state,
        issue.id,
        gate_pid,
        {:eligibility_unconfirmed, :malformed_tracker_response}
      )

    assert updated_state.gates == %{}
    assert updated_state.running == %{}
    assert updated_state.retry_attempts == %{}
    assert Task.Supervisor.children(task_supervisor) == []
    refute_receive {:agent_runner_started, _}, 100
  end

  test "guarded gate rejects R4, owner-gated, blocked, and ambiguous-risk candidates" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:agent_runner_started, issue.id})
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    issues = [
      guarded_integration_issue("gate-r4", "R4 — Owner Only"),
      %{guarded_integration_issue("gate-owner", "R1 — Low Risk") | labels: ["Agent Eligible", "R1 — Low Risk", "None", "Owner Review"]},
      %{guarded_integration_issue("gate-blocked", "R1 — Low Risk") | blocked_by: [%{id: "blocker", state: "In Progress"}]},
      %{guarded_integration_issue("gate-ambiguous-risk", "R1 — Low Risk") | labels: ["Agent Eligible", "R1 — Low Risk", "R2 — Bounded Development", "None"]}
    ]

    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    final_state =
      Enum.reduce(issues, state, fn issue, state ->
        issue_id = issue.id

        state =
          Orchestrator.choose_issues_for_test(
            [issue],
            state,
            fn [^issue_id] -> {:ok, [issue]} end
          )

        assert state.gates == %{}
        assert state.running == %{}
        assert state.claimed == MapSet.new()
        assert state.retry_attempts == %{}
        state
      end)

    assert final_state.gates == %{}
    assert final_state.running == %{}
    assert final_state.retry_attempts == %{}
    refute_receive {:agent_runner_started, _}, 100
  end

  test "duplicate ineligible guarded candidates create no eligibility gate" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    issue = guarded_integration_issue("duplicate-candidate", "R3 — Sensitive")
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    issue_id = issue.id
    state = Orchestrator.choose_issues_for_test([issue, issue], state, fn [^issue_id] -> {:ok, [issue]} end)

    assert state.gates == %{}
    assert state.gates == %{}
    assert state.running == %{}
    assert state.retry_attempts == %{}
  end

  test "legacy Linear configuration without Agent Eligible retains provider routing" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "linear",
      tracker_project_slug: "legacy-project",
      tracker_required_labels: ["symphony"],
      tracker_active_states: ["Ready"]
    )

    issue = %Issue{
      id: "legacy-linear",
      identifier: "NEM-LEGACY",
      title: "Legacy routing",
      state: "Ready",
      labels: ["symphony"],
      dispatchable: true
    }

    refute AutonomousEligibility.guarded?(Config.settings!().tracker)
    assert AutonomousEligibility.dispatchable?(issue, Config.settings!().tracker)
  end

  test "concurrency one starts only one gate and one AgentRunner for two candidates" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:concurrency_agent_started, self(), issue.id})

      receive do
        :release_concurrency_agent -> :ok
      end
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    first_issue = guarded_integration_issue("concurrency-first", "R1 — Low Risk")
    second_issue = guarded_integration_issue("concurrency-second", "R1 — Low Risk")
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    fetcher = fn [issue_id] ->
      issue = if issue_id == first_issue.id, do: first_issue, else: second_issue
      {:ok, [issue]}
    end

    updated_state = Orchestrator.choose_issues_for_test([first_issue, second_issue], state, fetcher)

    assert map_size(updated_state.gates) == 1
    assert Map.has_key?(updated_state.gates, first_issue.id)
    refute Orchestrator.should_dispatch_issue_for_test(second_issue, updated_state)
    assert_receive {:concurrency_agent_started, agent_pid, "concurrency-first"}, 1_000
    refute_receive {:concurrency_agent_started, _, _}, 100

    send(agent_pid, :release_concurrency_agent)
    assert :ok = Task.Supervisor.terminate_child(task_supervisor, agent_pid)
  end

  test "pending gate blocks a second candidate and a retry gate" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    pending_issue = guarded_integration_issue("pending-gate", "R1 — Low Risk")
    second_issue = guarded_integration_issue("pending-second", "R1 — Low Risk")

    state = %Orchestrator.State{
      max_concurrent_agents: 1,
      gates: %{pending_issue.id => %{pid: self(), ref: make_ref()}},
      running: %{},
      claimed: MapSet.new([second_issue.id]),
      blocked: %{},
      retry_attempts: %{}
    }

    refute Orchestrator.should_dispatch_issue_for_test(second_issue, state)

    retry_state =
      Orchestrator.handle_retry_issue_for_test(
        state,
        second_issue.id,
        1,
        %{identifier: second_issue.identifier, error: "retry"},
        fn ["pending-second"] -> {:ok, [second_issue]} end
      )

    assert retry_state.gates == state.gates
    assert map_size(retry_state.retry_attempts) == 1
    refute Map.has_key?(retry_state.gates, second_issue.id)
    Process.cancel_timer(retry_state.retry_attempts[second_issue.id].timer_ref)
  end

  test "gate rejection releases its reservation for the next eligible issue" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    rejected_issue = guarded_integration_issue("reservation-rejected", "R1 — Low Risk")
    rejected_issue_r3 = %{rejected_issue | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}
    next_issue = guarded_integration_issue("reservation-next", "R1 — Low Risk")
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    rejected_state =
      Orchestrator.choose_issues_for_test(
        [rejected_issue],
        state,
        sequenced_fetcher([{:ok, [rejected_issue]}, {:ok, [rejected_issue_r3]}])
      )

    assert_receive {:autonomous_gate_rejected, "reservation-rejected", gate_pid, :ineligible_for_autonomous_dispatch},
                   1_000

    released_state =
      Orchestrator.handle_autonomous_gate_rejected_for_test(
        rejected_state,
        rejected_issue.id,
        gate_pid,
        :ineligible_for_autonomous_dispatch
      )

    assert released_state.gates == %{}

    next_state =
      Orchestrator.choose_issues_for_test(
        [next_issue],
        released_state,
        fn ["reservation-next"] -> {:ok, [next_issue]} end
      )

    assert map_size(next_state.gates) == 1
    assert Map.has_key?(next_state.gates, next_issue.id)
    Task.Supervisor.terminate_child(task_supervisor, next_state.gates[next_issue.id].pid)
  end

  test "active autonomous issue that becomes R3 is stopped without retry" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    eligible_issue = guarded_integration_issue("active-mutated-r3", "R1 — Low Risk")
    ineligible_issue = %{eligible_issue | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    {:ok, worker_pid} =
      Task.Supervisor.start_child(task_supervisor, fn ->
        receive do
          :stop -> :ok
        end
      end)

    ref = Process.monitor(worker_pid)

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{
        eligible_issue.id => %{
          pid: worker_pid,
          ref: ref,
          identifier: eligible_issue.identifier,
          issue: eligible_issue,
          autonomous: true,
          started_at: DateTime.utc_now()
        }
      },
      claimed: MapSet.new([eligible_issue.id]),
      blocked: %{},
      retry_attempts: %{}
    }

    state =
      Orchestrator.reconcile_running_issues_for_test(
        state,
        fn ["active-mutated-r3"] -> {:ok, [ineligible_issue]} end
      )

    refute Map.has_key?(state.running, eligible_issue.id)
    refute MapSet.member?(state.claimed, eligible_issue.id)
    refute Map.has_key?(state.retry_attempts, eligible_issue.id)
    refute Process.alive?(worker_pid)
  end

  test "autonomous running issue stops after three consecutive refresh failures" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    issue = guarded_integration_issue("refresh-fails", "R1 — Low Risk")
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    {:ok, worker_pid} =
      Task.Supervisor.start_child(task_supervisor, fn ->
        receive do
          :stop -> :ok
        end
      end)

    ref = Process.monitor(worker_pid)

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{
        issue.id => %{
          pid: worker_pid,
          ref: ref,
          identifier: issue.identifier,
          issue: issue,
          autonomous: true,
          started_at: DateTime.utc_now()
        }
      },
      claimed: MapSet.new([issue.id]),
      blocked: %{},
      retry_attempts: %{}
    }

    fetcher = fn ["refresh-fails"] -> raise "tracker unavailable" end
    state = Orchestrator.reconcile_running_issues_for_test(state, fetcher)
    assert state.eligibility_refresh_failures[issue.id].count == 1
    state = Orchestrator.reconcile_running_issues_for_test(state, fetcher)
    assert state.eligibility_refresh_failures[issue.id].count == 2
    state = Orchestrator.reconcile_running_issues_for_test(state, fetcher)

    refute Map.has_key?(state.running, issue.id)
    refute MapSet.member?(state.claimed, issue.id)
    refute Map.has_key?(state.retry_attempts, issue.id)
    refute Process.alive?(worker_pid)
  end

  test "successful confirmed eligible refresh resets the failure counter" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    issue = guarded_integration_issue("refresh-resets", "R1 — Low Risk")
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    {:ok, worker_pid} =
      Task.Supervisor.start_child(task_supervisor, fn ->
        receive do
          :stop -> :ok
        end
      end)

    ref = Process.monitor(worker_pid)

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{
        issue.id => %{
          pid: worker_pid,
          ref: ref,
          identifier: issue.identifier,
          issue: issue,
          autonomous: true,
          started_at: DateTime.utc_now()
        }
      },
      claimed: MapSet.new([issue.id]),
      blocked: %{},
      retry_attempts: %{},
      eligibility_refresh_failures: %{issue.id => %{count: 2, reason: :prior_failure}}
    }

    state =
      Orchestrator.reconcile_running_issues_for_test(
        state,
        fn ["refresh-resets"] -> {:ok, [issue]} end
      )

    assert state.eligibility_refresh_failures == %{}
    assert Map.has_key?(state.running, issue.id)
    send(worker_pid, :stop)
    assert :ok = Task.Supervisor.terminate_child(task_supervisor, worker_pid)
  end

  test "orchestrator reaches AgentRunner exactly once for an eligible R1 issue" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:agent_runner_started, self(), issue.id})

      receive do
        :release_agent_runner -> :ok
      end
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    issue = guarded_integration_issue("orchestrator-r1", "R1 — Low Risk")
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      retry_attempts: %{}
    }

    updated_state =
      Orchestrator.choose_issues_for_test([issue], state, fn ["orchestrator-r1"] -> {:ok, [issue]} end)

    assert_receive {:agent_runner_started, worker_pid, "orchestrator-r1"}, 1_000
    refute_receive {:agent_runner_started, _, "orchestrator-r1"}, 100

    updated_state =
      Orchestrator.handle_autonomous_gate_passed_for_test(
        updated_state,
        issue.id,
        worker_pid,
        issue,
        nil,
        nil
      )

    assert Map.has_key?(updated_state.running, issue.id)
    assert MapSet.member?(updated_state.claimed, issue.id)
    assert updated_state.retry_attempts == %{}
    assert Task.Supervisor.children(task_supervisor) == [worker_pid]

    second_issue = guarded_integration_issue("orchestrator-r1-second", "R1 — Low Risk")
    refute Orchestrator.should_dispatch_issue_for_test(second_issue, updated_state)

    send(worker_pid, :release_agent_runner)
    assert :ok = Task.Supervisor.terminate_child(task_supervisor, worker_pid)
  end

  test "retry re-fetch cancels an eligible R1 issue after it becomes R3" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:agent_runner_started, issue.id})
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    issue = guarded_integration_issue("retry-r3", "R1 — Low Risk")
    ineligible_issue = %{issue | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}

    state = %Orchestrator.State{
      claimed: MapSet.new([issue.id]),
      retry_attempts: %{issue.id => %{attempt: 1, timer_ref: nil}},
      running: %{}
    }

    updated_state =
      Orchestrator.handle_retry_issue_for_test(
        state,
        issue.id,
        1,
        %{identifier: issue.identifier, error: "agent exited"},
        fn ["retry-r3"] -> {:ok, [ineligible_issue]} end
      )

    refute_receive {:agent_runner_started, _}, 100
    refute MapSet.member?(updated_state.claimed, issue.id)
    refute Map.has_key?(updated_state.running, issue.id)
    refute Map.has_key?(updated_state.retry_attempts, issue.id)
  end

  test "retry-time gate rejection releases the claim and restores capacity" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)

    issue = guarded_integration_issue("retry-gate-r3", "R1 — Low Risk")
    ineligible_issue = %{issue | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}
    unrelated_issue_id = "unrelated-claim"
    timer_ref = Process.send_after(self(), :stale_retry_timer, 60_000)
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %Orchestrator.State{
      task_supervisor: task_supervisor,
      max_concurrent_agents: 1,
      running: %{},
      claimed: MapSet.new([issue.id, unrelated_issue_id]),
      blocked: %{},
      retry_attempts: %{
        issue.id => %{attempt: 1, timer_ref: timer_ref}
      }
    }

    state =
      Orchestrator.handle_retry_issue_for_test(
        state,
        issue.id,
        1,
        %{identifier: issue.identifier, error: "runtime failure"},
        sequenced_fetcher([
          {:ok, [issue]},
          {:ok, [issue]},
          {:ok, [ineligible_issue]}
        ])
      )

    assert_receive {:autonomous_gate_rejected, "retry-gate-r3", gate_pid, :ineligible_for_autonomous_dispatch}, 1_000

    state =
      Orchestrator.handle_autonomous_gate_rejected_for_test(
        state,
        issue.id,
        gate_pid,
        :ineligible_for_autonomous_dispatch
      )

    assert state.gates == %{}
    assert state.running == %{}
    assert state.claimed == MapSet.new([unrelated_issue_id])
    assert state.retry_attempts == %{}
    assert Process.read_timer(timer_ref) == false

    assert state.claimed == MapSet.new([unrelated_issue_id])

    next_issue = guarded_integration_issue("after-retry-gate", "R1 — Low Risk")

    next_state =
      Orchestrator.choose_issues_for_test(
        [next_issue],
        state,
        sequenced_fetcher([{:ok, [next_issue]}, {:ok, [next_issue]}])
      )

    assert map_size(next_state.gates) == 1
    assert Map.has_key?(next_state.gates, next_issue.id)
  end

  test "gate monitor cleanup releases only its reservation and is idempotent" do
    issue_id = "crashed-gate"
    unrelated_issue_id = "unrelated-gate-claim"
    timer_ref = Process.send_after(self(), :crashed_gate_retry_timer, 60_000)
    gate_ref = make_ref()
    gate_pid = self()

    state = %Orchestrator.State{
      gates: %{issue_id => %{pid: gate_pid, ref: gate_ref}},
      claimed: MapSet.new([issue_id, unrelated_issue_id]),
      retry_attempts: %{issue_id => %{timer_ref: timer_ref}},
      running: %{}
    }

    {:noreply, state} =
      Orchestrator.handle_info(
        {:DOWN, gate_ref, :process, gate_pid, :shutdown},
        state
      )

    assert state.gates == %{}
    assert state.running == %{}
    assert state.claimed == MapSet.new([unrelated_issue_id])
    assert state.retry_attempts == %{}
    assert Process.read_timer(timer_ref) == false

    {:noreply, duplicate_state} =
      Orchestrator.handle_info(
        {:DOWN, gate_ref, :process, gate_pid, :shutdown},
        state
      )

    assert duplicate_state == state
  end

  test "eligibility lookup errors fail closed without dispatch or retry" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    test_pid = self()

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      send(test_pid, {:agent_runner_started, issue.id})
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :agent_runner_observer) end)

    issue_id = "lookup-error"

    state = %Orchestrator.State{
      claimed: MapSet.new([issue_id]),
      retry_attempts: %{},
      running: %{}
    }

    updated_state =
      Orchestrator.schedule_issue_retry_for_test(
        state,
        issue_id,
        1,
        %{identifier: "NEM-LOOKUP", error: "agent exited"},
        fn ["lookup-error"] -> raise "tracker unavailable" end
      )

    refute_receive {:agent_runner_started, _}, 100
    refute MapSet.member?(updated_state.claimed, issue_id)
    assert updated_state.retry_attempts == %{}
    assert updated_state.running == %{}
  end

  test "retry releases its claim when dispatch revalidation no longer finds the issue" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-retry-refresh-#{System.unique_integer([:positive])}"
      )

    issue_id = "retry-refreshed-issue"

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        tracker_kind: "memory",
        workspace_root: test_root,
        hook_before_run: "exit 1"
      )

      Application.put_env(:symphony_elixir, :memory_tracker_issues, [])
      {:ok, task_supervisor} = Task.Supervisor.start_link()

      state = %Orchestrator.State{
        task_supervisor: task_supervisor,
        claimed: MapSet.new([issue_id]),
        retry_attempts: %{}
      }

      issue = %Issue{
        id: issue_id,
        identifier: "MT-566",
        title: "Retry refreshed issue",
        state: "In Progress",
        dispatchable: true,
        labels: []
      }

      updated_state =
        Orchestrator.handle_retry_issue_lookup_for_test(issue, state, issue_id, 1, %{
          identifier: issue.identifier,
          error: "agent exited"
        })

      refute MapSet.member?(updated_state.claimed, issue_id)
      refute Map.has_key?(updated_state.running, issue_id)
      refute Map.has_key?(updated_state.retry_attempts, issue_id)
    after
      File.rm_rf(test_root)
    end
  end

  test "agent runner does not continue after a required label is removed" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_required_labels: ["symphony"])

    issue = %Issue{
      id: "issue-label-continuation",
      identifier: "MT-563",
      title: "Stop after opt-out",
      state: "In Progress",
      labels: ["symphony"]
    }

    refreshed_issue = %{issue | labels: []}
    fetcher = fn ["issue-label-continuation"] -> {:ok, [refreshed_issue]} end

    assert {:done, ^refreshed_issue} =
             AgentRunner.continue_with_issue_for_test(issue, fetcher)
  end

  test "guarded continuation eligibility-unconfirmed issue-not-found is terminal without retry" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)

    issue = guarded_integration_issue("continuation-missing", "R1 — Low Risk")

    assert {:error, {:eligibility_unconfirmed, :issue_not_found}} =
             AgentRunner.continue_with_issue_for_test(issue, fn ["continuation-missing"] ->
               {:ok, []}
             end)
  end

  test "guarded continuation eligibility lookup failure is terminal without retry" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)

    issue = guarded_integration_issue("continuation-malformed", "R1 — Low Risk")

    assert {:error, {:eligibility_unconfirmed, :malformed_tracker_response}} =
             AgentRunner.continue_with_issue_for_test(issue, fn ["continuation-malformed"] ->
               {:ok, %{unexpected: true}}
             end)
  end

  test "guarded continuation rejects an R1 to R3 mutation before another turn" do
    guarded_orchestrator_workflow!(
      tracker_project_slug: "configured-project",
      tracker_team_id: "configured-team",
      max_concurrent_agents: 1
    )

    issue = guarded_integration_issue("continuation-r3", "R1 — Low Risk")
    refreshed_issue = %{issue | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}

    assert {:done, ^refreshed_issue} =
             AgentRunner.continue_with_issue_for_test(issue, fn ["continuation-r3"] ->
               {:ok, [refreshed_issue]}
             end)
  end

  test "guarded continuation remains eligible for an unchanged R1 issue" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)
    issue = guarded_integration_issue("continuation-r1", "R1 — Low Risk")

    assert {:continue, ^issue} =
             AgentRunner.continue_with_issue_for_test(issue, fn ["continuation-r1"] ->
               {:ok, [issue]}
             end)
  end

  test "guarded runtime continuation stops when owner-authorized scope is removed" do
    guarded_orchestrator_workflow!(max_concurrent_agents: 1)

    issue = %{
      guarded_integration_issue("continuation-runtime", "R3 — Sensitive")
      | labels: ["Agent Eligible", "R3 — Sensitive", "Owner Authorized"],
        description: "Owner explicitly authorized this bounded Symphony control-plane runtime infrastructure change."
    }

    refreshed_issue = %{issue | description: "Owner authorized a product-only change."}

    assert {:error, :runtime_maintenance_authorization_lost} =
             AgentRunner.continue_with_issue_for_test(issue, fn ["continuation-runtime"] ->
               {:ok, [refreshed_issue]}
             end)
  end

  test "non-retryable eligibility shutdown never schedules normal continuation" do
    issue_id = "non-retryable-shutdown"

    state = %Orchestrator.State{
      running: %{},
      claimed: MapSet.new([issue_id]),
      retry_attempts: %{}
    }

    running_entry = %{
      pid: self(),
      ref: make_ref(),
      identifier: "NEM-NONRETRY",
      issue: %Issue{id: issue_id, identifier: "NEM-NONRETRY", title: "No continuation"},
      started_at: DateTime.utc_now()
    }

    updated_state =
      Orchestrator.handle_agent_down_for_test(
        {:shutdown, {:non_retryable, {:eligibility_unconfirmed, :issue_not_found}}},
        state,
        issue_id,
        running_entry,
        "session-nonretry"
      )

    refute MapSet.member?(updated_state.claimed, issue_id)
    assert updated_state.retry_attempts == %{}
  end

  test "explicit terminal success completes without scheduling continuation" do
    issue_id = "explicit-terminal-success"

    state = %Orchestrator.State{
      running: %{},
      claimed: MapSet.new([issue_id]),
      retry_attempts: %{}
    }

    running_entry = %{
      pid: self(),
      ref: make_ref(),
      identifier: "NEM-TERMINAL",
      issue: %Issue{id: issue_id, identifier: "NEM-TERMINAL", title: "Terminal work"},
      started_at: DateTime.utc_now()
    }

    updated_state =
      Orchestrator.handle_agent_down_for_test(
        {:shutdown, :task_terminal_success},
        state,
        issue_id,
        running_entry,
        "session-terminal"
      )

    assert MapSet.member?(updated_state.completed, issue_id)
    assert updated_state.retry_attempts == %{}
    assert MapSet.member?(updated_state.claimed, issue_id)
  end

  test "normal worker exit schedules active-state continuation retry" do
    issue_id = "issue-resume"
    ref = make_ref()
    orchestrator_name = Module.concat(__MODULE__, :ContinuationOrchestrator)
    {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

    on_exit(fn ->
      if Process.alive?(pid) do
        Process.exit(pid, :normal)
      end
    end)

    initial_state = :sys.get_state(pid)

    running_entry = %{
      pid: self(),
      ref: ref,
      identifier: "MT-558",
      issue: %Issue{id: issue_id, identifier: "MT-558", state: "In Progress"},
      started_at: DateTime.utc_now()
    }

    :sys.replace_state(pid, fn _ ->
      initial_state
      |> Map.put(:running, %{issue_id => running_entry})
      |> Map.put(:claimed, MapSet.new([issue_id]))
      |> Map.put(:retry_attempts, %{})
    end)

    send(pid, {:DOWN, ref, :process, self(), :normal})
    Process.sleep(50)
    state = :sys.get_state(pid)

    refute Map.has_key?(state.running, issue_id)
    assert MapSet.member?(state.completed, issue_id)
    assert %{attempt: 1, due_at_ms: due_at_ms} = state.retry_attempts[issue_id]
    assert is_integer(due_at_ms)
    assert_due_in_range(due_at_ms, 350, 1_100)
  end

  test "abnormal worker exit increments retry attempt progressively" do
    issue_id = "issue-crash"
    ref = make_ref()
    orchestrator_name = Module.concat(__MODULE__, :CrashRetryOrchestrator)
    {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

    on_exit(fn ->
      if Process.alive?(pid) do
        Process.exit(pid, :normal)
      end
    end)

    initial_state = :sys.get_state(pid)

    running_entry = %{
      pid: self(),
      ref: ref,
      identifier: "MT-559",
      retry_attempt: 2,
      issue: %Issue{id: issue_id, identifier: "MT-559", state: "In Progress"},
      started_at: DateTime.utc_now()
    }

    :sys.replace_state(pid, fn _ ->
      initial_state
      |> Map.put(:running, %{issue_id => running_entry})
      |> Map.put(:claimed, MapSet.new([issue_id]))
      |> Map.put(:retry_attempts, %{})
    end)

    send(pid, {:DOWN, ref, :process, self(), :boom})
    Process.sleep(50)
    state = :sys.get_state(pid)

    assert %{attempt: 3, due_at_ms: due_at_ms, identifier: "MT-559", error: "agent exited: :boom"} =
             state.retry_attempts[issue_id]

    assert_due_in_range(due_at_ms, 39_500, 40_500)
  end

  test "first abnormal worker exit waits before retrying" do
    issue_id = "issue-crash-initial"
    ref = make_ref()
    orchestrator_name = Module.concat(__MODULE__, :InitialCrashRetryOrchestrator)
    {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

    on_exit(fn ->
      if Process.alive?(pid) do
        Process.exit(pid, :normal)
      end
    end)

    initial_state = :sys.get_state(pid)

    running_entry = %{
      pid: self(),
      ref: ref,
      identifier: "MT-560",
      issue: %Issue{id: issue_id, identifier: "MT-560", state: "In Progress"},
      started_at: DateTime.utc_now()
    }

    :sys.replace_state(pid, fn _ ->
      initial_state
      |> Map.put(:running, %{issue_id => running_entry})
      |> Map.put(:claimed, MapSet.new([issue_id]))
      |> Map.put(:retry_attempts, %{})
    end)

    send(pid, {:DOWN, ref, :process, self(), :boom})
    Process.sleep(50)
    state = :sys.get_state(pid)

    assert %{attempt: 1, due_at_ms: due_at_ms, identifier: "MT-560", error: "agent exited: :boom"} =
             state.retry_attempts[issue_id]

    assert_due_in_range(due_at_ms, 9_000, 10_500)
  end

  test "stale retry timer messages do not consume newer retry entries" do
    issue_id = "issue-stale-retry"
    orchestrator_name = Module.concat(__MODULE__, :StaleRetryOrchestrator)
    {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

    on_exit(fn ->
      if Process.alive?(pid) do
        Process.exit(pid, :normal)
      end
    end)

    initial_state = :sys.get_state(pid)
    current_retry_token = make_ref()
    stale_retry_token = make_ref()

    :sys.replace_state(pid, fn _ ->
      initial_state
      |> Map.put(:retry_attempts, %{
        issue_id => %{
          attempt: 2,
          timer_ref: nil,
          retry_token: current_retry_token,
          due_at_ms: System.monotonic_time(:millisecond) + 30_000,
          identifier: "MT-561",
          error: "agent exited: :boom"
        }
      })
    end)

    send(pid, {:retry_issue, issue_id, stale_retry_token})
    Process.sleep(50)

    assert %{
             attempt: 2,
             retry_token: ^current_retry_token,
             identifier: "MT-561",
             error: "agent exited: :boom"
           } = :sys.get_state(pid).retry_attempts[issue_id]
  end

  test "manual refresh coalesces repeated requests and ignores superseded ticks" do
    now_ms = System.monotonic_time(:millisecond)
    stale_tick_token = make_ref()

    state = %Orchestrator.State{
      poll_interval_ms: 30_000,
      max_concurrent_agents: 1,
      next_poll_due_at_ms: now_ms + 30_000,
      poll_check_in_progress: false,
      tick_timer_ref: nil,
      tick_token: stale_tick_token,
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      codex_rate_limits: nil
    }

    assert {:reply, %{queued: true, coalesced: false}, refreshed_state} =
             Orchestrator.handle_call(:request_refresh, {self(), make_ref()}, state)

    assert is_reference(refreshed_state.tick_timer_ref)
    assert is_reference(refreshed_state.tick_token)
    refute refreshed_state.tick_token == stale_tick_token
    assert refreshed_state.next_poll_due_at_ms <= System.monotonic_time(:millisecond)

    assert {:reply, %{queued: true, coalesced: true}, coalesced_state} =
             Orchestrator.handle_call(:request_refresh, {self(), make_ref()}, refreshed_state)

    assert coalesced_state.tick_token == refreshed_state.tick_token
    assert {:noreply, ^coalesced_state} = Orchestrator.handle_info({:tick, stale_tick_token}, coalesced_state)
  end

  test "select_worker_host_for_test skips full ssh hosts under the shared per-host cap" do
    write_workflow_file!(Workflow.workflow_file_path(),
      worker_ssh_hosts: ["worker-a", "worker-b"],
      worker_max_concurrent_agents_per_host: 1
    )

    state = %Orchestrator.State{
      running: %{
        "issue-1" => %{worker_host: "worker-a"}
      }
    }

    assert Orchestrator.select_worker_host_for_test(state, nil) == "worker-b"
  end

  test "select_worker_host_for_test returns no_worker_capacity when every ssh host is full" do
    write_workflow_file!(Workflow.workflow_file_path(),
      worker_ssh_hosts: ["worker-a", "worker-b"],
      worker_max_concurrent_agents_per_host: 1
    )

    state = %Orchestrator.State{
      running: %{
        "issue-1" => %{worker_host: "worker-a"},
        "issue-2" => %{worker_host: "worker-b"}
      }
    }

    assert Orchestrator.select_worker_host_for_test(state, nil) == :no_worker_capacity
  end

  test "select_worker_host_for_test keeps the preferred ssh host when it still has capacity" do
    write_workflow_file!(Workflow.workflow_file_path(),
      worker_ssh_hosts: ["worker-a", "worker-b"],
      worker_max_concurrent_agents_per_host: 2
    )

    state = %Orchestrator.State{
      running: %{
        "issue-1" => %{worker_host: "worker-a"},
        "issue-2" => %{worker_host: "worker-b"}
      }
    }

    assert Orchestrator.select_worker_host_for_test(state, "worker-a") == "worker-a"
  end

  defp assert_due_in_range(due_at_ms, min_remaining_ms, max_remaining_ms) do
    remaining_ms = due_at_ms - System.monotonic_time(:millisecond)

    assert remaining_ms >= min_remaining_ms
    assert remaining_ms <= max_remaining_ms
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_app_env(key, value), do: Application.put_env(:symphony_elixir, key, value)

  defp restart_default_runtime! do
    if Process.whereis(SymphonyElixir.AgentRuntimeSupervisor) do
      :ok =
        Supervisor.terminate_child(
          SymphonyElixir.Supervisor,
          SymphonyElixir.AgentRuntimeSupervisor
        )
    end

    case Supervisor.restart_child(
           SymphonyElixir.Supervisor,
           SymphonyElixir.AgentRuntimeSupervisor
         ) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  defp eventually_value(fun, attempts \\ 100)

  defp eventually_value(_fun, 0), do: nil

  defp eventually_value(fun, attempts) do
    case fun.() do
      nil ->
        Process.sleep(10)
        eventually_value(fun, attempts - 1)

      value ->
        value
    end
  end

  test "fetch issues by states with empty state set is a no-op" do
    assert {:ok, []} = Client.fetch_issues_by_states([])
  end

  test "prompt builder renders issue and attempt values from workflow template" do
    workflow_prompt =
      "Ticket {{ issue.identifier }} {{ issue.title }} labels={{ issue.labels }} attempt={{ attempt }}"

    write_workflow_file!(Workflow.workflow_file_path(), prompt: workflow_prompt)

    issue = %Issue{
      identifier: "S-1",
      title: "Refactor backend request path",
      description: "Replace transport layer",
      state: "Todo",
      url: "https://example.org/issues/S-1",
      labels: ["backend"]
    }

    prompt = PromptBuilder.build_prompt(issue, attempt: 3)

    assert prompt =~ "Ticket S-1 Refactor backend request path"
    assert prompt =~ "labels=backend"
    assert prompt =~ "attempt=3"
  end

  test "prompt builder keeps runtime controls prohibited for ordinary product work" do
    write_workflow_file!(Workflow.workflow_file_path(), prompt: "Ordinary bounded product task.")

    issue = %Issue{
      id: "ordinary-1",
      identifier: "NEM-ORDINARY",
      title: "Product change",
      description: "Update the product API.",
      state: "Ready",
      labels: ["Agent Eligible", "R2 — Bounded Development", "None"],
      blocked_by: [],
      project_slug: "development-automation-725d5477b053",
      team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
      dispatchable: true
    }

    refute PromptBuilder.build_prompt(issue) =~ "Owner-authorized Symphony control-plane exception"
  end

  test "prompt builder grants only the explicit owner-authorized runtime exception" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_project_slug: "development-automation-725d5477b053",
      tracker_team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
      tracker_required_labels: ["Agent Eligible"],
      tracker_active_states: ["Ready"],
      prompt: "Bounded control-plane task."
    )

    issue = %Issue{
      id: "runtime-1",
      identifier: "NEM-RUNTIME",
      title: "Owner-authorized Symphony runtime change",
      description: "Owner explicitly authorized this bounded Symphony control-plane runtime infrastructure change.",
      state: "Ready",
      labels: ["Agent Eligible", "R3 — Sensitive", "Owner Authorized"],
      blocked_by: [],
      project_slug: "development-automation-725d5477b053",
      team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
      dispatchable: true
    }

    prompt = PromptBuilder.build_prompt(issue)
    assert prompt =~ "Owner-authorized Symphony control-plane exception"
    assert prompt =~ "exact runtime/config/source/LaunchAgent/WORKFLOW scope"
  end

  test "prompt builder renders issue datetime fields without crashing" do
    workflow_prompt = "Ticket {{ issue.identifier }} created={{ issue.created_at }} updated={{ issue.updated_at }}"

    write_workflow_file!(Workflow.workflow_file_path(), prompt: workflow_prompt)

    created_at = DateTime.from_naive!(~N[2026-02-26 18:06:48], "Etc/UTC")
    updated_at = DateTime.from_naive!(~N[2026-02-26 18:07:03], "Etc/UTC")

    issue = %Issue{
      identifier: "MT-697",
      title: "Live smoke",
      description: "Prompt should serialize datetimes",
      state: "Todo",
      url: "https://example.org/issues/MT-697",
      labels: [],
      created_at: created_at,
      updated_at: updated_at
    }

    prompt = PromptBuilder.build_prompt(issue)

    assert prompt =~ "Ticket MT-697"
    assert prompt =~ "created=2026-02-26T18:06:48Z"
    assert prompt =~ "updated=2026-02-26T18:07:03Z"
  end

  test "prompt builder normalizes nested date-like values, maps, and structs in issue fields" do
    write_workflow_file!(Workflow.workflow_file_path(), prompt: "Ticket {{ issue.identifier }}")

    issue = %Issue{
      identifier: "MT-701",
      title: "Serialize nested values",
      description: "Prompt builder should normalize nested terms",
      state: "Todo",
      url: "https://example.org/issues/MT-701",
      labels: [
        ~N[2026-02-27 12:34:56],
        ~D[2026-02-28],
        ~T[12:34:56],
        %{phase: "test"},
        URI.parse("https://example.org/issues/MT-701")
      ]
    }

    assert PromptBuilder.build_prompt(issue) == "Ticket MT-701"
  end

  test "prompt builder uses strict variable rendering" do
    workflow_prompt = "Work on ticket {{ missing.ticket_id }} and follow these steps."

    write_workflow_file!(Workflow.workflow_file_path(), prompt: workflow_prompt)

    issue = %Issue{
      identifier: "MT-123",
      title: "Investigate broken sync",
      description: "Reproduce and fix",
      state: "In Progress",
      url: "https://example.org/issues/MT-123",
      labels: ["bug"]
    }

    assert_raise Solid.RenderError, fn ->
      PromptBuilder.build_prompt(issue)
    end
  end

  test "prompt builder surfaces invalid template content with prompt context" do
    write_workflow_file!(Workflow.workflow_file_path(), prompt: "{% if issue.identifier %}")

    issue = %Issue{
      identifier: "MT-999",
      title: "Broken prompt",
      description: "Invalid template syntax",
      state: "Todo",
      url: "https://example.org/issues/MT-999",
      labels: []
    }

    assert_raise RuntimeError, ~r/template_parse_error:.*template="/s, fn ->
      PromptBuilder.build_prompt(issue)
    end
  end

  test "prompt builder uses a sensible default template when workflow prompt is blank" do
    write_workflow_file!(Workflow.workflow_file_path(), prompt: "   \n")

    issue = %Issue{
      identifier: "MT-777",
      title: "Make fallback prompt useful",
      description: "Include enough issue context to start working.",
      state: "In Progress",
      url: "https://example.org/issues/MT-777",
      labels: ["prompt"]
    }

    prompt = PromptBuilder.build_prompt(issue)

    assert prompt =~ "You are working on an issue from the configured tracker."
    assert prompt =~ "Identifier: MT-777"
    assert prompt =~ "Title: Make fallback prompt useful"
    assert prompt =~ "Body:"
    assert prompt =~ "Include enough issue context to start working."
    assert Config.workflow_prompt() =~ "{{ issue.identifier }}"
    assert Config.workflow_prompt() =~ "{{ issue.title }}"
    assert Config.workflow_prompt() =~ "{{ issue.description }}"
  end

  test "prompt builder default template handles missing issue body" do
    write_workflow_file!(Workflow.workflow_file_path(), prompt: "")

    issue = %Issue{
      identifier: "MT-778",
      title: "Handle empty body",
      description: nil,
      state: "Todo",
      url: "https://example.org/issues/MT-778",
      labels: []
    }

    prompt = PromptBuilder.build_prompt(issue)

    assert prompt =~ "Identifier: MT-778"
    assert prompt =~ "Title: Handle empty body"
    assert prompt =~ "No description provided."
  end

  test "prompt builder reports workflow load failures separately from template parse errors" do
    original_workflow_path = Workflow.workflow_file_path()
    workflow_store_pid = Process.whereis(SymphonyElixir.WorkflowStore)

    on_exit(fn ->
      Workflow.set_workflow_file_path(original_workflow_path)

      if is_pid(workflow_store_pid) and is_nil(Process.whereis(SymphonyElixir.WorkflowStore)) do
        Supervisor.restart_child(SymphonyElixir.Supervisor, SymphonyElixir.WorkflowStore)
      end
    end)

    assert :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, SymphonyElixir.WorkflowStore)

    Workflow.set_workflow_file_path(Path.join(System.tmp_dir!(), "missing-workflow-#{System.unique_integer([:positive])}.md"))

    issue = %Issue{
      identifier: "MT-780",
      title: "Workflow unavailable",
      description: "Missing workflow file",
      state: "Todo",
      url: "https://example.org/issues/MT-780",
      labels: []
    }

    assert_raise RuntimeError, ~r/workflow_unavailable:/, fn ->
      PromptBuilder.build_prompt(issue)
    end
  end

  test "in-repo WORKFLOW.md renders correctly" do
    workflow_path = Workflow.workflow_file_path()
    previous_linear_api_key = System.get_env("LINEAR_API_KEY")

    on_exit(fn -> restore_env("LINEAR_API_KEY", previous_linear_api_key) end)

    System.put_env("LINEAR_API_KEY", "test-linear-api-key")
    Workflow.set_workflow_file_path(Path.expand("WORKFLOW.md", File.cwd!()))

    issue = %Issue{
      identifier: "MT-616",
      title: "Use rich templates for WORKFLOW.md",
      description: "Render with rich template variables",
      state: "In Progress",
      url: "https://example.org/issues/MT-616/use-rich-templates-for-workflowmd",
      labels: ["templating", "workflow"]
    }

    on_exit(fn -> Workflow.set_workflow_file_path(workflow_path) end)

    prompt = PromptBuilder.build_prompt(issue, attempt: 2)

    assert prompt =~ "You are working on a Linear ticket `MT-616`"
    assert prompt =~ "Issue context:"
    assert prompt =~ "Identifier: MT-616"
    assert prompt =~ "Title: Use rich templates for WORKFLOW.md"
    assert prompt =~ "Current status: In Progress"
    assert prompt =~ "https://example.org/issues/MT-616/use-rich-templates-for-workflowmd"
    assert prompt =~ "This is an unattended orchestration session."
    assert prompt =~ "Only stop early for a true external blocker"
    assert prompt =~ "Do not include \"next steps for user\""
    assert prompt =~ "open and follow `.codex/skills/land/SKILL.md`"
    assert prompt =~ "Do not call `gh pr merge` directly"
    assert prompt =~ "Follow-up context:"
    assert prompt =~ "follow-up attempt #2"
  end

  test "prompt builder adds continuation guidance for retries" do
    workflow_prompt = "{% if attempt %}Retry #" <> "{{ attempt }}" <> "{% endif %}"
    write_workflow_file!(Workflow.workflow_file_path(), prompt: workflow_prompt)

    issue = %Issue{
      identifier: "MT-201",
      title: "Continue autonomous ticket",
      description: "Retry flow",
      state: "In Progress",
      url: "https://example.org/issues/MT-201",
      labels: []
    }

    prompt = PromptBuilder.build_prompt(issue, attempt: 2)

    assert prompt == "Retry #2"
  end

  test "agent runner keeps workspace after successful codex run" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-agent-runner-retain-workspace-#{System.unique_integer([:positive])}"
      )

    try do
      template_repo = Path.join(test_root, "source")
      workspace_root = Path.join(test_root, "workspaces")
      codex_binary = Path.join(test_root, "fake-codex")

      File.mkdir_p!(template_repo)
      File.mkdir_p!(workspace_root)
      File.write!(Path.join(template_repo, "README.md"), "# test")
      System.cmd("git", ["-C", template_repo, "init", "-b", "main"])
      System.cmd("git", ["-C", template_repo, "config", "user.name", "Test User"])
      System.cmd("git", ["-C", template_repo, "config", "user.email", "test@example.com"])
      System.cmd("git", ["-C", template_repo, "add", "README.md"])
      System.cmd("git", ["-C", template_repo, "commit", "-m", "initial"])

      File.write!(codex_binary, """
      #!/bin/sh
      count=0
      while IFS= read -r line; do
        count=$((count + 1))
        case "$count" in
          1)
            printf '%s\\n' '{\"id\":1,\"result\":{}}'
            ;;
          2)
            ;;
          3)
            printf '%s\\n' '{\"id\":2,\"result\":{\"thread\":{\"id\":\"thread-1\"}}}'
            ;;
          4)
            printf '%s\\n' '{\"id\":3,\"result\":{\"turn\":{\"id\":\"turn-1\"}}}'
            printf '%s\\n' '{\"method\":\"turn/completed\"}'
            exit 0
            ;;
          *)
            ;;
        esac
      done
      """)

      File.chmod!(codex_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "cp #{Path.join(template_repo, "README.md")} README.md",
        codex_command: "#{codex_binary} app-server"
      )

      issue = %Issue{
        identifier: "S-99",
        title: "Smoke test",
        description: "Run and keep workspace",
        state: "In Progress",
        url: "https://example.org/issues/S-99",
        labels: ["backend"]
      }

      before = MapSet.new(File.ls!(workspace_root))
      assert {:ok, :task_terminal_success} = AgentRunner.run(issue)
      entries_after = MapSet.new(File.ls!(workspace_root))

      created =
        MapSet.difference(entries_after, before) |> Enum.filter(&(&1 == "S-99"))

      created = MapSet.new(created)

      assert MapSet.size(created) == 1
      workspace_name = created |> Enum.to_list() |> List.first()
      assert workspace_name == "S-99"

      workspace = Path.join(workspace_root, workspace_name)
      assert File.exists?(workspace)
      assert File.exists?(Path.join(workspace, "README.md"))
    after
      File.rm_rf(test_root)
    end
  end

  test "agent runner forwards timestamped codex updates to recipient" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-agent-runner-updates-#{System.unique_integer([:positive])}"
      )

    try do
      template_repo = Path.join(test_root, "source")
      workspace_root = Path.join(test_root, "workspaces")
      codex_binary = Path.join(test_root, "fake-codex")

      File.mkdir_p!(template_repo)
      File.write!(Path.join(template_repo, "README.md"), "# test")
      System.cmd("git", ["-C", template_repo, "init", "-b", "main"])
      System.cmd("git", ["-C", template_repo, "config", "user.name", "Test User"])
      System.cmd("git", ["-C", template_repo, "config", "user.email", "test@example.com"])
      System.cmd("git", ["-C", template_repo, "add", "README.md"])
      System.cmd("git", ["-C", template_repo, "commit", "-m", "initial"])

      File.write!(
        codex_binary,
        """
        #!/bin/sh
        count=0
        while IFS= read -r line; do
          count=$((count + 1))
          case "$count" in
            1)
              printf '%s\\n' '{\"id\":1,\"result\":{}}'
              ;;
            2)
              printf '%s\\n' '{\"id\":2,\"result\":{\"thread\":{\"id\":\"thread-live\"}}}'
              ;;
            3)
              printf '%s\\n' '{\"id\":3,\"result\":{\"turn\":{\"id\":\"turn-live\"}}}'
              ;;
            4)
              printf '%s\\n' '{\"method\":\"turn/completed\"}'
              ;;
            *)
              ;;
          esac
        done
        """
      )

      File.chmod!(codex_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "cp #{Path.join(template_repo, "README.md")} README.md",
        codex_command: "#{codex_binary} app-server"
      )

      issue = %Issue{
        id: "issue-live-updates",
        identifier: "MT-99",
        title: "Smoke test",
        description: "Capture codex updates",
        state: "In Progress",
        url: "https://example.org/issues/MT-99",
        labels: ["backend"]
      }

      test_pid = self()

      assert {:ok, :task_terminal_success} =
               AgentRunner.run(
                 issue,
                 test_pid,
                 issue_state_fetcher: fn [_issue_id] -> {:ok, [%{issue | state: "Done"}]} end
               )

      assert_receive {:codex_worker_update, "issue-live-updates",
                      %{
                        event: :session_started,
                        timestamp: %DateTime{},
                        session_id: session_id
                      }},
                     500

      assert session_id == "thread-live-turn-live"
    after
      File.rm_rf(test_root)
    end
  end

  test "agent runner surfaces ssh startup failures instead of silently hopping hosts" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-agent-runner-single-host-#{System.unique_integer([:positive])}"
      )

    previous_path = System.get_env("PATH")
    previous_trace = System.get_env("SYMP_TEST_SSH_TRACE")

    on_exit(fn ->
      restore_env("PATH", previous_path)
      restore_env("SYMP_TEST_SSH_TRACE", previous_trace)
    end)

    try do
      trace_file = Path.join(test_root, "ssh.trace")
      fake_ssh = Path.join(test_root, "ssh")

      File.mkdir_p!(test_root)
      System.put_env("SYMP_TEST_SSH_TRACE", trace_file)
      System.put_env("PATH", test_root <> ":" <> (previous_path || ""))

      File.write!(fake_ssh, """
      #!/bin/sh
      trace_file="${SYMP_TEST_SSH_TRACE:-/tmp/symphony-fake-ssh.trace}"
      printf 'ARGV:%s\\n' "$*" >> "$trace_file"

      case "$*" in
        *worker-a*"__SYMPHONY_WORKSPACE__"*)
          printf '%s\\n' 'worker-a prepare failed' >&2
          exit 75
          ;;
        *worker-b*"__SYMPHONY_WORKSPACE__"*)
          printf '%s\\t%s\\t%s\\n' '__SYMPHONY_WORKSPACE__' '1' '/remote/home/.symphony-remote-workspaces/MT-SSH-FAILOVER'
          exit 0
          ;;
        *)
          exit 0
          ;;
      esac
      """)

      File.chmod!(fake_ssh, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: "~/.symphony-remote-workspaces",
        worker_ssh_hosts: ["worker-a", "worker-b"]
      )

      issue = %Issue{
        id: "issue-ssh-failover",
        identifier: "MT-SSH-FAILOVER",
        title: "Do not fail over within a single worker run",
        description: "Surface the startup failure to the orchestrator",
        state: "In Progress"
      }

      assert_raise RuntimeError, ~r/workspace_prepare_failed/, fn ->
        AgentRunner.run(issue, nil, worker_host: "worker-a")
      end

      trace = File.read!(trace_file)
      assert trace =~ "worker-a bash -lc"
      refute trace =~ "worker-b bash -lc"
    after
      File.rm_rf(test_root)
    end
  end

  test "agent runner continues with a follow-up turn while the issue remains active" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-agent-runner-continuation-#{System.unique_integer([:positive])}"
      )

    try do
      template_repo = Path.join(test_root, "source")
      workspace_root = Path.join(test_root, "workspaces")
      codex_binary = Path.join(test_root, "fake-codex")
      trace_file = Path.join(test_root, "codex.trace")

      File.mkdir_p!(template_repo)
      File.write!(Path.join(template_repo, "README.md"), "# test")
      System.cmd("git", ["-C", template_repo, "init", "-b", "main"])
      System.cmd("git", ["-C", template_repo, "config", "user.name", "Test User"])
      System.cmd("git", ["-C", template_repo, "config", "user.email", "test@example.com"])
      System.cmd("git", ["-C", template_repo, "add", "README.md"])
      System.cmd("git", ["-C", template_repo, "commit", "-m", "initial"])

      File.write!(codex_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_CODEx_TRACE:-/tmp/codex.trace}"
      run_id="$(date +%s%N)-$$"
      printf 'RUN:%s\\n' "$run_id" >> "$trace_file"
      count=0

      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"
        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{}}'
            ;;
          2)
            ;;
          3)
            printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-cont"}}}'
            ;;
          4)
            printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-cont-1"}}}'
            printf '%s\\n' '{"method":"turn/completed"}'
            ;;
          5)
            printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-cont-2"}}}'
            printf '%s\\n' '{"method":"turn/completed"}'
            ;;
        esac
      done
      """)

      File.chmod!(codex_binary, 0o755)
      System.put_env("SYMP_TEST_CODEx_TRACE", trace_file)

      on_exit(fn -> System.delete_env("SYMP_TEST_CODEx_TRACE") end)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "cp #{Path.join(template_repo, "README.md")} README.md",
        codex_command: "#{codex_binary} app-server",
        max_turns: 3
      )

      parent = self()

      state_fetcher = fn [_issue_id] ->
        attempt = Process.get(:agent_turn_fetch_count, 0) + 1
        Process.put(:agent_turn_fetch_count, attempt)
        send(parent, {:issue_state_fetch, attempt})

        state =
          if attempt == 1 do
            "In Progress"
          else
            "Done"
          end

        {:ok,
         [
           %Issue{
             id: "issue-continue",
             identifier: "MT-247",
             title: "Continue until done",
             description: "Still active after first turn",
             state: state,
             dispatchable: true
           }
         ]}
      end

      issue = %Issue{
        id: "issue-continue",
        identifier: "MT-247",
        title: "Continue until done",
        description: "Still active after first turn",
        state: "In Progress",
        url: "https://example.org/issues/MT-247",
        labels: []
      }

      assert {:ok, :task_terminal_success} =
               AgentRunner.run(issue, nil, issue_state_fetcher: state_fetcher)

      assert_receive {:issue_state_fetch, 1}
      assert_receive {:issue_state_fetch, 2}

      lines = File.read!(trace_file) |> String.split("\n", trim: true)

      assert length(Enum.filter(lines, &String.starts_with?(&1, "RUN:"))) == 1
      assert length(Enum.filter(lines, &String.contains?(&1, "\"method\":\"thread/start\""))) == 1

      turn_texts =
        lines
        |> Enum.filter(&String.starts_with?(&1, "JSON:"))
        |> Enum.map(&String.trim_leading(&1, "JSON:"))
        |> Enum.map(&Jason.decode!/1)
        |> Enum.filter(&(&1["method"] == "turn/start"))
        |> Enum.map(fn payload ->
          get_in(payload, ["params", "input"])
          |> Enum.map_join("\n", &Map.get(&1, "text", ""))
        end)

      assert length(turn_texts) == 2
      assert Enum.at(turn_texts, 0) =~ "You are an agent for this repository."
      refute Enum.at(turn_texts, 1) =~ "You are an agent for this repository."
      assert Enum.at(turn_texts, 1) =~ "Continuation guidance:"
      assert Enum.at(turn_texts, 1) =~ "continuation turn #2 of 3"
    after
      System.delete_env("SYMP_TEST_CODEx_TRACE")
      File.rm_rf(test_root)
    end
  end

  test "explicit task terminal success stops without continuation" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-agent-runner-terminal-success-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      codex_binary = Path.join(test_root, "fake-codex")
      File.mkdir_p!(test_root)

      File.write!(codex_binary, """
      #!/bin/sh
      count=0
      while IFS= read -r line; do
        count=$((count + 1))
        case "$count" in
          1) printf '%s\\n' '{"id":1,"result":{}}' ;;
          2) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-terminal"}}}' ;;
          3) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-terminal"}}}' ;;
          4)
            printf '%s\\n' '{"method":"codex/event/agent_message_content_delta","params":{"msg":{"content":"SYMPHONY_TASK_TERMINAL_SUCCESS"}}}'
            printf '%s\\n' '{"method":"turn/completed"}'
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(codex_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        codex_command: "#{codex_binary} app-server",
        max_turns: 2
      )

      issue = %Issue{
        id: "issue-terminal-success",
        identifier: "MT-249",
        title: "Explicit terminal success",
        description: "Complete bounded work",
        state: "In Progress",
        url: "https://example.org/issues/MT-249",
        labels: []
      }

      fetcher = fn ["issue-terminal-success"] ->
        flunk("explicit terminal success must not re-fetch issue state")
      end

      assert {:ok, :task_terminal_success} =
               AgentRunner.run(issue, nil, issue_state_fetcher: fetcher)
    after
      File.rm_rf(test_root)
    end
  end

  test "max-turn exhaustion blocks the worker without retry" do
    issue_id = "issue-max-turns-blocked"

    state = %Orchestrator.State{
      running: %{},
      claimed: MapSet.new([issue_id]),
      retry_attempts: %{}
    }

    running_entry = %{
      pid: self(),
      ref: make_ref(),
      identifier: "MT-250",
      issue: %Issue{id: issue_id, identifier: "MT-250", title: "Bounded worker"},
      started_at: DateTime.utc_now()
    }

    updated_state =
      Orchestrator.handle_agent_down_for_test(
        {:shutdown, {:non_retryable, {:max_turns_exhausted, %{turns: 2}}}},
        state,
        issue_id,
        running_entry,
        "session-max-turns"
      )

    assert Map.has_key?(updated_state.blocked, issue_id)
    assert updated_state.retry_attempts == %{}
    assert MapSet.member?(updated_state.claimed, issue_id)
  end

  test "agent runner stops continuing once agent.max_turns is reached" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-agent-runner-max-turns-#{System.unique_integer([:positive])}"
      )

    try do
      template_repo = Path.join(test_root, "source")
      workspace_root = Path.join(test_root, "workspaces")
      codex_binary = Path.join(test_root, "fake-codex")
      trace_file = Path.join(test_root, "codex.trace")

      File.mkdir_p!(template_repo)
      File.write!(Path.join(template_repo, "README.md"), "# test")
      System.cmd("git", ["-C", template_repo, "init", "-b", "main"])
      System.cmd("git", ["-C", template_repo, "config", "user.name", "Test User"])
      System.cmd("git", ["-C", template_repo, "config", "user.email", "test@example.com"])
      System.cmd("git", ["-C", template_repo, "add", "README.md"])
      System.cmd("git", ["-C", template_repo, "commit", "-m", "initial"])

      File.write!(codex_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_CODEx_TRACE:-/tmp/codex.trace}"
      printf 'RUN\\n' >> "$trace_file"
      count=0

      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"
        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{}}'
            ;;
          2)
            ;;
          3)
            printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-max"}}}'
            ;;
          4)
            printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-max-1"}}}'
            printf '%s\\n' '{"method":"turn/completed"}'
            ;;
          5)
            printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-max-2"}}}'
            printf '%s\\n' '{"method":"turn/completed"}'
            ;;
        esac
      done
      """)

      File.chmod!(codex_binary, 0o755)
      System.put_env("SYMP_TEST_CODEx_TRACE", trace_file)

      on_exit(fn -> System.delete_env("SYMP_TEST_CODEx_TRACE") end)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "cp #{Path.join(template_repo, "README.md")} README.md",
        codex_command: "#{codex_binary} app-server",
        max_turns: 2
      )

      state_fetcher = fn [_issue_id] ->
        {:ok,
         [
           %Issue{
             id: "issue-max-turns",
             identifier: "MT-248",
             title: "Stop at max turns",
             description: "Still active",
             state: "In Progress",
             dispatchable: true
           }
         ]}
      end

      issue = %Issue{
        id: "issue-max-turns",
        identifier: "MT-248",
        title: "Stop at max turns",
        description: "Still active",
        state: "In Progress",
        url: "https://example.org/issues/MT-248",
        labels: []
      }

      assert {:error, {:max_turns_exhausted, %{turns: 2}}} =
               AgentRunner.run(issue, nil, issue_state_fetcher: state_fetcher)

      trace = File.read!(trace_file)
      assert length(String.split(trace, "RUN", trim: true)) == 1
      assert length(Regex.scan(~r/"method":"turn\/start"/, trace)) == 2
    after
      System.delete_env("SYMP_TEST_CODEx_TRACE")
      File.rm_rf(test_root)
    end
  end

  test "app server starts with workspace cwd and expected startup command" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-app-server-args-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-77")
      codex_binary = Path.join(test_root, "fake-codex")
      trace_file = Path.join(test_root, "codex-args.trace")
      previous_trace = System.get_env("SYMP_TEST_CODex_TRACE")

      on_exit(fn ->
        if is_binary(previous_trace) do
          System.put_env("SYMP_TEST_CODex_TRACE", previous_trace)
        else
          System.delete_env("SYMP_TEST_CODex_TRACE")
        end
      end)

      System.put_env("SYMP_TEST_CODex_TRACE", trace_file)
      File.mkdir_p!(workspace)

      File.write!(codex_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_CODex_TRACE:-/tmp/codex-args.trace}"
      count=0
      printf 'ARGV:%s\\n' \"$*\" >> \"$trace_file\"
      printf 'CWD:%s\\n' \"$PWD\" >> \"$trace_file\"

      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' \"$line\" >> \"$trace_file\"
        case \"$count\" in
          1)
            printf '%s\\n' '{\"id\":1,\"result\":{}}'
            ;;
          2)
            printf '%s\\n' '{\"id\":2,\"result\":{\"thread\":{\"id\":\"thread-77\"}}}'
            ;;
          3)
            printf '%s\\n' '{\"id\":3,\"result\":{\"turn\":{\"id\":\"turn-77\"}}}'
            ;;
          4)
            printf '%s\\n' '{\"method\":\"turn/completed\"}'
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(codex_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        codex_command: "#{codex_binary} app-server"
      )

      issue = %Issue{
        id: "issue-args",
        identifier: "MT-77",
        title: "Validate codex args",
        description: "Check startup args and cwd",
        state: "In Progress",
        url: "https://example.org/issues/MT-77",
        labels: ["backend"]
      }

      assert {:ok, _result} = AppServer.run(workspace, "Fix workspace start args", issue)
      assert {:ok, canonical_workspace} = SymphonyElixir.PathSafety.canonicalize(workspace)

      trace = File.read!(trace_file)
      lines = String.split(trace, "\n", trim: true)

      assert argv_line = Enum.find(lines, fn line -> String.starts_with?(line, "ARGV:") end)
      assert String.contains?(argv_line, "app-server")
      refute Enum.any?(lines, &String.contains?(&1, "--yolo"))
      assert cwd_line = Enum.find(lines, fn line -> String.starts_with?(line, "CWD:") end)
      assert String.ends_with?(cwd_line, Path.basename(workspace))

      assert Enum.any?(lines, fn line ->
               if String.starts_with?(line, "JSON:") do
                 line
                 |> String.trim_leading("JSON:")
                 |> Jason.decode!()
                 |> then(fn payload ->
                   expected_approval_policy = %{
                     "reject" => %{
                       "sandbox_approval" => true,
                       "rules" => true,
                       "mcp_elicitations" => true
                     }
                   }

                   payload["method"] == "thread/start" &&
                     get_in(payload, ["params", "approvalPolicy"]) == expected_approval_policy &&
                     get_in(payload, ["params", "sandbox"]) == "workspace-write" &&
                     get_in(payload, ["params", "cwd"]) == canonical_workspace
                 end)
               else
                 false
               end
             end)

      expected_turn_sandbox_policy = %{
        "type" => "workspaceWrite",
        "writableRoots" => [canonical_workspace],
        "readOnlyAccess" => %{"type" => "fullAccess"},
        "networkAccess" => false,
        "excludeTmpdirEnvVar" => false,
        "excludeSlashTmp" => false
      }

      assert Enum.any?(lines, fn line ->
               if String.starts_with?(line, "JSON:") do
                 line
                 |> String.trim_leading("JSON:")
                 |> Jason.decode!()
                 |> then(fn payload ->
                   expected_approval_policy = %{
                     "reject" => %{
                       "sandbox_approval" => true,
                       "rules" => true,
                       "mcp_elicitations" => true
                     }
                   }

                   payload["method"] == "turn/start" &&
                     get_in(payload, ["params", "cwd"]) == canonical_workspace &&
                     get_in(payload, ["params", "approvalPolicy"]) == expected_approval_policy &&
                     get_in(payload, ["params", "sandboxPolicy"]) == expected_turn_sandbox_policy
                 end)
               else
                 false
               end
             end)
    after
      File.rm_rf(test_root)
    end
  end

  test "app server startup command supports codex args override from workflow config" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-app-server-custom-args-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-88")
      codex_binary = Path.join(test_root, "fake-codex")
      trace_file = Path.join(test_root, "codex-custom-args.trace")
      previous_trace = System.get_env("SYMP_TEST_CODex_TRACE")

      on_exit(fn ->
        if is_binary(previous_trace) do
          System.put_env("SYMP_TEST_CODex_TRACE", previous_trace)
        else
          System.delete_env("SYMP_TEST_CODex_TRACE")
        end
      end)

      System.put_env("SYMP_TEST_CODex_TRACE", trace_file)
      File.mkdir_p!(workspace)

      File.write!(codex_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_CODex_TRACE:-/tmp/codex-custom-args.trace}"
      count=0
      printf 'ARGV:%s\\n' \"$*\" >> \"$trace_file\"

      while IFS= read -r line; do
        count=$((count + 1))
        case \"$count\" in
          1)
            printf '%s\\n' '{\"id\":1,\"result\":{}}'
            ;;
          2)
            printf '%s\\n' '{\"id\":2,\"result\":{\"thread\":{\"id\":\"thread-88\"}}}'
            ;;
          3)
            printf '%s\\n' '{\"id\":3,\"result\":{\"turn\":{\"id\":\"turn-88\"}}}'
            ;;
          4)
            printf '%s\\n' '{\"method\":\"turn/completed\"}'
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(codex_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        codex_command: "#{codex_binary} --config 'model=\"gpt-5.5\"' app-server"
      )

      issue = %Issue{
        id: "issue-custom-args",
        identifier: "MT-88",
        title: "Validate custom codex args",
        description: "Check startup args override",
        state: "In Progress",
        url: "https://example.org/issues/MT-88",
        labels: ["backend"]
      }

      assert {:ok, _result} = AppServer.run(workspace, "Fix workspace start args", issue)

      trace = File.read!(trace_file)
      lines = String.split(trace, "\n", trim: true)

      assert argv_line = Enum.find(lines, fn line -> String.starts_with?(line, "ARGV:") end)
      assert String.contains?(argv_line, "--config model=\"gpt-5.5\" app-server")
      refute String.contains?(argv_line, "--ask-for-approval never")
      refute String.contains?(argv_line, "--sandbox danger-full-access")
    after
      File.rm_rf(test_root)
    end
  end

  test "app server startup payload uses configurable approval and sandbox settings from workflow config" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-app-server-policy-overrides-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-99")
      codex_binary = Path.join(test_root, "fake-codex")
      trace_file = Path.join(test_root, "codex-policy-overrides.trace")
      previous_trace = System.get_env("SYMP_TEST_CODex_TRACE")

      on_exit(fn ->
        if is_binary(previous_trace) do
          System.put_env("SYMP_TEST_CODex_TRACE", previous_trace)
        else
          System.delete_env("SYMP_TEST_CODex_TRACE")
        end
      end)

      System.put_env("SYMP_TEST_CODex_TRACE", trace_file)
      File.mkdir_p!(workspace)

      File.write!(codex_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_CODex_TRACE:-/tmp/codex-policy-overrides.trace}"
      count=0

      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"

        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{}}'
            ;;
          2)
            printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-99"}}}'
            ;;
          3)
            printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-99"}}}'
            ;;
          4)
            printf '%s\\n' '{"method":"turn/completed"}'
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(codex_binary, 0o755)

      workspace_cache = Path.join(Path.expand(workspace), ".cache")
      File.mkdir_p!(workspace_cache)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        codex_command: "#{codex_binary} app-server",
        codex_approval_policy: "on-request",
        codex_thread_sandbox: "workspace-write",
        codex_turn_sandbox_policy: %{
          type: "workspaceWrite",
          writableRoots: [Path.expand(workspace), workspace_cache]
        }
      )

      issue = %Issue{
        id: "issue-policy-overrides",
        identifier: "MT-99",
        title: "Validate codex policy overrides",
        description: "Check startup policy payload overrides",
        state: "In Progress",
        url: "https://example.org/issues/MT-99",
        labels: ["backend"]
      }

      assert {:ok, _result} = AppServer.run(workspace, "Fix workspace start args", issue)

      lines = File.read!(trace_file) |> String.split("\n", trim: true)

      assert Enum.any?(lines, fn line ->
               if String.starts_with?(line, "JSON:") do
                 line
                 |> String.trim_leading("JSON:")
                 |> Jason.decode!()
                 |> then(fn payload ->
                   payload["method"] == "thread/start" &&
                     get_in(payload, ["params", "approvalPolicy"]) == "on-request" &&
                     get_in(payload, ["params", "sandbox"]) == "workspace-write"
                 end)
               else
                 false
               end
             end)

      expected_turn_policy = %{
        "type" => "workspaceWrite",
        "writableRoots" => [Path.expand(workspace), workspace_cache]
      }

      assert Enum.any?(lines, fn line ->
               if String.starts_with?(line, "JSON:") do
                 line
                 |> String.trim_leading("JSON:")
                 |> Jason.decode!()
                 |> then(fn payload ->
                   payload["method"] == "turn/start" &&
                     get_in(payload, ["params", "approvalPolicy"]) == "on-request" &&
                     get_in(payload, ["params", "sandboxPolicy"]) == expected_turn_policy
                 end)
               else
                 false
               end
             end)
    after
      File.rm_rf(test_root)
    end
  end

  test "real AgentRunner auth failure reaches monitored DOWN without auxiliary dependence" do
    test_pid = self()
    test_root = Path.join(System.tmp_dir!(), "symphony-real-auth-down-#{System.unique_integer([:positive])}")
    codex_binary = Path.join(test_root, "fake-codex-auth")
    issue = guarded_integration_issue("real-auth-down", "R1 — Low Risk")
    previous_client = Application.get_env(:symphony_elixir, :linear_client_module)
    previous_fetcher = Application.get_env(:symphony_elixir, :core_test_linear_fetcher)
    previous_observer = Application.get_env(:symphony_elixir, :agent_runner_observer)

    on_exit(fn ->
      restore_app_env(:linear_client_module, previous_client)
      restore_app_env(:core_test_linear_fetcher, previous_fetcher)
      restore_app_env(:agent_runner_observer, previous_observer)
      File.rm_rf(test_root)
    end)

    File.mkdir_p!(test_root)

    File.write!(codex_binary, """
    #!/bin/sh
    count=0
    while IFS= read -r line; do
      count=$((count + 1))
      case "$count" in
        1) printf '%s\\n' '{"id":1,"result":{}}' ;;
        2) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-auth"}}}' ;;
        3) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-auth"}}}' ;;
        4) printf '%s\\n' '{"method":"turn/failed","params":{"error":{"code":"unauthorized","message":"invalid api key"}}}' ; exit 0 ;;
      esac
    done
    """)

    File.chmod!(codex_binary, 0o755)
    guarded_orchestrator_workflow!(workspace_root: test_root, codex_command: codex_binary)
    Application.put_env(:symphony_elixir, :linear_client_module, SymphonyElixir.CoreTest.FakeLinearClient)

    Application.put_env(:symphony_elixir, :core_test_linear_fetcher, fn
      :states, _states -> {:ok, [issue]}
      :ids, _ids -> {:ok, [issue]}
    end)

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn observed_issue ->
      send(test_pid, {:real_agent_runner_invoked, observed_issue.id})
      Process.sleep(25)
    end)

    auxiliary_sink = self()

    {orchestrator_pid, task_supervisor_name} =
      start_real_orchestrator!(agent_non_retryable_recipient: auxiliary_sink)

    send(orchestrator_pid, :run_poll_cycle)
    assert_receive {:real_agent_runner_invoked, "real-auth-down"}, 1_000

    running_entry =
      eventually_value(fn ->
        case :sys.get_state(orchestrator_pid).running[issue.id] do
          %{pid: pid} = entry when is_pid(pid) -> entry
          _ -> nil
        end
      end)

    down_ref = Process.monitor(running_entry.pid)

    assert_receive {:agent_non_retryable, "real-auth-down", _agent_pid, {:codex_authentication_failed, {:turn_failed, _}}},
                   1_000

    assert_receive {:DOWN, ^down_ref, :process, _pid, down_reason}, 1_000

    assert {:shutdown, {:non_retryable, {:codex_authentication_failed, {:turn_failed, _}}}} =
             down_reason

    state =
      eventually_value(fn ->
        state = :sys.get_state(orchestrator_pid)

        if state.running == %{} and state.gates == %{} and state.claimed == MapSet.new() and
             state.retry_attempts == %{} do
          state
        end
      end)

    assert is_struct(state, Orchestrator.State)
    assert Task.Supervisor.children(task_supervisor_name) == []
  end

  test "real AgentRunner operator cancellation blocks without retry" do
    test_pid = self()
    test_root = Path.join(System.tmp_dir!(), "symphony-real-operator-cancel-#{System.unique_integer([:positive])}")
    codex_binary = Path.join(test_root, "fake-codex-cancelled")
    issue = guarded_integration_issue("real-operator-cancel", "R1 — Low Risk")
    previous_client = Application.get_env(:symphony_elixir, :linear_client_module)
    previous_fetcher = Application.get_env(:symphony_elixir, :core_test_linear_fetcher)
    previous_observer = Application.get_env(:symphony_elixir, :agent_runner_observer)

    on_exit(fn ->
      restore_app_env(:linear_client_module, previous_client)
      restore_app_env(:core_test_linear_fetcher, previous_fetcher)
      restore_app_env(:agent_runner_observer, previous_observer)
      File.rm_rf(test_root)
    end)

    File.mkdir_p!(test_root)

    File.write!(codex_binary, """
    #!/bin/sh
    count=0
    while IFS= read -r line; do
      count=$((count + 1))
      case "$count" in
        1) printf '%s\\n' '{"id":1,"result":{}}' ;;
        2) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-cancelled"}}}' ;;
        3) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-cancelled"}}}' ;;
        4) printf '%s\\n' '{"method":"turn/cancelled","params":null}' ; exit 0 ;;
      esac
    done
    """)

    File.chmod!(codex_binary, 0o755)
    guarded_orchestrator_workflow!(workspace_root: test_root, codex_command: codex_binary, max_turns: 1)
    Application.put_env(:symphony_elixir, :linear_client_module, SymphonyElixir.CoreTest.FakeLinearClient)

    Application.put_env(:symphony_elixir, :core_test_linear_fetcher, fn
      :states, _states -> {:ok, [issue]}
      :ids, _ids -> {:ok, [issue]}
    end)

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn observed_issue ->
      send(test_pid, {:real_operator_cancel_agent_runner, observed_issue.id})
    end)

    {orchestrator_pid, task_supervisor_name} =
      start_real_orchestrator!(agent_non_retryable_recipient: self())

    send(orchestrator_pid, :run_poll_cycle)
    assert_receive {:real_operator_cancel_agent_runner, "real-operator-cancel"}, 1_000

    assert_receive {
                     :agent_non_retryable,
                     "real-operator-cancel",
                     _agent_pid,
                     {:operator_interrupted, {:turn_cancelled, nil}}
                   },
                   1_000

    state =
      eventually_value(fn ->
        state = :sys.get_state(orchestrator_pid)

        if state.running == %{} and state.gates == %{} and
             Map.has_key?(state.blocked, issue.id) and state.retry_attempts == %{} do
          state
        end
      end)

    assert is_struct(state, Orchestrator.State)
    assert state.blocked[issue.id].error == "codex turn cancelled by operator"
    assert MapSet.member?(state.claimed, issue.id)
    assert Task.Supervisor.children(task_supervisor_name) == []
    Process.sleep(100)
    assert state.retry_attempts == %{}
  end

  test "real retry gate is created, rejects gate-time R3, and releases capacity" do
    test_pid = self()
    test_root = Path.join(System.tmp_dir!(), "symphony-real-retry-capacity-#{System.unique_integer([:positive])}")
    codex_binary = Path.join(test_root, "fake-codex-success")
    first_issue = guarded_integration_issue("real-retry-r3", "R1 — Low Risk")
    second_issue = guarded_integration_issue("real-retry-second", "R1 — Low Risk")
    {:ok, invocation_counts} = Agent.start_link(fn -> %{} end)

    {:ok, issue_agent} =
      Agent.start_link(fn -> %{first: first_issue, second: second_issue, phase: :first, retry_calls: 0} end)

    previous_client = Application.get_env(:symphony_elixir, :linear_client_module)
    previous_fetcher = Application.get_env(:symphony_elixir, :core_test_linear_fetcher)
    previous_observer = Application.get_env(:symphony_elixir, :agent_runner_observer)

    on_exit(fn ->
      restore_app_env(:linear_client_module, previous_client)
      restore_app_env(:core_test_linear_fetcher, previous_fetcher)
      restore_app_env(:agent_runner_observer, previous_observer)
      File.rm_rf(test_root)
    end)

    File.mkdir_p!(test_root)
    write_fake_codex_success!(codex_binary)

    guarded_orchestrator_workflow!(
      workspace_root: test_root,
      codex_command: "/bin/false",
      max_turns: 1,
      max_retry_backoff_ms: 500
    )

    Application.put_env(:symphony_elixir, :linear_client_module, SymphonyElixir.CoreTest.FakeLinearClient)

    Application.put_env(:symphony_elixir, :core_test_linear_fetcher, fn
      :states, _states ->
        Agent.get(issue_agent, fn %{first: first, second: second, phase: phase} ->
          {:ok, if(phase == :first or phase == :retry_gate, do: [first], else: [second])}
        end)

      :ids, ids ->
        block_gate_lookup? =
          Agent.get_and_update(issue_agent, fn %{phase: phase, retry_calls: retry_calls} = state ->
            should_block = phase == :retry_gate and retry_calls >= 2
            {should_block, %{state | retry_calls: retry_calls + 1}}
          end)

        if block_gate_lookup? do
          send(test_pid, {:retry_gate_lookup_waiting, self()})

          receive do
            :release_retry_gate ->
              Agent.get(issue_agent, fn %{first: first} ->
                {:ok, [%{first | labels: ["Agent Eligible", "R3 — Sensitive", "None"]}]}
              end)
          end
        else
          Agent.get(issue_agent, fn %{first: first, second: second} ->
            {:ok, Enum.filter([first, second], &(&1.id in ids))}
          end)
        end
    end)

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn issue ->
      Agent.update(invocation_counts, &Map.update(&1, issue.id, 1, fn count -> count + 1 end))
      send(test_pid, {:real_capacity_agent_runner, issue.id})
    end)

    {orchestrator_pid, task_supervisor_name} = start_real_orchestrator!()

    on_exit(fn ->
      if Process.alive?(invocation_counts), do: Agent.stop(invocation_counts)
      if Process.alive?(issue_agent), do: Agent.stop(issue_agent)
    end)

    send(orchestrator_pid, :run_poll_cycle)
    assert_receive {:real_capacity_agent_runner, "real-retry-r3"}, 1_000

    retry_entry =
      eventually_value(fn ->
        case :sys.get_state(orchestrator_pid).retry_attempts[first_issue.id] do
          %{attempt: 1, retry_token: token, timer_ref: timer_ref} = retry
          when is_reference(token) and is_reference(timer_ref) ->
            retry

          _ ->
            nil
        end
      end)

    assert is_integer(Process.read_timer(retry_entry.timer_ref))
    Agent.update(issue_agent, &%{&1 | phase: :retry_gate, retry_calls: 0})

    gate_entry =
      eventually_value(fn ->
        case :sys.get_state(orchestrator_pid).gates[first_issue.id] do
          %{pid: pid} = entry when is_pid(pid) -> entry
          _ -> nil
        end
      end)

    assert_receive {:retry_gate_lookup_waiting, gate_lookup_pid}, 1_000
    assert Process.read_timer(retry_entry.timer_ref) == false
    gate_ref = Process.monitor(gate_entry.pid)
    Agent.update(issue_agent, &%{&1 | phase: :retry_gate, retry_calls: 3})
    send(gate_lookup_pid, :release_retry_gate)

    assert_receive {:DOWN, ^gate_ref, :process, _gate_pid, :normal}, 1_000

    assert eventually_value(fn ->
             state = :sys.get_state(orchestrator_pid)

             state.running == %{} and state.gates == %{} and state.claimed == MapSet.new() and
               state.retry_attempts == %{} and state.max_concurrent_agents == 1
           end)

    Process.sleep(600)
    assert Agent.get(invocation_counts, &Map.get(&1, first_issue.id, 0)) == 1
    refute_receive {:real_capacity_agent_runner, "real-retry-r3"}, 50
    guarded_orchestrator_workflow!(workspace_root: test_root, codex_command: codex_binary, max_turns: 1)
    Agent.update(issue_agent, &%{&1 | phase: :second})
    send(orchestrator_pid, :run_poll_cycle)
    assert_receive {:real_capacity_agent_runner, "real-retry-second"}, 1_000

    assert eventually_value(fn ->
             state = :sys.get_state(orchestrator_pid)

             state.max_concurrent_agents == 1 and
               (Map.has_key?(state.running, second_issue.id) or Map.has_key?(state.gates, second_issue.id))
           end)

    assert Task.Supervisor.children(task_supervisor_name) != []
  end

  test "real orchestrator rejects initial R3 before any worker state or workspace" do
    test_pid = self()
    test_root = Path.join(System.tmp_dir!(), "symphony-real-initial-r3-#{System.unique_integer([:positive])}")
    issue = guarded_integration_issue("real-initial-r3", "R3 — Sensitive")
    previous_client = Application.get_env(:symphony_elixir, :linear_client_module)
    previous_fetcher = Application.get_env(:symphony_elixir, :core_test_linear_fetcher)
    previous_observer = Application.get_env(:symphony_elixir, :agent_runner_observer)

    on_exit(fn ->
      restore_app_env(:linear_client_module, previous_client)
      restore_app_env(:core_test_linear_fetcher, previous_fetcher)
      restore_app_env(:agent_runner_observer, previous_observer)
      File.rm_rf(test_root)
    end)

    guarded_orchestrator_workflow!(
      workspace_root: test_root,
      codex_command: "/bin/false",
      poll_interval_ms: 50
    )

    Application.put_env(:symphony_elixir, :linear_client_module, SymphonyElixir.CoreTest.FakeLinearClient)

    Application.put_env(:symphony_elixir, :core_test_linear_fetcher, fn
      :states, _states -> {:ok, [issue]}
      :ids, _ids -> {:ok, [issue]}
    end)

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn observed_issue ->
      send(test_pid, {:unexpected_agent_runner, observed_issue.id})
    end)

    {orchestrator_pid, task_supervisor_name} = start_real_orchestrator!()
    send(orchestrator_pid, :run_poll_cycle)
    Process.sleep(100)

    state = :sys.get_state(orchestrator_pid)
    assert state.running == %{}
    assert state.gates == %{}
    assert state.claimed == MapSet.new()
    assert state.retry_attempts == %{}
    assert Task.Supervisor.children(task_supervisor_name) == []
    refute_receive {:unexpected_agent_runner, _}, 50
    refute File.exists?(Path.join(test_root, issue.identifier))
  end

  test "real orchestrator performs one bounded ordinary retry through its mailbox" do
    test_pid = self()
    test_root = Path.join(System.tmp_dir!(), "symphony-real-ordinary-retry-#{System.unique_integer([:positive])}")
    issue = guarded_integration_issue("real-ordinary-retry", "R1 — Low Risk")
    previous_client = Application.get_env(:symphony_elixir, :linear_client_module)
    previous_fetcher = Application.get_env(:symphony_elixir, :core_test_linear_fetcher)
    previous_observer = Application.get_env(:symphony_elixir, :agent_runner_observer)
    {:ok, invocation_count} = Agent.start_link(fn -> 0 end)

    on_exit(fn ->
      restore_app_env(:linear_client_module, previous_client)
      restore_app_env(:core_test_linear_fetcher, previous_fetcher)
      restore_app_env(:agent_runner_observer, previous_observer)
      File.rm_rf(test_root)
    end)

    guarded_orchestrator_workflow!(workspace_root: test_root, codex_command: "/bin/false")
    Application.put_env(:symphony_elixir, :linear_client_module, SymphonyElixir.CoreTest.FakeLinearClient)

    Application.put_env(:symphony_elixir, :core_test_linear_fetcher, fn
      :states, _states -> {:ok, [issue]}
      :ids, _ids -> {:ok, [issue]}
    end)

    Application.put_env(:symphony_elixir, :agent_runner_observer, fn observed_issue ->
      Agent.update(invocation_count, &(&1 + 1))
      send(test_pid, {:real_retry_agent_runner, observed_issue.id})
    end)

    {orchestrator_pid, _task_supervisor_name} = start_real_orchestrator!()

    on_exit(fn ->
      if Process.alive?(invocation_count), do: Agent.stop(invocation_count)
    end)

    send(orchestrator_pid, :run_poll_cycle)
    issue_id = issue.id
    assert_receive {:real_retry_agent_runner, ^issue_id}, 1_000

    retry_entry =
      eventually_value(fn ->
        case :sys.get_state(orchestrator_pid).retry_attempts[issue.id] do
          %{attempt: 1, retry_token: token} = retry when is_reference(token) -> retry
          _ -> nil
        end
      end)

    assert is_map(retry_entry)
    send(orchestrator_pid, {:retry_issue, issue.id, retry_entry.retry_token})
    assert_receive {:real_retry_agent_runner, ^issue_id}, 1_000

    second_retry =
      eventually_value(fn ->
        case :sys.get_state(orchestrator_pid).retry_attempts[issue.id] do
          %{attempt: 2} = retry -> retry
          _ -> nil
        end
      end)

    assert is_map(second_retry)
    Process.sleep(10_500)
    assert Agent.get(invocation_count, & &1) == 2
  end

  defp guarded_orchestrator_workflow!(overrides) do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      Keyword.merge(
        [
          tracker_kind: "linear",
          tracker_project_slug: "development-automation-725d5477b053",
          tracker_team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
          tracker_required_labels: ["Agent Eligible"],
          tracker_active_states: ["Ready"],
          max_concurrent_agents: 1
        ],
        overrides
      )
    )
  end

  defp write_fake_codex_success!(path) do
    File.write!(path, """
    #!/bin/sh
    count=0
    while IFS= read -r line; do
      count=$((count + 1))
      case "$count" in
        1) printf '%s\\n' '{"id":1,"result":{}}' ;;
        2) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-success"}}}' ;;
        3) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-success"}}}' ;;
        4) printf '%s\\n' '{"method":"turn/completed"}' ; exit 0 ;;
      esac
    done
    """)

    File.chmod!(path, 0o755)
  end

  defp guarded_integration_issue(issue_id, risk_label) do
    %Issue{
      id: issue_id,
      identifier: "NEM-#{issue_id}",
      title: "Guarded orchestrator integration test",
      state: "Ready",
      labels: ["Agent Eligible", risk_label, "None"],
      project_slug: "development-automation-725d5477b053",
      team_id: "f63d6703-f022-4a7b-951f-4ad88aa93714",
      blocked_by: [],
      dispatchable: true
    }
  end

  defp sequenced_fetcher(responses) when is_list(responses) do
    {:ok, response_agent} = Agent.start_link(fn -> responses end)

    fn _issue_ids ->
      Agent.get_and_update(response_agent, fn
        [response | rest] -> {response, rest}
        [] -> {{:error, :unexpected_fetch}, []}
      end)
    end
  end

  defp start_real_orchestrator!(orchestrator_opts \\ []) do
    suffix = System.unique_integer([:positive])
    task_supervisor_name = Module.concat(__MODULE__, "RealTaskSupervisor#{suffix}")
    orchestrator_name = Module.concat(__MODULE__, "RealOrchestrator#{suffix}")
    default_runtime_was_running? = stop_default_runtime_for_real_test!()

    {:ok, _task_supervisor_pid} = Task.Supervisor.start_link(name: task_supervisor_name)

    {:ok, orchestrator_pid} =
      Orchestrator.start_link(
        Keyword.merge(
          [name: orchestrator_name, task_supervisor: task_supervisor_name],
          orchestrator_opts
        )
      )

    on_exit(fn ->
      cleanup_real_orchestrator!(orchestrator_pid, task_supervisor_name, default_runtime_was_running?)
    end)

    {orchestrator_pid, task_supervisor_name}
  end

  defp cleanup_real_orchestrator!(orchestrator_pid, task_supervisor_name, default_runtime_was_running?) do
    stop_real_process(orchestrator_pid)
    stop_real_process(Process.whereis(task_supervisor_name))

    if default_runtime_was_running? do
      restore_default_runtime_for_real_test!()
    end
  end

  defp stop_real_process(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal)
      catch
        :exit, _reason -> :ok
      end
    end
  end

  defp stop_real_process(_pid), do: :ok

  defp restore_default_runtime_for_real_test! do
    if is_nil(Process.whereis(SymphonyElixir.AgentRuntimeSupervisor)) do
      previous_client = Application.get_env(:symphony_elixir, :linear_client_module)
      previous_fetcher = Application.get_env(:symphony_elixir, :core_test_linear_fetcher)

      Application.delete_env(:symphony_elixir, :linear_client_module)
      Application.delete_env(:symphony_elixir, :core_test_linear_fetcher)

      try do
        terminate_workflow_store_for_real_test!()
        restart_workflow_store_for_real_test!()
        restart_agent_runtime_for_real_test!()
      after
        restore_app_env(:linear_client_module, previous_client)
        restore_app_env(:core_test_linear_fetcher, previous_fetcher)
      end
    end
  end

  defp terminate_workflow_store_for_real_test! do
    case Supervisor.terminate_child(SymphonyElixir.Supervisor, SymphonyElixir.WorkflowStore) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      {:error, :not_running} -> :ok
    end
  end

  defp restart_agent_runtime_for_real_test! do
    case Supervisor.restart_child(SymphonyElixir.Supervisor, SymphonyElixir.AgentRuntimeSupervisor) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, :not_found} -> :ok
    end
  end

  defp stop_default_runtime_for_real_test! do
    case Enum.find(Supervisor.which_children(SymphonyElixir.Supervisor), fn
           {SymphonyElixir.AgentRuntimeSupervisor, _pid, _type, _modules} -> true
           _child -> false
         end) do
      {SymphonyElixir.AgentRuntimeSupervisor, pid, _type, _modules} when is_pid(pid) ->
        :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, SymphonyElixir.AgentRuntimeSupervisor)
        not Process.alive?(pid)

      _ ->
        case Process.whereis(SymphonyElixir.AgentRuntimeSupervisor) do
          pid when is_pid(pid) ->
            Process.unlink(pid)
            Process.exit(pid, :kill)
            true

          _ ->
            false
        end
    end
  end

  defp restart_workflow_store_for_real_test! do
    case Supervisor.restart_child(SymphonyElixir.Supervisor, SymphonyElixir.WorkflowStore) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, :not_found} -> :ok
    end
  end
end
