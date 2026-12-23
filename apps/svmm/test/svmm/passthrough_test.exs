defmodule Svmm.PassthroughTest do
  use ExUnit.Case, async: true

  alias Svmm.Passthrough

  defp dev(address, group, opts) do
    %{
      address: address,
      iommu_group: group,
      vendor_id: Keyword.get(opts, :vendor, "8086"),
      product_id: Keyword.get(opts, :product, "1572"),
      class: Keyword.get(opts, :class, "0x020000"),
      assignable: Keyword.get(opts, :assignable, true),
      assignable_reason: Keyword.get(opts, :reason, "")
    }
  end

  # Two NICs alone in their groups, a GPU with its audio function behind a bridge (group 14),
  # a disk controller the host uses, and a device without IOMMU information.
  defp host do
    devices = [
      dev("0000:41:00.0", 21, []),
      dev("0000:42:00.0", 22, []),
      dev("0000:00:01.0", 14, class: "0x060400", assignable: false, reason: "used by the host"),
      dev("0000:01:00.0", 14, vendor: "10de", product: "2684", class: "0x030000"),
      dev("0000:01:00.1", 14, vendor: "10de", product: "22ba", class: "0x040300"),
      dev("0000:03:00.0", 20,
        vendor: "144d",
        assignable: false,
        reason: "used by the host (nvme0n1)"
      ),
      dev("0000:05:00.0", 30, assignable: nil)
    ]

    %{connections: [%{resources: %{devices: []}}, %{resources: %{devices: devices}}]}
  end

  defp resolve(addresses, requests, taken \\ []),
    do: Passthrough.resolve(host(), addresses, requests, MapSet.new(taken))

  test "a device by address, its group completed without the bridge" do
    assert resolve(["0000:41:00.0"], []) == {:ok, ["0000:41:00.0"]}
    assert resolve(["0000:01:00.0"], []) == {:ok, ["0000:01:00.0", "0000:01:00.1"]}

    assert resolve(["0000:01:00.1", "0000:01:00.0"], []) ==
             {:ok, ["0000:01:00.1", "0000:01:00.0"]}
  end

  test "devices by kind, the free ones in address order" do
    req = %{vendor_id: "8086", product_id: "1572", count: 2}
    assert resolve([], [req]) == {:ok, ["0000:41:00.0", "0000:42:00.0"]}
    assert resolve([], [%{req | count: 1}], ["0000:41:00.0"]) == {:ok, ["0000:42:00.0"]}

    assert {:error, "The host has 1 free assignable 8086:1572 device; the VM needs 2."} =
             resolve([], [req], ["0000:41:00.0"])

    # Any product of the vendor, with the address asked for not taken twice.
    assert resolve(["0000:41:00.0"], [%{vendor_id: "8086", product_id: "", count: 1}]) ==
             {:ok, ["0000:41:00.0", "0000:42:00.0"]}

    assert resolve([], [%{vendor_id: "10DE", product_id: "2684", count: 1}]) ==
             {:ok, ["0000:01:00.0", "0000:01:00.1"]}
  end

  test "what cannot be given is refused, with the reason" do
    assert {:error, "The host has no PCI device 0000:99:00.0."} = resolve(["0000:99:00.0"], [])

    assert {:error,
            "Host device 0000:03:00.0 cannot be given to a VM: used by the host (nvme0n1)."} =
             resolve(["0000:03:00.0"], [])

    assert {:error, text} = resolve(["0000:05:00.0"], [])
    assert text =~ "does not say whether it can"

    assert {:error, "Host device 0000:41:00.0 is given to another VM."} =
             resolve(["0000:41:00.0"], [], ["0000:41:00.0"])

    # The audio function goes with the GPU, so the GPU cannot go while another VM has it.
    assert {:error, text} = resolve(["0000:01:00.0"], [], ["0000:01:00.1"])
    assert text =~ "shares its IOMMU group with 0000:01:00.1"
  end

  test "a host that did not report devices" do
    assert {:error, "The host has not reported its PCI devices."} =
             Passthrough.resolve(%{connections: []}, ["0000:41:00.0"], [], MapSet.new())
  end

  test "only agents that build host devices are used" do
    assert Passthrough.agent_supports?(%{agent_version: "0.6.0"})
    assert Passthrough.agent_supports?(%{agent_version: "v1.2.3"})
    assert Passthrough.agent_supports?(%{agent_version: "dev"})
    refute Passthrough.agent_supports?(%{agent_version: "0.5.1"})
    refute Passthrough.agent_supports?(%{agent_version: ""})
    refute Passthrough.agent_supports?(%{agent_version: nil})
    refute Passthrough.agent_supports?(nil)
  end
end
