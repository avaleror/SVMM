defmodule SvmmScheduler.PlacementContractTest do
  # Contract for SVMM_ARCHITECTURE.md §23.6 step 1 (filters, scoring, reservations).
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
      cluster_id: Keyword.get(opts, :cluster, "c"),
      connections: conns,
      capabilities: %{
        guest_architectures: Keyword.get(opts, :archs, ["x86_64"]),
        hardware_virtualization: Keyword.get(opts, :kvm, true)
      }
    }
  end

  defp vm(host_uuid, gib), do: %{host_uuid: host_uuid, memory_bytes: gib * @gib}

  defp by_host(list), do: Map.new(list, &{&1.host_uuid, &1})

  test "reserved memory counts as used memory" do
    hosts = [host("h1", 16, [conn("a1")]), host("h2", 32, [conn("a2")])]

    assert {:ok, %{host_uuid: "h2"}} = Placement.choose_host(4 * @gib, hosts, [])

    assert {:ok, %{host_uuid: "h1", agent_id: "a1"}} =
             Placement.choose_host(4 * @gib, hosts, [], reserved: %{"h2" => 20 * @gib})

    assert {:error, :insufficient_memory} =
             Placement.choose_host(4 * @gib, hosts, [vm("h1", 10)],
               reserved: %{"h1" => 4 * @gib, "h2" => 30 * @gib}
             )

    # A reservation on an unknown host changes nothing.
    assert {:ok, %{host_uuid: "h2"}} =
             Placement.choose_host(4 * @gib, hosts, [], reserved: %{"gone" => 100 * @gib})
  end

  test "evaluate gives every host one verdict, with the reason it was left out" do
    hosts = [
      host("ok", 32, [conn("a1")]),
      host("small", 2, [conn("a2")]),
      host("off", 64, [conn("a3", alive?: false)]),
      host("broken", 64, [conn("a4", libvirt: :error)]),
      host("dflt", 64, [conn("a5")], cluster: "default"),
      host("sess", 64, [conn("a6", type: :session)]),
      host("arm32", 64, [conn("a7")], archs: ["armv7l"])
    ]

    list = Placement.evaluate(4 * @gib, hosts, [], needs_system: true)
    assert Enum.map(list, & &1.host_uuid) == Enum.map(hosts, & &1.uuid)
    v = by_host(list)

    assert %{result: :ok, agent_id: "a1"} = v["ok"]
    assert v["ok"].score != nil
    assert v["small"].result == {:rejected, :insufficient_memory}
    assert v["off"].result == {:rejected, :host_offline}
    assert v["broken"].result == {:rejected, :host_offline}
    assert v["dflt"].result == {:rejected, :default_cluster}
    assert v["sess"].result == {:rejected, :system_connection_required}
    assert v["arm32"].result == {:rejected, :architecture}

    for {_uuid, %{result: {:rejected, _}} = r} <- v, do: assert(r.score == nil)
  end

  test "evaluate applies the cluster filter and the reservations" do
    hosts = [host("in", 32, [conn("a1")]), host("out", 64, [conn("a2")], cluster: "x")]

    v = by_host(Placement.evaluate(4 * @gib, hosts, [], cluster_id: "c"))
    assert v["in"].result == :ok
    assert v["out"].result == {:rejected, :other_cluster}

    v = by_host(Placement.evaluate(4 * @gib, hosts, [], reserved: %{"in" => 30 * @gib}))
    assert v["in"].result == {:rejected, :insufficient_memory}
    assert v["out"].result == :ok
  end

  test "choose_host picks the best score that evaluate gives" do
    hosts = [
      host("a", 16, [conn("a1")]),
      host("b", 64, [conn("b1")], kvm: false),
      host("c", 24, [conn("c1")]),
      host("d", 8, [conn("d1")])
    ]

    vms = [vm("a", 2), vm("c", 4)]
    ok = Placement.evaluate(@gib, hosts, vms) |> Enum.filter(&(&1.result == :ok))
    best = Enum.max_by(ok, & &1.score)

    # KVM first, then free memory: "c" (20 GiB free) beats "a" (14) and the bigger non-KVM "b".
    assert best.host_uuid == "c"

    assert {:ok, %{host_uuid: "c", agent_id: "c1"}} = Placement.choose_host(@gib, hosts, vms)
  end
end
