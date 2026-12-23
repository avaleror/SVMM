defmodule Svmm.NetworkVisibility do
  @moduledoc """
  Correlates physical host networks, virtual bridges, VM network interfaces,
  and discovered guest IP addresses to calculate visibility and communication zones.
  """

  alias Svmm.{Inventory, VmDevices}
  alias Svmm.Agents.VmAddresses

  @type vm_endpoint :: %{
          agent_id: String.t(),
          uuid: String.t(),
          name: String.t(),
          host_uuid: String.t(),
          mac: String.t(),
          ips: [String.t()],
          state: atom()
        }

  # What a host has of a network: its own copy of the definition, with the addresses that show
  # how it is reached. `address` is the network's address on that host (the bridge address, for
  # example `192.168.122.1/24`), `bridge_ips` the IPv4 addresses the host has on that bridge and
  # `uplink_ips` the IPv4 addresses of its physical interfaces (how the hosts reach each other).
  @type host_presence :: %{
          host_uuid: String.t(),
          hostname: String.t(),
          agent_id: String.t(),
          active?: boolean(),
          bridge: String.t(),
          address: String.t() | nil,
          forward_mode: String.t() | nil,
          bridge_ips: [String.t()],
          uplink_ips: [String.t()]
        }

  @type fabric :: %{
          name: String.t(),
          cluster_id: String.t() | nil,
          bridge: String.t(),
          forward_mode: String.t() | nil,
          subnet: String.t() | nil,
          spans_hosts?: boolean(),
          local_copies?: boolean(),
          hosts: [host_presence()],
          vms: [vm_endpoint()]
        }

  @type host_overview :: %{
          uuid: String.t(),
          hostname: String.t(),
          alive?: boolean(),
          uplink_ips: [String.t()],
          connections: [%{agent_id: String.t(), manage?: boolean(), networks: [map()]}]
        }

  # A network of these modes is attached to a host bridge or a physical interface, so its guests
  # sit on the physical network and hosts can reach each other through it. Every other mode (NAT,
  # routed, isolated) is private to the host: the same name and subnet on two hosts are two
  # separate networks, and their guests do not reach each other.
  @spanning_modes ["bridge", "direct"]

  @doc """
  Returns a list of all known network fabrics across all clusters and hosts,
  including which hosts configure them and which VMs are plugged into them with their IPs.
  """
  @spec summary(map() | nil, DateTime.t()) :: [fabric()]
  def summary(principal, now \\ DateTime.utc_now()) do
    hosts = Inventory.list_hosts(now) |> filter_hosts_by_principal(principal)
    vms = Inventory.list_vms(now) |> filter_vms_by_principal(principal)

    # Collect all unique networks reported by system connections
    all_host_nets =
      for host <- hosts,
          conn <- host.connections,
          conn.connection_type == :system and conn.resources != nil,
          net <- conn.resources.networks do
        {host, conn.agent_id, net}
      end

    # A network is a name within a cluster: hosts of two clusters that call a network the same
    # have nothing to do with each other.
    grouped_by_net_name =
      Enum.group_by(all_host_nets, fn {host, _agent, net} -> {host.cluster_id, net.name} end)

    # For each network name, find attached VMs
    for {{cluster_id, name}, host_net_pairs} <- grouped_by_net_name do
      first_net = elem(hd(host_net_pairs), 2)
      host_uuids = host_net_pairs |> Enum.map(fn {host, _a, _n} -> host.uuid end) |> MapSet.new()
      modes = for {_host, _agent, net} <- host_net_pairs, do: net.forward_mode

      # It reaches the physical network only where every host says so: one host that reports
      # `bridge` for a name does not make the NAT copies of the others one network.
      spans? = Enum.all?(modes, &(&1 in @spanning_modes))

      host_presences =
        Enum.map(host_net_pairs, fn {host, conn_agent, net} ->
          interfaces = host_interfaces(host)

          %{
            host_uuid: host.uuid,
            hostname: host.hostname || host.uuid,
            agent_id: conn_agent,
            active?: net.active,
            bridge: net.bridge,
            address: blank_to_nil(net.address),
            forward_mode: blank_to_nil(net.forward_mode),
            bridge_ips:
              ipv4(interfaces, &(&1.name == net.bridge and net.bridge not in [nil, ""])),
            uplink_ips: ipv4(interfaces, &physical_up?/1)
          }
        end)

      attached_vms =
        for vm <- vms,
            MapSet.member?(host_uuids, vm.host_uuid),
            iface <- devices_interfaces(vm),
            matches_network?(iface, name, first_net.bridge) do
          ips = VmAddresses.ips(vm.agent_id, vm.uuid, now)

          %{
            agent_id: vm.agent_id,
            uuid: vm.uuid,
            name: vm.name,
            host_uuid: vm.host_uuid,
            mac: iface.mac,
            ips: ips,
            state: vm.effective_state
          }
        end
        |> Enum.uniq_by(&{&1.uuid, &1.mac})
        |> Enum.sort_by(&String.downcase(&1.name))

      %{
        name: name,
        cluster_id: cluster_id,
        bridge: first_net.bridge,
        forward_mode: first_net.forward_mode,
        subnet: first_net.address,
        spans_hosts?: spans?,
        local_copies?: length(host_presences) > 1 and not spans?,
        hosts: host_presences,
        vms: attached_vms
      }
    end
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  @doc """
  The hosts the principal sees, each with the IPv4 addresses of its physical interfaces and the
  virtual networks of its system connections (a connection with `manage?: true` is up, with
  libvirt working, so networks can be created and changed through it). A host with no network
  yet is listed too, so one can be created on it.
  """
  @spec hosts(map() | nil, DateTime.t()) :: [host_overview()]
  def hosts(principal, now \\ DateTime.utc_now()) do
    Inventory.list_hosts(now)
    |> filter_hosts_by_principal(principal)
    |> Enum.map(fn host ->
      %{
        uuid: host.uuid,
        hostname: host.hostname || host.uuid,
        alive?: host.alive?,
        uplink_ips: ipv4(host_interfaces(host), &physical_up?/1),
        connections:
          for conn <- host.connections, conn.connection_type == :system do
            %{
              agent_id: conn.agent_id,
              manage?: conn.alive? and conn.libvirt_status == :ok,
              networks: if(conn.resources, do: conn.resources.networks, else: [])
            }
          end
      }
    end)
    |> Enum.sort_by(&String.downcase(&1.hostname))
  end

  defp host_interfaces(host) do
    for conn <- host.connections,
        conn.resources != nil,
        i <- Map.get(conn.resources, :interfaces, []),
        do: i
  end

  defp physical_up?(i),
    do: to_string(Map.get(i, :kind)) == "physical" and Map.get(i, :link_up) == true

  defp ipv4(interfaces, keep?) do
    interfaces
    |> Enum.filter(keep?)
    |> Enum.flat_map(&(Map.get(&1, :addresses) || []))
    |> Enum.reject(&String.contains?(&1, ":"))
    |> Enum.uniq()
  end

  defp blank_to_nil(v) when v in [nil, ""], do: nil
  defp blank_to_nil(v), do: v

  defp matches_network?(%{type: "network", source: source}, name, _bridge), do: source == name

  defp matches_network?(%{type: "bridge", source: source}, _name, bridge)
       when is_binary(bridge) and bridge != "", do: source == bridge

  defp matches_network?(_iface, _name, _bridge), do: false

  defp devices_interfaces(vm) do
    case VmDevices.parse(vm.xml) do
      {:ok, devices} -> devices.interfaces
      _ -> []
    end
  end

  defp filter_hosts_by_principal(hosts, nil), do: hosts
  defp filter_hosts_by_principal(hosts, %{role: "admin"}), do: hosts
  defp filter_hosts_by_principal(hosts, %{clusters: :all}), do: hosts

  defp filter_hosts_by_principal(hosts, %{clusters: allowed}) when is_list(allowed),
    do: Enum.filter(hosts, &(&1.cluster_id in allowed))

  defp filter_hosts_by_principal(hosts, _), do: hosts

  defp filter_vms_by_principal(vms, nil), do: vms
  defp filter_vms_by_principal(vms, %{role: "admin"}), do: vms
  defp filter_vms_by_principal(vms, %{clusters: :all}), do: vms

  defp filter_vms_by_principal(vms, %{clusters: allowed}) when is_list(allowed),
    do: Enum.filter(vms, &(&1.cluster_id in allowed))

  defp filter_vms_by_principal(vms, _), do: vms
end
