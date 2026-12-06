defmodule SymphonyElixir.IssueMetadata do
  @moduledoc """
  Binds normalized metadata returned by the host validator before dispatch.
  """

  alias SymphonyElixir.Tracker.Issue

  @required ~w(repository base branch)a
  @optional ~w(harness model effort)a
  @timeout_ms 5_000
  @output_limit 65_536

  @spec validate(Issue.t(), map(), keyword()) :: {:ok, map() | nil} | {:error, term()} | {:unavailable, term()}
  def validate(%Issue{} = issue, review, opts \\ []) do
    required? = review.enabled or Keyword.get(opts, :required, false)

    case Keyword.get_lazy(opts, :validator, fn ->
           Application.get_env(:symphony_elixir, :issue_metadata_validator)
         end) do
      validator when is_function(validator, 1) -> validator.(issue)
      nil when required? -> validate_on_host(issue, review.executable, Keyword.get(opts, :timeout_ms, @timeout_ms))
      nil -> {:ok, issue.symphony}
    end
  end

  @spec decode_result(binary()) :: {:ok, map()} | {:error, term()}
  def decode_result(output) do
    with {:ok, %{"metadata" => metadata}} when is_map(metadata) <- Jason.decode(output),
         true <- Enum.all?(@required, &present?(metadata[Atom.to_string(&1)])),
         true <- Enum.all?(@optional, &optional_string?(metadata[Atom.to_string(&1)])) do
      binding = Map.new(@required ++ @optional, &{&1, metadata[Atom.to_string(&1)]})
      {:ok, Map.put(binding, :review, metadata["review"])}
    else
      _ -> {:error, "Host validator returned malformed metadata"}
    end
  end

  @spec rejection_marker(String.t() | nil) :: String.t()
  def rejection_marker(description) do
    sha = Base.encode16(:crypto.hash(:sha256, description || ""), case: :lower)
    "<!-- symphony-metadata-error:#{sha} -->"
  end

  @spec comment_already_posted?([map()], String.t()) :: boolean()
  def comment_already_posted?(comments, marker) do
    Enum.any?(comments, fn
      %{"body" => body} when is_binary(body) -> marker in String.split(body, "\n")
      _ -> false
    end)
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
  defp optional_string?(value), do: is_nil(value) or present?(value)

  defp validate_on_host(_issue, nil, _timeout_ms), do: {:unavailable, "Host metadata validator executable is unset"}

  defp validate_on_host(issue, executable, timeout_ms) do
    case invoke_host(issue, executable, timeout_ms) do
      {:ok, _binding} = result -> result
      {:rejected, reason} -> {:error, reason}
      {:error, reason} -> {:unavailable, reason}
    end
  end

  defp invoke_host(issue, executable, timeout_ms) do
    input = Jason.encode!(%{issue_id: issue.id, identifier: issue.identifier, description: issue.description})
    directory = Path.join(System.tmp_dir!(), "symphony-metadata-" <> Base.url_encode64(:crypto.strong_rand_bytes(18)))
    path = Path.join(directory, "issue.json")

    with :ok <- File.mkdir(directory) do
      try do
        with :ok <- File.chmod(directory, 0o700),
             :ok <- File.write(path, input, [:exclusive]) do
          run_validator(executable, path, timeout_ms)
        end
      after
        File.rm_rf(directory)
      end
    end
  end

  defp run_validator(executable, path, timeout_ms) do
    port =
      Port.open(
        {:spawn_executable, System.find_executable("sh")},
        [:binary, :exit_status, :stderr_to_stdout, args: ["-c", ~S(exec "$1" --validate-metadata - < "$2"), "sh", executable, path]]
      )

    try do
      receive_output(port, "", System.monotonic_time(:millisecond) + timeout_ms)
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    error in [ArgumentError, ErlangError] -> {:error, Exception.message(error)}
  end

  defp receive_output(port, output, deadline) do
    receive do
      {^port, {:data, chunk}} when byte_size(output) + byte_size(chunk) <= @output_limit ->
        receive_output(port, output <> chunk, deadline)

      {^port, {:data, _chunk}} ->
        {:error, "Host validator output exceeded the size limit"}

      {^port, {:exit_status, 0}} ->
        decode_result(output)

      {^port, {:exit_status, status}} ->
        # Shell execution failures and signals indicate that the validator did not complete.
        tag = if status < 126, do: :rejected, else: :error
        {tag, "Host validator exited with status #{status}: #{output |> String.replace_invalid() |> String.trim()}"}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        {:error, "Host validator timed out"}
    end
  end
end
