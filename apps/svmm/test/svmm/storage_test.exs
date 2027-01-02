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

  describe "image_users, with one pool inside another" do
    defp users(path, pools, other) do
      conns = [conn("a", pools), conn("b", [pool("deep", source: "nas:/export/sub", path: "/b")])]
      disk = %{type: "file", source: path}
      [{^disk, users}] = Storage.image_users("a", [disk], conns, [vm("b", "theirs", other)])
      Enum.map(users, & &1.vm_name)
    end

    test "a pool that is not active does not hide the one that is mounted, nor is forgotten" do
      outer = pool("outer", path: "/srv", active: true)
      inner = pool("inner", path: "/srv/sub", source: "nas:/export/sub/old", active: false)

      assert users("/srv/sub/d.qcow2", [outer, inner], "/b/d.qcow2") == ["theirs"]
      assert users("/srv/sub/d.qcow2", [outer, inner], "/b/old/d.qcow2") == ["theirs"]
      assert users("/srv/sub/d.qcow2", [outer, %{inner | active: true}], "/b/d.qcow2") == []
    end

    test "a volume of a directory pool there counts for every image it may be" do
      pools = [
        pool("outer", path: "/srv", active: true),
        pool("inner", path: "/srv/sub", source: "nas:/export/sub/old", active: false),
        pool("dir", path: "/srv/sub", source: "", type: "dir")
      ]

      conns = [conn("a", pools), conn("b", [pool("deep", source: "nas:/export/sub", path: "/b")])]

      for path <- ["/b/d.qcow2", "/b/old/d.qcow2"] do
        users = Storage.other_users("a", "dir", "d.qcow2", conns, [vm("b", "theirs", path)])
        assert [%{vm_name: "theirs"}] = users
      end
    end

    test "a local file system inside a shared one is local" do
      outer = pool("outer", path: "/srv", active: true)
      inner = pool("inner", path: "/srv/sub", source: "/dev/sdb1", type: "fs", active: true)

      assert users("/srv/sub/d.qcow2", [outer, inner], "/b/d.qcow2") == []

      assert users("/srv/sub/d.qcow2", [outer, %{inner | active: false}], "/b/d.qcow2") == [
               "theirs"
             ]

      assert users("/srv/sub/d.qcow2", [outer, %{inner | type: "dir"}], "/b/d.qcow2") == [
               "theirs"
             ]
    end

    test "a disk that only the running VM still has counts" do
      conns = [conn("a", [pool("nas")]), conn("b", [pool("nas")])]
      running = vm("b", "theirs", "/mnt/nas/d.qcow2")
      saved = vm("b", "theirs", "/mnt/nas/new.qcow2")
      disk = %{type: "file", source: "/mnt/nas/d.qcow2"}

      assert [{_, [%{vm_name: "theirs"}]}] =
               Storage.image_users("a", [disk], conns, [Map.put(saved, :live_xml, running.xml)])
    end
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

  describe "images by path, and by pool and volume" do
    defp volume_vm(agent, name, pool, volume) do
      xml = """
      <domain type='kvm'><name>#{name}</name><devices>
        <disk type='volume' device='disk'><source pool='#{pool}' volume='#{volume}'/><target dev='vda'/></disk>
      </devices></domain>
      """

      %{agent_id: agent, uuid: "u-" <> name, name: name, xml: xml}
    end

    defp names(path, conns, vms) do
      [{_disk, users}] = Storage.image_users("a", [%{type: "file", source: path}], conns, vms)
      Enum.map(users, & &1.vm_name)
    end

    test "a disk given by pool and volume counts, also in a pool without a path" do
      rbd = [type: "rbd", source: "ceph/vms", path: ""]

      conns = [
        conn("a", [pool("nas"), pool("r1", rbd)]),
        conn("b", [pool("img"), pool("r2", rbd)])
      ]

      vms = [volume_vm("b", "nfs", "img", "d.qcow2"), volume_vm("b", "ceph", "r2", "d.qcow2")]

      assert [%{vm_name: "nfs"}] = Storage.other_users("a", "nas", "d.qcow2", conns, vms)
      assert [%{vm_name: "ceph"}] = Storage.other_users("a", "r1", "d.qcow2", conns, vms)

      assert Storage.other_users("a", "nas", "d.qcow2", conns, [volume_vm("b", "x", "no", "d")]) ==
               []
    end

    test "a host that mounts only a directory of the export has the same image" do
      conns = [
        conn("a", [pool("nas", path: "/mnt/nas")]),
        conn("b", [pool("sub", source: "nas:/export/sub", path: "/srv/sub")])
      ]

      vms = [vm("b", "web", "/srv/sub/d.qcow2")]
      assert names("/mnt/nas/sub/d.qcow2", conns, vms) == ["web"]
      assert names("/mnt/nas//sub/d.qcow2", conns, vms) == ["web"]
      assert names("/mnt/nas/d.qcow2", conns, vms) == []
    end

    test "the deepest pool holds the file, and a directory with a longer name is another one" do
      conns = [
        conn("a", [
          pool("nas", path: "/mnt/nas"),
          pool("in", source: "nas:/else", path: "/mnt/nas/in")
        ]),
        conn("b", [
          pool("else", source: "nas:/else", path: "/srv/else"),
          pool("img", path: "/srv/img")
        ])
      ]

      vms = [vm("b", "deep", "/srv/else/d.qcow2"), vm("b", "top", "/srv/img/in/d.qcow2")]
      assert names("/mnt/nas/in/d.qcow2", conns, vms) == ["deep"]
      assert names("/mnt/nas2/in/d.qcow2", conns, vms) == []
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
