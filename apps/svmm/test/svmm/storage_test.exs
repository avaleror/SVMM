defmodule Svmm.StorageTest do
  use ExUnit.Case, async: true

  alias Svmm.Storage

  defp pool(name, opts \\ []) do
    Map.merge(
      %{name: name, type: "netfs", source: "nas:/export", path: "/mnt/#{name}"},
      Map.new(opts)
    )
  end

  defp conn(agent, pools), do: %{agent_id: agent, resources: %{pools: pools}}

  defp vm(agent, name, source, disk_opts \\ "") do
    xml = """
    <domain type='kvm'><name>#{name}</name><devices>
      <disk type='file' device='disk'><source file='#{source}'/><target dev='vda' bus='virtio'/>#{disk_opts}</disk>
    </devices></domain>
    """

    %{agent_id: agent, uuid: "u-" <> name, name: name, xml: xml}
  end

  test "shared storage is NFS, iSCSI and the like, not local pools" do
    assert Storage.shared?(%{type: "netfs"})
    assert Storage.shared?(%{type: "iscsi"})
    refute Storage.shared?(%{type: "dir"})
    refute Storage.shared?(%{type: "zfs"})
    refute Storage.shared?(%{type: "logical"})
    refute Storage.shared?(%{})
  end

  test "the same storage is recognised by type and source, whatever the pool is called" do
    assert Storage.key(pool("a", source: "NAS:/export/")) == Storage.key(pool("b"))
    refute Storage.key(pool("a", source: "nas:/other")) == Storage.key(pool("b"))
    # Only the host is case-insensitive: two exports whose paths differ in case are two storages.
    refute Storage.key(pool("a", source: "nas:/Data")) ==
             Storage.key(pool("a", source: "nas:/data"))

    assert Storage.key(pool("a", source: "NAS:/Data")) ==
             Storage.key(pool("a", source: "nas:/Data"))

    refute Storage.key(pool("a", type: "dir")) == Storage.key(pool("a"))
  end

  test "a volume's path is the pool path and its name" do
    assert Storage.volume_path(%{path: "/mnt/x/"}, "d.qcow2") == "/mnt/x/d.qcow2"
    assert Storage.volume_path(%{path: ""}, "d.qcow2") == ""
  end

  describe "other_users" do
    setup do
      # b mounts the same export under another pool name and path.
      conns = [
        conn("a", [pool("nas", path: "/mnt/nas")]),
        conn("b", [pool("images", path: "/srv/img")]),
        conn("c", [pool("other", source: "nas:/else", path: "/mnt/else")])
      ]

      %{conns: conns}
    end

    test "finds the VM of another host using the volume under that host's own path", %{
      conns: conns
    } do
      vms = [
        vm("b", "web", "/srv/img/disk.qcow2"),
        vm("b", "db", "/srv/img/other.qcow2"),
        vm("c", "far", "/mnt/else/disk.qcow2"),
        vm("a", "mine", "/mnt/nas/disk.qcow2")
      ]

      assert [%{vm_name: "web", agent_id: "b", writable?: true}] =
               Storage.other_users("a", "nas", "disk.qcow2", conns, vms)
    end

    test "nothing for a local pool or an unknown pool", %{conns: conns} do
      local = [conn("a", [pool("l", type: "dir", source: "")]), hd(tl(conns))]
      vms = [vm("b", "web", "/srv/img/disk.qcow2")]

      assert Storage.other_users("a", "l", "disk.qcow2", local, vms) == []
      assert Storage.other_users("a", "nope", "disk.qcow2", conns, vms) == []
      assert Storage.other_users("zz", "nas", "disk.qcow2", conns, vms) == []
    end

    test "read-only disks and a host that has not reported are handled", %{conns: conns} do
      conns = conns ++ [%{agent_id: "d", resources: nil}]
      vms = [vm("b", "ro", "/srv/img/disk.qcow2", "<readonly/>"), vm("d", "x", "/x")]

      assert [%{vm_name: "ro", writable?: false}] =
               Storage.other_users("a", "nas", "disk.qcow2", conns, vms)
    end
  end

  describe "check_attach" do
    defp user(writable?), do: %{agent_id: "b", vm_uuid: "u", vm_name: "web", writable?: writable?}

    test "an unused volume can be attached any way" do
      assert :ok = Storage.check_attach("a", [], %{})
      assert :ok = Storage.check_attach("a", [], %{readonly: true})
    end

    test "a writable disk needs the volume to itself" do
      assert {:error, {:conflict, msg}} = Storage.check_attach("a", [user(true)], %{})
      assert msg =~ "web (b)"
      assert {:error, {:conflict, msg}} = Storage.check_attach("a", [user(false)], %{})
      assert msg =~ "read-only"
    end

    test "many may read, but nobody joins a writer" do
      assert :ok = Storage.check_attach("a", [user(false)], %{readonly: true})
      assert :ok = Storage.check_attach("a", [user(false), user(false)], %{shareable: true})

      assert {:error, {:conflict, msg}} =
               Storage.check_attach("a", [user(true)], %{readonly: true})

      assert msg =~ "writes"
    end
  end
end
