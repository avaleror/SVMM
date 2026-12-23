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
        devices: MapSet.t(pci_address)}
  """

  @type claim :: %{
          vcpu_cpus: MapSet.t(non_neg_integer()),
          other_cpus: MapSet.t(non_neg_integer()),
          hugepages: %{pos_integer() => non_neg_integer()},
          devices: MapSet.t(String.t())
        }

  @typedoc "A claim of someone else on the host: a VM, or a create still in flight."
  @type holder :: %{name: String.t(), claim: claim()}

  @typedoc "Why a claim does not fit: what kind of resource, and a sentence for the operator."
  @type conflict :: {:cpus | :hugepages | :devices, String.t()}

  @doc "A claim of nothing."
  @spec empty() :: claim()
  def empty,
    do: %{
      vcpu_cpus: MapSet.new(),
      other_cpus: MapSet.new(),
      hugepages: %{},
      devices: MapSet.new()
    }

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

    %{
      vcpu_cpus: t |> Map.get(:vcpu_pins, []) |> Enum.map(& &1.host_cpus) |> cpus(),
      other_cpus:
        [
          Map.get(t, :emulator_cpus, "")
          | Enum.map(Map.get(t, :iothread_pins, []), & &1.host_cpus)
        ]
        |> cpus(),
      hugepages: hugepages(Map.get(t, :hugepage_kib, 0), memory_bytes),
      devices: MapSet.new(devices, &String.downcase/1)
    }
  end

  @doc """
  The claim of a domain XML (what a VM defined from it holds). An XML that does not parse holds
  nothing; libvirt would not have it either.
  """
  @spec from_xml(String.t() | nil) :: claim()
  def from_xml(xml) when is_binary(xml) do
    if String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) do
      empty()
    else
      {doc, _rest} = :xmerl_scan.string(String.to_charlist(xml), quiet: true)
      claim_of(doc)
    end
  catch
    _kind, _reason -> empty()
  end

  def from_xml(_xml), do: empty()

  defp claim_of(doc) do
    page = List.first(nodes(doc, ~c"/domain/memoryBacking/hugepages/page"))

    %{
      vcpu_cpus:
        doc |> nodes(~c"/domain/cputune/vcpupin") |> Enum.map(&attr(&1, ~c"cpuset")) |> cpus(),
      other_cpus:
        (nodes(doc, ~c"/domain/cputune/emulatorpin") ++
           nodes(doc, ~c"/domain/cputune/iothreadpin"))
        |> Enum.map(&attr(&1, ~c"cpuset"))
        |> cpus(),
      hugepages:
        if(page,
          do: hugepages(kib(attr(page, ~c"size"), attr(page, ~c"unit")), memory_bytes(doc)),
          else: %{}
        ),
      devices: doc |> nodes(~c"/domain/devices/hostdev[@type='pci']") |> pci_addresses()
    }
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
        devices: MapSet.union(acc.devices, c.devices)
      }
    end)
  end

  @doc """
  Why `claim` does not fit on `host` (a `Svmm.Inventory` host) next to `holders`: `[]` when it
  fits. The CPUs first, then the huge pages, then the devices.
  """
  @spec conflicts(map(), [holder()], claim()) :: [conflict()]
  def conflicts(host, holders, claim) do
    cpu_conflicts(holders, claim) ++
      hugepage_conflicts(host, holders, claim) ++ device_conflicts(holders, claim)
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
  # may use them. A set that does not parse holds nothing.
  defp cpus(sets) do
    sets
    |> Enum.flat_map(&cpuset/1)
    |> MapSet.new()
  end

  defp cpuset(s) when is_binary(s) and s != "" do
    {plus, minus} =
      s
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reduce({[], []}, fn
        "^" <> part, {p, m} -> {p, m ++ range(part)}
        part, {p, m} -> {p ++ range(part), m}
      end)

    plus -- minus
  end

  defp cpuset(_), do: []

  defp range(part) do
    case String.split(part, "-") do
      [a] -> span(a, a)
      [a, b] -> span(a, b)
      _ -> []
    end
  end

  defp span(a, b) do
    with {from, ""} when from >= 0 <- Integer.parse(a),
         {to, ""} when to >= from and to - from <= 4096 <- Integer.parse(b) do
      Enum.to_list(from..to)
    else
      _ -> []
    end
  end

  defp hugepages(size_kib, memory_bytes)
       when is_integer(size_kib) and size_kib > 0 and memory_bytes > 0,
       do: %{size_kib => memory_bytes}

  defp hugepages(_size_kib, _memory_bytes), do: %{}

  defp memory_bytes(doc) do
    case nodes(doc, ~c"/domain/memory") do
      [m | _] -> kib(text(m), attr(m, ~c"unit")) * 1024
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

  defp pci_addresses(hostdevs) do
    for hd <- hostdevs, a <- nodes(hd, ~c"source/address"), into: MapSet.new() do
      [d, b, s, f] = Enum.map([~c"domain", ~c"bus", ~c"slot", ~c"function"], &hex(attr(a, &1)))
      :io_lib.format(~c"~4.16.0b:~2.16.0b:~2.16.0b.~.16b", [d, b, s, f]) |> to_string()
    end
  end

  defp hex("0x" <> h), do: hex(h)

  defp hex(h) when is_binary(h) do
    case Integer.parse(h, 16) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp hex(_), do: 0

  defp nodes(doc, path), do: :xmerl_xpath.string(path, doc)

  defp attr(node, name) do
    case :xmerl_xpath.string(~c"@" ++ name, node) do
      [{:xmlAttribute, _, _, _, _, _, _, _, value, _} | _] -> to_string(value)
      _ -> nil
    end
  end

  defp text(node) do
    node
    |> then(&:xmerl_xpath.string(~c"text()", &1))
    |> Enum.map_join(fn {:xmlText, _, _, _, value, _} -> to_string(value) end)
    |> String.trim()
  end

  # --- text ---

  defp plural(set, one, many), do: if(MapSet.size(set) == 1, do: one, else: many)
  defp verb(set), do: if(MapSet.size(set) == 1, do: "is", else: "are")
  defp mib(bytes), do: div(bytes + 1_048_575, 1_048_576)
  defp size_text(2048), do: "2 MiB"
  defp size_text(1_048_576), do: "1 GiB"
  defp size_text(kib), do: "#{kib} KiB"
end
