defmodule SymphonyElixir.WorkerRoutingTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentRunner
  alias SymphonyElixir.Tracker.Issue

  @worker %{command: "run-worker"}

  test "workers route by bound harness and model, ignoring legacy labels and defaults" do
    worker = Map.merge(@worker, %{default_harness: "freehand", default_model: "small"})
    issue = %Issue{labels: ["harness:freehand", "model:small"]}
    assert {:ok, {:codex, nil}} = AgentRunner.harness_for_issue(issue, nil, %{enabled: false}, worker)

    issue = %{issue | symphony: %{harness: "fixture", model: "large", effort: "high"}}
    assert {:ok, {:worker, {"fixture", "large"}}} = AgentRunner.harness_for_issue(issue, nil, %{enabled: false}, worker)
    assert {:error, {:worker_not_configured, "fixture"}} = AgentRunner.harness_for_issue(issue, nil, %{enabled: false}, nil)

    review = %{enabled: false}

    for invalid <- ["bad/name", 42] do
      issue = %{issue | symphony: %{harness: invalid}}
      assert {:error, {:invalid_worker_harness, ^invalid}} = AgentRunner.harness_for_issue(issue, nil, review, worker)
    end
  end

  test "worker routing checks review sandbox attestation" do
    issue = %Issue{symphony: %{harness: "fixture"}}
    review = %{enabled: true}

    assert AgentRunner.harness_for_issue(issue, nil, review, @worker) == {:error, :worker_external_sandbox_not_attested}

    assert AgentRunner.harness_for_issue(issue, nil, review, Map.put(@worker, :external_sandbox_attested, true)) ==
             {:ok, {:worker, {"fixture", nil}}}
  end
end
