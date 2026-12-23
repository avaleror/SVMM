defmodule Svmm.PlacementModeTest do
  use ExUnit.Case, async: true

  alias Svmm.PlacementMode

  test "a VM that names nothing of its host is cluster-managed" do
    xml = """
    <domain type="kvm"><memory unit="GiB">4</memory>
    <memoryBacking><hugepages/><locked/></memoryBacking>
    <cpu mode="host-passthrough"/></domain>
    """

    assert %{mode: :cluster, reasons: []} = PlacementMode.of(xml)
    assert %{mode: :cluster} = PlacementMode.of(nil)
  end

  test "CPU pins, NUMA binding and host devices pin a VM, each said" do
    xml = """
    <domain type="kvm">
      <cputune><vcpupin vcpu="0" cpuset="4"/><emulatorpin cpuset="0"/></cputune>
      <numatune><memory mode="strict" nodeset="1"/></numatune>
      <devices><hostdev mode="subsystem" type="pci" managed="yes">
        <source><address domain="0x0000" bus="0x41" slot="0x00" function="0x0"/></source>
      </hostdev></devices>
    </domain>
    """

    assert %{mode: :pinned, reasons: [:cpu_pinning, :numa_binding, :host_devices], held: held} =
             PlacementMode.of(xml)

    assert PlacementMode.describe(:cpu_pinning, held) == "pinned to host CPUs 4, 0"
    assert PlacementMode.describe(:host_devices, held) == "host PCI device 0000:41:00.0"
    assert PlacementMode.describe(:numa_binding, held) == "memory bound to host NUMA nodes"
  end

  test "guest NUMA cells bound with memnode pin; unbound cells do not" do
    bound =
      ~s(<domain><numatune><memnode cellid="0" mode="strict" nodeset="0"/></numatune></domain>)

    assert %{reasons: [:numa_binding]} = PlacementMode.of(bound)

    unbound = ~s(<domain><cpu><numa><cell id="0" cpus="0-1" memory="1"/></numa></cpu></domain>)
    assert %{mode: :cluster} = PlacementMode.of(unbound)
  end
end
