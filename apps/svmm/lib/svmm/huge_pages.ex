defmodule Svmm.HugePages do
  @moduledoc """
  Whether a host has huge pages configured for a VM that asks for them (`tuning.hugepage_kib`).

  Libvirt only takes huge pages that the host has already reserved (`vm.nr_hugepages`, or
  `hugepages=` on the kernel command line for 1 GiB): a VM that asks for more than the host
  reserves is defined but cannot start. The agent reports the reserved pages of every size in
  the host topology (`total`, and `free` right now). This checks the **configured** total, not
  the free pages: the pages of VMs that are shut off are not taken, so the free count says little
  about whether this VM could run alone, and it changes with every start.

  A host that did not report its topology (an older agent, or no report yet) is `:unknown`; the
  scheduler gives it the benefit of the doubt, as for vhostmd.
  """

  @type status :: :ok | :unknown | {:short, String.t()}

  @doc """
  Judges `host` (a `Svmm.Inventory` host map) for a VM with `memory_bytes` of memory in pages of
  `size_kib`. `size_kib` 0 (no huge pages) is always `:ok`.
  """
  @spec status(map(), non_neg_integer(), non_neg_integer()) :: status()
  def status(_host, 0, _memory_bytes), do: :ok

  def status(host, size_kib, memory_bytes) do
    case topology(host) do
      nil -> :unknown
      topology -> judge(configured(topology, size_kib), size_kib, memory_bytes)
    end
  end

  @doc "True unless the host is known not to have enough pages."
  @spec usable?(map(), non_neg_integer(), non_neg_integer()) :: boolean()
  def usable?(host, size_kib, memory_bytes),
    do: not match?({:short, _}, status(host, size_kib, memory_bytes))

  @doc "The reason a host falls short, as a sentence; `nil` when it does not or it is unknown."
  @spec problem(map(), non_neg_integer(), non_neg_integer()) :: String.t() | nil
  def problem(host, size_kib, memory_bytes) do
    case status(host, size_kib, memory_bytes) do
      {:short, text} -> text
      _ -> nil
    end
  end

  @doc """
  The KiB of huge pages of `size_kib` the host reserves, or `nil` when it did not report its
  topology.
  """
  @spec configured_kib(map(), pos_integer()) :: non_neg_integer() | nil
  def configured_kib(host, size_kib) do
    case topology(host) do
      nil -> nil
      topology -> configured(topology, size_kib)
    end
  end

  defp judge(have_kib, size_kib, memory_bytes) do
    need_kib = div(memory_bytes + 1023, 1024)

    if have_kib >= need_kib,
      do: :ok,
      else: {:short, short_text(have_kib, size_kib, need_kib)}
  end

  defp short_text(0, size_kib, need_kib) do
    "The host has no #{size(size_kib)} huge pages reserved; the VM needs #{mib(need_kib)} MiB of them."
  end

  defp short_text(have_kib, size_kib, need_kib) do
    "The host has #{mib(have_kib)} MiB of #{size(size_kib)} huge pages reserved; the VM needs #{mib(need_kib)} MiB."
  end

  defp mib(kib), do: div(kib + 1023, 1024)

  defp size(2048), do: "2 MiB"
  defp size(1_048_576), do: "1 GiB"
  defp size(kib), do: "#{kib} KiB"

  # The first live connection that reported a topology. Pages of NUMA cells add up; a host
  # without cells reports them as a whole.
  defp topology(%{connections: connections}) do
    Enum.find_value(connections, fn conn ->
      case conn do
        %{resources: %{topology: %{} = t}} -> t
        _ -> nil
      end
    end)
  end

  defp topology(_host), do: nil

  defp configured(topology, size_kib) do
    cells = Map.get(topology, :numa_cells, [])

    pages =
      if Enum.any?(cells, &(Map.get(&1, :hugepages, []) != [])),
        do: Enum.flat_map(cells, &Map.get(&1, :hugepages, [])),
        else: Map.get(topology, :hugepages, [])

    pages
    |> Enum.filter(&(&1.size_kib == size_kib))
    |> Enum.reduce(0, &(&1.total * size_kib + &2))
  end
end
