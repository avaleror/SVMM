defmodule Svmm.HostClaimsTest do
  use ExUnit.Case, async: true

  alias Svmm.HostClaims

  @gib 1_073_741_824

  # A pinned SAP-like VM: vCPUs on 4-7 (5 excluded, as virsh may write), emulator on 0-1, an I/O
  # thread on 2, 4 GiB in 2 MiB pages, a GPU and its audio function.
  @sap_xml """
  <domain type="kvm">
    <name>hana</name>
    <memory unit="GiB">4</memory>
    <memoryBacking><hugepages><page size="2" unit="M"/></hugepages></memoryBacking>
    <cputune>
      <vcpupin vcpu="0" cpuset="4-7,^5"/>
      <emulatorpin cpuset="0-1"/>
      <iothreadpin iothread="1" cpuset="2"/>
    </cputune>
    <devices>
      <hostdev mode="subsystem" type="pci" managed="yes">
        <source><address domain="0x0000" bus="0x01" slot="0x00" function="0x0"/></source>
      </hostdev>
      <hostdev mode="subsystem" type="pci" managed="yes">
        <source><address domain="0x0000" bus="0x01" slot="0x00" function="0x1"/></source>
      </hostdev>
    </devices>
  </domain>
  """

  defp host(hugepages_2m_total) do
    %{
      uuid: "h",
      connections: [
        %{resources: %{topology: %{hugepages: [%{size_kib: 2048, total: hugepages_2m_total}]}}}
      ]
    }
  end

  describe "from_xml/1" do
    test "reads pinned CPUs, huge pages and PCI devices" do
      c = HostClaims.from_xml(@sap_xml)

      assert HostClaims.summary(c) == %{
               vcpu_cpus: "4,6-7",
               other_cpus: "0-2",
               hugepages: [%{size_kib: 2048, bytes: 4 * @gib}],
               devices: ["0000:01:00.0", "0000:01:00.1"]
             }
    end

    test "a VM that pins nothing holds nothing, and no XML holds nothing" do
      assert HostClaims.empty?(HostClaims.from_xml("<domain><name>x</name></domain>"))
      assert HostClaims.empty?(HostClaims.from_xml(nil))
      assert HostClaims.empty?(HostClaims.from_xml(""))
    end

    test "what cannot be read is unknown, not nothing" do
      unreadable = [
        "<domain><nope",
        ~s(<!DOCTYPE x><domain/>),
        "<domain>" <> String.duplicate("<a>", 200) <> String.duplicate("</a>", 200) <> "</domain>",
        # a cpuset, a page size and an address that do not read
        "<domain><cputune><vcpupin vcpu='0' cpuset='x-y'/></cputune></domain>",
        "<domain><cputune><emulatorpin cpuset='0-99999'/></cputune></domain>",
        "<domain><memory unit='KiB'>1048576</memory><memoryBacking><hugepages><page size='big'/></hugepages></memoryBacking></domain>",
        "<domain><devices><hostdev type='pci'><source><address bus='0x01'/></source></hostdev></devices></domain>",
        "<domain><devices><hostdev type='pci'/></devices></domain>"
      ]

      for xml <- unreadable do
        claim = HostClaims.from_xml(xml)
        assert claim.unreadable?, xml
        refute HostClaims.empty?(claim), xml
      end
    end

    test "an unreadable VM stops a host from giving CPUs, pages and devices, and nothing else" do
      held = [%{name: "VM broken", claim: HostClaims.from_xml("<domain><nope")}]

      assert [{:unreadable, text}] =
               HostClaims.conflicts(
                 host(0),
                 held,
                 HostClaims.from_request(%{emulator_cpus: "3"}, @gib)
               )

      assert text =~ "VM broken"

      assert [{:unreadable, _}] =
               HostClaims.conflicts(
                 host(0),
                 held,
                 HostClaims.from_request(nil, @gib, ["0000:01:00.0"])
               )

      # A VM that wants none of them is not held back by it.
      assert HostClaims.conflicts(host(0), held, HostClaims.empty()) == []

      # A claim that cannot be read is not granted either.
      assert [{:unreadable, _}] =
               HostClaims.conflicts(host(0), [], HostClaims.from_xml("<domain><nope"))

      assert HostClaims.union(held).unreadable?
    end

    test "a cpuset with exclusions is read, and a very long one is read quickly" do
      xml = "<domain><cputune><vcpupin vcpu='0' cpuset='0-7,^3'/></cputune></domain>"
      assert HostClaims.summary(HostClaims.from_xml(xml)).vcpu_cpus == "0-2,4-7"

      wide = Enum.map_join(1..500, ",", fn _ -> "0-8000" end)
      xml = "<domain><cputune><vcpupin vcpu='0' cpuset='#{wide}'/></cputune></domain>"
      {micros, claim} = :timer.tc(fn -> HostClaims.from_xml(xml) end)
      refute claim.unreadable?
      assert MapSet.size(claim.vcpu_cpus) == 8001
      assert micros < 500_000

      # Over the length a cpuset may have: refused, and as quickly.
      long = String.duplicate("0-8000,", 100_000)
      xml = "<domain><cputune><vcpupin vcpu='0' cpuset='#{long}'/></cputune></domain>"
      {micros, claim} = :timer.tc(fn -> HostClaims.from_xml(xml) end)
      assert claim.unreadable?
      assert micros < 500_000
    end

    test "huge pages without a unit are KiB, and memory in bytes is converted" do
      xml = """
      <domain><memory unit="b">2147483648</memory>
      <memoryBacking><hugepages><page size="1048576"/></hugepages></memoryBacking></domain>
      """

      assert HostClaims.from_xml(xml).hugepages == %{1_048_576 => 2 * @gib}
    end
  end

  test "from_request/3 takes the tuning, the memory and the devices" do
    tuning = %{
      vcpu_pins: [%{vcpu: 0, host_cpus: "8"}, %{vcpu: 1, host_cpus: "9"}],
      emulator_cpus: "0",
      iothread_pins: [],
      hugepage_kib: 2048
    }

    c = HostClaims.from_request(tuning, @gib, ["0000:41:00.0"])
    assert HostClaims.summary(c).vcpu_cpus == "8-9"
    assert HostClaims.summary(c).other_cpus == "0"
    assert c.hugepages == %{2048 => @gib}
    assert MapSet.to_list(c.devices) == ["0000:41:00.0"]
    assert HostClaims.empty?(HostClaims.from_request(nil, @gib))
  end

  describe "conflicts/3" do
    setup do
      held = [%{name: "VM hana", claim: HostClaims.from_xml(@sap_xml)}]
      {:ok, held: held}
    end

    test "a vCPU on another VM's vCPU or thread CPU is refused", %{held: held} do
      claim = HostClaims.from_request(%{vcpu_pins: [%{vcpu: 0, host_cpus: "6-8"}]}, @gib)

      assert [{:cpus, "Host CPUs 6-7 are pinned to VM hana."}] =
               HostClaims.conflicts(host(0), held, claim)

      claim = HostClaims.from_request(%{vcpu_pins: [%{vcpu: 0, host_cpus: "1"}]}, @gib)

      assert [{:cpus, "Host CPU 1 is pinned to VM hana."}] =
               HostClaims.conflicts(host(0), held, claim)
    end

    test "emulator threads may share CPUs, but not with another VM's vCPUs", %{held: held} do
      shares =
        HostClaims.from_request(
          %{emulator_cpus: "0-1", vcpu_pins: [%{vcpu: 0, host_cpus: "9"}]},
          @gib
        )

      assert HostClaims.conflicts(host(0), held, shares) == []

      on_vcpu = HostClaims.from_request(%{emulator_cpus: "4"}, @gib)
      assert [{:cpus, _}] = HostClaims.conflicts(host(0), held, on_vcpu)

      # CPU 5 was excluded from the other VM's set, so it is free.
      free = HostClaims.from_request(%{vcpu_pins: [%{vcpu: 0, host_cpus: "5"}]}, @gib)
      assert HostClaims.conflicts(host(0), held, free) == []
    end

    test "huge pages of all the VMs must fit in what the host reserves", %{held: held} do
      claim = HostClaims.from_request(%{hugepage_kib: 2048}, 2 * @gib)

      # 3072 pages are 6 GiB: 4 GiB for hana and 2 GiB for this one fit exactly.
      assert HostClaims.conflicts(host(3072), held, claim) == []

      assert [{:hugepages, text}] = HostClaims.conflicts(host(2048), held, claim)

      assert text =~
               "4096 MiB of 2 MiB huge pages reserved and 4096 MiB of them are for other VMs (VM hana)"

      assert text =~ "this VM needs 2048 MiB"

      # Unknown reservation: not checked here (Svmm.HugePages decides).
      assert HostClaims.conflicts(%{connections: []}, held, claim) == []
    end

    test "a device goes to one VM", %{held: held} do
      claim = HostClaims.from_request(nil, @gib, ["0000:01:00.1", "0000:41:00.0"])

      assert [{:devices, "Host device 0000:01:00.1 is given to VM hana."}] =
               HostClaims.conflicts(host(0), held, claim)
    end
  end

  test "by_host/3 groups VMs and creates in flight, and leaves one VM out on request" do
    vms = [
      %{host_uuid: "h", agent_id: "a", uuid: "1", name: "hana", xml: @sap_xml},
      %{host_uuid: "h", agent_id: "a", uuid: "2", name: "plain", xml: "<domain/>"},
      %{host_uuid: nil, agent_id: "a", uuid: "3", name: "lost", xml: @sap_xml}
    ]

    pending = [
      %{
        host_uuid: "g",
        name: "a VM being created",
        claim: HostClaims.from_request(nil, 1, ["0000:02:00.0"])
      }
    ]

    assert %{"h" => [%{name: "VM hana"}], "g" => [%{name: "a VM being created"}]} =
             HostClaims.by_host(vms, pending)

    assert HostClaims.by_host(vms, [], except: {"a", "1"}) == %{}
  end

  test "cpu_list/1 writes ranges" do
    assert HostClaims.cpu_list([5, 0, 1, 2, 9, 10]) == "0-2,5,9-10"
    assert HostClaims.cpu_list([]) == ""
  end
end
