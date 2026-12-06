defmodule SymphonyElixir.WorkerRunnerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Worker.{Protocol, Runner}

  @fixture Path.expand("../fixtures/external_worker.py", __DIR__)
  @issue %Issue{id: "issue-worker", identifier: "TEST-42"}

  @tag :tmp_dir
  test "request context and process-bound MCP calls work on successive invocations", %{tmp_dir: workspace} do
    parent = self()

    executor = fn name, args, _binding, context ->
      send(parent, {:tool_call, name, args, context})
      %{"success" => true}
    end

    session = session(workspace, %{}, tool_executor: executor)
    assert {:ok, %{session_id: first}} = Runner.run_turn(session, "tool", @issue)
    assert_receive {:tool_call, "linear_read", %{"operation" => "issue"}, context}
    assert context[:issue] == @issue
    assert context[:workspace] == workspace
    assert context[:session_id] == first
    assert {:ok, %{session_id: second}} = Runner.run_turn(session, "tool", @issue)
    assert first != second
  end

  @tag :tmp_dir
  test "heartbeats and raw output do not extend the activity deadline", %{tmp_dir: workspace} do
    session = session(workspace, %{stall_timeout_ms: 350})
    assert {:error, :stall_timeout} = Runner.run_turn(session, "heartbeat", @issue)
  end

  @tag :tmp_dir
  test "activity extends the stall deadline", %{tmp_dir: workspace} do
    session = session(workspace, %{stall_timeout_ms: 400})
    assert {:ok, _} = Runner.run_turn(session, "activity", @issue)
  end

  @tag :tmp_dir
  test "missing heartbeats trigger a separate timeout", %{tmp_dir: workspace} do
    session = session(workspace, %{heartbeat_timeout_ms: 350})
    assert {:error, :heartbeat_timeout} = Runner.run_turn(session, "silent", @issue)
  end

  @tag :tmp_dir
  test "the turn deadline bounds a worker that remains active", %{tmp_dir: workspace} do
    session = session(workspace, %{turn_timeout_ms: 350})
    assert {:error, :turn_timeout} = Runner.run_turn(session, "activity", @issue)
  end

  @tag :tmp_dir
  test "stop revokes MCP before TERM and allows the worker to reap its child", %{tmp_dir: workspace} do
    session = session(workspace)
    task = start_worker(session, "stop")
    assert_receive {:worker_event, :session_started}, 2_000

    :ok = AgentRunner.request_stop(task.pid, :issue_inactive)
    assert {:ok, %{stopped: :issue_inactive}} = Task.await(task)
    assert File.exists?(Path.join(workspace, "revoked"))
    assert File.exists?(Path.join(workspace, "reaped"))
  end

  @tag :tmp_dir
  test "stop escalates to KILL for a group that ignores TERM", %{tmp_dir: workspace} do
    session = session(workspace, %{stop_grace_ms: 80})
    task = start_worker(session, "force")
    assert_receive {:worker_event, :session_started}, 2_000

    [worker, child] = workspace |> Path.join("processes") |> File.read!() |> String.split()
    :ok = AgentRunner.request_stop(task.pid, :issue_inactive)
    assert {:ok, %{stopped: :issue_inactive}} = Task.await(task)
    assert eventually_stopped?(worker)
    assert eventually_stopped?(child)
  end

  @tag :tmp_dir
  test "exit status distinguishes retries, worker errors and missing terminal events", %{tmp_dir: workspace} do
    session = session(workspace)
    assert {:error, {:worker_retryable_exit, 75}} = Runner.run_turn(session, "retry", @issue)
    assert {:error, {:worker_exit, 7}} = Runner.run_turn(session, "fail", @issue)
    assert {:error, :worker_missing_finished} = Runner.run_turn(session, "missing_finished", @issue)
    assert {:error, :worker_reported_error} = Runner.run_turn(session, "error", @issue)
  end

  test "protocol accepts only supported versioned events" do
    assert {:ok, %{"schema_version" => 1, "prompt" => "line\nbreak"}} =
             Jason.decode(Protocol.encode_request(%{"prompt" => "line\nbreak"}))

    for type <- [:started, :heartbeat, :activity, :finished, :error] do
      assert {:ok, ^type} = Protocol.decode_event(Jason.encode!(%{schema_version: 1, event: type}))
    end

    for line <- ["plain output", "{broken", "[]", ~s({"schema_version":2,"event":"activity"}), ~s({"event":"activity"})] do
      assert :ignore = Protocol.decode_event(line)
    end
  end

  test "worker schema extends legacy SSH settings and validates the launcher config" do
    assert {:ok, settings} = Schema.parse(%{worker: %{ssh_hosts: ["host"]}})
    assert settings.worker.ssh_hosts == ["host"]
    assert is_nil(settings.worker.command)

    assert {:ok, settings} = Schema.parse(%{worker: %{command: "run-worker", default_harness: "freehand_1"}})
    assert settings.worker.heartbeat_timeout_ms == 30_000

    for {key, value} <- [
          command: " ",
          default_harness: "invalid/name",
          default_model: " ",
          stall_timeout_ms: 0,
          heartbeat_timeout_ms: -1,
          turn_timeout_ms: 0,
          stop_grace_ms: -1
        ] do
      worker = Map.put(%{command: "run-worker"}, key, value)
      assert {:error, {:invalid_workflow_config, message}} = Schema.parse(%{worker: worker})
      assert message =~ Atom.to_string(key)
    end

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{worker: %{default_harness: "freehand"}})

    assert message =~ "command"
  end

  @tag :tmp_dir
  test "review-enabled external workers require attestation", %{tmp_dir: workspace} do
    review = %{enabled: true, executable: "/review", state_root: "/state"}
    worker = %{command: "run-worker"}
    assert {:error, {:invalid_workflow_config, message}} = Schema.parse(%{worker: worker, review: review})
    assert message =~ "external_sandbox_attested"

    config = %{worker: worker, review: review}
    assert {:error, :worker_external_sandbox_not_attested} = Runner.start_session(workspace, {"freehand", nil}, config: config)

    assert {:ok, _settings} = Schema.parse(%{worker: Map.put(worker, :external_sandbox_attested, true), review: review})
  end

  defp session(workspace, overrides \\ %{}, opts \\ []) do
    defaults = %{
      command: "exec python3 '#{@fixture}'",
      heartbeat_timeout_ms: 1_500,
      stall_timeout_ms: 1_500,
      turn_timeout_ms: 5_000,
      stop_grace_ms: 1_000
    }

    {:ok, config} = Schema.parse(%{worker: Map.merge(defaults, overrides)})
    {:ok, session} = Runner.start_session(workspace, {"fixture", "fake-model"}, Keyword.put(opts, :config, config))
    session
  end

  defp start_worker(session, scenario) do
    parent = self()

    Task.async(fn ->
      Runner.run_turn(session, scenario, @issue, on_message: &send(parent, {:worker_event, &1.event}))
    end)
  end

  defp eventually_stopped?(pid, attempts \\ 50)
  defp eventually_stopped?(_pid, 0), do: false

  defp eventually_stopped?(pid, attempts) do
    case File.read("/proc/#{pid}/stat") do
      {:error, :enoent} ->
        true

      {:ok, stat} ->
        if String.contains?(stat, ") Z ") do
          true
        else
          Process.sleep(20)
          eventually_stopped?(pid, attempts - 1)
        end
    end
  end
end
