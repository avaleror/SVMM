defmodule Svmm.Grpc.CommandEncoderTest do
  use ExUnit.Case, async: true

  alias Svmm.Agents.Command
  alias Svmm.Grpc.CommandEncoder
  alias SvmmProto.Events

  defp encode(action, params),
    do: CommandEncoder.to_cloud_event(%Command{id: "c1", action: action, params: params})

  test "ping" do
    assert {:ok, ev} = encode(:ping, %{echo: "hi"})
    assert ev.id == "c1"
    assert ev.source == "svmm-server"
    assert {:ok, %{echo: "hi"}} = Events.parse_ping(ev)
  end

  test "list_volumes, delete_volume and change_media" do
    assert {:ok, ev} = encode(:list_volumes, %{pool: "p"})
    assert {:ok, %{pool: "p"}} = Events.parse_list_volumes(ev)

    assert {:ok, ev} = encode(:delete_volume, %{pool: "p", name: "a"})
    assert {:ok, %{pool: "p", name: "a"}} = Events.parse_delete_volume(ev)

    assert {:ok, ev} = encode(:change_media, %{vm_uuid: "u", target: "sda", path: ""})
    assert {:ok, %{vm_uuid: "u", target: "sda", path: ""}} = Events.parse_change_media(ev)
  end

  test "change_vm_settings carries only what is set" do
    assert {:ok, ev} =
             encode(:change_vm_settings, %{
               vm_uuid: "u",
               name: "n",
               firmware: :uefi,
               boot_order: ["cdrom", "hd"]
             })

    assert {:ok, cmd} = Events.parse_change_vm_settings(ev)
    assert cmd.vm_uuid == "u" and cmd.name == "n" and cmd.firmware == :FIRMWARE_UEFI
    assert cmd.boot_order.devices == ["cdrom", "hd"]
    assert cmd.memory_bytes == nil and cmd.vcpus == nil and cmd.secure_boot == nil

    assert {:ok, ev} =
             encode(:change_vm_settings, %{
               vm_uuid: "u",
               memory_bytes: 1_073_741_824,
               secure_boot: false
             })

    assert {:ok, cmd} = Events.parse_change_vm_settings(ev)
    assert cmd.memory_bytes == 1_073_741_824 and cmd.secure_boot == false
    assert cmd.name == nil and cmd.boot_order == nil and cmd.firmware == nil
  end

  test "change_vm_settings sends the boot order of single devices" do
    assert {:ok, ev} =
             encode(:change_vm_settings, %{
               vm_uuid: "u",
               device_boot_order: ["cdrom:sda", "interface:52:54:00:aa:bb:cc", "disk:vda"]
             })

    assert {:ok, cmd} = Events.parse_change_vm_settings(ev)

    assert Enum.map(cmd.device_boot_order.devices, &{&1.kind, &1.id}) == [
             {:KIND_DISK, "sda"},
             {:KIND_INTERFACE, "52:54:00:aa:bb:cc"},
             {:KIND_DISK, "vda"}
           ]

    assert cmd.boot_order == nil
  end

  test "change_vm_settings sends the tuning, empty to remove it" do
    alias Svmm.Agents.VmTuning

    tuning = %{
      VmTuning.empty()
      | vcpu_pins: [%{vcpu: 0, host_cpus: "4"}],
        numa_cells: [%{id: 0, vcpus: "0", memory_bytes: 1_073_741_824, host_node: 1}],
        hugepage_kib: 1_048_576,
        locked_memory: true
    }

    assert {:ok, ev} = encode(:change_vm_settings, %{vm_uuid: "u", tuning: tuning})
    assert {:ok, cmd} = Events.parse_change_vm_settings(ev)
    assert [%{vcpu: 0, host_cpus: "4"}] = cmd.tuning.vcpu_pins
    assert [%{id: 0, host_node: 1, memory_bytes: 1_073_741_824}] = cmd.tuning.numa_cells
    assert cmd.tuning.hugepage_kib == 1_048_576 and cmd.tuning.locked_memory

    # An empty tuning is a message that is there; no tuning key leaves it unset.
    assert {:ok, ev} = encode(:change_vm_settings, %{vm_uuid: "u", tuning: VmTuning.empty()})
    assert {:ok, %{tuning: %{hugepage_kib: 0}}} = Events.parse_change_vm_settings(ev)
    assert {:ok, ev} = encode(:change_vm_settings, %{vm_uuid: "u", vcpus: 2})
    assert {:ok, %{tuning: nil}} = Events.parse_change_vm_settings(ev)
  end

  test "delete_vm" do
    assert {:ok, ev} = encode(:delete_vm, %{vm_uuid: "u", remove_storage: true})
    assert {:ok, %{vm_uuid: "u", remove_storage: true}} = Events.parse_delete_vm(ev)

    assert {:ok, ev} = encode(:delete_vm, %{vm_uuid: "u"})
    assert {:ok, %{remove_storage: false, remove_paths: []}} = Events.parse_delete_vm(ev)

    assert {:ok, ev} = encode(:delete_vm, %{vm_uuid: "u", remove_snapshot_files: true})
    assert {:ok, %{remove_snapshot_files: true}} = Events.parse_delete_vm(ev)

    assert {:ok, ev} = encode(:delete_vm, %{vm_uuid: "u", remove_paths: ["/i/a"]})
    assert {:ok, %{remove_paths: ["/i/a"]}} = Events.parse_delete_vm(ev)
  end

  test "clone_vm" do
    assert {:ok, ev} =
             encode(:clone_vm, %{vm_uuid: "u", name: "copy", uuid: "n", pool: "fast"})

    assert {:ok, %{source_uuid: "u", name: "copy", uuid: "n", pool: "fast"}} =
             Events.parse_clone_vm(ev)

    assert {:ok, ev} = encode(:clone_vm, %{vm_uuid: "u", name: "copy"})
    assert {:ok, %{uuid: "", pool: ""}} = Events.parse_clone_vm(ev)
  end

  test "start_vm and stop_vm" do
    assert {:ok, ev} = encode(:start_vm, %{vm_uuid: "u"})
    assert {:ok, %{vm_uuid: "u"}} = Events.parse_start_vm(ev)

    assert {:ok, ev} = encode(:stop_vm, %{vm_uuid: "u", force: true})
    assert {:ok, %{vm_uuid: "u", force: true}} = Events.parse_stop_vm(ev)

    assert {:ok, ev} = encode(:stop_vm, %{vm_uuid: "u"})
    assert {:ok, %{force: false}} = Events.parse_stop_vm(ev)
  end

  test "reboot_vm, pause_vm and resume_vm" do
    assert {:ok, ev} = encode(:reboot_vm, %{vm_uuid: "u"})
    assert {:ok, %{vm_uuid: "u"}} = Events.parse_reboot_vm(ev)

    assert {:ok, ev} = encode(:pause_vm, %{vm_uuid: "u"})
    assert {:ok, %{vm_uuid: "u"}} = Events.parse_pause_vm(ev)

    assert {:ok, ev} = encode(:resume_vm, %{vm_uuid: "u"})
    assert {:ok, %{vm_uuid: "u"}} = Events.parse_resume_vm(ev)
  end

  test "open_console carries the VM and the session key" do
    assert {:ok, ev} = encode(:open_console, %{vm_uuid: "u", session_key: "secret"})

    assert {:ok, %{vm_uuid: "u", session_key: "secret", kind: :KIND_VNC}} =
             Events.parse_open_console(ev)
  end

  test "open_console asks for the serial console when told to" do
    assert {:ok, ev} = encode(:open_console, %{vm_uuid: "u", session_key: "s", kind: :serial})
    assert {:ok, %{kind: :KIND_SERIAL, vm_uuid: "u"}} = Events.parse_open_console(ev)
  end

  test "full_refresh" do
    assert {:ok, ev} = encode(:full_refresh, %{})
    assert {:ok, _} = Events.parse_full_refresh(ev)
  end

  test "unsupported actions and malformed params" do
    assert {:error, :unsupported_action} = encode(:reboot, %{})
    assert {:error, :unsupported_action} = encode(:start_vm, %{})
  end

  test "define_vm and create_vm" do
    assert {:ok, ev} = encode(:define_vm, %{xml: "<domain/>", start: true})
    assert {:ok, %{xml: "<domain/>", start: true}} = Events.parse_define_vm(ev)

    {:ok, spec} =
      Svmm.Agents.VmSpec.normalize(%{
        name: "web",
        memory_bytes: 1_073_741_824,
        vcpus: 2,
        firmware: :uefi,
        source_kind: :iso,
        source_path: "/a.iso",
        network: "br0"
      })

    assert {:ok, ev} = encode(:create_vm, %{spec: spec, start: false})
    assert {:ok, %{start: false, spec: wire}} = Events.parse_create_vm(ev)
    assert wire.name == "web" and wire.vcpus == 2 and wire.network == "br0"
    assert wire.firmware == :FIRMWARE_UEFI

    assert wire.disk.kind == :KIND_NEW_QCOW2 and
             wire.disk.size_bytes == Svmm.Agents.VmSpec.default_disk_size()

    assert wire.source.kind == :KIND_ISO and wire.source.path == "/a.iso"
    assert wire.vnc and wire.serial
  end

  test "create_vm carries the host devices the scheduler chose" do
    {:ok, spec} =
      Svmm.Agents.VmSpec.normalize(%{name: "gpu", memory_bytes: 1_073_741_824, vcpus: 2})

    assert {:ok, ev} = encode(:create_vm, %{spec: spec, start: false})
    assert {:ok, %{spec: %{host_devices: []}}} = Events.parse_create_vm(ev)

    spec = %{spec | host_devices: ["0000:01:00.0", "0000:01:00.1"]}
    assert {:ok, ev} = encode(:create_vm, %{spec: spec, start: false})
    assert {:ok, %{spec: wire}} = Events.parse_create_vm(ev)
    assert Enum.map(wire.host_devices, & &1.address) == ["0000:01:00.0", "0000:01:00.1"]
  end

  test "create_vm carries the tuning" do
    {:ok, spec} =
      Svmm.Agents.VmSpec.normalize(%{
        name: "sap",
        memory_bytes: 2 * 1_073_741_824,
        vcpus: 4,
        tuning: %{
          sockets: 1,
          cores: 2,
          threads: 2,
          vcpu_pins: [%{vcpu: 0, host_cpus: "4"}],
          emulator_cpus: "0-1",
          iothreads: 1,
          iothread_pins: [%{iothread: 1, host_cpus: "2"}],
          numa_cells: [%{id: 0, vcpus: "0-3", memory_mib: 2048, host_node: 1}],
          hugepage_kib: 2048,
          locked_memory: false,
          vhostmd: true
        }
      })

    assert {:ok, ev} = encode(:create_vm, %{spec: spec, start: false})
    assert {:ok, %{spec: %{tuning: t}}} = Events.parse_create_vm(ev)
    assert {t.sockets, t.cores, t.threads} == {1, 2, 2}
    assert [%{vcpu: 0, host_cpus: "4"}] = t.vcpu_pins
    assert t.emulator_cpus == "0-1" and t.iothreads == 1
    assert [%{iothread: 1, host_cpus: "2"}] = t.iothread_pins
    assert [%{id: 0, vcpus: "0-3", memory_bytes: 2_147_483_648, host_node: 1}] = t.numa_cells
    assert t.hugepage_kib == 2048 and not t.locked_memory and t.vhostmd
    refute t.no_balloon or t.cpu_cache_passthrough

    assert {:ok, %{spec: %{uuid: ""}}} = Events.parse_create_vm(ev)

    {:ok, with_uuid} =
      Svmm.Agents.VmSpec.normalize(%{
        name: "u",
        memory_bytes: 1_073_741_824,
        vcpus: 1,
        uuid: "123E4567-e89b-12d3-a456-426614174000"
      })

    assert {:ok, ev} = encode(:create_vm, %{spec: with_uuid, start: false})

    assert {:ok, %{spec: %{uuid: "123e4567-e89b-12d3-a456-426614174000"}}} =
             Events.parse_create_vm(ev)

    {:ok, plain} =
      Svmm.Agents.VmSpec.normalize(%{name: "p", memory_bytes: 1_073_741_824, vcpus: 1})

    assert {:ok, ev} = encode(:create_vm, %{spec: plain, start: false})
    assert {:ok, %{spec: %{tuning: nil}}} = Events.parse_create_vm(ev)
  end

  test "create_network and network_action" do
    assert {:ok, ev} =
             encode(:create_network, %{
               name: "lab",
               mode: :isolated,
               bridge: "",
               address: "10.9.0.1/24",
               dhcp: true,
               autostart: true,
               start: false
             })

    assert {:ok, %{name: "lab", mode: :MODE_ISOLATED, dhcp: true, autostart: true, start: false}} =
             Events.parse_create_network(ev)

    for {op, wire} <- [
          start: :ACTION_START,
          stop: :ACTION_STOP,
          delete: :ACTION_DELETE,
          autostart_on: :ACTION_AUTOSTART_ON,
          autostart_off: :ACTION_AUTOSTART_OFF
        ] do
      assert {:ok, ev} = encode(:network_action, %{name: "lab", op: op})
      assert {:ok, %{name: "lab", action: ^wire}} = Events.parse_network_action(ev)
    end
  end

  test "pool and interface commands" do
    assert {:ok, ev} =
             encode(:create_pool, %{
               name: "p",
               type: :netfs,
               target_path: "/mnt/p",
               source_host: "nas",
               source_dir: "/e",
               nfs_version: 3,
               owner: "107",
               group: "107",
               mode: "0770",
               autostart: true,
               start: true
             })

    assert {:ok,
            %{
              name: "p",
              type: :TYPE_NETFS,
              source_host: "nas",
              nfs_version: 3,
              owner: "107",
              mode: "0770",
              autostart: true,
              start: true
            }} =
             Events.parse_create_pool(ev)

    for {op, wire} <- [
          start: :ACTION_START,
          stop: :ACTION_STOP,
          delete: :ACTION_DELETE,
          autostart_on: :ACTION_AUTOSTART_ON,
          autostart_off: :ACTION_AUTOSTART_OFF,
          refresh: :ACTION_REFRESH
        ] do
      assert {:ok, ev} = encode(:pool_action, %{name: "p", op: op, delete_volumes: true})
      assert {:ok, %{action: ^wire, delete_volumes: true}} = Events.parse_pool_action(ev)
    end

    for {op, wire} <- [add: :OP_ADD, edit: :OP_EDIT, remove: :OP_REMOVE, set_link: :OP_SET_LINK] do
      assert {:ok, ev} =
               encode(:change_interface, %{
                 vm_uuid: "u1",
                 op: op,
                 mac: "52:54:00:aa:bb:cc",
                 new_mac: "",
                 model: "",
                 type: "network",
                 source: "lab",
                 link_up: true
               })

      assert {:ok, %{vm_uuid: "u1", op: ^wire, source: "lab", link_up: true}} =
               Events.parse_change_interface(ev)
    end
  end

  test "disk, filesystem and volume commands carry their fields" do
    assert {:ok, ev} =
             encode(:change_disk, %{
               vm_uuid: "u1",
               op: :edit,
               target: "vda",
               pool: "",
               volume: "",
               path: "",
               size_bytes: 0,
               format: "",
               bus: "",
               cache: "none",
               discard: "unmap",
               io: "",
               readonly: true,
               shareable: nil,
               delete_image: false
             })

    assert {:ok, %{op: :OP_EDIT, target: "vda", cache: "none", readonly: true, shareable: nil}} =
             Events.parse_change_disk(ev)

    assert {:ok, ev} =
             encode(:change_filesystem, %{
               vm_uuid: "u1",
               op: :add,
               source_dir: "/srv",
               target: "d",
               readonly: true
             })

    assert {:ok, %{op: :OP_ADD, source_dir: "/srv", target: "d", readonly: true}} =
             Events.parse_change_filesystem(ev)

    for {op, wire} <- [
          create: :OP_CREATE,
          resize: :OP_RESIZE,
          clone: :OP_CLONE,
          download: :OP_DOWNLOAD
        ] do
      assert {:ok, ev} =
               encode(:change_volume, %{
                 op: op,
                 pool: "p",
                 name: "v",
                 format: "qcow2",
                 capacity_bytes: 5,
                 backing: "",
                 new_name: "w",
                 new_pool: "q",
                 url: "",
                 sha256: "",
                 max_bytes: 0
               })

      assert {:ok, %{op: ^wire, pool: "p", capacity_bytes: 5, new_name: "w"}} =
               Events.parse_change_volume(ev)
    end

    assert {:ok, ev} =
             encode(:change_volume, %{
               op: :download,
               pool: "p",
               name: "d.iso",
               format: "iso",
               capacity_bytes: 0,
               backing: "",
               new_name: "",
               new_pool: "",
               url: "https://example.com/d.iso",
               sha256: String.duplicate("a", 64),
               max_bytes: 99
             })

    assert {:ok, %{url: "https://example.com/d.iso", max_bytes: 99, format: "iso"} = cmd} =
             Events.parse_change_volume(ev)

    assert cmd.sha256 == String.duplicate("a", 64)
  end

  test "snapshot, autostart and undefine commands" do
    assert {:ok, ev} = encode(:set_autostart, %{vm_uuid: "u", autostart: true})
    assert {:ok, %{vm_uuid: "u", autostart: true}} = Events.parse_set_autostart(ev)

    assert {:ok, ev} =
             encode(:undefine_vm, %{
               vm_uuid: "u",
               require_shutoff: true,
               remove_nvram: true,
               remove_snapshot_metadata: false,
               remove_managed_save: false
             })

    assert {:ok, %{vm_uuid: "u", require_shutoff: true, remove_nvram: true}} =
             Events.parse_undefine_vm(ev)

    for {kind, wire} <- [internal: :KIND_INTERNAL, external: :KIND_EXTERNAL] do
      assert {:ok, ev} =
               encode(:create_snapshot, %{
                 vm_uuid: "u",
                 name: "s",
                 description: "d",
                 kind: kind,
                 memory: true,
                 quiesce: true
               })

      assert {:ok,
              %{
                vm_uuid: "u",
                name: "s",
                description: "d",
                kind: ^wire,
                memory: true,
                quiesce: true
              }} =
               Events.parse_create_snapshot(ev)
    end

    assert {:ok, ev} =
             encode(:revert_snapshot, %{vm_uuid: "u", name: "s", start: true, force: false})

    assert {:ok, %{vm_uuid: "u", name: "s", start: true, force: false}} =
             Events.parse_revert_snapshot(ev)

    assert {:ok, ev} =
             encode(:delete_snapshot, %{
               vm_uuid: "u",
               name: "s",
               with_children: true,
               children_only: false,
               metadata_only: true
             })

    assert {:ok, %{name: "s", with_children: true, metadata_only: true}} =
             Events.parse_delete_snapshot(ev)
  end
end
