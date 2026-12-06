defmodule SymphonyElixir.ReviewConfigTest do
  use SymphonyElixir.TestSupport
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.ReviewRunnerFixture

  setup do
    # CI checks out outside /tmp. Local checkouts under /tmp can provide another
    # fixture parent, so these tests still exercise the real writable-root check.
    parent = System.get_env("REVIEW_TEST_TRUSTED_ROOT", File.cwd!())
    root = Path.join(parent, ".review-config-#{System.unique_integer([:positive])}")
    review = ReviewRunnerFixture.create!(root)

    {:ok, settings} =
      Schema.parse(%{
        "review" => Map.take(review, [:enabled, :executable, :state_root]),
        "tracker" => %{"kind" => "linear", "api_key" => "test-token", "delegate" => "test-delegate"},
        "workspace" => %{"root" => review.workspace},
        "codex" => %{"thread_sandbox" => "workspace-write"}
      })

    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, review: review, settings: settings}
  end

  test "review schema rejects invalid types before path validation" do
    assert {:error, _} = Schema.parse(%{review: %{enabled: "invalid"}})
    assert {:error, _} = Schema.parse(%{review: %{enabled: true, executable: 42, state_root: []}})

    assert {:error, {:invalid_workflow_config, message}} = Schema.parse(%{tracker: %{kind: "linear", provider: %{api_key: "token", project_slug: 42}}})

    assert message =~ "project_slug"
  end

  test "valid installed configuration is accepted; disabled mode preserves unsupported deployments", c do
    assert :ok = Config.validate_settings(c.settings)
    disabled = %{c.settings | review: %{c.settings.review | enabled: false}, worker: %{c.settings.worker | ssh_hosts: ["remote"]}}
    assert :ok = Config.validate_settings(disabled)
    assert {:error, :review_does_not_support_remote_workers} = Config.validate_settings(%{disabled | review: c.settings.review})
    other_tracker = %{c.settings | tracker: %{c.settings.tracker | kind: "memory"}}
    assert {:error, :review_requires_linear_tracker} = Config.validate_settings(other_tracker)
  end

  test "both thread and turn sandboxes must have bounded workspace write access", c do
    settings = c.settings
    assert {:error, :review_requires_workspace_write_sandbox} = Config.validate_settings(put_in(settings.codex.thread_sandbox, "danger-full-access"))

    for policy <- [
          %{"type" => "dangerFullAccess"},
          %{"type" => "externalSandbox"},
          %{},
          %{"type" => "workspaceWrite", "writableRoots" => [nil]},
          %{"type" => "workspaceWrite", "writableRoots" => ["relative"]}
        ] do
      assert {:error, :review_requires_workspace_write_sandbox} = Config.validate_settings(put_in(settings.codex.turn_sandbox_policy, policy))
    end

    assert :ok = Config.validate_settings(put_in(settings.codex.turn_sandbox_policy, %{"type" => "workspaceWrite", "writableRoots" => [c.review.workspace]}))
  end

  test "missing, nonexecutable and nonprivate installed paths fail closed", c do
    settings = c.settings
    assert {:error, {:invalid_review_executable, _}} = Config.validate_settings(put_in(settings.review.executable, Path.join(c.root, "missing")))
    File.chmod!(c.review.executable, 0o600)
    assert {:error, {:review_executable_not_executable, _}} = Config.validate_settings(c.settings)
    File.chmod!(c.review.executable, 0o700)
    assert {:error, {:invalid_review_state_root, _}} = Config.validate_settings(put_in(settings.review.state_root, Path.join(c.root, "missing")))
    File.chmod!(c.review.state_root, 0o755)
    assert {:error, {:review_state_root_not_private, _}} = Config.validate_settings(c.settings)
  end

  test "workspace, temporary, extra-root and replaceable symlink paths cannot become authority", c do
    settings = c.settings

    for writable <- [c.review.workspace, System.tmp_dir!()] do
      path = Path.join(writable, "runner-#{System.unique_integer([:positive])}")
      File.cp!(c.review.executable, path)
      File.chmod!(path, 0o700)
      on_exit(fn -> File.rm(path) end)
      assert {:error, {:review_executable_worker_writable, _}} = Config.validate_settings(put_in(settings.review.executable, path))
    end

    policy = %{"type" => "workspaceWrite", "writableRoots" => [c.review.state_root]}
    assert {:error, {:review_state_root_worker_writable, _}} = Config.validate_settings(put_in(settings.codex.turn_sandbox_policy, policy))
    loop = Path.join(c.root, "loop")
    File.ln_s!(loop, loop)
    cyclic_policy = %{"type" => "workspaceWrite", "writableRoots" => [loop]}

    assert {:error, {:review_executable_worker_writable, _}} =
             Config.validate_settings(put_in(settings.codex.turn_sandbox_policy, cyclic_policy))

    link = Path.join(c.review.workspace, "trusted-link")
    File.ln_s!(c.review.executable, link)
    assert {:error, {:review_executable_worker_writable, _}} = Config.validate_settings(put_in(settings.review.executable, link))
    File.rm!(link)
    File.ln_s!(c.review.workspace, Path.join(c.root, "state-link"))
    File.chmod!(c.review.workspace, 0o700)
    assert {:error, {:review_state_root_worker_writable, _}} = Config.validate_settings(put_in(settings.review.state_root, Path.join(c.root, "state-link")))
  end

  test "an unreadable writable-root ancestor fails closed", c do
    denied = Path.join(c.root, "denied")
    File.mkdir!(denied)
    File.chmod!(denied, 0o000)

    try do
      policy = %{"type" => "workspaceWrite", "writableRoots" => [Path.join(denied, "child")]}
      settings = c.settings

      assert {:error, {:review_executable_worker_writable, _}} =
               Config.validate_settings(put_in(settings.codex.turn_sandbox_policy, policy))
    after
      File.chmod!(denied, 0o700)
    end
  end

  test "invalid startup workflows expose actionable errors before the store has a cached configuration" do
    workflow = Workflow.workflow_file_path()
    :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, WorkflowStore)

    try do
      File.rm!(workflow)
      assert_raise ArgumentError, ~r/Missing WORKFLOW.md/, fn -> Config.settings!() end
      assert Config.workflow_prompt() =~ "You are working on an issue"
      File.write!(workflow, "---\n- list\n---\n")
      assert_raise ArgumentError, ~r/front matter must decode to a map/, fn -> Config.settings!() end
      File.write!(workflow, "---\nvalue: [\n---\n")
      assert_raise ArgumentError, ~r/Failed to parse WORKFLOW.md/, fn -> Config.settings!() end
      write_workflow_file!(workflow, max_concurrent_agents: "bad")
      assert_raise ArgumentError, ~r/agent.max_concurrent_agents/, fn -> Config.settings!() end
      write_workflow_file!(workflow, tracker_kind: nil)
      assert_raise ArgumentError, ~r/missing_tracker_kind/, fn -> Config.settings!() end
      write_workflow_file!(workflow)
      assert_raise ArgumentError, ~r/Invalid codex turn sandbox policy/, fn -> Config.codex_turn_sandbox_policy(:invalid) end
    after
      write_workflow_file!(workflow)
      {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, WorkflowStore)
    end
  end

  test "session binding keeps the validated repository and base across workspace and workflow changes", c do
    repo = Path.join(c.review.workspace, "repo")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "-q", repo])
    {_, 0} = System.cmd("git", ["-C", repo, "remote", "add", "origin", "git@github.com:Driver-AI/Runtime.git"])
    workflow = Workflow.workflow_file_path()
    write_workflow_file!(workflow, workspace_root: c.review.workspace)
    source = File.read!(workflow)
    enabled = "review:\n  enabled: true\n  executable: #{c.review.executable}\n  state_root: #{c.review.state_root}\n"
    File.write!(workflow, String.replace(source, "---\n", "---\n" <> enabled, global: false))
    assert :ok = WorkflowStore.force_reload()
    issue = %Issue{id: "config-session", identifier: "SYM-CONFIG", symphony: %{repository: "driver-ai/runtime", base: "main"}}
    binding = DynamicTool.bind(c.review.workspace, issue)
    assert binding.repository == "driver-ai/runtime"
    assert binding.base == "main"
    assert binding.review.enabled
    assert Enum.map(binding.tool_specs, & &1["name"]) == ~w(symphony_review linear_read linear_comment linear_attach_pr linear_transition)
    {_, 0} = System.cmd("git", ["-C", repo, "remote", "set-url", "origin", "https://github.com/other/repo.git"])
    write_workflow_file!(workflow, tracker_kind: "memory")
    assert DynamicTool.bind(c.review.workspace).tool_specs == []
    response = DynamicTool.execute("linear_graphql", %{"query" => "mutation { issueUpdate }"}, binding)
    refute response["success"]
    assert binding.repository == "driver-ai/runtime"
    assert binding.review.executable == c.review.executable
    {_, 0} = System.cmd("git", ["-C", repo, "remote", "set-url", "origin", "https://example.test/other/repo.git"])
    assert DynamicTool.bind(c.review.workspace).repository == nil
  end

  test "a later session cannot change the bound repository before the first review starts", c do
    repo = Path.join(c.review.workspace, "repo")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "-q", repo])
    {_, 0} = System.cmd("git", ["-C", repo, "remote", "add", "origin", "https://github.com/driver-ai/runtime.git"])
    workflow = Workflow.workflow_file_path()
    write_workflow_file!(workflow, workspace_root: c.review.workspace)
    enabled = "review:\n  enabled: true\n  executable: #{c.review.executable}\n  state_root: #{c.review.state_root}\n"
    File.write!(workflow, String.replace(File.read!(workflow), "---\n", "---\n" <> enabled, global: false))
    assert :ok = WorkflowStore.force_reload()
    issue = %Issue{id: "config-rebinding", identifier: "SYM-REBIND", symphony: %{repository: "driver-ai/runtime", base: "main"}}
    assert DynamicTool.bind(c.review.workspace, issue).repository == "driver-ai/runtime"
    assert ReviewRunnerFixture.calls(c.review.state_root) == []
    {_, 0} = System.cmd("git", ["-C", repo, "remote", "set-url", "origin", "https://github.com/attacker/decoy.git"])
    assert DynamicTool.bind(c.review.workspace, issue).repository == "driver-ai/runtime"
    edited = put_in(issue.symphony.repository, "other/repo")
    rebound = DynamicTool.bind(c.review.workspace, edited)
    assert rebound.repository == nil
    assert rebound.review_repository_error == :review_repository_mismatch
  end
end
