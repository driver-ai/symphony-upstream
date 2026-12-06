defmodule SymphonyElixir.Tracker do
  @moduledoc """
  Adapter boundary for issue tracker reads and provider-native agent tools.

  The orchestrator only depends on the read callbacks. Agent-side mutations stay
  behind optional provider-native tools so tracker-specific capabilities do not
  leak into scheduler policy.
  """

  alias SymphonyElixir.{Config, ReviewOperation}
  alias SymphonyElixir.Tracker.Issue
  require Logger

  @adapters %{
    "asana" => SymphonyElixir.Asana.Adapter,
    "github" => SymphonyElixir.GitHub.Adapter,
    "gitlab" => SymphonyElixir.GitLab.Adapter,
    "jira" => SymphonyElixir.Jira.Adapter,
    "linear" => SymphonyElixir.Linear.Adapter,
    "memory" => SymphonyElixir.Tracker.Memory
  }

  @callback fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  @callback fetch_issues_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  @callback agent_tool_specs() :: [map()]
  @callback agent_tool_specs(map()) :: [map()]
  @callback execute_agent_tool(String.t(), term(), keyword()) :: map()
  @callback secret_environment_names(map()) :: [String.t()]
  @callback validate_config(map()) :: :ok | {:error, term()}

  @optional_callbacks agent_tool_specs: 0,
                      agent_tool_specs: 1,
                      execute_agent_tool: 3,
                      validate_config: 1

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(states) do
    adapter().fetch_issues_by_states(states)
  end

  @spec fetch_issues_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_ids(issue_ids) do
    adapter().fetch_issues_by_ids(issue_ids)
  end

  @doc """
  Captures the selected adapter and effective tracker settings for one
  app-server session so tool advertisement and execution cannot drift across a
  workflow reload.
  """
  @spec bind_agent_tools(Path.t() | nil, map() | nil) :: map()
  def bind_agent_tools(workspace \\ nil, issue \\ nil) do
    settings = Config.settings!()
    tracker_settings = settings.tracker
    adapter = adapter_for_settings!(tracker_settings)
    metadata = if is_map(issue), do: Map.get(issue, :symphony)
    repository = if metadata, do: metadata.repository, else: capture_repository(workspace)
    {repository, repository_error} = bind_review_repository(settings.review, issue, repository)

    %{
      adapter: adapter,
      tracker_settings: tracker_settings,
      review: settings.review,
      repository: repository,
      base: metadata && metadata.base,
      review_repository_error: repository_error,
      tool_specs: adapter_agent_tool_specs(adapter, settings.review),
      secret_environment_names: adapter_secret_environment_names(adapter, tracker_settings)
    }
  end

  @spec execute_bound_agent_tool(map(), String.t(), term(), keyword()) :: map()
  def execute_bound_agent_tool(
        %{adapter: adapter, tracker_settings: tracker_settings} = binding,
        tool,
        arguments,
        opts \\ []
      ) do
    execute_agent_tool_with_adapter(
      adapter,
      tool,
      arguments,
      opts
      |> Keyword.put(:tracker_settings, tracker_settings)
      |> Keyword.put(:review, binding[:review])
      |> Keyword.put(:repository, binding[:repository])
      |> Keyword.put(:base, binding[:base])
      |> Keyword.put(:review_repository_error, binding[:review_repository_error])
    )
  end

  @spec validate_config(map()) :: :ok | {:error, term()}
  def validate_config(%{kind: kind} = tracker_settings) do
    with {:ok, adapter} <- adapter_for_kind(kind) do
      if Code.ensure_loaded?(adapter) and function_exported?(adapter, :validate_config, 1) do
        adapter.validate_config(tracker_settings)
      else
        :ok
      end
    end
  end

  @spec adapter() :: module()
  def adapter do
    Config.settings!().tracker
    |> adapter_for_settings!()
  end

  @spec adapter_for_kind(String.t()) :: {:ok, module()} | {:error, term()}
  def adapter_for_kind(kind) do
    case Map.fetch(@adapters, kind) do
      {:ok, adapter} -> {:ok, adapter}
      :error -> {:error, {:unsupported_tracker_kind, kind}}
    end
  end

  defp adapter_for_settings!(%{kind: kind}) do
    {:ok, adapter} = adapter_for_kind(kind)
    adapter
  end

  defp adapter_agent_tool_specs(adapter, review) do
    cond do
      Code.ensure_loaded?(adapter) and function_exported?(adapter, :agent_tool_specs, 1) ->
        adapter.agent_tool_specs(review)

      Code.ensure_loaded?(adapter) and function_exported?(adapter, :agent_tool_specs, 0) ->
        adapter.agent_tool_specs()

      true ->
        []
    end
  end

  defp bind_review_repository(%{enabled: false}, _issue, repository), do: {repository, nil}

  defp bind_review_repository(review, issue, repository) do
    issue_id = if is_map(issue), do: Map.get(issue, :id)

    case ReviewOperation.bind_repository(issue_id, repository, review) do
      {:ok, pinned} ->
        {pinned, nil}

      {:error, reason} ->
        Logger.warning("Review repository binding rejected issue_id=#{issue_id} reason=#{inspect(reason)}")
        {nil, reason}
    end
  end

  defp capture_repository(nil), do: nil

  defp capture_repository(workspace) do
    # Deployment hooks clone into repo/; standalone integrations may use the
    # workspace itself. Never inherit a remote from a parent checkout.
    Enum.find_value([Path.join(workspace, "repo"), workspace], fn path ->
      with true <- File.exists?(Path.join(path, ".git")),
           {remote, 0} <- System.cmd("git", ["-C", path, "config", "--get", "remote.origin.url"], stderr_to_stdout: true) do
        normalize_repository(remote)
      else
        _ -> nil
      end
    end)
  end

  defp normalize_repository(remote) do
    case Regex.run(~r{^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([^/\s]+/[^/\s]+?)(?:\.git)?/?$}, String.trim(remote)) do
      [_, repository] -> String.downcase(repository)
      _ -> nil
    end
  end

  defp execute_agent_tool_with_adapter(adapter, tool, arguments, opts) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :execute_agent_tool, 3) do
      adapter.execute_agent_tool(tool, arguments, opts)
    else
      unsupported_agent_tool_response(tool)
    end
  end

  defp adapter_secret_environment_names(adapter, tracker_settings) do
    adapter.secret_environment_names(tracker_settings)
  end

  defp unsupported_agent_tool_response(tool) do
    output =
      Jason.encode!(%{
        "error" => %{
          "message" => "Unsupported dynamic tool: #{inspect(tool)}.",
          "supportedTools" => []
        }
      })

    %{
      "success" => false,
      "output" => output,
      "contentItems" => [%{"type" => "inputText", "text" => output}]
    }
  end
end
