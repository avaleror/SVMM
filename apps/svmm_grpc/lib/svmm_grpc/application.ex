defmodule SvmmGrpc.Application do
  @moduledoc """
  Supervises the gRPC agent transport, independently of the core `:svmm` tree.

  A crash or restart here never touches EKV, DurableServer or the agent
  registry. Nothing runs on a replica: it only holds a copy of the database, with as
  little as possible running. On a primary the command dispatcher always runs, and the
  network listener only when `GRPC_ENABLED` is not false.
  """
  use Application

  @impl true
  def start(_type, _args) do
    config = Svmm.Config.load()

    Supervisor.start_link(children(config), strategy: :one_for_one, name: SvmmGrpc.Supervisor)
  end

  # grpc_server counts `max_body_size` over the whole life of a stream, not per message, and
  # its default is 4 MiB. The agent's `Connect` stream and every console tunnel (VNC) live for
  # hours and carry far more, so with the default each is cut off ("Request body too large") as
  # soon as it has sent 4 MiB: a console after a few minutes. The size of one message is bounded
  # separately (`:max_message_length`), and agents are authenticated (mutual TLS), so the cap
  # on a stream is only a sanity limit.
  @max_stream_bytes Bitwise.bsl(1, 40)

  @spec children(map()) :: [Supervisor.child_spec() | {module(), term()}]
  def children(config) do
    if Svmm.Config.node_role(config) == :primary,
      do: [{Svmm.Grpc.CommandDispatcher, []}] ++ listener(config),
      else: []
  end

  defp listener(config) do
    if Svmm.Config.grpc_enabled?(config) do
      cred =
        case Svmm.Grpc.TLS.credential(config) do
          {:ok, cred} -> cred
          {:error, message} -> raise message
        end

      [
        # start_server: true is required, otherwise grpc_server never binds the port.
        {GRPC.Server.Supervisor,
         [
           endpoint: Svmm.Grpc.Endpoint,
           port: Svmm.Config.grpc_port(config),
           start_server: true,
           max_body_size: @max_stream_bytes
         ] ++
           if(cred, do: [adapter_opts: [cred: cred]], else: [])}
      ]
    else
      []
    end
  end
end
