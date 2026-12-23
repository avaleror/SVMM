defmodule Svmm.Server.Status do
  @moduledoc """
  Read-only snapshot of the SVMM server for the status page: the nodes of the
  Erlang cluster with their address and role, agent counts and health checks.

  Only nodes currently connected over Erlang distribution are visible; a replica
  that is down does not appear.
  """

  alias Svmm.Agents.{Registry, Transport}

  @type node_info :: %{
          name: String.t(),
          ip: String.t() | nil,
          role: :primary | :replica,
          self?: boolean()
        }

  @spec snapshot() :: map()
  def snapshot do
    nodes = nodes()

    %{
      nodes: nodes,
      primaries: Enum.count(nodes, &(&1.role == :primary)),
      replicas: Enum.count(nodes, &(&1.role == :replica)),
      connected_agents: connected_agents(),
      registered_agents: length(registered_agents()),
      ekv_up?: ekv_up?(),
      grpc_listening?: grpc_listening?(),
      uptime_seconds: uptime_seconds(),
      version: version()
    }
  end

  @doc "Nodes of the cluster, this node first."
  @spec nodes() :: [node_info()]
  def nodes do
    own_role = Svmm.Config.node_role(Svmm.Config.load())
    own = %{name: to_string(Node.self()), ip: local_ip(), role: own_role, self?: true}
    [own | Enum.map(Node.list(), &remote_node/1)]
  end

  @doc false
  @spec role_from_name(String.t()) :: :primary | :replica
  def role_from_name(name) do
    case String.split(name, "@", parts: 2) do
      ["replica" <> _, _] -> :replica
      _ -> :primary
    end
  end

  @doc false
  @spec host_part(String.t()) :: String.t() | nil
  def host_part(name) do
    case String.split(name, "@", parts: 2) do
      [_, host] when host != "" -> host
      _ -> nil
    end
  end

  defp remote_node(node) do
    name = to_string(node)
    %{name: name, ip: name |> host_part() |> resolve(), role: role_from_name(name), self?: false}
  end

  defp resolve(nil), do: nil

  defp resolve(host) do
    case host |> String.to_charlist() |> :inet.getaddr(:inet) do
      {:ok, ip} -> ip |> :inet.ntoa() |> to_string()
      _ -> host
    end
  end

  defp local_ip do
    with host when is_binary(host) <- host_part(to_string(Node.self())),
         ip when is_binary(ip) <- resolve(host),
         {:ok, _tuple} <- ip |> String.to_charlist() |> :inet.parse_address(),
         false <- ip == "127.0.0.1" do
      ip
    else
      _ -> first_interface_ip()
    end
  end

  defp first_interface_ip do
    case :inet.getifaddrs() do
      {:ok, ifaddrs} ->
        ifaddrs
        |> Enum.flat_map(fn {_name, opts} -> Keyword.get_values(opts, :addr) end)
        |> Enum.find(&(tuple_size(&1) == 4 and &1 != {127, 0, 0, 1}))
        |> case do
          nil -> nil
          ip -> ip |> :inet.ntoa() |> to_string()
        end

      _ ->
        nil
    end
  end

  # The transport adapter may be missing or not running; never fail the page for it.
  defp connected_agents do
    Transport.connected_count()
  rescue
    UndefinedFunctionError -> 0
  catch
    :exit, _ -> 0
  end

  defp registered_agents do
    Registry.list_agents()
  catch
    :exit, _ -> []
  end

  defp ekv_up? do
    _ = EKV.get(:svmm_cluster, "svmm/health")
    true
  catch
    _, _ -> false
  end

  defp grpc_listening? do
    config = Svmm.Config.load()

    if Svmm.Config.grpc_enabled?(config) do
      port = Svmm.Config.grpc_port(config)

      case :gen_tcp.connect(~c"127.0.0.1", port, [], 500) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          true

        _ ->
          false
      end
    else
      false
    end
  end

  defp uptime_seconds do
    {ms, _} = :erlang.statistics(:wall_clock)
    div(ms, 1000)
  end

  defp version, do: Svmm.Version.server()
end
