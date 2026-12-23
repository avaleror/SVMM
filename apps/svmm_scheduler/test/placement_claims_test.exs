defmodule SvmmScheduler.PlacementClaimsTest do
  @moduledoc "What VMs hold exclusively (pinned CPUs, huge pages, PCI devices) in placement."
  use ExUnit.Case, async: true

  alias Svmm.HostClaims
  alias SvmmScheduler.Placement

  @gib 1_073_741_824

  @nic %{
    vendor_id: "8086",
    product_id: "1572",
    class: "0x020000",
    assignable: true,
    assignable_reason: ""
  }

  defp host(uuid, opts \\ []) do
    devices =
      Keyword.get(opts, :devices, [
        Map.merge(@nic, %{address: "0000:41:00.0", iommu_group: 21}),
        Map.merge(@nic, %{address: "0000:42:00.0", iommu_group: 22})
      ])

    resources = %{
      devices: devices,
      topology: %{
        numa_cells: [],
        hugepages: [%{size_kib: 2048, total: Keyword.get(opts, :pages, 2048), free: 0}]
      }
    }

    %{
      uuid: uuid,
      memory_bytes: 64 * @gib,
      cluster_id: "c",
      capabilities: %{guest_architectures: ["x86_64"], hardware_virtualization: true},
      connections: [
        %{
          agent_id: "a-" <> uuid,
          alive?: true,
          libvirt_status: :ok,
          connection_type: :system,
          agent_version: Keyword.get(opts, :agent_version, "0.6.0"),
          resources: resources
        }
      ]
    }
  end

  # A VM on host `uuid` with vCPUs pinned to `cpus`, `gib` of 2 MiB pages and the given devices.
  defp vm(host_uuid, name, cpus, gib, devices \\ []) do
    hostdevs =
      for d <- devices do
        [dom, bus, rest] = String.split(d, ":")
        [slot, fun] = String.split(rest, ".")

        ~s(<hostdev mode="subsystem" type="pci" managed="yes"><source><address domain="0x#{dom}" ) <>
          ~s(bus="0x#{bus}" slot="0x#{slot}" function="0x#{fun}"/></source></hostdev>)
      end

    xml = """
    <domain><name>#{name}</name><memory unit="GiB">#{gib}</memory>
    <memoryBacking><hugepages><page size="2048" unit="KiB"/></hugepages></memoryBacking>
    <cputune><vcpupin vcpu="0" cpuset="#{cpus}"/></cputune>
    <devices>#{Enum.join(hostdevs)}</devices></domain>
    """

    %{
      host_uuid: host_uuid,
      agent_id: "a-" <> host_uuid,
      uuid: name,
      name: name,
      memory_bytes: gib * @gib,
      xml: xml
    }
  end

  defp pinned(cpus), do: %{vcpu_pins: [%{vcpu: 0, host_cpus: cpus}], hugepage_kib: 2048}

  test "a host whose CPUs another VM pins is left out, with the reason" do
    hosts = [host("h1"), host("h2")]
    vms = [vm("h1", "hana", "4-7", 1)]

    assert {:ok, %{host_uuid: "h2"}} =
             Placement.choose_host(@gib, hosts, vms, tuning: pinned("6"), hugepage_kib: 2048)

    [v1, v2] = Placement.evaluate(@gib, hosts, vms, tuning: pinned("6"))
    assert v1.result == {:rejected, :resources_taken}
    assert v1.detail == "Host CPU 6 is pinned to VM hana."
    assert v2.result == :ok

    assert {:error, {:resources_taken, "Host CPU 6 is pinned to VM hana."}} =
             Placement.choose_host(@gib, [host("h1")], vms, tuning: pinned("6"))
  end

  test "huge pages of the other VMs are counted" do
    # 2048 pages are 4 GiB; hana has 3 of them.
    vms = [vm("h1", "hana", "4", 3)]
    opts = [tuning: pinned("8"), hugepage_kib: 2048]

    assert {:ok, _} = Placement.choose_host(@gib, [host("h1")], vms, opts)

    assert {:error, {:resources_taken, text}} =
             Placement.choose_host(2 * @gib, [host("h1")], vms, opts)

    assert text ==
             "The host has 4096 MiB of 2 MiB huge pages reserved and 3072 MiB of them are for " <>
               "other VMs (VM hana); this VM needs 2048 MiB."
  end

  test "a named host is refused when what the VM needs is held, though its memory is not checked" do
    vms = [vm("h1", "hana", "4-7", 1, ["0000:41:00.0"])]

    assert {:error, {:resources_taken, "Host CPU 5 is pinned to VM hana."}} =
             Placement.choose_host(@gib, [host("h1")], vms, host_uuid: "h1", tuning: pinned("5"))

    assert {:error, {:devices_unavailable, "Host device 0000:41:00.0 is given to another VM."}} =
             Placement.choose_host(@gib, [host("h1")], vms,
               host_uuid: "h1",
               host_devices: ["0000:41:00.0"]
             )

    assert {:ok, %{host_devices: ["0000:42:00.0"], claim: claim}} =
             Placement.choose_host(500 * @gib, [host("h1")], vms,
               host_uuid: "h1",
               host_devices: ["0000:42:00.0"]
             )

    assert MapSet.to_list(claim.devices) == ["0000:42:00.0"]
  end

  test "devices by kind go to a host that has them free, mapped to its addresses" do
    vms = [vm("h1", "a", "1", 1, ["0000:41:00.0"]), vm("h1", "b", "2", 1, ["0000:42:00.0"])]
    req = [%{vendor_id: "8086", product_id: "1572", count: 2}]

    assert {:ok, %{host_uuid: "h2", host_devices: ["0000:41:00.0", "0000:42:00.0"]}} =
             Placement.choose_host(@gib, [host("h1"), host("h2")], vms, device_requests: req)

    assert {:error, {:devices_unavailable, text}} =
             Placement.choose_host(@gib, [host("h1")], vms, device_requests: req)

    assert text =~ "0 free assignable 8086:1572 devices; the VM needs 2"
  end

  test "an agent that does not know host devices is not given any" do
    old = host("h1", agent_version: "0.5.1")

    assert {:error, {:devices_unavailable, text}} =
             Placement.choose_host(@gib, [old], [], host_devices: ["0000:41:00.0"])

    assert text =~ "(0.5.1) cannot give PCI devices"
    # A VM without devices still goes there.
    assert {:ok, %{host_uuid: "h1", host_devices: []}} = Placement.choose_host(@gib, [old], [])
  end

  test "creates in flight hold what they will hold" do
    pending = [
      %{
        host_uuid: "h1",
        name: "a VM being created",
        claim: HostClaims.from_request(pinned("3"), @gib)
      }
    ]

    assert {:error, {:resources_taken, "Host CPU 3 is pinned to a VM being created."}} =
             Placement.choose_host(@gib, [host("h1")], [],
               tuning: pinned("3"),
               pending_claims: pending
             )
  end

  test "a raw XML is placed with what its definition holds" do
    vms = [vm("h1", "hana", "4", 1)]
    claim = HostClaims.from_xml(vm("h1", "copy", "4", 1).xml)

    assert {:ok, %{host_uuid: "h2", claim: ^claim}} =
             Placement.choose_host(0, [host("h1"), host("h2")], vms, claim: claim)
  end

  test "VMs that hold nothing are not parsed and change nothing" do
    vms = [
      %{host_uuid: "h1", agent_id: "a-h1", uuid: "x", name: "x", memory_bytes: @gib, xml: "<bad"}
    ]

    assert {:ok, %{host_uuid: "h1", host_devices: []}} =
             Placement.choose_host(@gib, [host("h1")], vms)
  end
end
