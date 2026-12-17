defmodule Svmm.Console do
  @moduledoc """
  Runtime layer: console sessions that pair a browser with an agent's tunnel.

  A console is two connections meeting at the server: the browser's WebSocket
  (`:browser`) and the agent's `ConsoleTunnel` stream (`:agent`). This module knows
  neither transport. Each side is a process that attaches itself, then sends raw
  bytes with `send_to/3` and receives them as messages:

    * `{:console_data, session_id, binary}`: bytes from the other side
    * `{:console_closed, session_id}`: the other side is gone; stop

  ## Lifecycle

    1. `create/1` makes a session for one VM and one owner. It returns the session
       `id` (kept by the browser side) and the `agent_key` (sent to the agent in the
       `open_console` command). They are different secrets, so a browser cannot
       impersonate the agent nor the reverse.
    2. The agent attaches with `attach_agent/2` using its key, the browser with
       `attach_browser/3`, which also checks that the user is the owner.
    3. Either side dying (or `close/1`) ends the session and tells the other side.

  A session that is not fully attached within `console_attach_ttl_s` (default 30)
  is dropped. Keys are single use: attaching twice is refused. Sessions are in
  memory only and never persisted. Limits (`console_max_per_owner`, default 5 and
  `console_max_per_agent`, default 20) bound how many exist at once.
  """
  use GenServer

  @name __MODULE__
  @table __MODULE__.Peers

  @type session :: %{id: String.t(), agent_key: String.t()}

  # --- Client API ---

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, @name))

  @doc "Creates a `:vnc` (default) or `:serial` session for `vm_uuid` on `agent_id`, owned by `owner`."
  @spec create(%{
          required(:agent_id) => String.t(),
          required(:vm_uuid) => String.t(),
          required(:owner) => term(),
          optional(:kind) => :vnc | :serial
        }) ::
          {:ok, session()} | {:error, :too_many_sessions}
  def create(%{agent_id: _, vm_uuid: _, owner: _} = attrs),
    do: GenServer.call(@name, {:create, attrs})

  @doc "The agent's side attaches with the key it was sent. Returns the session id."
  @spec attach_agent(String.t(), pid()) :: {:ok, String.t()} | {:error, :unknown_session}
  def attach_agent(agent_key, pid) when is_binary(agent_key) and is_pid(pid),
    do: GenServer.call(@name, {:attach_agent, agent_key, pid})

  @doc "The browser's side attaches; only the session's owner may."
  @spec attach_browser(String.t(), term(), pid()) ::
          {:ok, %{agent_id: String.t(), vm_uuid: String.t(), kind: :vnc | :serial}}
          | {:error, :unknown_session | :forbidden}
  def attach_browser(id, owner, pid) when is_binary(id) and is_pid(pid),
    do: GenServer.call(@name, {:attach_browser, id, owner, pid})

  @doc "Ends a session, telling whichever sides are attached."
  @spec close(String.t()) :: :ok
  def close(id), do: GenServer.call(@name, {:close, id})

  @doc """
  Sends bytes to the other side of session `id`. `from` is the sender's side.

  While the peer has not attached yet the bytes are held (up to
  `console_buffer_bytes`, default 256 KiB, per direction) and delivered, in order,
  when it does. A VNC server speaks first, so the banner would otherwise be lost
  when the agent is faster than the browser. `{:error, :unknown_session}` when the
  session is gone, `{:error, :buffer_full}` when the limit is hit.
  """
  @spec send_to(String.t(), :browser | :agent, binary()) ::
          :ok | {:error, :unknown_session | :buffer_full}
  def send_to(id, from, data) when from in [:browser, :agent] and is_binary(data) do
    peer = if from == :browser, do: :agent, else: :browser

    case :ets.lookup(@table, {id, peer}) do
      [{_, pid}] ->
        send(pid, {:console_data, id, data})
        :ok

      [] ->
        GenServer.call(@name, {:buffer, id, peer, data})
    end
  end

  @doc "How many sessions exist (for tests and monitoring)."
  @spec count() :: non_neg_integer()
  def count, do: GenServer.call(@name, :count)

  @doc false
  @spec sweep(DateTime.t()) :: :ok
  def sweep(now \\ DateTime.utc_now()), do: GenServer.call(@name, {:sweep, now})

  # --- Server ---

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    sweep_ms = Keyword.get(opts, :sweep_ms, 5_000)
    if sweep_ms, do: :timer.send_interval(sweep_ms, :sweep)
    {:ok, %{sessions: %{}, by_key: %{}, monitors: %{}}}
  end

  @impl true
  def handle_call({:create, attrs}, _from, state) do
    if over_limit?(state, attrs) do
      {:reply, {:error, :too_many_sessions}, state}
    else
      id = token()
      agent_key = token()

      session = %{
        id: id,
        agent_key: agent_key,
        agent_id: attrs.agent_id,
        vm_uuid: attrs.vm_uuid,
        kind: Map.get(attrs, :kind, :vnc),
        owner: attrs.owner,
        created_at: DateTime.utc_now(),
        browser: nil,
        agent: nil,
        # Bytes waiting for a side that has not attached, by destination.
        pending: %{browser: [], agent: []}
      }

      state = %{
        state
        | sessions: Map.put(state.sessions, id, session),
          by_key: Map.put(state.by_key, agent_key, id)
      }

      {:reply, {:ok, %{id: id, agent_key: agent_key}}, state}
    end
  end

  def handle_call({:attach_agent, key, pid}, _from, state) do
    with id when is_binary(id) <- Map.get(state.by_key, key),
         %{agent: nil} = session <- Map.get(state.sessions, id) do
      # The key is single use: forget it as soon as it is redeemed.
      state = %{state | by_key: Map.delete(state.by_key, key)}
      {:reply, {:ok, id}, attach(state, session, :agent, pid)}
    else
      _ -> {:reply, {:error, :unknown_session}, state}
    end
  end

  def handle_call({:attach_browser, id, owner, pid}, _from, state) do
    case Map.get(state.sessions, id) do
      %{browser: nil, owner: ^owner} = session ->
        reply = {:ok, %{agent_id: session.agent_id, vm_uuid: session.vm_uuid, kind: session.kind}}
        {:reply, reply, attach(state, session, :browser, pid)}

      %{browser: nil} ->
        {:reply, {:error, :forbidden}, state}

      _ ->
        {:reply, {:error, :unknown_session}, state}
    end
  end

  def handle_call({:buffer, id, dest, data}, _from, state) do
    max = Application.get_env(:svmm, :console_buffer_bytes, 256 * 1024)

    case Map.get(state.sessions, id) do
      nil ->
        {:reply, {:error, :unknown_session}, state}

      # The peer attached between the caller's lookup and now.
      %{^dest => pid} when is_pid(pid) ->
        send(pid, {:console_data, id, data})
        {:reply, :ok, state}

      session ->
        queued = session.pending[dest]

        if IO.iodata_length(queued) + byte_size(data) > max do
          {:reply, {:error, :buffer_full}, state}
        else
          session = put_in(session.pending[dest], queued ++ [data])
          {:reply, :ok, %{state | sessions: Map.put(state.sessions, id, session)}}
        end
    end
  end

  def handle_call({:close, id}, _from, state), do: {:reply, :ok, drop(state, id)}
  def handle_call(:count, _from, state), do: {:reply, map_size(state.sessions), state}
  def handle_call({:sweep, now}, _from, state), do: {:reply, :ok, expire(state, now)}

  @impl true
  def handle_info(:sweep, state), do: {:noreply, expire(state, DateTime.utc_now())}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} -> {:noreply, state}
      {id, monitors} -> {:noreply, drop(%{state | monitors: monitors}, id)}
    end
  end

  defp attach(state, session, side, pid) do
    ref = Process.monitor(pid)
    :ets.insert(@table, {{session.id, side}, pid})
    # Whatever the other side sent before this one arrived goes first.
    Enum.each(session.pending[side], &send(pid, {:console_data, session.id, &1}))
    session = session |> Map.put(side, pid) |> put_in([:pending, side], [])

    %{
      state
      | sessions: Map.put(state.sessions, session.id, session),
        monitors: Map.put(state.monitors, ref, session.id)
    }
  end

  # Ends the session: tells the attached sides and forgets everything about it.
  defp drop(state, id) do
    case Map.pop(state.sessions, id) do
      {nil, _} -> state
      {session, sessions} -> close_session(state, id, session, sessions)
    end
  end

  defp close_session(state, id, session, sessions) do
    for side <- [:browser, :agent] do
      :ets.delete(@table, {id, side})
      if pid = Map.get(session, side), do: send(pid, {:console_closed, id})
    end

    monitors = state.monitors |> Enum.reject(fn {_ref, sid} -> sid == id end) |> Map.new()
    by_key = Map.delete(state.by_key, session.agent_key)
    %{state | sessions: sessions, monitors: monitors, by_key: by_key}
  end

  # A session must be fully attached soon after it is created.
  defp expire(state, now) do
    ttl = Application.get_env(:svmm, :console_attach_ttl_s, 30)

    state.sessions
    |> Enum.filter(fn {_id, s} ->
      (s.browser == nil or s.agent == nil) and DateTime.diff(now, s.created_at, :second) >= ttl
    end)
    |> Enum.reduce(state, fn {id, _s}, acc -> drop(acc, id) end)
  end

  defp over_limit?(state, attrs) do
    per_owner = Application.get_env(:svmm, :console_max_per_owner, 5)
    per_agent = Application.get_env(:svmm, :console_max_per_agent, 20)
    sessions = Map.values(state.sessions)

    Enum.count(sessions, &(&1.owner == attrs.owner)) >= per_owner or
      Enum.count(sessions, &(&1.agent_id == attrs.agent_id)) >= per_agent
  end

  defp token, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
