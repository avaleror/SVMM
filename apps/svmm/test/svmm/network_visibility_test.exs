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

  defp host_resources(agent, networks, interfaces \\ []) do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        networks: networks,
        interfaces: interfaces,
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

  describe "who decides that a network reaches the physical network" do
    defp net(mode, extra \\ %{}) do
      Map.merge(
        %{
          name: "default",
          active: true,
          autostart: true,
          persistent: true,
          bridge: "br0",
          forward_mode: mode,
          address: "10.0.0.1/24"
        },
        extra
      )
    end

    test "one host reporting bridge does not make the NAT copies of the others one network" do
      {:ok, cluster} = Inventory.create_cluster("Mixed")
      # "aaa" sorts first and says bridge; "bbb" and "ccc" have a private NAT network.
      for {agent, host} <- [{"agent-aaa", "host-aaa"}, {"agent-bbb", "host-bbb"}] do
        register(agent, host, hostname: String.replace(host, "host-", ""))
        :ok = Inventory.assign_host(host, cluster.id)
      end

      host_resources("agent-aaa", [net("bridge")])
      host_resources("agent-bbb", [net("nat")])

      # The bridge host is its own fabric; the NAT host's network is private to it.
      assert [bridged, private] =
               Enum.filter(NetworkVisibility.summary(nil), &(&1.name == "default"))

      assert bridged.spans_hosts?
      refute private.spans_hosts?
      assert private.private?
      assert private.id == "default-host-bbb"
    end

    test "a network spans the hosts only when every host says it does" do
      {:ok, cluster} = Inventory.create_cluster("Bridged")

      for {agent, host} <- [{"agent-s1", "host-s1"}, {"agent-s2", "host-s2"}] do
        register(agent, host, hostname: host)
        :ok = Inventory.assign_host(host, cluster.id)
        host_resources(agent, [net("bridge")])
      end

      assert [fabric] = Enum.filter(NetworkVisibility.summary(nil), &(&1.name == "default"))
      assert fabric.spans_hosts?
      refute fabric.private?
    end

    test "the same name in two clusters is two networks" do
      {:ok, one} = Inventory.create_cluster("One")
      {:ok, two} = Inventory.create_cluster("Two")

      for {agent, host, cluster} <- [{"agent-c1", "host-c1", one}, {"agent-c2", "host-c2", two}] do
        register(agent, host, hostname: host)
        :ok = Inventory.assign_host(host, cluster.id)
        host_resources(agent, [net("nat")])
      end

      add_vm("agent-c1", "vm-c1", "in-one", [
        %{type: "network", source: "default", mac: "52:54:00:aa:00:01"}
      ])

      add_vm("agent-c2", "vm-c2", "in-two", [
        %{type: "network", source: "default", mac: "52:54:00:aa:00:02"}
      ])

      fabrics = Enum.filter(NetworkVisibility.summary(nil), &(&1.name == "default"))
      assert length(fabrics) == 2
      # Each network has only the VMs of its own cluster.
      assert Enum.sort(Enum.map(fabrics, fn f -> Enum.map(f.vms, & &1.name) end)) == [
               ["in-one"],
               ["in-two"]
             ]

      assert Enum.all?(fabrics, &(&1.hosts |> length() == 1 and &1.private?))
    end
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

      # A NAT network is private to its host: "default" on two hosts is two fabrics, one VM each,
      # although both VMs have an address in 192.168.122.0/24.
      defaults = Enum.filter(fabrics, &(&1.name == "default"))
      assert length(defaults) == 2
      assert Enum.all?(defaults, &(&1.bridge == "virbr0" and &1.subnet == "192.168.122.1/24"))
      assert Enum.all?(defaults, &(length(&1.vms) == 1 and &1.private?))

      vm_names = Enum.flat_map(defaults, fn f -> Enum.map(f.vms, & &1.name) end)
      assert "db-01" in vm_names
      assert "app-01" in vm_names

      ips = Enum.flat_map(defaults, fn f -> Enum.flat_map(f.vms, & &1.ips) end)
      assert "192.168.122.100" in ips
      assert "192.168.122.101" in ips
    end
  end

  describe "check/3" do
    defp nic(addr),
      do: %{name: "eno1", kind: "physical", link_up: true, addresses: [addr], mac: "aa:bb:cc"}

    defp data(now \\ DateTime.utc_now()) do
      %{
        fabrics: NetworkVisibility.summary(nil, now),
        hosts: NetworkVisibility.hosts(nil, now),
        vms: Inventory.list_vms(now)
      }
    end

    defp two_hosts_with_vms(mode) do
      for {agent, host, ip, vm, mac} <- [
            {"agent-x1", "host-x1", "10.0.0.5/24", "vm-x1", "52:54:00:00:00:01"},
            {"agent-x2", "host-x2", "10.0.0.6/24", "vm-x2", "52:54:00:00:00:02"}
          ] do
        register(agent, host, hostname: host)
        host_resources(agent, [nat_net(mode)], [nic(ip)])

        add_vm(agent, vm, vm, [%{type: "network", source: "default", mac: mac}])
      end
    end

    defp nat_net(mode) do
      %{
        name: "default",
        active: true,
        autostart: true,
        persistent: true,
        bridge: "br0",
        forward_mode: mode,
        address: "10.0.0.1/24"
      }
    end

    test "two VMs on the NAT network of different hosts are not connected" do
      two_hosts_with_vms("nat")
      result = NetworkVisibility.check({:vm, "vm-x1"}, {:vm, "vm-x2"}, data())
      assert result.verdict == :no
      assert Enum.join(result.reasons) =~ "own default network"
    end

    test "two VMs on a bridge of different hosts are connected" do
      two_hosts_with_vms("bridge")
      result = NetworkVisibility.check({:vm, "vm-x1"}, {:vm, "vm-x2"}, data())
      assert result.verdict == :yes
    end

    test "hosts in the same subnet reach each other, others need a router" do
      two_hosts_with_vms("nat")

      assert %{verdict: :yes} =
               NetworkVisibility.check({:host, "host-x1"}, {:host, "host-x2"}, data())

      register("agent-x3", "host-x3", hostname: "host-x3")
      host_resources("agent-x3", [], [nic("172.16.0.5/24")])

      assert %{verdict: :maybe} =
               NetworkVisibility.check({:host, "host-x1"}, {:host, "host-x3"}, data())
    end

    test "a host reaches the VMs of its own NAT network, not those of another host" do
      two_hosts_with_vms("nat")

      assert %{verdict: :yes} =
               NetworkVisibility.check({:host, "host-x1"}, {:vm, "vm-x1"}, data())

      assert %{verdict: :no} = NetworkVisibility.check({:host, "host-x1"}, {:vm, "vm-x2"}, data())
    end

    test "the way out depends on the network mode and the host's next hop" do
      up = %{present: true, gateway: "10.0.0.254", interface: "br0", gateway_resolved: true}
      silent = %{up | gateway_resolved: false}

      assert %{verdict: :no} = NetworkVisibility.outbound("", up)
      assert %{verdict: :no} = NetworkVisibility.outbound(nil, up)
      assert %{verdict: :yes, text: t} = NetworkVisibility.outbound("nat", up)
      assert t =~ "NAT"
      assert %{verdict: :yes} = NetworkVisibility.outbound("route", up)
      assert %{verdict: :yes, text: t} = NetworkVisibility.outbound("bridge", up)
      assert t =~ "physical network"
      assert %{verdict: :maybe} = NetworkVisibility.outbound("nat", silent)
      assert %{verdict: :no} = NetworkVisibility.outbound("nat", %{present: false})
      assert %{verdict: :unknown} = NetworkVisibility.outbound("nat", nil)
    end

    test "the internet from a VM: an isolated network has no way out, a NAT one has" do
      for {agent, host, mode} <- [
            {"agent-i1", "host-i1", "nat"},
            {"agent-i2", "host-i2", ""}
          ] do
        register(agent, host, hostname: host)

        Ingress.handle(%Event{
          kind: :host_resources,
          agent_id: agent,
          received_at: DateTime.utc_now(),
          payload: %{
            networks: [%{nat_net(mode) | forward_mode: mode}],
            pools: [],
            default_route: %{
              present: true,
              gateway: "10.0.0.254",
              interface: "br0",
              gateway_resolved: true
            }
          }
        })

        add_vm(agent, "vm-" <> host, "vm-" <> host, [
          %{type: "network", source: "default", mac: "52:54:00:00:0#{String.last(host)}:01"}
        ])
      end

      assert %{verdict: :yes} =
               NetworkVisibility.check({:vm, "vm-host-i1"}, {:internet, ""}, data())

      assert %{verdict: :no} =
               NetworkVisibility.check({:internet, ""}, {:vm, "vm-host-i2"}, data())

      assert %{verdict: :yes} =
               NetworkVisibility.check({:host, "host-i2"}, {:internet, ""}, data())
    end
  end
end
