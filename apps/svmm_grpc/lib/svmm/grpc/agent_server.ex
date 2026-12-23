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
  """
  use GRPC.Server, service: Svmm.Agent.V1.AgentService.Service
  require Logger

  alias Io.Cloudevents.V1.CloudEvent
  alias Svmm.Agents.{Commands, Event, Ingress, Registry}
  alias Svmm.Grpc.{CommandDispatcher, CommandEncoder, Payload}
  alias SvmmProto.Events

  @source_prefix "svmm-agent/"
  @ack_timeout_ms 60_000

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

  # Returns the agent id learned from the event source.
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
        if id != agent_id, do: CommandDispatcher.register_stream(id, self())
        dispatch(ev, id)
        id
    end
  end

  defp dispatch(%CloudEvent{type: type} = ev, agent_id) do
    case decode(type, ev) do
      :unsupported ->
        Logger.info("Ignoring unsupported event type #{inspect(type)} from #{agent_id}")

      {:ok, kind, payload} ->
        Ingress.handle(%Event{
          kind: kind,
          agent_id: agent_id,
          payload: payload,
          received_at: DateTime.utc_now()
        })

      {:error, reason} ->
        Logger.warning("Bad #{type} event from #{agent_id}: #{inspect(reason)}")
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

  defp disconnected(agent_id) do
    CommandDispatcher.unregister_stream(agent_id)
    Registry.mark_offline(agent_id, :disconnected)
    :ok
  end

  @doc false
  @spec agent_id_from_source(term()) :: String.t() | nil
  def agent_id_from_source(@source_prefix <> id) when id != "", do: id
  def agent_id_from_source(_), do: nil
end
