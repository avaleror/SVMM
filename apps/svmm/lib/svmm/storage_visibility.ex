defmodule Svmm.StorageVisibility do
  @moduledoc """
  Aggregates storage pools across hosts and clusters into:
  - Shared pools (NFS, iSCSI, netfs mounted across multiple hosts or declared shared)
  - Local host pools (dir, fs on individual hosts)
  - VM disk allocations mapping which VMs use which storage pools.
  """

  alias Svmm.{Inventory, Storage, VmDevices}

  @type host_mount :: %{
          host_uuid: String.t(),
          hostname: String.t(),
          active?: boolean(),
          path: String.t() | nil
        }

  @type vm_allocation :: %{
          agent_id: String.t(),
          uuid: String.t(),
          name: String.t(),
          host_uuid: String.t(),
          disk_source: String.t(),
          state: atom()
        }

  @type shared_pool :: %{
          name: String.t(),
          type: String.t(),
          path: String.t() | nil,
          capacity_bytes: non_neg_integer() | nil,
          available_bytes: non_neg_integer() | nil,
          hosts: [host_mount()],
          vms: [vm_allocation()]
        }

  @type local_pool :: %{
          name: String.t(),
          type: String.t(),
          host_uuid: String.t(),
          hostname: String.t(),
          path: String.t() | nil,
          active?: boolean(),
          capacity_bytes: non_neg_integer() | nil,
          available_bytes: non_neg_integer() | nil,
          vms: [vm_allocation()]
        }

  @doc """
  Returns all storage pools separated into shared and local pools with their VM allocations.
  """
  @spec summary(map() | nil, DateTime.t()) :: %{
          shared_pools: [shared_pool()],
          local_pools: [local_pool()]
        }
  def summary(principal, now \\ DateTime.utc_now()) do
    hosts = Inventory.list_hosts(now) |> filter_hosts_by_principal(principal)
    vms = Inventory.list_vms(now) |> filter_vms_by_principal(principal)

    all_host_pools = collect_pools(hosts)
    grouped_by_name = Enum.group_by(all_host_pools, fn {_host, pool} -> pool.name end)

    {shared_groups, local_groups} =
      Enum.split_with(grouped_by_name, &shared_group?/1)

    %{
      shared_pools: build_shared_pools(shared_groups, vms),
      local_pools: build_local_pools(local_groups, vms)
    }
  end

  defp collect_pools(hosts) do
    for host <- hosts,
        conn <- host.connections,
        conn.connection_type == :system and conn.resources != nil,
        pool <- conn.resources.pools do
      {host, pool}
    end
  end

  defp shared_group?({_name, pairs}) do
    Enum.any?(pairs, fn {_host, p} -> Storage.shared?(p) end) or length(pairs) > 1
  end

  defp build_shared_pools(shared_groups, vms) do
    for {name, pairs} <- shared_groups do
      first_pool = elem(hd(pairs), 1)

      hosts_mounted =
        Enum.map(pairs, fn {host, pool} ->
          %{
            host_uuid: host.uuid,
            hostname: host.hostname || host.uuid,
            active?: pool.active,
            path: pool.path
          }
        end)

      vms_using = vms_for_pools(vms, pairs)

      %{
        name: name,
        type: first_pool.type,
        path: first_pool.path,
        capacity_bytes: first_pool.capacity_bytes,
        available_bytes: first_pool.available_bytes,
        hosts: hosts_mounted,
        vms: vms_using
      }
    end
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  defp build_local_pools(local_groups, vms) do
    for {_name, pairs} <- local_groups,
        {host, pool} <- pairs do
      vms_using = vms_for_local_pool(vms, host.uuid, pool)

      %{
        name: pool.name,
        type: pool.type,
        host_uuid: host.uuid,
        hostname: host.hostname || host.uuid,
        path: pool.path,
        active?: pool.active,
        capacity_bytes: pool.capacity_bytes,
        available_bytes: pool.available_bytes,
        vms: vms_using
      }
    end
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  defp vms_for_pools(vms, pairs) do
    for vm <- vms,
        disk <- devices_disks(vm),
        Enum.any?(pairs, fn {_host, pool} -> in_pool?(disk.source, pool) end) do
      to_vm_allocation(vm, disk.source)
    end
    |> Enum.uniq_by(&{&1.uuid, &1.disk_source})
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  defp vms_for_local_pool(vms, host_uuid, pool) do
    for vm <- vms,
        vm.host_uuid == host_uuid,
        disk <- devices_disks(vm),
        in_pool?(disk.source, pool) do
      to_vm_allocation(vm, disk.source)
    end
    |> Enum.uniq_by(&{&1.uuid, &1.disk_source})
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  defp to_vm_allocation(vm, disk_source) do
    %{
      agent_id: vm.agent_id,
      uuid: vm.uuid,
      name: vm.name,
      host_uuid: vm.host_uuid,
      disk_source: disk_source,
      state: vm.effective_state
    }
  end

  defp in_pool?(source, %{path: path})
       when is_binary(source) and is_binary(path) and path != "" do
    String.starts_with?(source, String.trim_trailing(path, "/") <> "/")
  end

  defp in_pool?(_source, _pool), do: false

  defp devices_disks(vm) do
    case VmDevices.parse(vm.xml) do
      {:ok, devices} -> devices.disks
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
