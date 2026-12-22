defmodule Svmm.Agents.VmTuning do
  @moduledoc """
  The `tuning` part of a VM spec: what pins a VM to host resources (vCPU topology, CPU and
  I/O thread pinning, NUMA cells, huge pages, locked memory, no balloon, cache passthrough,
  the vhostmd channel). It is what SAP workloads need; see the wiki page *SAP workloads*.

  `normalize/3` checks the request as far as the spec itself allows (numbers, cpuset syntax,
  that the topology multiplies to the vCPUs and the NUMA cells cover every vCPU and all the
  memory once). Whether the host has those CPUs, nodes and huge page sizes only the agent can
  tell, from its own topology; it checks again before it makes the disk.

  A normalized tuning is a map with atom keys, or `nil` when nothing is asked for:

      %{
        sockets: 0, cores: 0, threads: 0,
        vcpu_pins: [%{vcpu: 0, host_cpus: "4"}],
        emulator_cpus: "0-1",
        iothreads: 1, iothread_pins: [%{iothread: 1, host_cpus: "2"}],
        numa_cells: [%{id: 0, vcpus: "0-7", memory_bytes: 17_179_869_184, host_node: 0 | nil}],
        hugepage_kib: 0 | 2048 | 1_048_576,
        locked_memory: false, no_balloon: false, cpu_cache_passthrough: false, vhostmd: false
      }
  """

  @hugepages [0, 2048, 1_048_576]
  @flags [:locked_memory, :no_balloon, :cpu_cache_passthrough, :vhostmd]

  @type t :: %{atom() => term()}

  @doc "A tuning that asks for nothing: sent to a VM, it removes the VM's tuning."
  @spec empty() :: t()
  def empty do
    %{
      sockets: 0,
      cores: 0,
      threads: 0,
      vcpu_pins: [],
      emulator_cpus: "",
      iothreads: 0,
      iothread_pins: [],
      numa_cells: [],
      hugepage_kib: 0,
      locked_memory: false,
      no_balloon: false,
      cpu_cache_passthrough: false,
      vhostmd: false
    }
  end

  @doc "True when `value` has the shape `normalize/3` returns (and `empty/0`)."
  @spec shape?(term()) :: boolean()
  def shape?(value) when is_map(value) do
    Enum.all?(Map.keys(empty()), &Map.has_key?(value, &1))
  end

  def shape?(_value), do: false

  @doc "True when the tuning needs a system libvirt connection (it pins or reserves host resources)."
  @spec needs_system?(t() | nil) :: boolean()
  def needs_system?(nil), do: false

  def needs_system?(t) do
    t.vcpu_pins != [] or t.emulator_cpus != "" or t.iothread_pins != [] or
      t.hugepage_kib != 0 or t.locked_memory or
      Enum.any?(t.numa_cells, &(&1.host_node != nil))
  end

  @doc """
  Normalizes `raw` (atom or string keys; numbers may be strings, as from a form) for a VM of
  `vcpus` vCPUs and `memory_bytes` of memory. Returns `{:ok, tuning | nil}` or `{:error,
  %{field => message}}` with the fields prefixed `tuning_`.
  """
  @spec normalize(term(), integer(), integer()) ::
          {:ok, t() | nil} | {:error, %{atom() => String.t()}}
  def normalize(nil, _vcpus, _memory), do: {:ok, nil}

  def normalize(raw, vcpus, memory) when is_map(raw) do
    raw = Map.new(raw, fn {k, v} -> {to_string(k), v} end)

    t = %{
      sockets: int(raw["sockets"]),
      cores: int(raw["cores"]),
      threads: int(raw["threads"]),
      vcpu_pins: pins(raw["vcpu_pins"], "vcpu", :vcpu),
      emulator_cpus: text(raw["emulator_cpus"]),
      iothreads: int(raw["iothreads"]),
      iothread_pins: pins(raw["iothread_pins"], "iothread", :iothread),
      numa_cells: cells(raw["numa_cells"]),
      hugepage_kib: int(raw["hugepage_kib"])
    }

    t = Enum.reduce(@flags, t, &Map.put(&2, &1, bool(raw[Atom.to_string(&1)])))

    case errors(t, vcpus, memory) do
      e when map_size(e) == 0 -> {:ok, if(empty?(t), do: nil, else: t)}
      e -> {:error, e}
    end
  end

  def normalize(_raw, _vcpus, _memory), do: {:error, %{tuning: "must be an object"}}

  @zero_fields [:sockets, :cores, :threads, :iothreads, :hugepage_kib]
  @empty_lists [:vcpu_pins, :iothread_pins, :numa_cells]

  defp empty?(t) do
    Enum.all?(@zero_fields, &(t[&1] == 0)) and Enum.all?(@empty_lists, &(t[&1] == [])) and
      t.emulator_cpus == "" and not Enum.any?(@flags, &t[&1])
  end

  defp errors(t, vcpus, memory) do
    %{}
    |> topology(t, vcpus)
    |> vcpu_pins(t, vcpus)
    |> check(
      :tuning_emulator_cpus,
      t.emulator_cpus == "" or cpuset(t.emulator_cpus) != :error,
      "a CPU list like 0-1,8"
    )
    |> iothreads(t)
    |> numa(t, vcpus, memory)
    |> check(
      :tuning_hugepage_kib,
      t.hugepage_kib in @hugepages,
      "0, 2048 (2 MiB) or 1048576 (1 GiB)"
    )
    |> check(
      :tuning_hugepage_kib,
      t.hugepage_kib == 0 or rem(memory, t.hugepage_kib * 1024) == 0,
      "memory must be a whole number of huge pages"
    )
    |> check(
      :tuning_locked_memory,
      not (t.hugepage_kib != 0 and t.locked_memory),
      "huge pages are never swapped, so locking the memory adds nothing; turn one of them off " <>
        "(a VM with both crashed at start-up twice in about 20 starts on the lab)"
    )
  end

  defp topology(errors, %{sockets: 0, cores: 0, threads: 0}, _vcpus), do: errors

  defp topology(errors, t, vcpus) do
    check(
      errors,
      :tuning_topology,
      t.sockets > 0 and t.cores > 0 and t.threads > 0 and
        t.sockets * t.cores * t.threads == vcpus,
      "sockets x cores x threads must equal the vCPUs (#{vcpus}), each at least 1"
    )
  end

  defp vcpu_pins(errors, t, vcpus) do
    ids = Enum.map(t.vcpu_pins, & &1.vcpu)

    check(
      errors,
      :tuning_vcpu_pins,
      Enum.all?(t.vcpu_pins, &(&1.vcpu in 0..(vcpus - 1)//1 and cpuset(&1.host_cpus) != :error)) and
        ids == Enum.uniq(ids),
      "each entry needs a vCPU number below #{vcpus}, once, and a CPU list like 4-7"
    )
  end

  defp iothreads(errors, t) do
    ids = Enum.map(t.iothread_pins, & &1.iothread)

    errors
    |> check(:tuning_iothreads, t.iothreads in 0..64, "between 0 and 64")
    |> check(
      :tuning_iothread_pins,
      Enum.all?(
        t.iothread_pins,
        &(&1.iothread in 1..t.iothreads//1 and cpuset(&1.host_cpus) != :error)
      ) and ids == Enum.uniq(ids),
      "each entry needs an I/O thread from 1 to the number of I/O threads, once, and a CPU list"
    )
  end

  defp numa(errors, %{numa_cells: []}, _vcpus, _memory), do: errors

  defp numa(errors, %{numa_cells: cells}, vcpus, memory) do
    sets = Enum.map(cells, &cpuset(&1.vcpus))
    ids = Enum.map(cells, & &1.id)

    covered? =
      Enum.all?(sets, &is_list/1) and
        Enum.sort(List.flatten(sets)) == Enum.to_list(0..(vcpus - 1)//1)

    errors
    |> check(
      :tuning_numa_cells,
      ids == Enum.uniq(ids) and Enum.all?(ids, &(&1 >= 0)),
      "cell ids must be unique numbers"
    )
    |> check(
      :tuning_numa_cells,
      covered?,
      "the cells' vCPUs must cover every vCPU (0-#{vcpus - 1}) exactly once"
    )
    |> check(
      :tuning_numa_cells,
      Enum.all?(cells, &(is_nil(&1.host_node) or &1.host_node >= 0)) and
        Enum.sum(Enum.map(cells, & &1.memory_bytes)) == memory,
      "the cells' memory must add up to the VM's memory, and a host node is a number"
    )
  end

  defp check(errors, _field, true, _message), do: errors
  defp check(errors, field, _false, message), do: Map.put_new(errors, field, message)

  @doc """
  A libvirt cpuset ("4", "4-7", "4,6,8-9") as sorted CPU numbers, or `:error`. The exclusion
  syntax (`^3`) is refused, as the agent does: a pin should say what it wants.
  """
  @spec cpuset(term()) :: [non_neg_integer()] | :error
  def cpuset(s) when is_binary(s) do
    sets =
      for part <- String.split(String.trim(s), ",") do
        case String.split(String.trim(part), "-") do
          [a] -> range(a, a)
          [a, b] -> range(a, b)
          _ -> :error
        end
      end

    if :error in sets,
      do: :error,
      else: sets |> List.flatten() |> Enum.uniq() |> Enum.sort()
  end

  def cpuset(_), do: :error

  defp range(a, b) do
    with {from, ""} when from >= 0 <- Integer.parse(a),
         {to, ""} when to >= from and to - from <= 4096 <- Integer.parse(b) do
      Enum.to_list(from..to)
    else
      _ -> :error
    end
  end

  defp pins(list, key, field) when is_list(list) do
    for %{} = p <- list do
      p = Map.new(p, fn {k, v} -> {to_string(k), v} end)
      %{field => int(p[key], -1), host_cpus: text(p["host_cpus"])}
    end
  end

  defp pins(_, _key, _field), do: []

  defp cells(list) when is_list(list) do
    for %{} = c <- list do
      c = Map.new(c, fn {k, v} -> {to_string(k), v} end)

      %{
        id: int(c["id"], -1),
        vcpus: text(c["vcpus"]),
        memory_bytes: cell_memory(c),
        host_node: if(c["host_node"] in [nil, ""], do: nil, else: int(c["host_node"], -1))
      }
    end
  end

  defp cells(_), do: []

  defp cell_memory(%{"memory_bytes" => bytes}) when bytes != nil, do: int(bytes)
  defp cell_memory(c), do: int(c["memory_mib"]) * 1_048_576

  defp text(v) when is_binary(v), do: String.trim(v)
  defp text(_), do: ""

  # Missing or blank is `default`; anything else that is not a whole number is -1, which the
  # checks refuse.
  defp int(v, default \\ 0)
  defp int(nil, default), do: default
  defp int(v, _default) when is_integer(v), do: v

  defp int(v, default) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} -> n
      _ -> if String.trim(v) == "", do: default, else: -1
    end
  end

  defp int(_, _default), do: -1

  defp bool(v) when v in [true, "true", "on", "1"], do: true
  defp bool(_), do: false
end
