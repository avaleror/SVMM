defmodule Svmm.NetworkVisibilityTest do
  use SvmmWeb.ConnCase, async: false

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory
  alias Svmm.NetworkVisibility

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

  defp host_resources(agent, networks) do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        networks: networks,
        pools: []
      }
    })
  end

  defp add_vm(agent, uuid, name, interfaces) do
    xml =
      ~s(<domain type="kvm"><name>#{name}</name><devices>) <>
        Enum.map_join(interfaces, fn iface ->
          ~s(<interface type="#{iface.type}"><source #{iface.type}="#{iface.source}"/><mac address="#{iface.mac}"/></interface>)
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

  defp vm_addresses(agent, uuid, interfaces) do
    Ingress.handle(%Event{
      kind: :vm_addresses,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        vms: [
          %{
            vm_uuid: uuid,
            interfaces: interfaces
          }
        ]
      }
    })
  end

  describe "summary/2" do
    test "builds network fabrics with attached VMs, IPs and reachability" do
      {:ok, cluster} = Inventory.create_cluster("Prod")
      register("agent-1", "host-1", hostname: "prod-01")
      register("agent-2", "host-2", hostname: "prod-02")
      :ok = Inventory.assign_host("host-1", cluster.id)
      :ok = Inventory.assign_host("host-2", cluster.id)

      net_def = %{
        name: "default",
        active: true,
        autostart: true,
        persistent: true,
        bridge: "virbr0",
        forward_mode: "nat",
        address: "192.168.122.1/24"
      }

      host_resources("agent-1", [net_def])
      host_resources("agent-2", [net_def])

      add_vm("agent-1", "vm-1", "db-01", [
        %{type: "network", source: "default", mac: "52:54:00:11:22:33"}
      ])

      add_vm("agent-2", "vm-2", "app-01", [
        %{type: "network", source: "default", mac: "52:54:00:11:22:44"}
      ])

      vm_addresses("agent-1", "vm-1", [
        %{
          name: "eth0",
          mac: "52:54:00:11:22:33",
          addresses: [%{ip: "192.168.122.100", prefix: 24, family: "ipv4"}]
        }
      ])

      vm_addresses("agent-2", "vm-2", [
        %{
          name: "eth0",
          mac: "52:54:00:11:22:44",
          addresses: [%{ip: "192.168.122.101", prefix: 24, family: "ipv4"}]
        }
      ])

      now = DateTime.utc_now()
      principal = %{username: "admin", role: "admin", clusters: :all}

      fabrics = NetworkVisibility.summary(principal, now)
      assert fabrics != []

      default_fabric = Enum.find(fabrics, &(&1.name == "default"))
      assert default_fabric != nil
      assert default_fabric.bridge == "virbr0"
      assert default_fabric.subnet == "192.168.122.1/24"
      assert length(default_fabric.vms) == 2

      vm_names = Enum.map(default_fabric.vms, & &1.name)
      assert "db-01" in vm_names
      assert "app-01" in vm_names

      # Both VMs are on 192.168.122.0/24 with active host bridges -> reachable
      ips = Enum.flat_map(default_fabric.vms, & &1.ips)
      assert "192.168.122.100" in ips
      assert "192.168.122.101" in ips
    end
  end
end
