defmodule Svmm.Agents.CommandTest do
  use ExUnit.Case, async: true

  alias Svmm.Agents.Command

  test "lists the supported actions" do
    assert Command.actions() == [
             :ping,
             :start_vm,
             :stop_vm,
             :delete_vm,
             :clone_vm,
             :list_volumes,
             :delete_volume,
             :change_media,
             :reboot_vm,
             :pause_vm,
             :resume_vm,
             :open_console,
             :define_vm,
             :create_vm,
             :create_network,
             :network_action,
             :create_pool,
             :pool_action,
             :change_interface,
             :change_disk,
             :change_filesystem,
             :change_volume,
             :set_autostart,
             :change_vm_settings,
             :undefine_vm,
             :create_snapshot,
             :revert_snapshot,
             :delete_snapshot,
             :full_refresh
           ]
  end

  test "ping defaults to an empty echo" do
    assert {:ok, %Command{id: "c1", action: :ping, params: %{echo: ""}}} =
             Command.build("c1", :ping, %{})

    assert {:ok, %{params: %{echo: "hi"}}} = Command.build("c1", :ping, %{echo: "hi"})
    assert {:error, :invalid_params} = Command.build("c1", :ping, %{echo: 5})
  end

  test "start_vm requires a vm_uuid" do
    assert {:ok, %{params: %{vm_uuid: "u"}}} =
             Command.build("c1", :start_vm, %{vm_uuid: "u", extra: 1})

    assert {:error, :invalid_params} = Command.build("c1", :start_vm, %{})
    assert {:error, :invalid_params} = Command.build("c1", :start_vm, %{vm_uuid: ""})
    assert {:error, :invalid_params} = Command.build("c1", :start_vm, %{vm_uuid: 1})
  end

  test "change_vm_settings takes only the settings that are present" do
    assert {:ok, %{params: params}} =
             Command.build("c1", :change_vm_settings, %{
               vm_uuid: "u",
               name: "web-2",
               memory_bytes: 2_147_483_648,
               vcpus: 4,
               firmware: :uefi,
               secure_boot: true,
               boot_order: ["cdrom", "hd"],
               unknown: 1
             })

    assert params == %{
             vm_uuid: "u",
             name: "web-2",
             memory_bytes: 2_147_483_648,
             vcpus: 4,
             firmware: :uefi,
             secure_boot: true,
             boot_order: ["cdrom", "hd"]
           }

    assert {:ok, %{params: %{vm_uuid: "u", vcpus: 1}}} =
             Command.build("c2", :change_vm_settings, %{vm_uuid: "u", vcpus: 1})

    for bad <- [
          %{vm_uuid: "u"},
          %{vm_uuid: "u", unknown: 1},
          %{vm_uuid: "u", name: "a b"},
          %{vm_uuid: "u", memory_bytes: 0},
          %{vm_uuid: "u", vcpus: 0},
          %{vm_uuid: "u", firmware: :other},
          %{vm_uuid: "u", secure_boot: "yes"},
          %{vm_uuid: "u", boot_order: []},
          %{vm_uuid: "u", boot_order: ["usb"]},
          %{name: "x"}
        ] do
      assert {:error, _} = Command.build("c3", :change_vm_settings, bad)
    end
  end

  test "change_vm_settings takes the boot order of single devices" do
    order = ["cdrom:sda", "interface:52:54:00:aa:bb:cc", "disk:vda"]

    assert {:ok, %{params: %{device_boot_order: ^order}}} =
             Command.build("c1", :change_vm_settings, %{vm_uuid: "u", device_boot_order: order})

    for bad <- [
          [],
          ["vda"],
          ["usb:1"],
          ["disk:"],
          ["disk:vda", "disk:vda"],
          ["disk:a b"],
          "disk:vda",
          Enum.map(1..33, &"disk:vd#{&1}")
        ] do
      assert {:error, _} =
               Command.build("c2", :change_vm_settings, %{vm_uuid: "u", device_boot_order: bad})
    end

    # libvirt does not allow both kinds of order.
    assert {:error, _} =
             Command.build("c3", :change_vm_settings, %{
               vm_uuid: "u",
               boot_order: ["hd"],
               device_boot_order: ["disk:vda"]
             })
  end

  test "change_vm_settings takes a whole tuning, empty to remove it" do
    alias Svmm.Agents.VmTuning

    tuning = %{VmTuning.empty() | hugepage_kib: 2048, vhostmd: true}

    assert {:ok, %{params: %{tuning: ^tuning}}} =
             Command.build("c1", :change_vm_settings, %{vm_uuid: "u", tuning: tuning})

    empty = VmTuning.empty()

    assert {:ok, %{params: %{tuning: ^empty}}} =
             Command.build("c2", :change_vm_settings, %{vm_uuid: "u", tuning: empty})

    for bad <- [nil, %{}, %{hugepage_kib: 2048}, "yes"] do
      assert {:error, _} = Command.build("c3", :change_vm_settings, %{vm_uuid: "u", tuning: bad})
    end
  end

  test "delete_vm requires a vm_uuid and a boolean remove_storage" do
    assert {:ok, %{params: %{vm_uuid: "u", remove_storage: false}}} =
             Command.build("c1", :delete_vm, %{vm_uuid: "u"})

    assert {:ok, %{params: %{remove_storage: true}}} =
             Command.build("c1", :delete_vm, %{vm_uuid: "u", remove_storage: true})

    assert {:error, :invalid_params} =
             Command.build("c1", :delete_vm, %{vm_uuid: "u", remove_storage: "yes"})

    assert {:error, :invalid_params} = Command.build("c1", :delete_vm, %{remove_storage: true})

    assert {:ok, %{params: %{remove_snapshot_files: false}}} =
             Command.build("c1", :delete_vm, %{vm_uuid: "u"})

    assert {:ok, %{params: %{remove_snapshot_files: true}}} =
             Command.build("c1", :delete_vm, %{vm_uuid: "u", remove_snapshot_files: true})

    assert {:error, :invalid_params} =
             Command.build("c1", :delete_vm, %{vm_uuid: "u", remove_snapshot_files: "yes"})

    assert {:ok, %{params: %{remove_paths: ["/i/a.qcow2"]}}} =
             Command.build("c1", :delete_vm, %{vm_uuid: "u", remove_paths: ["/i/a.qcow2"]})

    for bad <- [["relative"], [""], [1], "x", ["/a\nb"]] do
      assert {:error, :invalid_params} =
               Command.build("c1", :delete_vm, %{vm_uuid: "u", remove_paths: bad})
    end
  end

  test "clone_vm needs a source and a valid name, and takes an optional uuid and pool" do
    assert {:ok, %{params: %{vm_uuid: "u", name: "copy", uuid: "", pool: ""}}} =
             Command.build("c1", :clone_vm, %{vm_uuid: "u", name: "copy"})

    assert {:ok, %{params: %{uuid: "99999999-2222-3333-4444-555555555555", pool: "fast"}}} =
             Command.build("c1", :clone_vm, %{
               vm_uuid: "u",
               name: "copy",
               uuid: "99999999-2222-3333-4444-555555555555",
               pool: "fast"
             })

    for bad <- [
          %{name: "copy"},
          %{vm_uuid: "u"},
          %{vm_uuid: "u", name: "has space"},
          %{vm_uuid: "u", name: "-lead"},
          %{vm_uuid: "u", name: 5},
          %{vm_uuid: "u", name: "copy", uuid: "nope"},
          %{vm_uuid: "u", name: "copy", pool: 1}
        ] do
      assert {:error, :invalid_params} = Command.build("c1", :clone_vm, bad)
    end
  end

  test "volume and media commands validate their names and paths" do
    assert {:ok, %{params: %{pool: "images"}}} =
             Command.build("c", :list_volumes, %{pool: "images"})

    assert {:error, :invalid_params} = Command.build("c", :list_volumes, %{pool: ""})
    assert {:error, :invalid_params} = Command.build("c", :list_volumes, %{pool: "a/b"})

    assert {:ok, %{params: %{pool: "p", name: "a.qcow2"}}} =
             Command.build("c", :delete_volume, %{pool: "p", name: "a.qcow2"})

    assert {:error, :invalid_params} =
             Command.build("c", :delete_volume, %{pool: "p", name: "../x"})

    assert {:error, :invalid_params} = Command.build("c", :delete_volume, %{pool: "p"})

    assert {:ok, %{params: %{vm_uuid: "u", target: "sda", path: "/i/a.iso"}}} =
             Command.build("c", :change_media, %{vm_uuid: "u", target: "sda", path: "/i/a.iso"})

    assert {:ok, %{params: %{path: ""}}} =
             Command.build("c", :change_media, %{vm_uuid: "u", target: "sda"})

    for bad <- ["relative.iso", "/a\nb", 5] do
      assert {:error, :invalid_params} =
               Command.build("c", :change_media, %{vm_uuid: "u", target: "sda", path: bad})
    end

    assert {:error, :invalid_params} = Command.build("c", :change_media, %{vm_uuid: "u"})
  end

  test "stop_vm requires a vm_uuid and a boolean force" do
    assert {:ok, %{params: %{vm_uuid: "u", force: false}}} =
             Command.build("c1", :stop_vm, %{vm_uuid: "u"})

    assert {:ok, %{params: %{force: true}}} =
             Command.build("c1", :stop_vm, %{vm_uuid: "u", force: true})

    assert {:error, :invalid_params} =
             Command.build("c1", :stop_vm, %{vm_uuid: "u", force: "yes"})

    assert {:error, :invalid_params} = Command.build("c1", :stop_vm, %{force: true})
  end

  test "reboot_vm, pause_vm and resume_vm require a vm_uuid" do
    for action <- [:reboot_vm, :pause_vm, :resume_vm] do
      assert {:ok, %{action: ^action, params: %{vm_uuid: "u"}}} =
               Command.build("c1", action, %{vm_uuid: "u", ignored: 1})

      assert {:error, :invalid_params} = Command.build("c1", action, %{})
      assert {:error, :invalid_params} = Command.build("c1", action, %{vm_uuid: ""})
    end
  end

  test "open_console needs a vm_uuid and a session_key" do
    assert {:ok, %{params: %{vm_uuid: "u", session_key: "k"}}} =
             Command.build("c1", :open_console, %{vm_uuid: "u", session_key: "k", extra: 1})

    assert {:error, :invalid_params} = Command.build("c1", :open_console, %{vm_uuid: "u"})

    assert {:error, :invalid_params} =
             Command.build("c1", :open_console, %{vm_uuid: "u", session_key: ""})

    assert {:error, :invalid_params} = Command.build("c1", :open_console, %{session_key: "k"})
  end

  test "open_console takes a kind, vnc by default" do
    assert {:ok, %{params: %{kind: :vnc}}} =
             Command.build("c1", :open_console, %{vm_uuid: "u", session_key: "k"})

    assert {:ok, %{params: %{kind: :serial}}} =
             Command.build("c1", :open_console, %{vm_uuid: "u", session_key: "k", kind: :serial})

    assert {:error, :invalid_params} =
             Command.build("c1", :open_console, %{vm_uuid: "u", session_key: "k", kind: :rdp})
  end

  test "full_refresh takes no params" do
    assert {:ok, %{params: %{}}} = Command.build("c1", :full_refresh, %{anything: 1})
  end

  test "unknown actions and bad arguments" do
    assert {:error, :unknown_action} = Command.build("c1", :reboot, %{})
    assert {:error, :unknown_action} = Command.build("c1", "start_vm", %{})
    assert {:error, :invalid_params} = Command.build("c1", :ping, "not a map")
    assert {:error, :invalid_params} = Command.build(nil, :ping, %{})
  end

  describe "virtual networks" do
    test "create_network is normalized, booleans default to false" do
      assert {:ok,
              %{
                params: %{
                  name: "lab",
                  mode: :nat,
                  bridge: "",
                  address: "192.168.150.1/24",
                  dhcp: false,
                  autostart: false,
                  start: false
                }
              }} =
               Command.build("c", :create_network, %{
                 name: "lab",
                 mode: :nat,
                 address: "192.168.150.1/24"
               })

      assert {:ok, %{params: %{mode: :bridge, bridge: "br0", start: true}}} =
               Command.build("c", :create_network, %{
                 name: "lan",
                 mode: :bridge,
                 bridge: "br0",
                 start: true
               })
    end

    test "create_network refuses what the agent would" do
      for bad <- [
            %{mode: :nat},
            %{name: "", mode: :nat},
            %{name: "a b", mode: :nat},
            %{name: "../x", mode: :nat},
            %{name: "lab"},
            %{name: "lab", mode: :weird},
            %{name: "lab", mode: "nat"},
            %{name: "lab", mode: :nat, address: 5},
            %{name: "lab", mode: :nat, bridge: 5},
            %{name: "lab", mode: :nat, dhcp: "yes"}
          ] do
        assert {:error, :invalid_params} = Command.build("c", :create_network, bad), inspect(bad)
      end
    end

    test "network_action needs a name and a known op" do
      for op <- [:start, :stop, :delete, :autostart_on, :autostart_off] do
        assert {:ok, %{params: %{name: "lab", op: ^op}}} =
                 Command.build("c", :network_action, %{name: "lab", op: op})
      end

      for bad <- [
            %{op: :start},
            %{name: "lab"},
            %{name: "lab", op: :explode},
            %{name: 1, op: :stop}
          ] do
        assert {:error, :invalid_params} = Command.build("c", :network_action, bad), inspect(bad)
      end
    end
  end

  describe "pools and interfaces" do
    test "create_pool checks the kind of pool" do
      dir = %{name: "p", type: :dir, target_path: "/srv/p"}

      assert {:ok, %{params: %{source_host: "", autostart: false, start: false}}} =
               Command.build("c", :create_pool, dir)

      nfs = %{
        name: "n",
        type: :netfs,
        target_path: "/mnt/n",
        source_host: "nas",
        source_dir: "/e"
      }

      assert {:ok, %{params: %{type: :netfs}}} = Command.build("c", :create_pool, nfs)

      for bad <- [
            %{dir | type: :lvm},
            %{dir | target_path: "rel"},
            Map.put(dir, :source_host, "nas"),
            %{nfs | source_dir: ""},
            Map.delete(nfs, :source_host),
            Map.put(dir, :start, "yes"),
            %{dir | name: "a/b"}
          ] do
        assert {:error, :invalid_params} = Command.build("c", :create_pool, bad), inspect(bad)
      end
    end

    test "pool_action needs a name and a known op" do
      for op <- [:start, :stop, :delete, :autostart_on, :autostart_off, :refresh] do
        assert {:ok, %{params: %{op: ^op, delete_volumes: false}}} =
                 Command.build("c", :pool_action, %{name: "p", op: op})
      end

      assert {:ok, %{params: %{delete_volumes: true}}} =
               Command.build("c", :pool_action, %{name: "p", op: :delete, delete_volumes: true})

      for bad <- [
            %{op: :start},
            %{name: "p", op: :nope},
            %{name: "p", op: :delete, delete_volumes: 1}
          ] do
        assert {:error, :invalid_params} = Command.build("c", :pool_action, bad), inspect(bad)
      end
    end

    test "change_interface checks the NIC" do
      vm = %{vm_uuid: "u1"}

      assert {:ok, %{params: %{op: :add, mac: "", model: "", link_up: false}}} =
               Command.build(
                 "c",
                 :change_interface,
                 Map.merge(vm, %{op: :add, type: "network", source: "lab"})
               )

      assert {:ok, %{params: %{op: :set_link, link_up: true}}} =
               Command.build(
                 "c",
                 :change_interface,
                 Map.merge(vm, %{op: :set_link, mac: "52:54:00:aa:bb:cc", link_up: true})
               )

      for bad <- [
            %{op: :add, type: "tap"},
            %{op: :remove},
            %{op: :remove, mac: "nope"},
            %{op: :edit, mac: "52:54:00:aa:bb:cc", new_mac: "x"},
            %{op: :nope, mac: "52:54:00:aa:bb:cc"},
            %{op: :add, source: String.duplicate("a", 65)}
          ] do
        assert {:error, :invalid_params} =
                 Command.build("c", :change_interface, Map.merge(vm, bad)),
               inspect(bad)
      end

      assert {:error, :invalid_params} = Command.build("c", :change_interface, %{op: :add})
    end
  end

  describe "disks, shared directories and volumes" do
    test "change_disk needs one source to add, and a target to edit" do
      vm = %{vm_uuid: "u1"}

      assert {:ok, %{params: %{op: :add, path: "/i/a.qcow2", readonly: nil, delete_image: false}}} =
               Command.build("c", :change_disk, Map.merge(vm, %{op: :add, path: "/i/a.qcow2"}))

      assert {:ok, %{params: %{size_bytes: 1_073_741_824, pool: "p"}}} =
               Command.build(
                 "c",
                 :change_disk,
                 Map.merge(vm, %{
                   op: :add,
                   pool: "p",
                   volume: "n.qcow2",
                   size_bytes: 1_073_741_824
                 })
               )

      assert {:ok, %{params: %{op: :edit, target: "vda", cache: "none", readonly: true}}} =
               Command.build(
                 "c",
                 :change_disk,
                 Map.merge(vm, %{op: :edit, target: "vda", cache: "none", readonly: true})
               )

      for bad <- [
            %{op: :add},
            %{op: :add, pool: "p", size_bytes: 1_073_741_824},
            %{op: :add, path: "/i/a", volume: "v", pool: "p"},
            %{op: :add, volume: "v"},
            %{op: :edit},
            %{op: :edit, target: "../x"},
            %{op: :remove, target: "vda", bus: "floppy"},
            %{op: :edit, target: "vda", cache: "fast"},
            %{op: :add, path: "relative"},
            %{op: :edit, target: "vda", readonly: "yes"}
          ] do
        assert {:error, :invalid_params} = Command.build("c", :change_disk, Map.merge(vm, bad)),
               inspect(bad)
      end
    end

    test "change_filesystem needs an absolute directory and a tag" do
      vm = %{vm_uuid: "u1"}

      assert {:ok, %{params: %{op: :add, source_dir: "/srv/d", target: "d", readonly: false}}} =
               Command.build(
                 "c",
                 :change_filesystem,
                 Map.merge(vm, %{op: :add, source_dir: "/srv/d", target: "d"})
               )

      assert {:ok, %{params: %{op: :remove, target: "d"}}} =
               Command.build("c", :change_filesystem, Map.merge(vm, %{op: :remove, target: "d"}))

      for bad <- [
            %{op: :add, source_dir: "rel", target: "d"},
            %{op: :add, source_dir: "/srv", target: ""},
            %{op: :add, source_dir: "/srv", target: "a b"},
            %{op: :edit, target: "d"}
          ] do
        assert {:error, :invalid_params} =
                 Command.build("c", :change_filesystem, Map.merge(vm, bad)),
               inspect(bad)
      end
    end

    test "change_volume checks the operation" do
      assert {:ok, %{params: %{op: :create, capacity_bytes: 1024, format: "qcow2"}}} =
               Command.build("c", :change_volume, %{
                 op: :create,
                 pool: "p",
                 name: "v.qcow2",
                 format: "qcow2",
                 capacity_bytes: 1024
               })

      assert {:ok, %{params: %{backing: "base.qcow2"}}} =
               Command.build("c", :change_volume, %{
                 op: :create,
                 pool: "p",
                 name: "v",
                 capacity_bytes: 1,
                 backing: "base.qcow2"
               })

      assert {:ok, %{params: %{op: :clone, new_name: "w.qcow2", new_pool: "q"}}} =
               Command.build("c", :change_volume, %{
                 op: :clone,
                 pool: "p",
                 name: "v",
                 new_name: "w.qcow2",
                 new_pool: "q"
               })

      sha = String.duplicate("A", 64)

      dl = %{
        op: :download,
        pool: "p",
        name: "d.iso",
        format: "iso",
        url: "https://example.com/d.iso",
        sha256: sha
      }

      assert {:ok, %{params: %{op: :download, sha256: lower, max_bytes: 0, capacity_bytes: 0}}} =
               Command.build("c", :change_volume, dl)

      assert lower == String.downcase(sha)

      for bad <- [
            %{dl | url: "http://example.com/d.iso"},
            %{dl | url: "file:///etc/passwd"},
            %{dl | url: "https://user:pw@example.com/d.iso"},
            %{dl | url: "https://"},
            %{dl | sha256: ""},
            %{dl | sha256: "abc"},
            %{dl | format: "vmdk"},
            %{dl | format: ""},
            Map.put(dl, :max_bytes, -1)
          ] do
        assert {:error, :invalid_params} = Command.build("c", :change_volume, bad), inspect(bad)
      end

      for bad <- [
            %{op: :create, pool: "p", name: "v"},
            %{op: :resize, pool: "p", name: "v", capacity_bytes: 0},
            %{op: :clone, pool: "p", name: "v"},
            %{op: :create, pool: "p", name: "a/b", capacity_bytes: 1},
            %{op: :create, pool: "p", name: "v", capacity_bytes: 1, format: "Q C"},
            %{op: :resize, pool: "p", name: "v", capacity_bytes: 1, backing: "/x"}
          ] do
        assert {:error, :invalid_params} = Command.build("c", :change_volume, bad), inspect(bad)
      end
    end
  end

  describe "define_vm and create_vm" do
    test "define_vm needs xml within the limit" do
      assert {:ok, %{params: %{xml: "<domain/>", start: false}}} =
               Command.build("c", :define_vm, %{xml: "<domain/>"})

      assert {:ok, %{params: %{start: true}}} =
               Command.build("c", :define_vm, %{xml: "<domain/>", start: true})

      for bad <- [
            %{},
            %{xml: ""},
            %{xml: "  "},
            %{xml: 1},
            %{xml: String.duplicate("a", 1_048_577)},
            %{xml: "<d/>", start: 1}
          ] do
        assert {:error, :invalid_params} = Command.build("c", :define_vm, bad)
      end
    end

    test "create_vm needs a valid normalized spec" do
      {:ok, spec} =
        Svmm.Agents.VmSpec.normalize(%{name: "a", memory_bytes: 1_073_741_824, vcpus: 1})

      assert {:ok, %{params: %{spec: ^spec, start: false}}} =
               Command.build("c", :create_vm, %{spec: spec})

      assert {:error, :invalid_params} =
               Command.build("c", :create_vm, %{spec: %{spec | vcpus: 0}})

      assert {:error, :invalid_params} = Command.build("c", :create_vm, %{})

      assert {:error, :invalid_params} =
               Command.build("c", :create_vm, %{spec: spec, start: "yes"})
    end
  end

  describe "snapshots, autostart and undefine" do
    test "set_autostart needs a boolean" do
      assert {:ok, %{params: %{vm_uuid: "u", autostart: true}}} =
               Command.build("c", :set_autostart, %{vm_uuid: "u", autostart: true})

      for bad <- [%{vm_uuid: "u"}, %{vm_uuid: "u", autostart: "yes"}, %{autostart: true}] do
        assert {:error, :invalid_params} = Command.build("c", :set_autostart, bad)
      end
    end

    test "undefine_vm requires a shut-off VM by default" do
      assert {:ok, %{params: p}} = Command.build("c", :undefine_vm, %{vm_uuid: "u"})
      assert p.require_shutoff == true
      assert p.remove_nvram == false and p.remove_snapshot_metadata == false

      assert {:ok, %{params: %{require_shutoff: false, remove_nvram: true}}} =
               Command.build("c", :undefine_vm, %{
                 vm_uuid: "u",
                 require_shutoff: false,
                 remove_nvram: true
               })

      assert {:error, :invalid_params} =
               Command.build("c", :undefine_vm, %{vm_uuid: "u", remove_nvram: 1})
    end

    test "create_snapshot validates name, description and kind" do
      assert {:ok, %{params: p}} = Command.build("c", :create_snapshot, %{vm_uuid: "u"})
      assert %{name: "", kind: :internal, memory: false, quiesce: false} = p

      assert {:ok, %{params: %{name: "before upgrade-1.2", kind: :external, memory: true}}} =
               Command.build("c", :create_snapshot, %{
                 vm_uuid: "u",
                 name: "before upgrade-1.2",
                 kind: :external,
                 memory: true
               })

      for bad <- [
            %{vm_uuid: "u", name: "-lead"},
            %{vm_uuid: "u", name: "a/b"},
            %{vm_uuid: "u", name: String.duplicate("a", 65)},
            %{vm_uuid: "u", description: String.duplicate("d", 513)},
            %{vm_uuid: "u", kind: :other},
            %{vm_uuid: "u", memory: "yes"}
          ] do
        assert {:error, :invalid_params} = Command.build("c", :create_snapshot, bad)
      end
    end

    test "revert and delete need a name and take flags" do
      assert {:ok, %{params: %{name: "s", start: true, force: false}}} =
               Command.build("c", :revert_snapshot, %{vm_uuid: "u", name: "s", start: true})

      assert {:ok, %{params: %{with_children: true, children_only: false, metadata_only: false}}} =
               Command.build("c", :delete_snapshot, %{
                 vm_uuid: "u",
                 name: "s",
                 with_children: true
               })

      for action <- [:revert_snapshot, :delete_snapshot],
          bad <- [%{vm_uuid: "u"}, %{vm_uuid: "u", name: ""}] do
        assert {:error, :invalid_params} = Command.build("c", action, bad)
      end
    end
  end
end

defmodule Svmm.Agents.CommandPoolOptionsTest do
  use ExUnit.Case, async: true

  alias Svmm.Agents.Command

  @nfs %{name: "nas", type: :netfs, target_path: "/mnt/nas", source_host: "h", source_dir: "/e"}

  test "an NFS pool may name its version and the permissions of the target directory" do
    assert {:ok, %{params: %{nfs_version: 0, owner: "", group: "", mode: ""}}} =
             Command.build("c", :create_pool, @nfs)

    assert {:ok, %{params: %{nfs_version: 3, owner: "107", group: "7", mode: "0770"}}} =
             Command.build(
               "c",
               :create_pool,
               Map.merge(@nfs, %{nfs_version: 3, owner: "107", group: "7", mode: "0770"})
             )
  end

  test "a version or permission that makes no sense is refused" do
    for bad <- [
          %{nfs_version: 5},
          %{nfs_version: "3"},
          %{owner: "qemu"},
          %{group: "-1"},
          %{mode: "rwx"},
          %{mode: "0789"},
          %{owner: 107}
        ] do
      assert {:error, :invalid_params} = Command.build("c", :create_pool, Map.merge(@nfs, bad)),
             inspect(bad)
    end

    dir = %{name: "d", type: :dir, target_path: "/srv/d", nfs_version: 3}
    assert {:error, :invalid_params} = Command.build("c", :create_pool, dir)
  end
end
