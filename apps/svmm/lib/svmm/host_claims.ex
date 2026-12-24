defmodule Svmm.HostClaims do
  @moduledoc """
  What VMs hold exclusively on their host: the host CPUs their vCPUs are pinned to, the huge pages
  that back their memory and the PCI devices given to them (SVMM_ARCHITECTURE.md §23.7).

  Every VM defined on a host counts, running or not, as memory does: a VM that is shut off holds
  its CPUs, pages and devices for when it starts, and two VMs that cannot run together are not put
  on one host. The claims are read from each VM's saved definition (its domain XML), so VMs made
  from raw XML or outside SVMM count too.

  The rules:

    * a host CPU that a vCPU is pinned to belongs to that VM alone: no vCPU, emulator thread or
      I/O thread of another VM may be pinned to it;
    * emulator and I/O thread pins may share host CPUs with each other (they are housekeeping);
    * the huge pages of one size that the VMs of a host use together must fit in what the host
      reserves (`Svmm.HugePages`; an unknown reservation is not checked);
    * a PCI device is given to one VM only.

  VMs whose vCPUs are not pinned float over every host CPU and are not counted: keeping them off
  the pinned CPUs is the host's job (`isolcpus`, or systemd's `CPUAffinity`, see the wiki page
  *SAP workloads*). Huge pages are counted per host, not per NUMA node.

  A claim is a map:

      %{vcpu_cpus: MapSet.t(cpu), other_cpus: MapSet.t(cpu), hugepages: %{size_kib => bytes},
        devices: MapSet.t(pci_address), unreadable?: boolean}

  `unreadable?` is true when the definition (or a cpuset, a page size or a PCI address in it) could
  not be read: what it holds is then **unknown**, not nothing. A host with such a VM is not
  given CPUs, huge pages or devices (`conflicts/3`), and such a claim is never granted.
  """

  alias Svmm.{CpuSet, Xml}

  @type claim :: %{
          vcpu_cpus: MapSet.t(non_neg_integer()),
          other_cpus: MapSet.t(non_neg_integer()),
          hugepages: %{pos_integer() => non_neg_integer()},
          devices: MapSet.t(String.t()),
          unreadable?: boolean()
        }

  @typedoc "A claim of someone else on the host: a VM, or a create still in flight."
  @type holder :: %{name: String.t(), claim: claim()}

  @typedoc "Why a claim does not fit: what kind of resource, and a sentence for the operator."
  @type conflict :: {:cpus | :hugepages | :devices | :unreadable, String.t()}

  @doc "A claim of nothing."
  @spec empty() :: claim()
  def empty,
    do: %{
      vcpu_cpus: MapSet.new(),
      other_cpus: MapSet.new(),
      hugepages: %{},
      devices: MapSet.new(),
      unreadable?: false
    }

  @doc "A claim of something that could not be read: nothing is known about what it holds."
  @spec unreadable() :: claim()
  def unreadable, do: %{empty() | unreadable?: true}

  @doc "True when the claim holds nothing."
  @spec empty?(claim()) :: boolean()
  def empty?(claim), do: claim == empty()

  @doc """
  The claim of a VM to create: its `tuning` (a normalized `Svmm.Agents.VmTuning` map, or `nil`), its
  memory and the PCI addresses it gets.
  """
  @spec from_request(map() | nil, non_neg_integer(), [String.t()]) :: claim()
  def from_request(tuning, memory_bytes, devices \\ []) do
    t = tuning || %{}

    {vcpu_cpus, bad_vcpu?} = t |> Map.get(:vcpu_pins, []) |> Enum.map(& &1.host_cpus) |> cpus()

    {other_cpus, bad_other?} =
      [Map.get(t, :emulator_cpus, "") | Enum.map(Map.get(t, :iothread_pins, []), & &1.host_cpus)]
      |> cpus()

    %{
      vcpu_cpus: vcpu_cpus,
      other_cpus: other_cpus,
      hugepages: hugepages(Map.get(t, :hugepage_kib, 0), memory_bytes),
      devices: MapSet.new(devices, &String.downcase/1),
      unreadable?: bad_vcpu? or bad_other?
    }
  end

  @doc """
  The claim of a domain XML (what a VM defined from it holds). No XML (`nil`, `""`) holds nothing.
  An XML that cannot be read (not well formed, too big, with a DTD, a cpuset or an address that
  does not parse) is `unreadable/0`: it may hold anything, so it is never taken for a VM that holds
  nothing. A definition libvirt would refuse cannot be on a host, but what SVMM cannot read it also
  cannot check, and the answer to that is "no", not "all clear".
  """
  @spec from_xml(String.t() | nil) :: claim()
  def from_xml(xml) when xml in [nil, ""], do: empty()

  def from_xml(xml) do
    case Xml.parse(xml) do
      {:ok, doc} -> claim_of(doc)
      {:error, _} -> unreadable()
    end
  end

  defp claim_of(doc) do
    {vcpu_cpus, bad_vcpu?} =
      doc |> nodes("/domain/cputune/vcpupin") |> Enum.map(&attr(&1, "cpuset")) |> cpus()

    {other_cpus, bad_other?} =
      (nodes(doc, "/domain/cputune/emulatorpin") ++ nodes(doc, "/domain/cputune/iothreadpin"))
      |> Enum.map(&attr(&1, "cpuset"))
      |> cpus()

    {hugepages, bad_pages?} = pages(doc)

    {devices, bad_devices?} =
      doc |> nodes("/domain/devices/hostdev[@type='pci']") |> pci_addresses()

    %{
      vcpu_cpus: vcpu_cpus,
      other_cpus: other_cpus,
      hugepages: hugepages,
      devices: devices,
      unreadable?: bad_vcpu? or bad_other? or bad_pages? or bad_devices?
    }
  end

  # The huge pages of the domain: its whole memory in pages of the size given. A page element
  # whose size or whose memory does not read is unknown, not "no huge pages".
  defp pages(doc) do
    case nodes(doc, "/domain/memoryBacking/hugepages/page") do
      [] ->
        {%{}, false}

      [page | _] ->
        size = kib(attr(page, "size"), attr(page, "unit"))
        memory = memory_bytes(doc)

        if size > 0 and memory > 0,
          do: {hugepages(size, memory), false},
          else: {%{}, true}
    end
  end

  @doc """
  The holders of every host: `%{host_uuid => [holder]}`, from the inventory's VMs (each with
  `host_uuid`, `name` and `xml`) and the creates in flight (`%{host_uuid, name, claim}`). VMs that
  hold nothing are left out. `:except` is `{agent_id, vm_uuid}` of a VM not to count (the one being
  changed).
  """
  @spec by_host([map()], [map()], keyword()) :: %{String.t() => [holder()]}
  def by_host(vms, pending \\ [], opts \\ []) do
    except = Keyword.get(opts, :except)

    vm_holders =
      for vm <- vms,
          is_binary(Map.get(vm, :host_uuid)),
          {Map.get(vm, :agent_id), vm.uuid} != except,
          claim = from_xml(Map.get(vm, :xml)),
          not empty?(claim),
          do: {vm.host_uuid, %{name: "VM " <> (Map.get(vm, :name) || vm.uuid), claim: claim}}

    pending_holders =
      for p <- pending, not empty?(p.claim), do: {p.host_uuid, Map.take(p, [:name, :claim])}

    Enum.group_by(vm_holders ++ pending_holders, &elem(&1, 0), &elem(&1, 1))
  end

  @doc "Everything the holders hold together."
  @spec union([holder()]) :: claim()
  def union(holders) do
    Enum.reduce(holders, empty(), fn %{claim: c}, acc ->
      %{
        vcpu_cpus: MapSet.union(acc.vcpu_cpus, c.vcpu_cpus),
        other_cpus: MapSet.union(acc.other_cpus, c.other_cpus),
        hugepages: Map.merge(acc.hugepages, c.hugepages, fn _k, a, b -> a + b end),
        devices: MapSet.union(acc.devices, c.devices),
        unreadable?: acc.unreadable? or c.unreadable?
      }
    end)
  end

  @doc """
  Why `claim` does not fit on `host` (a `Svmm.Inventory` host) next to `holders`: `[]` when it
  fits. The CPUs first, then the huge pages, then the devices.
  """
  @spec conflicts(map(), [holder()], claim()) :: [conflict()]
  def conflicts(host, holders, claim) do
    unreadable_conflicts(holders, claim) ++
      cpu_conflicts(holders, claim) ++
      hugepage_conflicts(host, holders, claim) ++ device_conflicts(holders, claim)
  end

  # What cannot be read cannot be shown to fit. A claim that holds nothing needs no check, so a
  # VM that asks for no CPUs, pages or devices is never held back by another VM's bad XML.
  defp unreadable_conflicts(holders, claim) do
    cond do
      claim.unreadable? ->
        [
          {:unreadable,
           "What this VM asks for (CPU pins, huge pages, devices) could not be read."}
        ]

      not asks?(claim) ->
        []

      true ->
        for %{name: name, claim: %{unreadable?: true}} <- holders do
          {:unreadable,
           "The definition of #{name} could not be read, so SVMM cannot tell which host " <>
             "CPUs, huge pages and devices it holds."}
        end
    end
  end

  defp asks?(claim) do
    MapSet.size(claim.vcpu_cpus) + MapSet.size(claim.other_cpus) + map_size(claim.hugepages) +
      MapSet.size(claim.devices) > 0
  end

  defp cpu_conflicts(holders, claim) do
    for %{name: name, claim: c} <- holders,
        taken =
          MapSet.union(
            MapSet.intersection(claim.vcpu_cpus, MapSet.union(c.vcpu_cpus, c.other_cpus)),
            MapSet.intersection(claim.other_cpus, c.vcpu_cpus)
          ),
        MapSet.size(taken) > 0 do
      {:cpus,
       "Host #{plural(taken, "CPU", "CPUs")} #{cpu_list(taken)} #{verb(taken)} pinned to #{name}."}
    end
  end

  defp hugepage_conflicts(host, holders, claim) do
    held = union(holders).hugepages

    for {size, bytes} <- claim.hugepages,
        reserved = Svmm.HugePages.configured_kib(host, size),
        is_integer(reserved),
        used = Map.get(held, size, 0),
        used + bytes > reserved * 1024 do
      users =
        holders
        |> Enum.filter(&(Map.get(&1.claim.hugepages, size, 0) > 0))
        |> Enum.map_join(", ", & &1.name)

      {:hugepages,
       "The host has #{mib(reserved * 1024)} MiB of #{size_text(size)} huge pages reserved and " <>
         "#{mib(used)} MiB of them are for other VMs (#{users}); this VM needs #{mib(bytes)} MiB."}
    end
  end

  defp device_conflicts(holders, claim) do
    for %{name: name, claim: c} <- holders,
        taken = MapSet.intersection(claim.devices, c.devices),
        MapSet.size(taken) > 0 do
      {:devices,
       "Host #{plural(taken, "device", "devices")} #{Enum.join(Enum.sort(taken), ", ")} " <>
         "#{verb(taken)} given to #{name}."}
    end
  end

  @doc """
  A claim for showing: CPU lists as cpusets, huge pages as `[%{size_kib, bytes}]`, devices sorted.
  """
  @spec summary(claim()) :: %{
          vcpu_cpus: String.t(),
          other_cpus: String.t(),
          hugepages: [%{size_kib: pos_integer(), bytes: non_neg_integer()}],
          devices: [String.t()]
        }
  def summary(claim) do
    %{
      vcpu_cpus: cpu_list(claim.vcpu_cpus),
      other_cpus: cpu_list(claim.other_cpus),
      hugepages:
        claim.hugepages
        |> Enum.sort()
        |> Enum.map(fn {size, bytes} -> %{size_kib: size, bytes: bytes} end),
      devices: Enum.sort(claim.devices)
    }
  end

  @doc "CPU numbers as a short cpuset: `[0, 1, 2, 5]` is `\"0-2,5\"`."
  @spec cpu_list(Enumerable.t()) :: String.t()
  def cpu_list(cpus) do
    cpus
    |> Enum.sort()
    |> Enum.chunk_while(
      nil,
      fn
        cpu, nil -> {:cont, {cpu, cpu}}
        cpu, {from, to} when cpu == to + 1 -> {:cont, {from, cpu}}
        cpu, range -> {:cont, range, {cpu, cpu}}
      end,
      fn
        nil -> {:cont, nil}
        range -> {:cont, range, nil}
      end
    )
    |> Enum.map_join(",", fn
      {cpu, cpu} -> Integer.to_string(cpu)
      {from, to} -> "#{from}-#{to}"
    end)
  end

  # --- parsing ---

  # libvirt cpusets, with the exclusions libvirt allows ("0-7,^3") since an XML made outside SVMM
  # may use them. `{cpus, bad?}`: a set that does not read (`Svmm.CpuSet`, which is bounded in time)
  # is `bad?`, not an empty set; a missing or empty one has nothing to claim.
  defp cpus(sets) do
    Enum.reduce(sets, {MapSet.new(), false}, fn
      set, acc when set in [nil, ""] ->
        acc

      set, {cpus, bad?} ->
        case CpuSet.parse(set, exclusions: true) do
          {:ok, list} -> {MapSet.union(cpus, MapSet.new(list)), bad?}
          :error -> {cpus, true}
        end
    end)
  end

  defp hugepages(size_kib, memory_bytes)
       when is_integer(size_kib) and size_kib > 0 and memory_bytes > 0,
       do: %{size_kib => memory_bytes}

  defp hugepages(_size_kib, _memory_bytes), do: %{}

  defp memory_bytes(doc) do
    case nodes(doc, "/domain/memory") do
      [m | _] -> kib(text(m), attr(m, "unit")) * 1024
      [] -> 0
    end
  end

  # A libvirt size with its unit (default KiB) in KiB.
  defp kib(value, unit) do
    case Integer.parse(value || "") do
      {n, ""} when unit in ["b", "bytes"] -> div(n, 1024)
      {n, ""} -> n * unit_kib(unit)
      _ -> 0
    end
  end

  defp unit_kib(u) when u in ["MiB", "M", "m"], do: 1024
  defp unit_kib(u) when u in ["GiB", "G", "g"], do: 1024 * 1024
  defp unit_kib(_kib), do: 1

  # `{addresses, bad?}`: a hostdev without a readable address is `bad?`, not "no device".
  defp pci_addresses(hostdevs) do
    addresses =
      for hd <- hostdevs, do: Enum.map(nodes(hd, "source/address"), &pci_address/1)

    bad? =
      Enum.any?(hostdevs, &(nodes(&1, "source/address") == [])) or
        :error in List.flatten(addresses)

    {addresses |> List.flatten() |> Enum.reject(&(&1 == :error)) |> MapSet.new(), bad?}
  end

  defp pci_address(a) do
    parts = Enum.map(["domain", "bus", "slot", "function"], &hex(attr(a, &1)))

    if :error in parts do
      :error
    else
      [d, b, s, f] = parts
      :io_lib.format(~c"~4.16.0b:~2.16.0b:~2.16.0b.~.16b", [d, b, s, f]) |> to_string()
    end
  end

  defp hex("0x" <> h), do: hex(h)

  defp hex(h) when is_binary(h) do
    case Integer.parse(h, 16) do
      {n, ""} -> n
      _ -> :error
    end
  end

  defp hex(_), do: :error

  defp nodes(doc, path), do: Xml.all(doc, path)
  defp attr(node, name), do: Xml.attr(node, name)
  defp text(node), do: Xml.string_value(node) |> String.trim()

  # --- text ---

  defp plural(set, one, many), do: if(MapSet.size(set) == 1, do: one, else: many)
  defp verb(set), do: if(MapSet.size(set) == 1, do: "is", else: "are")
  defp mib(bytes), do: div(bytes + 1_048_575, 1_048_576)
  defp size_text(2048), do: "2 MiB"
  defp size_text(1_048_576), do: "1 GiB"
  defp size_text(kib), do: "#{kib} KiB"
end
