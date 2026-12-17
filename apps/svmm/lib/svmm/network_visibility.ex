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

  @type host_presence :: %{
          host_uuid: String.t(),
          hostname: String.t(),
          active?: boolean(),
          bridge: String.t()
        }

  @type fabric :: %{
          name: String.t(),
          bridge: String.t(),
          forward_mode: String.t() | nil,
          subnet: String.t() | nil,
          hosts: [host_presence()],
          vms: [vm_endpoint()]
        }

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
        {host, net}
      end

    grouped_by_net_name =
      Enum.group_by(all_host_nets, fn {_host, net} -> net.name end)

    # For each network name, find attached VMs
    for {name, host_net_pairs} <- grouped_by_net_name do
      first_net = elem(hd(host_net_pairs), 1)

      host_presences =
        Enum.map(host_net_pairs, fn {host, net} ->
          %{
            host_uuid: host.uuid,
            hostname: host.hostname || host.uuid,
            active?: net.active,
            bridge: net.bridge
          }
        end)

      attached_vms =
        for vm <- vms,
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
        bridge: first_net.bridge,
        forward_mode: first_net.forward_mode,
        subnet: first_net.address,
        hosts: host_presences,
        vms: attached_vms
      }
    end
    |> Enum.sort_by(&String.downcase(&1.name))
  end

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
