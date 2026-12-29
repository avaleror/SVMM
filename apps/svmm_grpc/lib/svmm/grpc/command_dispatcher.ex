defmodule Svmm.Grpc.CommandDispatcher do
  @moduledoc """
  Manages bidirectional gRPC command streams between SVMM and agents.
  """
  use GenServer
  require Logger

  alias Svmm.Agents.Command

  @name __MODULE__

  defstruct streams: %{}, monitors: %{}

  # --- Client API ---

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Makes `pid` the stream of the agent, whoever has it now."
  @spec register_stream(String.t(), pid(), GenServer.server()) :: :ok
  def register_stream(agent_id, pid, server \\ @name) do
    GenServer.call(server, {:claim_stream, agent_id, pid, :any})
  end

  @doc """
  Makes `pid` the stream of the agent only when it has none, or when the one it has is `over`.
  Otherwise gives the pid that has it. A stream that loses its place gets `:stream_replaced`.
  """
  @spec claim_stream(String.t(), pid(), pid() | nil, GenServer.server()) ::
          :ok | {:error, {:held_by, pid()}}
  def claim_stream(agent_id, pid, over \\ nil, server \\ @name) do
    GenServer.call(server, {:claim_stream, agent_id, pid, over})
  end

  @doc "Ends the stream of the agent if it is `pid`, and says whether it was."
  @spec unregister_stream(String.t(), pid(), GenServer.server()) :: boolean()
  def unregister_stream(agent_id, pid, server \\ @name) do
    GenServer.call(server, {:unregister_stream, agent_id, pid})
  end

  @doc "The pid of the agent's stream, or `nil`."
  @spec stream(String.t(), GenServer.server()) :: pid() | nil
  def stream(agent_id, server \\ @name) do
    GenServer.call(server, {:stream, agent_id})
  end

  @doc "Takes the stream away from the agent, whoever has it. That one gets `:stream_replaced`."
  @spec drop_stream(String.t(), GenServer.server()) :: :ok
  def drop_stream(agent_id, server \\ @name) do
    GenServer.call(server, {:drop_stream, agent_id})
  end

  @spec send_command(String.t(), Command.t(), GenServer.server()) ::
          :ok | {:error, :not_connected}
  def send_command(agent_id, %Command{} = cmd, server \\ @name) do
    GenServer.call(server, {:send_command, agent_id, cmd})
  end

  @spec connected?(String.t(), GenServer.server()) :: boolean()
  def connected?(agent_id, server \\ @name) do
    GenServer.call(server, {:connected?, agent_id})
  end

  @spec connected_count(GenServer.server()) :: non_neg_integer()
  def connected_count(server \\ @name) do
    GenServer.call(server, :connected_count)
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_call({:claim_stream, agent_id, pid, over}, _from, state) do
    case Map.get(state.streams, agent_id) do
      {^pid, _ref} ->
        {:reply, :ok, state}

      {held_by, _ref} when over not in [:any, held_by] ->
        {:reply, {:error, {:held_by, held_by}}, state}

      {held_by, _ref} ->
        send(held_by, :stream_replaced)
        {:reply, :ok, state |> remove_agent_stream(agent_id) |> add_agent_stream(agent_id, pid)}

      nil ->
        {:reply, :ok, add_agent_stream(state, agent_id, pid)}
    end
  end

  @impl true
  def handle_call({:unregister_stream, agent_id, pid}, _from, state) do
    case Map.get(state.streams, agent_id) do
      {^pid, _ref} -> {:reply, true, remove_agent_stream(state, agent_id)}
      _ -> {:reply, false, state}
    end
  end

  @impl true
  def handle_call({:stream, agent_id}, _from, state) do
    case Map.get(state.streams, agent_id) do
      {pid, _ref} -> {:reply, pid, state}
      nil -> {:reply, nil, state}
    end
  end

  @impl true
  def handle_call({:drop_stream, agent_id}, {caller, _tag}, state) do
    case Map.get(state.streams, agent_id) do
      {pid, _ref} when pid != caller -> send(pid, :stream_replaced)
      _ -> :ok
    end

    {:reply, :ok, remove_agent_stream(state, agent_id)}
  end

  @impl true
  def handle_call(:connected_count, _from, state) do
    {:reply, map_size(state.streams), state}
  end

  def handle_call({:connected?, agent_id}, _from, state) do
    connected = Map.has_key?(state.streams, agent_id)
    {:reply, connected, state}
  end

  @impl true
  def handle_call({:send_command, agent_id, cmd}, _from, state) do
    case Map.get(state.streams, agent_id) do
      nil ->
        {:reply, {:error, :not_connected}, state}

      {pid, _ref} ->
        send(pid, {:push_command, cmd})
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.get(state.monitors, ref) do
      nil ->
        {:noreply, state}

      agent_id ->
        Logger.info("Agent #{agent_id} gRPC command stream disconnected")
        {:noreply, remove_agent_stream(state, agent_id)}
    end
  end

  defp add_agent_stream(state, agent_id, pid) do
    ref = Process.monitor(pid)
    Logger.info("Agent #{agent_id} registered gRPC command stream (pid: #{inspect(pid)})")

    %{
      state
      | streams: Map.put(state.streams, agent_id, {pid, ref}),
        monitors: Map.put(state.monitors, ref, agent_id)
    }
  end

  defp remove_agent_stream(state, agent_id) do
    case Map.get(state.streams, agent_id) do
      nil ->
        state

      {_pid, ref} ->
        Process.demonitor(ref, [:flush])
        streams = Map.delete(state.streams, agent_id)
        monitors = Map.delete(state.monitors, ref)
        %{state | streams: streams, monitors: monitors}
    end
  end
end
