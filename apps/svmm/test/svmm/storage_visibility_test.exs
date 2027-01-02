defmodule Svmm.StorageVisibilityTest do
  use SvmmWeb.ConnCase, async: false

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory
  alias Svmm.StorageVisibility

  setup do
    clean_inventory_on_exit()
    :ok
  end

  defp register(agent, host, opts) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: Keyword.get(opts, :now, DateTime.utc_now()),
      payload: %{
        connection_type: Keyword.get(opts, :type, :system),
        user: Keyword.get(opts, :user, ""),
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: host,
          hostname: Keyword.get(opts, :hostname, "host-" <> host),
          os: %{name: "linux", version: "openSUSE", kernel: "6.12"},
          cpu_model: "EPYC",
          cpu_generation: "Rome",
          cpu_vendor: "AMD",
          cpu_count: 8,
          memory_bytes: 32 * 1_073_741_824,
          nics: [],
          capabilities: %{}
        }
      }
    })
  end

  defp host_resources(agent, pools) do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        networks: [],
        pools: pools
      }
    })
  end

  defp add_vm(agent, uuid, name, disk_sources) do
    xml =
      ~s(<domain type="kvm"><name>#{name}</name><devices>) <>
        Enum.map_join(disk_sources, fn src ->
          ~s(<disk type="file" device="disk"><source file="#{src}"/><target dev="vda" bus="virtio"/></disk>)
        end) <> ~s(</devices></domain>)

    Ingress.handle(%Event{
      kind: :vm,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: uuid,
        name: name,
        state: :running,
        vcpus: 2,
        memory_bytes: 2_147_483_648,
        xml: xml
      }
    })
  end

  describe "summary/2" do
    test "distinguishes shared pools from local pools and tracks VM disk allocations" do
      {:ok, cluster} = Inventory.create_cluster("Prod-Cluster")
      register("agent-1", "host-1", hostname: "node-1")
      register("agent-2", "host-2", hostname: "node-2")
      :ok = Inventory.assign_host("host-1", cluster.id)
      :ok = Inventory.assign_host("host-2", cluster.id)

      nfs_pool = %{
        name: "nfs-shared",
        type: "netfs",
        active: true,
        autostart: true,
        persistent: true,
        path: "/mnt/nfs",
        capacity_bytes: 1_000_000_000_000,
        available_bytes: 600_000_000_000
      }

      local_pool = %{
        name: "local-scratch",
        type: "dir",
        active: true,
        autostart: true,
        persistent: true,
        path: "/var/lib/libvirt/images",
        capacity_bytes: 500_000_000_000,
        available_bytes: 300_000_000_000
      }

      host_resources("agent-1", [nfs_pool, local_pool])
      host_resources("agent-2", [nfs_pool])

      add_vm("agent-1", "vm-1", "db-01", ["/mnt/nfs/db.qcow2"])
      add_vm("agent-2", "vm-2", "app-01", ["/mnt/nfs/app.qcow2"])
      add_vm("agent-1", "vm-3", "scratch-01", ["/var/lib/libvirt/images/scratch.qcow2"])

      principal = %{username: "admin", role: "admin", clusters: :all}
      now = DateTime.utc_now()

      res = StorageVisibility.summary(principal, now)

      assert %{shared_pools: shared, local_pools: local} = res

      # Shared pool check
      shared_pool = Enum.find(shared, &(&1.name == "nfs-shared"))
      assert shared_pool != nil
      assert shared_pool.type == "netfs"
      assert length(shared_pool.hosts) == 2
      assert length(shared_pool.vms) == 2

      vm_names = Enum.map(shared_pool.vms, & &1.name)
      assert "db-01" in vm_names
      assert "app-01" in vm_names

      # Local pool check
      local_item = Enum.find(local, &(&1.name == "local-scratch"))
      assert local_item != nil
      assert local_item.host_uuid == "host-1"
      assert length(local_item.vms) == 1
      assert hd(local_item.vms).name == "scratch-01"
    end
  end
end
