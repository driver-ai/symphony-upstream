defmodule SymphonyElixir.Worker.Protocol do
  @moduledoc "Versioned request and control events for an external worker."

  @schema_version 1
  @events %{
    "started" => :started,
    "heartbeat" => :heartbeat,
    "activity" => :activity,
    "finished" => :finished,
    "error" => :error
  }

  @type event :: :started | :heartbeat | :activity | :finished | :error

  @spec encode_request(map()) :: binary()
  def encode_request(request) do
    request
    |> Map.delete(:schema_version)
    |> Map.put("schema_version", @schema_version)
    |> Jason.encode!()
    |> Kernel.<>("\n")
  end

  @spec decode_event(binary()) :: {:ok, event()} | :ignore
  def decode_event(line) do
    with {:ok, %{"schema_version" => @schema_version, "event" => event}} <- Jason.decode(line),
         {:ok, type} <- Map.fetch(@events, event) do
      {:ok, type}
    else
      _ -> :ignore
    end
  end
end
