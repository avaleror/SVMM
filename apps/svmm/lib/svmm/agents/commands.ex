defmodule Svmm.Agents.Commands do
  @moduledoc """
  Runtime layer: commands sent to agents and what became of them.

  A command is `:pending` from the moment it is tracked until the agent's
  `command_result` arrives (`:ok` or `:error`) or the TTL passes (`:timeout`).
  Delivery is at-most-once: nothing is retried or queued, and records are kept in
  memory only, then purged after a retention period.

  Every change is broadcast as `{:command_updated, record}` on `topic/0`
  (through `Svmm.PubSub`).

  Configuration (`config :svmm`): `command_ttl_s` (default 60),
  `command_retention_s` (default 600) and `command_sweep_ms` (default 5000).

  A record is `%{id, agent_id, action, params, status, result, progress, sent_at, completed_at}`.

  `progress` is nil, or what the agent last said about a long command (`%{step, message, percent,
  bytes_done, bytes_total, step_index, step_count, at}`; `percent` is nil when it cannot tell).
  A command that reports progress is not timed out while it does: the time to live counts from
  the last news of it, not from the sending.

  A command that timed out here may still run on the host: the agent does one at a time, and a copy
  can take hours. Its result still counts when it comes, so the record is kept for that long.
  """
  use GenServer

  alias Svmm.Agents.Command

  @name __MODULE__
  @topic "commands"

  # The longest the agent lets a command run (`LongTimeout` in svmm-agent).
  @late_s 12 * 3600

  @type status :: :pending | :ok | :error | :timeout
  @type command_record :: %{
          id: String.t(),
          agent_id: String.t(),
          action: atom(),
          params: map(),
          status: status(),
          result: map() | nil,
          progress: map() | nil,
          sent_at: DateTime.t(),
          completed_at: DateTime.t() | nil
        }

  # --- Client API ---

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "PubSub topic that receives `{:command_updated, record}`."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Starts tracking a command as pending."
  @spec track(Command.t(), String.t(), GenServer.server()) :: :ok
  def track(%Command{id: id} = cmd, agent_id, server \\ @name) when is_binary(id) do
    GenServer.call(server, {:track, cmd, agent_id, DateTime.utc_now()})
  end

  @doc "Forgets a command that could not be sent (nothing reached the agent)."
  @spec discard(String.t(), GenServer.server()) :: :ok
  def discard(id, server \\ @name), do: GenServer.call(server, {:discard, id})

  @doc """
  Records an agent's result. `result` is `%{status: :ok | :error, error_code, message, data}`.

  Only the agent the command was sent to can complete it, and only once. A result that comes after
  the timeout replaces it.
  """
  @spec complete(String.t(), String.t(), map(), GenServer.server()) ::
          :ok | {:error, :unknown_command | :wrong_agent | :not_pending}
  def complete(id, agent_id, result, server \\ @name) do
    GenServer.call(server, {:complete, id, agent_id, result, DateTime.utc_now()})
  end

  @doc """
  Records how far a pending command has got. Only the agent it was sent to may report on it,
  and only while it is pending. `progress` is `%{step, message, percent, bytes_done, bytes_total,
  step_index, step_count}`.
  """
  @spec progress(String.t(), String.t(), map(), GenServer.server()) ::
          :ok | {:error, :unknown_command | :wrong_agent | :not_pending}
  def progress(id, agent_id, progress, server \\ @name) do
    GenServer.call(server, {:progress, id, agent_id, progress, DateTime.utc_now()})
  end

  @spec get(String.t(), GenServer.server()) :: command_record() | nil
  def get(id, server \\ @name), do: GenServer.call(server, {:get, id})

  @doc "All known commands, newest first. Optionally only those of one agent."
  @spec list(String.t() | nil, GenServer.server()) :: [command_record()]
  def list(agent_id \\ nil, server \\ @name), do: GenServer.call(server, {:list, agent_id})

  @doc false
  @spec sweep(GenServer.server(), DateTime.t()) :: :ok
  def sweep(server \\ @name, now \\ DateTime.utc_now()), do: GenServer.call(server, {:sweep, now})

  # --- Server ---

  @impl true
  def init(opts) do
    sweep_ms = Keyword.get(opts, :sweep_ms, Application.get_env(:svmm, :command_sweep_ms, 5_000))
    if sweep_ms, do: :timer.send_interval(sweep_ms, :sweep)
    {:ok, %{commands: %{}}}
  end

  @impl true
  def handle_call({:track, cmd, agent_id, now}, _from, state) do
    record = %{
      id: cmd.id,
      agent_id: agent_id,
      action: cmd.action,
      # The session key of a console is a secret: the record is readable by the UI.
      params: Map.delete(cmd.params, :session_key),
      status: :pending,
      result: nil,
      progress: nil,
      sent_at: now,
      completed_at: nil
    }

    {:reply, :ok, put(state, record)}
  end

  def handle_call({:discard, id}, _from, state) do
    {:reply, :ok, %{state | commands: Map.delete(state.commands, id)}}
  end

  def handle_call({:complete, id, agent_id, result, now}, _from, state) do
    case Map.get(state.commands, id) do
      nil ->
        {:reply, {:error, :unknown_command}, state}

      %{agent_id: other} when other != agent_id ->
        {:reply, {:error, :wrong_agent}, state}

      %{status: status} when status not in [:pending, :timeout] ->
        {:reply, {:error, :not_pending}, state}

      record ->
        status = if result.status == :ok, do: :ok, else: :error
        updated = %{record | status: status, result: result, completed_at: now}
        {:reply, :ok, put(state, updated)}
    end
  end

  def handle_call({:progress, id, agent_id, progress, now}, _from, state) do
    case Map.get(state.commands, id) do
      nil ->
        {:reply, {:error, :unknown_command}, state}

      %{agent_id: other} when other != agent_id ->
        {:reply, {:error, :wrong_agent}, state}

      %{status: status} when status != :pending ->
        {:reply, {:error, :not_pending}, state}

      record ->
        {:reply, :ok, put(state, %{record | progress: Map.put(progress, :at, now)})}
    end
  end

  def handle_call({:get, id}, _from, state), do: {:reply, Map.get(state.commands, id), state}

  def handle_call({:list, agent_id}, _from, state) do
    list =
      state.commands
      |> Map.values()
      |> Enum.filter(&(agent_id == nil or &1.agent_id == agent_id))
      |> Enum.sort_by(& &1.sent_at, {:desc, DateTime})

    {:reply, list, state}
  end

  def handle_call({:sweep, now}, _from, state), do: {:reply, :ok, do_sweep(state, now)}

  @impl true
  def handle_info(:sweep, state), do: {:noreply, do_sweep(state, DateTime.utc_now())}

  defp do_sweep(state, now) do
    ttl = Application.get_env(:svmm, :command_ttl_s, 60)

    Enum.reduce(state.commands, state, fn {id, record}, acc ->
      cond do
        record.status == :pending and DateTime.diff(now, last_news(record), :second) >= ttl ->
          put(acc, %{record | status: :timeout, completed_at: now})

        record.status != :pending and
            DateTime.diff(now, record.completed_at, :second) >= retention(record.status) ->
          %{acc | commands: Map.delete(acc.commands, id)}

        true ->
          acc
      end
    end)
  end

  defp retention(:timeout), do: @late_s
  defp retention(_done), do: Application.get_env(:svmm, :command_retention_s, 600)

  # The time of the last sign of life of a command: its sending, or its latest progress.
  defp last_news(%{progress: %{at: at}}), do: at
  defp last_news(record), do: record.sent_at

  defp put(state, record) do
    Phoenix.PubSub.broadcast(Svmm.PubSub, @topic, {:command_updated, record})
    %{state | commands: Map.put(state.commands, record.id, record)}
  end
end
