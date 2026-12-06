defmodule SymphonyElixir.Worker.Runner do
  @moduledoc "Supervises one external worker invocation per turn."

  alias SymphonyElixir.Antigravity.McpBridge
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Config
  alias SymphonyElixir.Worker.Protocol

  @stop_run_message :symphony_stop_run
  @line_bytes 65_536

  @type session :: %{
          workspace: Path.t(),
          harness: String.t(),
          model: String.t() | nil,
          settings: map(),
          bridge_opts: keyword()
        }

  @spec validate_sandbox(map(), map()) :: :ok | {:error, :worker_external_sandbox_not_attested}
  def validate_sandbox(%{external_sandbox_attested: true}, _review), do: :ok
  def validate_sandbox(_settings, %{enabled: true}), do: {:error, :worker_external_sandbox_not_attested}
  def validate_sandbox(_settings, _review), do: :ok

  @spec start_session(Path.t(), {String.t(), String.t() | nil}, keyword()) ::
          {:ok, session()} | {:error, term()}
  def start_session(workspace, {harness, model}, opts \\ []) do
    config = Keyword.get_lazy(opts, :config, &Config.settings!/0)

    with :ok <- validate_sandbox(config.worker, config.review) do
      {:ok, %{workspace: workspace, harness: harness, model: model, settings: config.worker, bridge_opts: opts}}
    end
  end

  @spec stop_session(session()) :: :ok
  def stop_session(_session), do: :ok

  @spec run_turn(session(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_turn(session, prompt, issue, opts \\ []) do
    owner = self()
    ref = make_ref()
    on_message = Keyword.get(opts, :on_message, fn _ -> :ok end)

    {pid, monitor} =
      spawn_monitor(fn ->
        owner_monitor = Process.monitor(owner)
        result = invoke(session, prompt, issue, on_message, owner_monitor)
        send(owner, {ref, result})
      end)

    await_invocation(pid, monitor, ref)
  end

  defp await_invocation(pid, monitor, ref) do
    receive do
      {@stop_run_message, reason} ->
        send(pid, {@stop_run_message, reason})
        await_invocation(pid, monitor, ref)

      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:worker_supervisor_exit, reason}}
    end
  end

  defp invoke(session, prompt, issue, on_message, owner_monitor) do
    id = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
    binding = DynamicTool.bind(session.workspace, issue)
    context = [issue: issue, workspace: session.workspace, thread_id: id, session_id: id]

    opts =
      session.bridge_opts
      |> Keyword.put(:context, context)
      |> Keyword.put(:require_process_binding, true)

    with :ok <- validate_sandbox(session.settings, binding.review),
         bash when is_binary(bash) <- System.find_executable("bash"),
         kill when is_binary(kill) <- System.find_executable("kill"),
         {:ok, bridge} <- McpBridge.start(binding, opts) do
      try do
        request = worker_request(session, prompt, issue, bridge, id)
        run_with_bridge(session, request, binding, bridge, {bash, kill}, on_message, owner_monitor)
      after
        McpBridge.stop(bridge)
      end
    else
      nil -> {:error, :worker_process_utilities_unavailable}
      error -> error
    end
  end

  defp worker_request(session, prompt, issue, bridge, id) do
    %{
      "invocation_id" => id,
      "harness" => session.harness,
      "model" => session.model,
      "effort" => get_in(Map.get(issue, :symphony) || %{}, [:effort]),
      "mode" => "work",
      "workspace" => session.workspace,
      "issue" => Map.take(issue, [:id, :identifier, :title, :description, :state, :url, :labels, :native_ref]),
      "prompt" => prompt,
      "tool_bridge" => %{url: bridge.url, token: bridge.token}
    }
  end

  defp run_with_bridge(session, request, binding, bridge, {bash, kill}, on_message, owner_monitor) do
    port = open_port(bash, session, request, binding.secret_environment_names)

    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        try do
          :ok = McpBridge.authorize_process(bridge, pid)
          send_request(port, request)
          now = now_ms()

          await_event(%{
            port: port,
            bridge: bridge,
            id: request["invocation_id"],
            session: session,
            owner_monitor: owner_monitor,
            on_message: on_message,
            turn_deadline: now + session.settings.turn_timeout_ms,
            heartbeat_at: now,
            activity_at: now,
            truncated: false,
            phase: :waiting
          })
        after
          McpBridge.stop(bridge)
          terminate_group(kill, pid, port, session.settings.stop_grace_ms)
        end

      nil ->
        {:error, :worker_port_closed}
    end
  end

  defp open_port(bash, session, request, secret_names) do
    env = [
      {"SYMPHONY_INVOCATION_ID", request["invocation_id"]},
      {"SYMPHONY_HARNESS", request["harness"]},
      {"SYMPHONY_MODEL", request["model"] || ""},
      {"SYMPHONY_EFFORT", request["effort"] || ""},
      {"SYMPHONY_MODE", request["mode"]},
      {"SYMPHONY_TOOL_BRIDGE_URL", request["tool_bridge"].url},
      {"SYMPHONY_TOOL_BRIDGE_TOKEN", request["tool_bridge"].token},
      {"SYMPHONY_WORKSPACE", request["workspace"]},
      {"SYMPHONY_ISSUE_ID", request["issue"][:id] || ""},
      {"SYMPHONY_ISSUE_IDENTIFIER", request["issue"][:identifier] || ""}
    ]

    unset = Enum.map(["BASH_ENV" | secret_names], &{String.to_charlist(&1), false})

    Port.open({:spawn_executable, String.to_charlist(bash)}, [
      :binary,
      :exit_status,
      args: [~c"-c", ~c"IFS= read -r gate || exit 70; exec \"$0\" -c \"$1\"", String.to_charlist(bash), String.to_charlist(session.settings.command)],
      cd: String.to_charlist(session.workspace),
      env: unset ++ Enum.map(env, fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end),
      line: @line_bytes
    ])
  end

  defp send_request(port, request) do
    # The launcher waits for a blank line so tools cannot race PID authorization.
    Port.command(port, ["\n", Protocol.encode_request(request)])
  end

  defp await_event(state) do
    {deadline, timeout} =
      Enum.min_by(
        [
          {state.turn_deadline, :turn_timeout},
          {state.heartbeat_at + state.session.settings.heartbeat_timeout_ms, :heartbeat_timeout},
          {state.activity_at + state.session.settings.stall_timeout_ms, :stall_timeout}
        ],
        &elem(&1, 0)
      )

    remaining = deadline - now_ms()

    receive do
      {@stop_run_message, reason} -> {:ok, %{stopped: reason, session_id: state.id}}
      {:DOWN, monitor, :process, _pid, _reason} when monitor == state.owner_monitor -> {:error, :worker_owner_down}
    after
      0 -> await_port(state, remaining, timeout)
    end
  end

  defp await_port(_state, remaining, timeout) when remaining <= 0, do: {:error, timeout}

  defp await_port(state, remaining, timeout) do
    receive do
      {port, {:data, {:noeol, _chunk}}} when port == state.port ->
        await_event(%{state | truncated: true})

      {port, {:data, {:eol, line}}} when port == state.port ->
        event = if state.truncated, do: :ignore, else: Protocol.decode_event(line)
        handle_event(event, %{state | truncated: false})

      {port, {:exit_status, status}} when port == state.port ->
        exit_result(status, state)

      {@stop_run_message, reason} ->
        {:ok, %{stopped: reason, session_id: state.id}}

      {:DOWN, monitor, :process, _pid, _reason} when monitor == state.owner_monitor ->
        {:error, :worker_owner_down}
    after
      remaining -> {:error, timeout}
    end
  end

  defp handle_event({:ok, :started}, %{phase: :waiting} = state) do
    emit(state, :session_started)
    await_event(%{state | phase: :running, heartbeat_at: now_ms()})
  end

  defp handle_event({:ok, :heartbeat}, %{phase: :running} = state),
    do: await_event(%{state | heartbeat_at: now_ms()})

  defp handle_event({:ok, :activity}, %{phase: :running} = state) do
    emit(state, :notification)
    await_event(%{state | activity_at: now_ms()})
  end

  defp handle_event({:ok, event}, %{phase: phase} = state)
       when (event == :finished and phase == :running) or (event == :error and phase in [:waiting, :running]) do
    McpBridge.stop(state.bridge)
    await_event(%{state | phase: event})
  end

  defp handle_event(_event, state), do: await_event(state)

  defp exit_result(0, %{phase: :finished} = state) do
    emit(state, :turn_completed)
    {:ok, %{session_id: state.id}}
  end

  defp exit_result(0, %{phase: :error}), do: {:error, :worker_reported_error}
  defp exit_result(0, _state), do: {:error, :worker_missing_finished}
  defp exit_result(75, _state), do: {:error, {:worker_retryable_exit, 75}}
  defp exit_result(status, _state), do: {:error, {:worker_exit, status}}

  defp emit(state, event) do
    state.on_message.(%{
      event: event,
      timestamp: DateTime.utc_now(),
      session_id: state.id,
      conversation_id: state.id,
      harness: :worker,
      model_alias: state.session.model
    })
  end

  # OTP creates a new process group for the executable before exec.
  defp terminate_group(kill, pid, port, grace_ms) do
    group = "-" <> Integer.to_string(pid)

    if signal_group(kill, "-TERM", group) == 0 do
      wait_for_group(kill, group, now_ms() + grace_ms)
    end

    close_port(port)
  end

  defp wait_for_group(kill, group, deadline) do
    remaining = deadline - now_ms()

    cond do
      remaining <= 0 ->
        signal_group(kill, "-KILL", group)

      signal_group(kill, "-0", group) == 0 ->
        Process.sleep(min(remaining, 20))
        wait_for_group(kill, group, deadline)

      true ->
        :ok
    end
  end

  defp signal_group(kill, signal, group) do
    {_output, status} = System.cmd(kill, [signal, "--", group], stderr_to_stdout: true)
    status
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
