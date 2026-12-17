defmodule Svmm.VmSettingsTest do
  use ExUnit.Case, async: true

  alias Svmm.VmSettings

  @xml """
  <domain type='kvm'>
    <name>big</name>
    <memory unit='GiB'>8</memory>
    <maxMemory unit='GiB' slots='4'>16</maxMemory>
    <currentMemory unit='MiB'>4096</currentMemory>
    <memoryBacking>
      <hugepages><page size='2' unit='MiB' nodeset='0'/></hugepages>
      <source type='memfd'/><access mode='shared'/>
    </memoryBacking>
    <vcpu current='4'>8</vcpu>
    <iothreads>2</iothreads>
    <cputune>
      <vcpupin vcpu='0' cpuset='2'/><vcpupin vcpu='1' cpuset='3'/>
      <emulatorpin cpuset='0-1'/><iothreadpin iothread='1' cpuset='4'/>
      <shares>2048</shares>
    </cputune>
    <numatune><memory mode='strict' nodeset='0'/><memnode cellid='0' mode='strict' nodeset='0'/></numatune>
    <os firmware='efi'>
      <type arch='x86_64' machine='pc-q35-9.0'>hvm</type>
      <firmware><feature enabled='yes' name='secure-boot'/></firmware>
      <loader readonly='yes' secure='yes' type='pflash'>/usr/share/OVMF/OVMF_CODE.fd</loader>
      <nvram>/var/lib/libvirt/qemu/nvram/big_VARS.fd</nvram>
      <bootmenu enable='yes'/>
    </os>
    <features><acpi/><apic/><smm state='on'/></features>
    <cpu mode='host-passthrough' check='none' migratable='on'>
      <topology sockets='1' cores='4' threads='2'/>
      <feature policy='disable' name='hypervisor'/>
    </cpu>
    <clock offset='utc'><timer name='rtc' tickpolicy='catchup'/><timer name='hpet' present='no'/></clock>
    <on_poweroff>destroy</on_poweroff><on_reboot>restart</on_reboot><on_crash>destroy</on_crash>
    <devices>
      <disk type='file' device='disk'><target dev='vda' bus='virtio'/><boot order='2'/></disk>
      <disk type='file' device='cdrom'><target dev='sda' bus='sata'/><boot order='1'/></disk>
      <interface type='network'><mac address='52:54:00:00:00:01'/><boot order='3'/></interface>
      <tpm model='tpm-crb'><backend type='emulator' version='2.0'/></tpm>
      <watchdog model='i6300esb' action='reset'/>
      <vsock model='virtio'><cid auto='yes' address='5'/></vsock>
      <memballoon model='virtio'/>
    </devices>
  </domain>
  """

  test "parses memory, CPU, firmware, boot, devices and tuning" do
    assert {:ok, s} = VmSettings.parse(@xml)

    assert %{arch: "x86_64", machine: "pc-q35-9.0"} = s
    assert %{max_kib: 16_777_216, current_kib: 4_194_304} = s.memory
    assert [%{size_kib: 2048, nodeset: "0"}] = s.memory.hugepages
    assert %{backing_source: "memfd", access: "shared"} = s.memory
    assert %{count: 4, max: 8, sockets: 1, cores: 4, threads: 2} = s.vcpus
    assert %{mode: "host-passthrough", migratable: "on"} = s.cpu
    assert [%{policy: "disable", name: "hypervisor"}] = s.cpu.features
    assert %{type: "uefi", secure_boot: true, nvram: "/var/lib" <> _} = s.firmware
    assert %{order: ["cdrom:sda", "disk:vda", "interface:52:54:00:00:00:01"], menu: true} = s.boot
    assert %{model: "tpm-crb", version: "2.0", backend: "emulator"} = s.tpm
    assert %{model: "i6300esb", action: "reset"} = s.watchdog
    assert %{cid: "5"} = s.vsock
    assert %{model: "virtio"} = s.memballoon
    assert s.iothreads == 2
    assert [%{vcpu: "0", cpuset: "2"}, %{vcpu: "1"}] = s.cputune.vcpupin
    assert %{emulatorpin: "0-1", shares: "2048"} = s.cputune
    assert %{mode: "strict", nodeset: "0", memnodes: [%{cellid: "0"}]} = s.numatune

    assert %{offset: "utc", timers: [%{name: "rtc", tickpolicy: "catchup"}, %{name: "hpet"}]} =
             s.clock

    assert s.features == ["acpi", "apic", "smm"]
    assert %{on_poweroff: "destroy", on_reboot: "restart", on_crash: "destroy"} = s.events
  end

  test "rows are readable text, and empty settings give empty text" do
    {:ok, s} = VmSettings.parse(@xml)
    rows = Map.new(VmSettings.rows(s), fn {k, _label, v} -> {k, v} end)

    assert rows.memory_max == "16 GiB"
    assert rows.memory_current == "4 GiB"
    assert rows.vcpus == "4 of 8"
    assert rows.topology == "1 socket(s), 4 core(s), 2 thread(s)"
    assert rows.firmware == "uefi, secure boot"
    assert rows.tpm == "tpm-crb v2.0 emulator"
    assert rows.hugepages == "2 MiB on node 0"

    {:ok, empty} = VmSettings.parse("<domain/>")
    assert %{firmware: %{type: "bios"}, tpm: nil, cputune: nil, numatune: nil} = empty

    assert Enum.all?(VmSettings.rows(empty), fn {k, _, v} ->
             v == "" or k in [:firmware, :boot_menu]
           end)
  end

  test "a plain domain: bios, configured memory, legacy boot devices" do
    {:ok, s} =
      VmSettings.parse("""
      <domain><memory unit='KiB'>1048576</memory><vcpu>2</vcpu>
        <os><type arch='aarch64' machine='virt'>hvm</type><boot dev='hd'/><boot dev='cdrom'/></os></domain>
      """)

    assert %{max_kib: 1_048_576, current_kib: 1_048_576} = s.memory
    assert %{count: 2, max: 2} = s.vcpus
    assert s.boot.order == ["hd", "cdrom"]
    assert s.firmware.type == "bios"
  end

  test "documents with a DTD or entities, and broken XML, are refused" do
    assert {:error, :invalid_xml} = VmSettings.parse("<!DOCTYPE x [<!ENTITY a 'b'>]><domain/>")
    assert {:error, :invalid_xml} = VmSettings.parse("<domain><oops>")
    assert {:error, :invalid_xml} = VmSettings.parse(nil)
  end

  describe "pending/2" do
    test "lists what the saved definition changes" do
      saved = String.replace(@xml, "<vcpu current='4'>8</vcpu>", "<vcpu>16</vcpu>")
      saved = String.replace(saved, "<memballoon model='virtio'/>", "")

      diffs = VmSettings.pending(@xml, saved)
      assert Enum.map(diffs, & &1.key) == [:vcpus, :memballoon]
      assert %{live: "4 of 8", saved: "16"} = Enum.find(diffs, &(&1.key == :vcpus))
    end

    test "nothing waits without a saved definition or when both agree or one is broken" do
      assert VmSettings.pending(@xml, "") == []
      assert VmSettings.pending(@xml, nil) == []
      assert VmSettings.pending(@xml, @xml) == []
      assert VmSettings.pending(@xml, "<domain") == []
    end
  end

  describe "tuning/1" do
    test "reads the tuning of a definition" do
      xml = """
      <domain type='kvm'><name>t</name>
        <memory unit='GiB'>2</memory><vcpu>2</vcpu><iothreads>2</iothreads>
        <cputune><vcpupin vcpu='1' cpuset='5-6'/><vcpupin vcpu='0' cpuset='4'/>
          <emulatorpin cpuset='0-1'/><iothreadpin iothread='1' cpuset='2'/></cputune>
        <memoryBacking><hugepages><page size='1' unit='GiB'/></hugepages><locked/></memoryBacking>
        <numatune><memory mode='strict' nodeset='1'/><memnode cellid='1' mode='strict' nodeset='1'/></numatune>
        <cpu><topology sockets='2' cores='1' threads='1'/><cache mode='passthrough'/>
          <numa><cell id='0' cpus='0' memory='1' unit='GiB'/><cell id='1' cpus='1' memory='1048576' unit='KiB'/></numa></cpu>
        <devices><memballoon model='none'/>
          <channel type='unix'><target type='virtio' name='org.github.vhostmd.1'/></channel></devices>
      </domain>
      """

      assert {:ok, t} = VmSettings.tuning(xml)

      assert t == %{
               sockets: 2,
               cores: 1,
               threads: 1,
               vcpu_pins: [%{vcpu: 0, host_cpus: "4"}, %{vcpu: 1, host_cpus: "5-6"}],
               emulator_cpus: "0-1",
               iothreads: 2,
               iothread_pins: [%{iothread: 1, host_cpus: "2"}],
               numa_cells: [
                 %{id: 0, vcpus: "0", memory_bytes: 1_073_741_824, host_node: nil},
                 %{id: 1, vcpus: "1", memory_bytes: 1_073_741_824, host_node: 1}
               ],
               hugepage_kib: 1_048_576,
               locked_memory: true,
               no_balloon: true,
               cpu_cache_passthrough: true,
               vhostmd: true
             }

      assert Svmm.Agents.VmTuning.shape?(t)
    end

    test "a definition without tuning is the empty tuning" do
      assert {:ok, t} = VmSettings.tuning("<domain><name>x</name><devices/></domain>")
      assert t == Svmm.Agents.VmTuning.empty()
    end

    test "bad documents" do
      assert VmSettings.tuning("<domain") == {:error, :invalid_xml}
      assert VmSettings.tuning("<!DOCTYPE x><domain/>") == {:error, :invalid_xml}
      assert VmSettings.tuning(nil) == {:error, :invalid_xml}
    end
  end
end
