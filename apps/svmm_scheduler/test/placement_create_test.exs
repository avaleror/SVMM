defmodule SvmmScheduler.PlacementCreateTest do
  use ExUnit.Case, async: true

  alias SvmmScheduler.Placement

  @gib 1_073_741_824

  defp conn(agent, opts \\ []) do
    %{
      agent_id: agent,
      alive?: Keyword.get(opts, :alive?, true),
      libvirt_status: Keyword.get(opts, :libvirt, :ok),
      connection_type: Keyword.get(opts, :type, :system)
    }
  end

  defp host(uuid, gib, conns, opts \\ []) do
    %{
      uuid: uuid,
      memory_bytes: gib * @gib,
      cluster_id: opts[:cluster],
      connections: conns,
      capabilities:
        Map.new(
          [
            guest_architectures: Keyword.get(opts, :archs, ["x86_64"]),
            hardware_virtualization: Keyword.get(opts, :kvm, true)
          ],
          & &1
        )
    }
  end

  defp vm(host_uuid, gib), do: %{host_uuid: host_uuid, memory_bytes: gib * @gib}

  test "picks the host with the most free memory" do
    hosts = [host("h1", 16, [conn("a1")]), host("h2", 16, [conn("a2")])]
    vms = [vm("h1", 8), vm("h2", 2)]

    assert {:ok, %{host_uuid: "h2", agent_id: "a2"}} = Placement.choose_host(4 * @gib, hosts, vms)
  end

  test "a VM that pins resources goes to a system connection only" do
    sess = host("sess", 64, [conn("s1", type: :session)])
    both = host("both", 8, [conn("b-sess", type: :session), conn("b-sys")])

    assert {:ok, %{host_uuid: "both", agent_id: "b-sys"}} =
             Placement.choose_host(@gib, [sess, both], [], needs_system: true)

    # Without the need, the bigger session-only host wins.
    assert {:ok, %{host_uuid: "sess"}} = Placement.choose_host(@gib, [sess, both], [])

    assert {:error, :system_connection_required} =
             Placement.choose_host(@gib, [sess], [], needs_system: true)

    # A named host and a named session connection are refused the same way.
    assert {:error, :system_connection_required} =
             Placement.choose_host(@gib, [sess], [], needs_system: true, host_uuid: "sess")

    assert {:error, :system_connection_required} =
             Placement.choose_host(@gib, [both], [],
               needs_system: true,
               host_uuid: "both",
               agent_id: "b-sess"
             )

    # An offline host stays offline, not a connection problem.
    off = host("off", 8, [conn("o1", alive?: false)])

    assert {:error, :no_host_available} =
             Placement.choose_host(@gib, [off], [], needs_system: true)
  end

  test "a VM with the vhostmd channel skips hosts whose vhostmd is not ready" do
    ready = %{
      installed: true,
      active: true,
      virtio_transport: true,
      channel_path: "/run/x",
      libvirt_channel_dir: "/run/x"
    }

    with_vhostmd = fn h, v -> put_in(h.capabilities[:vhostmd], v) end

    big = with_vhostmd.(host("big", 64, [conn("a1")]), %{ready | active: false})
    good = with_vhostmd.(host("good", 8, [conn("a2")]), ready)
    old = host("old", 32, [conn("a3")])

    assert {:ok, %{host_uuid: "big"}} = Placement.choose_host(@gib, [big, good, old], [])

    # Without the report, an older agent is given the benefit of the doubt.
    assert {:ok, %{host_uuid: "old"}} =
             Placement.choose_host(@gib, [big, good, old], [], needs_vhostmd: true)

    assert {:ok, %{host_uuid: "good"}} =
             Placement.choose_host(@gib, [big, good], [], needs_vhostmd: true)

    assert {:error, {:vhostmd_unavailable, text}} =
             Placement.choose_host(@gib, [big], [], needs_vhostmd: true)

    assert text =~ "No host"

    assert {:error, {:vhostmd_unavailable, text}} =
             Placement.choose_host(@gib, [big, good], [],
               needs_vhostmd: true,
               host_uuid: "big"
             )

    assert text =~ "not running"
    assert {:ok, _} = Placement.choose_host(@gib, [big], [], host_uuid: "big")

    # A host that is offline stays a different problem.
    assert {:error, :no_host_available} = Placement.choose_host(@gib, [], [], needs_vhostmd: true)
  end

  test "huge pages: a host without them reserved is left out, an unknown one is not" do
    pages = fn size, total -> %{size_kib: size, total: total, free: total} end

    with_pages = fn host, list ->
      conn = hd(host.connections)

      %{
        host
        | connections: [
            Map.put(conn, :resources, %{topology: %{numa_cells: [], hugepages: list}})
          ]
      }
    end

    none = with_pages.(host("none", 64, [conn("a1")]), [pages.(2048, 0)])
    few = with_pages.(host("few", 8, [conn("a2")]), [pages.(2048, 256)])
    enough = with_pages.(host("enough", 8, [conn("a3")]), [pages.(2048, 1024)])
    unknown = host("unknown", 8, [conn("a4")])
    opts = [hugepage_kib: 2048]

    assert {:ok, %{host_uuid: "none"}} = Placement.choose_host(@gib, [none, enough], [])

    assert {:ok, %{host_uuid: "enough"}} =
             Placement.choose_host(@gib, [none, few, enough], [], opts)

    assert {:ok, %{host_uuid: "unknown"}} = Placement.choose_host(@gib, [none, unknown], [], opts)

    assert {:error, {:hugepages_unavailable, text}} =
             Placement.choose_host(@gib, [none, few], [], opts)

    assert text =~ "No host"

    assert {:error, {:hugepages_unavailable, text}} =
             Placement.choose_host(2 * @gib, [few, enough], [], [host_uuid: "few"] ++ opts)

    assert text =~ "512 MiB of 2 MiB" and text =~ "needs 2048 MiB"
    assert {:ok, _} = Placement.choose_host(@gib, [none], [], host_uuid: "none")
  end

  test "stopped VMs still reserve their memory" do
    hosts = [host("h1", 8, [conn("a1")])]
    # The VM list does not say whether the VM runs: every VM counts.
    assert {:error, :insufficient_memory} = Placement.choose_host(4 * @gib, hosts, [vm("h1", 6)])
    assert {:ok, _} = Placement.choose_host(2 * @gib, hosts, [vm("h1", 6)])
  end

  test "prefers hardware virtualization over free memory" do
    hosts = [
      host("tcg", 64, [conn("a1")], kvm: false),
      host("kvm", 8, [conn("a2")], kvm: true)
    ]

    assert {:ok, %{host_uuid: "kvm"}} = Placement.choose_host(@gib, hosts, [])
  end

  test "skips offline hosts, libvirt-down connections and other architectures" do
    hosts = [
      host("off", 64, [conn("a1", alive?: false)]),
      host("down", 64, [conn("a2", libvirt: :unavailable)]),
      host("arm", 64, [conn("a3")], archs: ["riscv64"]),
      host("ok", 4, [conn("a4")])
    ]

    assert {:ok, %{host_uuid: "ok"}} = Placement.choose_host(@gib, hosts, [])
    assert {:error, :no_host_available} = Placement.choose_host(@gib, Enum.take(hosts, 3), [])
    assert {:error, :no_host_available} = Placement.choose_host(@gib, [], [])
  end

  test "aarch64 hosts are accepted, other architectures are not" do
    pi = host("pi", 8, [conn("a1")], archs: ["aarch64"])
    riscv = host("rv", 64, [conn("a2")], archs: ["riscv64"])

    assert {:ok, %{host_uuid: "pi"}} = Placement.choose_host(@gib, [pi, riscv], [])
    assert {:error, :no_host_available} = Placement.choose_host(@gib, [riscv], [])
  end

  test "a host that never reported capabilities is considered" do
    h = %{host("old", 8, [conn("a1")]) | capabilities: %{}}
    assert {:ok, %{host_uuid: "old"}} = Placement.choose_host(@gib, [h], [])
  end

  test "prefers the system connection of a host" do
    h = host("h", 8, [conn("a-session", type: :session), conn("z-system")])
    assert {:ok, %{agent_id: "z-system"}} = Placement.choose_host(@gib, [h], [])

    h = host("h", 8, [conn("a-session", type: :session), conn("z-system", alive?: false)])
    assert {:ok, %{agent_id: "a-session"}} = Placement.choose_host(@gib, [h], [])
  end

  test "a refused connection is never the agent that creates a VM" do
    refused = Map.put(conn("a-refused"), :refused_uuid, "other")
    h = host("h", 8, [refused, conn("z-system")])
    assert {:ok, %{agent_id: "z-system"}} = Placement.choose_host(@gib, [h], [])

    h = host("h", 8, [refused])
    assert {:error, :no_host_available} = Placement.choose_host(@gib, [h], [])

    assert {:error, :host_offline} = Placement.choose_host(@gib, [h], [], host_uuid: "h")
  end

  test "the Default cluster is never chosen automatically, only by naming the host" do
    default = Svmm.Topology.default_cluster_id()

    hosts = [
      host("h1", 64, [conn("a1")], cluster: default),
      host("h2", 8, [conn("a2")], cluster: "c1")
    ]

    assert {:ok, %{host_uuid: "h2"}} = Placement.choose_host(@gib, hosts, [])

    assert {:error, :no_host_available} =
             Placement.choose_host(@gib, hosts, [], cluster_id: default)

    assert {:ok, %{host_uuid: "h1"}} = Placement.choose_host(@gib, hosts, [], host_uuid: "h1")
  end

  test "restricts to a cluster" do
    hosts = [
      host("h1", 64, [conn("a1")], cluster: "c1"),
      host("h2", 8, [conn("a2")], cluster: "c2")
    ]

    assert {:ok, %{host_uuid: "h2"}} = Placement.choose_host(@gib, hosts, [], cluster_id: "c2")
    assert {:error, :no_host_available} = Placement.choose_host(@gib, hosts, [], cluster_id: "c3")
  end

  test "unknown memory (raw XML) skips the capacity check" do
    hosts = [host("h1", 1, [conn("a1")])]
    assert {:ok, _} = Placement.choose_host(0, hosts, [vm("h1", 5)])
  end

  test "an explicit host must exist and be alive, and its memory is not checked" do
    hosts = [host("h1", 1, [conn("a1")]), host("h2", 8, [conn("a2", alive?: false)])]

    assert {:ok, %{host_uuid: "h1", agent_id: "a1"}} =
             Placement.choose_host(64 * @gib, hosts, [], host_uuid: "h1")

    assert {:error, :host_offline} = Placement.choose_host(@gib, hosts, [], host_uuid: "h2")
    assert {:error, :host_not_found} = Placement.choose_host(@gib, hosts, [], host_uuid: "nope")
  end

  test "an operator can pick the session connection of a host" do
    hosts = [host("h", 8, [conn("sys"), conn("sess", type: :session)])]

    assert {:ok, %{agent_id: "sys"}} = Placement.choose_host(@gib, hosts, [], host_uuid: "h")

    assert {:ok, %{agent_id: "sess", host_uuid: "h"}} =
             Placement.choose_host(@gib, hosts, [], host_uuid: "h", agent_id: "sess")

    # A connection that is not the host's, or that is down, is refused.
    assert {:error, :host_offline} =
             Placement.choose_host(@gib, hosts, [], host_uuid: "h", agent_id: "other")
  end
end
