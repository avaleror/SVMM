defmodule Svmm.Grpc.AgentServer do
  @moduledoc """
  gRPC server implementation of `Svmm.Agent.V1.AgentService`.

  The service has one RPC, `Connect`, a bidirectional stream of CloudEvents (see the
  `svmm-proto` repository). Each inbound event is mapped to a `Svmm.Agents.Event` and
  handed to `Svmm.Agents.Ingress`. Unknown event types are logged and dropped so a
  newer agent never breaks an older server.

  Outbound events are commands: one pushed by `Svmm.Grpc.CommandDispatcher` is
  encoded by `Svmm.Grpc.CommandEncoder` and sent on this stream, and the agent's
  `command_result` comes back as an ordinary inbound event.

  ## Which stream is the agent's

  An agent id belongs to one host (`Svmm.Topology.register/3`). A stream only becomes the
  agent's, and only then gets commands and has its events believed, when its registration is
  taken. Everything before that is dropped.

    * It names the agent's host: it takes the place of an older stream, which is what an agent
      that was restarted looks like.
    * It cannot name a host (libvirt is down), or the agent has no host yet: only when no other
      stream of the agent is alive, and the agent was not refused before.
    * It names another host: refused. It is a copied certificate, or a host that was reinstalled.
    * It names a host that belongs to another agent: refused.

  A refused stream is closed. The agent connects again on its own (at most every 30 seconds), so
  one that had to wait gets in when the older stream ends or has been silent for two minutes, and
  one that waits for an administrator when that one allows it.
  """
  use GRPC.Server, service: Svmm.Agent.V1.AgentService.Service
  require Logger

  alias Io.Cloudevents.V1.CloudEvent
  alias Svmm.Agents.{Commands, Event, Ingress, Registry}
  alias Svmm.Grpc.{CommandDispatcher, CommandEncoder, Payload}
  alias Svmm.Topology
  alias SvmmProto.Events

  @source_prefix "svmm-agent/"
  @ack_timeout_ms 60_000
  # An agent sends a heartbeat every 30 seconds. After this long without a word from it, its stream
  # is taken for dead (a host that lost its power does not close the connection).
  @silent_ms 120_000

  @doc "The console tunnel RPC; see `Svmm.Grpc.ConsoleTunnel`."
  @spec console_tunnel(Enumerable.t(), GRPC.Server.Stream.t()) :: :ok
  defdelegate console_tunnel(req_enum, stream), to: Svmm.Grpc.ConsoleTunnel, as: :run

  @spec connect(Enumerable.t(), struct()) :: :ok
  def connect(req_enum, stream) do
    handler = self()

    # The reader hands over one event at a time and waits until it was handled, so a sender that
    # is faster than the server cannot grow this process's mailbox: HTTP/2 flow control then holds
    # it back.
    reader =
      Task.async(fn ->
        Enum.each(req_enum, fn ev ->
          send(handler, {:cloud_event, ev, self()})

          receive do
            :ack -> :ok
          after
            @ack_timeout_ms -> exit(:no_ack)
          end
        end)

        send(handler, :client_finished)
      end)

    try do
      loop(nil, stream, identity!(stream))
    after
      Task.shutdown(reader, :brutal_kill)
    end
  end

  # With mutual TLS the certificate says who the agent is, and it may speak for no one else.
  defp identity!(stream) do
    case Svmm.Grpc.TLS.peer_identity(stream) do
      {:ok, name} ->
        name

      :none ->
        nil

      :invalid ->
        raise GRPC.RPCError,
          status: GRPC.Status.unauthenticated(),
          message: "the client certificate has no common name"
    end
  end

  defp loop(agent_id, stream, identity) do
    receive do
      {:cloud_event, %CloudEvent{} = ev, reader} ->
        agent_id = handle_event(ev, agent_id, identity)
        send(reader, :ack)
        loop(agent_id, stream, identity)

      {:push_command, cmd} ->
        push_command(cmd, agent_id, stream)
        loop(agent_id, stream, identity)

      :stream_replaced ->
        Logger.info("Closing a stream of #{agent_id}: the agent connected again")

        raise GRPC.RPCError,
          status: GRPC.Status.aborted(),
          message: "a newer connection of this agent took its place"

      :client_finished ->
        disconnected(agent_id)

      {:DOWN, _ref, :process, _pid, _reason} ->
        disconnected(agent_id)

      {ref, _result} when is_reference(ref) ->
        loop(agent_id, stream, identity)
    end
  end

  # Runs in the stream's own process, the only one allowed to reply on it.
  defp push_command(cmd, agent_id, stream) do
    case CommandEncoder.to_cloud_event(cmd) do
      {:ok, event} ->
        GRPC.Server.send_reply(stream, event)

      {:error, reason} ->
        Logger.warning("Cannot send command #{inspect(cmd.action)} to #{agent_id}: #{reason}")

        # It never left the server, so do not leave it pending until the TTL.
        Commands.complete(cmd.id, agent_id, %{
          status: :error,
          error_code: :unsupported,
          message: "server cannot encode this command",
          data: %{}
        })
    end
  end

  # Returns the agent this stream speaks for: `nil` until its registration was taken.
  defp handle_event(%CloudEvent{} = ev, agent_id, identity) do
    case agent_id_from_source(ev.source) do
      nil ->
        Logger.warning("Dropping event #{ev.id}: invalid source #{inspect(ev.source)}")
        agent_id

      id when identity != nil and id != identity ->
        Logger.warning(
          "Closing a stream: the certificate says #{inspect(identity)} but the event " <>
            "claims to be #{inspect(id)}"
        )

        disconnected(agent_id)

        raise GRPC.RPCError,
          status: GRPC.Status.permission_denied(),
          message: "the event source does not match the client certificate"

      id ->
        if agent_id not in [nil, id], do: disconnected(agent_id)
        decoded = decode(ev.type, ev)

        case take(ev, id, id == agent_id, decoded) do
          :ok ->
            id

          :not_yet ->
            Logger.debug("Dropping #{ev.type} from #{id}: it did not say what host it is")
            nil

          {:refused, status, message} ->
            raise GRPC.RPCError, status: status, message: message
        end
    end
  end

  # One decision at a time about an agent: whether this stream speaks for it, and what the event
  # changes. A stream that was replaced must not write over what the newer one said.
  defp take(ev, id, in?, {:ok, :registration, _payload} = decoded),
    do: decide(id, in?, fn -> register(event(ev, id, decoded), in?) end)

  # Dropped without waiting for a decision, so that a stream that never registers cannot keep the
  # others waiting.
  defp take(_ev, _id, false, _decoded), do: :not_yet
  defp take(ev, id, true, decoded), do: decide(id, true, fn -> dispatch(decoded, ev, id) end)

  defp decide(id, in?, fun) do
    Topology.one_agent_at_a_time(id, fn ->
      if in? and CommandDispatcher.stream(id) != self(),
        do: {:refused, GRPC.Status.aborted(), "this stream is no longer the one of the agent"},
        else: fun.()
    end)
  end

  # Whether a stream may speak for the agent (see the moduledoc). It becomes the agent's stream
  # when the topology took its registration, never before.
  defp register(%Event{agent_id: id, payload: %{host: %{uuid: uuid}}} = ev, in?)
       when is_binary(uuid) and uuid != "" do
    bound = Topology.bound_host(id)
    other? = other_alive?(id)

    cond do
      bound not in [nil, uuid] -> refuse_host(ev, other?)
      bound == nil and other? -> wait(id)
      # Refused without a trace on the agent, which is alive: once it is gone, the next try waits
      # for an administrator.
      other? and not Topology.may_claim?(id, ev.payload) -> refuse_kind(id, uuid)
      true -> accept(ev, in?)
    end
  end

  defp register(%Event{agent_id: id} = ev, in?) do
    cond do
      other_alive?(id) ->
        wait(id)

      Topology.refused?(id) ->
        leave(id)

        {:refused, GRPC.Status.permission_denied(),
         "#{id} was refused the host it claimed: it waits for an administrator, or for a " <>
           "registration with its own host"}

      true ->
        accept(ev, in?)
    end
  end

  defp accept(%Event{agent_id: id} = ev, in?) do
    case Ingress.register(ev, fn -> CommandDispatcher.register_stream(id, self()) end) do
      :ok ->
        :ok

      {:error, :host_claimed} ->
        leave(id)
        refuse_claim(id, ev.payload.host.uuid)

      {:error, _invalid} ->
        if in?,
          do: :ok,
          else: {:refused, GRPC.Status.invalid_argument(), "the registration is not valid"}
    end
  end

  defp wait(id) do
    {:refused, GRPC.Status.unavailable(),
     "duplicate agent id or certificate: another connection of #{id} is alive, " <>
       "and this one cannot show it is the same host"}
  end

  defp refuse_claim(id, uuid) do
    {:refused, GRPC.Status.permission_denied(),
     "duplicate host UUID: #{uuid} belongs to another agent than #{id}"}
  end

  defp refuse_kind(id, uuid) do
    Logger.warning(
      "Refused a second connection of #{id}: it is of another kind (system or session) than " <>
        "the one that is alive, and another agent has the host #{uuid} as that kind"
    )

    refuse_claim(id, uuid)
  end

  # Another machine with the id of this agent (`Svmm.Agents.Ingress.copy_refused/3`).
  defp refuse_host(%Event{agent_id: id, payload: %{host: %{uuid: uuid}} = payload}, other?) do
    if other? do
      Ingress.copy_refused(id, payload, agent: :connected)
    else
      leave(id)
      Ingress.copy_refused(id, payload, agent: :away)
    end

    {:refused, GRPC.Status.permission_denied(),
     "duplicate agent id or certificate: #{id} belongs to another host than #{uuid}"}
  end

  # Another stream has the agent and is not silent.
  defp other_alive?(id), do: CommandDispatcher.stream(id) not in [nil, self()] and not silent?(id)

  defp silent?(id) do
    case Registry.get_agent(id) do
      %{last_seen: at} -> DateTime.diff(DateTime.utc_now(), at, :millisecond) > @silent_ms
      nil -> false
    end
  end

  # Nobody speaks for the agent now.
  defp leave(id) do
    CommandDispatcher.drop_stream(id)
    if Registry.online?(id), do: Registry.mark_offline(id, :disconnected)
    :ok
  end

  defp event(_ev, id, {:ok, kind, payload}),
    do: %Event{kind: kind, agent_id: id, payload: payload, received_at: DateTime.utc_now()}

  defp dispatch(decoded, ev, agent_id) do
    case decoded do
      :unsupported ->
        Logger.info("Ignoring unsupported event type #{inspect(ev.type)} from #{agent_id}")

      {:ok, _kind, _payload} ->
        Ingress.handle(event(ev, agent_id, decoded))

      {:error, reason} ->
        Logger.warning("Bad #{ev.type} event from #{agent_id}: #{inspect(reason)}")
    end
  end

  # The plain events: the parser of each CloudEvent type and the kind it becomes.
  defp plain_events do
    %{
      Events.type_heartbeat() => {&Events.parse_heartbeat/1, :heartbeat},
      Events.type_registration() => {&Events.parse_registration/1, :registration},
      Events.type_vm() => {&Events.parse_vm/1, :vm},
      Events.type_vm_sync_complete() => {&Events.parse_vm_sync_complete/1, :vm_sync_complete},
      Events.type_vm_usage() => {&Events.parse_vm_usage/1, :vm_usage},
      Events.type_host_resources() => {&Events.parse_host_resources/1, :host_resources},
      Events.type_vm_addresses() => {&Events.parse_vm_addresses/1, :vm_addresses},
      Events.type_goodbye() => {&Events.parse_goodbye/1, :goodbye},
      Events.type_vm_snapshots() => {&Events.parse_vm_snapshots/1, :vm_snapshots},
      Events.type_pool_volumes() => {&Events.parse_pool_volumes/1, :pool_volumes}
    }
  end

  defp decode(type, ev) do
    case Map.fetch(plain_events(), type) do
      {:ok, {parse, kind}} -> ev |> parse.() |> wrap(kind)
      :error -> decode_command(type, ev)
    end
  end

  defp decode_command(type, ev) do
    cond do
      type == Events.type_command_result() -> decode_result(ev)
      type == Events.type_command_progress() -> decode_progress(ev)
      true -> :unsupported
    end
  end

  # A result is only meaningful with the id of the command it answers.
  defp decode_result(ev) do
    with {:ok, msg} <- Events.parse_command_result(ev),
         id when is_binary(id) and id != "" <- Events.correlation_id(ev) do
      {:ok, :command_result,
       :command_result |> Payload.from_proto(msg) |> Map.put(:command_id, id)}
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_correlation_id}
    end
  end

  # Progress, like a result, only means something with the id of its command.
  defp decode_progress(ev) do
    with {:ok, msg} <- Events.parse_command_progress(ev),
         id when is_binary(id) and id != "" <- Events.correlation_id(ev) do
      {:ok, :command_progress,
       :command_progress |> Payload.from_proto(msg) |> Map.put(:command_id, id)}
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_correlation_id}
    end
  end

  defp wrap({:ok, msg}, kind), do: {:ok, kind, Payload.from_proto(kind, msg)}
  defp wrap({:error, _} = error, _kind), do: error

  defp disconnected(nil), do: :ok

  # One decision with who comes next: otherwise an agent that connects again right now could be
  # marked offline by its older stream.
  defp disconnected(agent_id) do
    Topology.one_agent_at_a_time(agent_id, fn ->
      if CommandDispatcher.unregister_stream(agent_id, self()) and Registry.online?(agent_id),
        do: Registry.mark_offline(agent_id, :disconnected)
    end)

    :ok
  end

  @doc false
  @spec agent_id_from_source(term()) :: String.t() | nil
  def agent_id_from_source(@source_prefix <> id) when id != "", do: id
  def agent_id_from_source(_), do: nil
end
