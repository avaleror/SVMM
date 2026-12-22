defmodule Svmm.HugePagesTest do
  use ExUnit.Case, async: true

  alias Svmm.HugePages

  @gib 1_073_741_824

  defp pages(size, total), do: %{size_kib: size, total: total, free: total}

  defp host(topology), do: %{connections: [%{resources: %{topology: topology}}]}

  test "no huge pages asked: always ok, even without a topology" do
    assert HugePages.status(%{connections: []}, 0, @gib) == :ok
  end

  test "unknown without a topology, and usable" do
    assert HugePages.status(%{connections: []}, 2048, @gib) == :unknown
    assert HugePages.status(%{connections: [%{resources: %{}}]}, 2048, @gib) == :unknown

    assert HugePages.status(%{connections: [%{resources: %{topology: nil}}]}, 2048, @gib) ==
             :unknown

    assert HugePages.usable?(%{connections: []}, 2048, @gib)
    assert HugePages.problem(%{connections: []}, 2048, @gib) == nil
  end

  test "enough, exactly enough and not enough pages of the size asked" do
    ok = host(%{numa_cells: [], hugepages: [pages(2048, 512)]})
    assert HugePages.status(ok, 2048, @gib) == :ok
    assert HugePages.status(ok, 2048, @gib + 1) |> elem(0) == :short
    assert HugePages.usable?(ok, 2048, @gib)
    refute HugePages.usable?(ok, 2048, 2 * @gib)
  end

  test "none reserved, and only the other size" do
    none = host(%{numa_cells: [], hugepages: [pages(2048, 0), pages(1_048_576, 0)]})
    assert HugePages.problem(none, 2048, @gib) =~ "no 2 MiB huge pages reserved"

    other = host(%{numa_cells: [], hugepages: [pages(1_048_576, 4)]})
    assert HugePages.problem(other, 2048, @gib) =~ "no 2 MiB huge pages"
    assert HugePages.usable?(other, 1_048_576, 4 * @gib)
  end

  test "a shortfall says how much there is and how much is needed" do
    h = host(%{numa_cells: [], hugepages: [pages(1_048_576, 2)]})
    text = HugePages.problem(h, 1_048_576, 4 * @gib)
    assert text =~ "2048 MiB of 1 GiB" and text =~ "needs 4096 MiB"
  end

  test "pages of NUMA cells add up" do
    h =
      host(%{
        hugepages: [],
        numa_cells: [%{hugepages: [pages(2048, 300)]}, %{hugepages: [pages(2048, 300)]}]
      })

    assert HugePages.status(h, 2048, @gib) == :ok
    assert HugePages.problem(h, 2048, 2 * @gib) =~ "1200 MiB"
  end

  test "an unusual size is named in KiB" do
    h = host(%{numa_cells: [], hugepages: []})
    assert HugePages.problem(h, 64, @gib) =~ "64 KiB"
  end

  test "the first connection that reported a topology is used" do
    h = %{
      connections: [
        %{resources: %{}},
        %{resources: %{topology: %{numa_cells: [], hugepages: [pages(2048, 1024)]}}}
      ]
    }

    assert HugePages.status(h, 2048, @gib) == :ok
  end

  test "a host map without connections is unknown" do
    assert HugePages.status(%{}, 2048, @gib) == :unknown
  end
end
