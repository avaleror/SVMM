defmodule SvmmScheduler.PlacementFiltersTest do
  use ExUnit.Case, async: true

  alias SvmmScheduler.Placement

  @gib 1_073_741_824

  @ready %{
    installed: true,
    active: true,
    virtio_transport: true,
    channel_path: "/run/x",
    libvirt_channel_dir: "/run/x"
  }

  defp conn(agent, opts \\ []) do
    %{
      agent_id: agent,
      alive?: Keyword.get(opts, :alive?, true),
      libvirt_status: :ok,
      connection_type: Keyword.get(opts, :type, :system)
    }
  end

  defp host(uuid, gib, conns, opts \\ []) do
    caps = %{guest_architectures: Keyword.get(opts, :archs, ["x86_64"])}
    caps = if v = opts[:vhostmd], do: Map.put(caps, :vhostmd, v), else: caps

    %{
      uuid: uuid,
      memory_bytes: gib * @gib,
      cluster_id: Keyword.get(opts, :cluster, "c"),
      connections: conns,
      capabilities: caps
    }
  end

  defp result(memory, host, opts \\ []) do
    [%{result: result}] = Placement.evaluate(memory, [host], [], opts)
    result
  end

  test "huge pages: the configured total must cover the memory, and the order of filters holds" do
    topology = fn total ->
      %{topology: %{numa_cells: [], hugepages: [%{size_kib: 2048, total: total, free: total}]}}
    end

    with_topology = fn host, total ->
      %{host | connections: [Map.put(hd(host.connections), :resources, topology.(total))]}
    end

    h = with_topology.(host("h", 8, [conn("a1")]), 512)
    assert result(@gib, h, hugepage_kib: 2048) == :ok
    assert result(2 * @gib, h, hugepage_kib: 2048) == {:rejected, :hugepages_unavailable}
    assert result(2 * @gib, h) == :ok

    # Memory is judged after huge pages; a broken vhostmd comes first.
    big = with_topology.(host("b", 1, [conn("a2")], vhostmd: %{@ready | active: false}), 0)

    assert result(@gib, big, hugepage_kib: 2048, needs_vhostmd: true) ==
             {:rejected, :vhostmd_unavailable}

    assert result(@gib, big, hugepage_kib: 2048) == {:rejected, :hugepages_unavailable}
  end

  test "vhostmd: a host known to lack it is rejected, an unknown one is not" do
    broken = host("b", 8, [conn("a1")], vhostmd: %{@ready | active: false})
    good = host("g", 8, [conn("a2")], vhostmd: @ready)
    unknown = host("u", 8, [conn("a3")])

    assert result(@gib, broken, needs_vhostmd: true) == {:rejected, :vhostmd_unavailable}
    assert result(@gib, good, needs_vhostmd: true) == :ok
    assert result(@gib, unknown, needs_vhostmd: true) == :ok
    assert result(@gib, broken) == :ok
  end

  test "the first failing filter is the one reported" do
    # Fails every filter at once: each step removes the earliest failure.
    all_bad =
      host("x", 1, [conn("s", type: :session, alive?: false)],
        cluster: Svmm.Topology.default_cluster_id(),
        archs: ["riscv64"],
        vhostmd: %{@ready | installed: false}
      )

    opts = [needs_system: true, needs_vhostmd: true, cluster_id: "c"]
    assert result(4 * @gib, all_bad, opts) == {:rejected, :default_cluster}

    h = %{all_bad | cluster_id: "other"}
    assert result(4 * @gib, h, opts) == {:rejected, :other_cluster}

    h = %{h | cluster_id: "c"}
    assert result(4 * @gib, h, opts) == {:rejected, :host_offline}

    h = %{h | connections: [conn("s", type: :session)]}
    assert result(4 * @gib, h, opts) == {:rejected, :system_connection_required}

    h = %{h | connections: [conn("s")]}
    assert result(4 * @gib, h, opts) == {:rejected, :architecture}

    h = put_in(h.capabilities.guest_architectures, ["aarch64"])
    assert result(4 * @gib, h, opts) == {:rejected, :vhostmd_unavailable}

    h = put_in(h.capabilities.vhostmd, @ready)
    assert result(4 * @gib, h, opts) == {:rejected, :insufficient_memory}

    assert result(0, h, opts) == :ok
  end

  test "with a system connection needed, the verdict names the system one" do
    h = host("h", 8, [conn("a-sess", type: :session), conn("z-sys")])

    assert [%{agent_id: "z-sys"}] = Placement.evaluate(@gib, [h], [], needs_system: true)
    assert [%{agent_id: "z-sys"}] = Placement.evaluate(@gib, [h], [])
  end

  test "the score counts reservations as used memory" do
    h = host("h", 16, [conn("a1")])

    [%{score: {_kvm, free, "h"}}] =
      Placement.evaluate(@gib, [h], [], reserved: %{"h" => 6 * @gib})

    assert free == 10 * @gib
  end

  test "a named host ignores reservations, like it ignores memory" do
    h = host("h", 4, [conn("a1")])

    assert {:ok, %{host_uuid: "h"}} =
             Placement.choose_host(@gib, [h], [], host_uuid: "h", reserved: %{"h" => 100 * @gib})
  end
end
