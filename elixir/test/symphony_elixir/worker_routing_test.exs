defmodule SymphonyElixir.WorkerRoutingTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentRunner
  alias SymphonyElixir.Tracker.Issue

  @worker %{command: "run-worker", default_harness: "freehand", default_model: "small"}
  @review %{enabled: false}

  test "worker routes by explicit harness and model, with optional defaults" do
    assert route(["harness:claude-code", "model:large"], @worker) == {:ok, {:worker, {"claude-code", "large"}}}
    assert route(["harness:claude-code"], @worker) == {:ok, {:worker, {"claude-code", "small"}}}
    assert route([], @worker) == {:ok, {:worker, {"freehand", "small"}}}
    assert route(["harness:fixture"], %{command: "run-worker"}) == {:ok, {:worker, {"fixture", nil}}}
  end

  test "invalid and ambiguous selectors fail when a launcher is configured" do
    assert route(["harness:bad/name"], @worker) == {:error, {:invalid_worker_harness, "bad/name"}}
    assert route(["harness:freehand", "model:"], @worker) == {:error, :invalid_worker_model}
    assert route(["harness:"], @worker) == {:error, {:invalid_worker_harness, ""}}

    assert route([], %{@worker | default_harness: 42}) == {:error, {:invalid_worker_harness, 42}}
    assert route(["harness:freehand", "harness:other"], @worker) == {:error, {:ambiguous_harness_labels, ["freehand", "other"]}}
    assert route(["model:small", "model:large"], @worker) == {:error, {:ambiguous_model_labels, ["model:small", "model:large"]}}
  end

  test "legacy routing applies without an external command or harness selection" do
    anti = %{command: "agy"}
    issue = %Issue{labels: ["model:gemini-4-neon"]}
    legacy = {:ok, {:antigravity, "runtime/gemini-4-neon"}}

    assert AgentRunner.harness_for_issue(issue, anti, @review) == legacy
    assert AgentRunner.harness_for_issue(issue, anti, @review, nil) == legacy
    assert AgentRunner.harness_for_issue(issue, anti, @review, %{command: "run-worker"}) == legacy
    assert route(["harness:freehand"], %{ssh_hosts: ["host"]}) == {:ok, {:codex, nil}}
  end

  test "worker routing checks review sandbox attestation" do
    issue = %Issue{labels: ["harness:fixture"]}
    review = %{enabled: true}

    assert AgentRunner.harness_for_issue(issue, nil, review, @worker) == {:error, :worker_external_sandbox_not_attested}

    assert AgentRunner.harness_for_issue(issue, nil, review, Map.put(@worker, :external_sandbox_attested, true)) ==
             {:ok, {:worker, {"fixture", "small"}}}
  end

  defp route(labels, worker), do: AgentRunner.harness_for_issue(%Issue{labels: labels}, nil, @review, worker)
end
