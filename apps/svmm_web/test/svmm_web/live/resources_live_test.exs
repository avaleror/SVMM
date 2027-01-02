defmodule SvmmWeb.ResourcesLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, HostResources, Ingress}

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    {:ok, agent: "res-agent-#{n}", host: "res-host-#{n}", uuid: "res-vm-#{n}"}
  end

  defp register(agent, host, type \\ :system) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: type,
        user: if(type == :session, do: "alice", else: ""),
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{uuid: host, hostname: "kvm-" <> host, os: %{}, cpu_model: "x", cpu_count: 8}
      }
    })
  end

  defp resources(agent, networks, pools) do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{networks: networks, pools: pools}
    })
  end

  defp net(name, extra \\ %{}) do
    Map.merge(
      %{
        name: name,
        uuid: "u-" <> name,
        active: true,
        persistent: true,
        autostart: true,
        bridge: "virbr0",
        forward_mode: "nat",
        address: "192.168.122.1/24",
        dhcp: true
      },
      extra
    )
  end

  defp pool(name, extra \\ %{}) do
    Map.merge(
      %{
        name: name,
        uuid: "u-" <> name,
        active: true,
        persistent: true,
        autostart: false,
        type: "dir",
        path: "/var/lib/libvirt/images",
        capacity_bytes: 100 * 1_073_741_824,
        allocation_bytes: 40 * 1_073_741_824,
        available_bytes: 60 * 1_073_741_824,
        volume_count: 7
      },
      extra
    )
  end

  test "the host page lists networks and storage pools", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host)

    resources(
      ctx.agent,
      [net("default"), net("isolated", %{active: false, forward_mode: "", dhcp: false})],
      [pool("images"), pool("cold", %{active: false, capacity_bytes: 0, path: "/cold"})]
    )

    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

    assert has_element?(view, "#networks-#{ctx.agent}-default", "virbr0")
    assert has_element?(view, "#networks-#{ctx.agent}-default", "192.168.122.1/24")
    assert has_element?(view, "#networks-#{ctx.agent}-isolated", "isolated")
    assert has_element?(view, "#networks-#{ctx.agent}-isolated", "inactive")

    assert has_element?(view, "#pools-#{ctx.agent}-images", "/var/lib/libvirt/images")
    assert has_element?(view, "#pools-#{ctx.agent}-images", "40.0 GiB of 100.0 GiB")
    assert has_element?(view, "#pools-#{ctx.agent}-images", "7")
    assert has_element?(view, "#pools-#{ctx.agent}-cold", "inactive")
    refute has_element?(view, "#pools-#{ctx.agent}-cold-used")
    refute has_element?(view, "#resources-empty")
  end

  test "a host that has not reported says so", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host)
    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    assert has_element?(view, "#resources-empty")
  end

  test "system and session connections are listed apart, system first", %{conn: conn} = ctx do
    session = ctx.agent <> "-session"
    register(ctx.agent, ctx.host)
    register(session, ctx.host, :session)
    resources(ctx.agent, [net("sys-net")], [])
    resources(session, [net("user-net")], [])

    {:ok, view, html} = live(conn, ~p"/hosts/#{ctx.host}")
    assert has_element?(view, "#networks-#{ctx.agent}-sys-net")
    assert has_element?(view, "#networks-#{session}-user-net")

    assert :binary.match(html, "sys-net") < :binary.match(html, "user-net")
    HostResources.delete(session)
  end

  test "the VM page lists the disks and network interfaces from its XML", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host)

    xml = """
    <domain><devices>
      <disk type='file' device='disk'><driver type='qcow2'/><source file='/img/a.qcow2'/><target dev='vda' bus='virtio'/></disk>
      <disk type='file' device='cdrom'><source file='/isos/x.iso'/><target dev='sda' bus='sata'/><readonly/></disk>
      <interface type='network'><mac address='52:54:00:aa:bb:cc'/><source network='default'/><model type='virtio'/></interface>
    </devices></domain>
    """

    Ingress.handle(%Event{
      kind: :vm,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: ctx.uuid,
        name: "vm-one",
        state: :shutoff,
        vcpus: 1,
        memory_bytes: 1024,
        xml: xml
      }
    })

    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=hardware")
    assert has_element?(view, "#vm-disks-vda", "/img/a.qcow2")
    assert has_element?(view, "#vm-disks-vda", "qcow2")
    assert has_element?(view, "#vm-disks-sda", "read-only")
    assert has_element?(view, "#vm-interfaces-0", "default")
    assert has_element?(view, "#vm-interfaces-0", "52:54:00:aa:bb:cc")
  end

  test "the VM page shows the IP addresses found for its NIC, with their source",
       %{conn: conn} = ctx do
    Ingress.handle(%Event{
      kind: :vm,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: ctx.uuid,
        name: "vm-one",
        state: :running,
        vcpus: 1,
        memory_bytes: 1024,
        xml:
          "<domain type='kvm'><name>vm-one</name><devices><interface type='network'><mac address='52:54:00:aa:bb:cc'/><source network='default'/></interface></devices></domain>"
      }
    })

    Ingress.handle(%Event{
      kind: :vm_addresses,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        vms: [
          %{
            vm_uuid: ctx.uuid,
            interfaces: [
              %{
                name: "eth0",
                mac: "52:54:00:AA:BB:CC",
                addresses: [
                  %{ip: "192.168.122.45", prefix: 24, family: "ipv4", source: "lease"},
                  %{ip: "192.168.122.46", prefix: 0, family: "ipv4", source: "arp"}
                ]
              }
            ]
          }
        ]
      }
    })

    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=hardware")
    assert has_element?(view, "#vm-interfaces-0-ips", "192.168.122.45/24")
    assert has_element?(view, "#vm-interfaces-0-ips", "DHCP lease")
    assert has_element?(view, "#vm-interfaces-0-ips", "192.168.122.46")
    assert has_element?(view, "#vm-interfaces-0-ips", "ARP")
  end

  test "a VM whose XML cannot be read says so", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host)

    Ingress.handle(%Event{
      kind: :vm,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: ctx.uuid,
        name: "vm-bad",
        state: :shutoff,
        vcpus: 1,
        memory_bytes: 1024,
        xml: "<domain><devices>"
      }
    })

    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=hardware")
    assert has_element?(view, "#devices-error")
  end
end
