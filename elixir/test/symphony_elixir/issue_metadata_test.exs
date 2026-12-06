defmodule SymphonyElixir.IssueMetadataTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.IssueMetadata

  @metadata %{repository: "owner/repo", base: "main", branch: "symphony/test", harness: "codex", model: "gpt", effort: "high"}

  defmodule LinearEndpoint do
    @behaviour Plug

    @impl true
    def init(options), do: options

    @impl true
    def call(conn, state) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"query" => query, "variables" => variables} = Jason.decode!(body)
      data = Agent.get_and_update(state, &respond(query, variables, &1))

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{data: data}))
    end

    defp respond(query, variables, state) do
      cond do
        query =~ "SymphonyLinearViewer" ->
          {%{viewer: %{id: "viewer-id"}}, state}

        query =~ "SymphonyLinearPoll" ->
          send(state.owner, {:poll, query, variables})
          issues = if "Todo" in variables["stateNames"], do: [state.issue], else: []
          {%{issues: %{nodes: issues, pageInfo: %{hasNextPage: false, endCursor: nil}}}, state}

        query =~ "SymphonyLinearIssuesById" ->
          send(state.owner, {:by_ids, query, variables})
          {%{issues: %{nodes: [state.issue]}}, state}

        query =~ "SymphonyMetadataComments" ->
          {%{issue: %{comments: %{nodes: state.comments, pageInfo: %{hasNextPage: false, endCursor: nil}}}}, state}

        query =~ "SymphonyMetadataRejection" ->
          comment = %{body: variables["body"]}
          {%{commentCreate: %{success: true}}, %{state | comments: [comment | state.comments]}}
      end
    end
  end

  test "normalizes host output and detects the marker for only the matching description" do
    assert {:ok, metadata} = IssueMetadata.decode_result(Jason.encode!(%{metadata: @metadata}))
    assert metadata == Map.put(@metadata, :review, nil)

    assert {:error, "Host validator returned malformed metadata"} = IssueMetadata.decode_result("unparseable")
    assert {:error, _reason} = IssueMetadata.decode_result(Jason.encode!(%{metadata: %{repository: "owner/repo"}}))

    marker = IssueMetadata.rejection_marker("before")
    comments = [%{"body" => "#{marker}\n\nInvalid metadata"}]
    assert IssueMetadata.comment_already_posted?(comments, marker)
    refute IssueMetadata.comment_already_posted?(comments, IssueMetadata.rejection_marker("after"))
    refute IssueMetadata.comment_already_posted?([%{}], marker)
  end

  test "host receives stdin and nonzero exits surface the concrete error" do
    root = Path.dirname(Workflow.workflow_file_path())
    executable = Path.join(root, "validator")

    File.write!(executable, """
    #!/bin/sh
    [ "$1" = "--validate-metadata" ] && [ "$2" = "-" ] || exit 2
    input=$(cat)
    case "$input" in
      *'"description":"valid"'*) printf '%s' '#{Jason.encode!(%{metadata: @metadata})}' ;;
      *) echo 'missing Symphony metadata' >&2; exit 1 ;;
    esac
    """)

    File.chmod!(executable, 0o700)
    review = %{enabled: true, executable: executable}
    issue = %Issue{id: "id", identifier: "TEST-1", description: "valid"}
    assert {:ok, %{repository: "owner/repo"}} = IssueMetadata.validate(issue, review)
    assert {:error, "Host validator exited with status 1: missing Symphony metadata"} = IssueMetadata.validate(%{issue | description: "invalid"}, review)
  end

  test "host failures are bounded and mapped to errors" do
    root = Path.dirname(Workflow.workflow_file_path())
    executable = Path.join(root, "validator")
    File.write!(executable, "#!/bin/sh\nhead -c 70000 /dev/zero\n")
    File.chmod!(executable, 0o700)

    issue = %Issue{}
    review = %{enabled: true, executable: executable}
    assert {:unavailable, "Host validator output exceeded the size limit"} = IssueMetadata.validate(issue, review)

    File.write!(executable, "#!/bin/sh\nexec sleep 1\n")
    assert {:unavailable, "Host validator timed out"} = IssueMetadata.validate(issue, review, timeout_ms: 50)
    assert {:unavailable, _reason} = IssueMetadata.validate(issue, %{review | executable: 123})
    assert {:unavailable, _reason} = IssueMetadata.validate(issue, %{review | executable: executable <> "-missing"})
  end

  test "non-review validators can use fixture metadata or explicitly require the host" do
    issue = %Issue{symphony: @metadata}
    review = %{enabled: false, executable: nil}

    assert {:ok, @metadata} = IssueMetadata.validate(issue, review)
    assert {:unavailable, "Host metadata validator executable is unset"} = IssueMetadata.validate(issue, review, required: true)
  end

  test "rejection survives repeated polls and restarts, then dispatches the edited issue" do
    owner = self()

    tracker =
      start_supervised!(
        {Agent,
         fn ->
           %{
             owner: owner,
             comments: [],
             validator_ready: false,
             issue: %{id: "metadata-issue", identifier: "TEST-META", title: "Metadata", description: "invalid", state: %{name: "Todo"}, delegate: %{id: "viewer-id"}}
           }
         end}
      )

    endpoint = start_supervised!({Bandit, plug: {LinearEndpoint, tracker}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_address, port}} = ThousandIsland.listener_info(endpoint)
    workspace_root = Path.join(Path.dirname(Workflow.workflow_file_path()), "workspaces")
    workspace = Path.join(workspace_root, "TEST-META")
    task_supervisor = start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})

    Application.put_env(:symphony_elixir, :issue_metadata_validator, fn
      %Issue{description: "valid"} ->
        if Agent.get(tracker, & &1.validator_ready), do: {:ok, @metadata}, else: {:unavailable, "Validator timed out"}

      %Issue{} ->
        {:error, "missing Symphony metadata"}
    end)

    on_exit(fn -> Application.delete_env(:symphony_elixir, :issue_metadata_validator) end)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_endpoint: "http://127.0.0.1:#{port}",
      tracker_delegate: "me",
      poll_interval_ms: 60_000,
      workspace_root: workspace_root,
      hook_after_create: "printf '%s' \"$SYMPHONY_ISSUE_REPOSITORY\" > repository",
      codex_command: "exit 1"
    )

    name = __MODULE__.Orchestrator
    child = {Orchestrator, name: name, task_supervisor: task_supervisor}
    pid = start_supervised!(child)

    assert_receive {:poll, query, %{"delegateId" => "viewer-id", "stateNames" => ["Todo", "In Progress"]}}, 2_000
    assert query =~ "delegate: {id: {eq: $delegateId}}"
    refute query =~ "projectSlugs"

    assert_receive {:by_ids, by_ids, variables}, 2_000
    assert by_ids =~ "issues(filter: {id: {in: $ids}}"
    refute Map.has_key?(variables, "delegateId")

    poll(pid)
    refute File.exists?(workspace)
    assert Task.Supervisor.children(task_supervisor) == []
    assert [%{body: body}] = Agent.get(tracker, & &1.comments)
    assert body =~ IssueMetadata.rejection_marker("invalid")
    assert body =~ "missing Symphony metadata"

    stop_supervised!(Orchestrator)
    pid = start_supervised!(child)
    poll(pid)
    assert [%{body: ^body}] = Agent.get(tracker, & &1.comments)
    refute File.exists?(workspace)

    Agent.update(tracker, &put_in(&1.issue.description, "valid"))
    poll(pid)
    refute File.exists?(workspace)
    assert [%{body: ^body}] = Agent.get(tracker, & &1.comments)

    Agent.update(tracker, &%{&1 | validator_ready: true})
    poll(pid)
    assert_eventually_created(Path.join(workspace, "repository"))
    assert [%{body: ^body}] = Agent.get(tracker, & &1.comments)

    Agent.update(tracker, &put_in(&1.issue.delegate, nil))
    assert {:ok, [%Issue{delegate_id: nil, dispatchable: false}]} = Client.fetch_issues_by_ids(["metadata-issue"])
  end

  defp poll(pid) do
    send(pid, :run_poll_cycle)
    :sys.get_state(pid)
  end

  defp assert_eventually_created(path, attempts \\ 50)
  defp assert_eventually_created(path, 0), do: assert(File.read!(path) == "owner/repo")

  defp assert_eventually_created(path, attempts) do
    case File.read(path) do
      {:ok, "owner/repo"} ->
        :ok

      _ ->
        Process.sleep(20)
        assert_eventually_created(path, attempts - 1)
    end
  end
end
