defmodule Svmm.Agents.VmTuningTest do
  use ExUnit.Case, async: true

  alias Svmm.Agents.{VmSpec, VmTuning}

  @gib 1_073_741_824

  defp spec(tuning, overrides \\ %{}) do
    VmSpec.normalize(
      Map.merge(
        %{name: "sap", memory_bytes: 16 * @gib, vcpus: 8, disk_kind: :none, source_kind: :pxe},
        Map.put(overrides, :tuning, tuning)
      )
    )
  end

  defp errors(tuning, overrides \\ %{}) do
    assert {:error, e} = spec(tuning, overrides)
    e
  end

  test "no tuning, or an empty one, is nil" do
    assert {:ok, %{tuning: nil}} = spec(nil)
    assert {:ok, %{tuning: nil}} = spec(%{})
    assert {:ok, %{tuning: nil}} = spec(%{"sockets" => "", "locked_memory" => "false"})
  end

  test "a full SAP tuning, with string keys as from JSON" do
    raw = %{
      "sockets" => 1,
      "cores" => 4,
      "threads" => 2,
      "vcpu_pins" => [%{"vcpu" => 0, "host_cpus" => "4"}, %{"vcpu" => 1, "host_cpus" => "5-6"}],
      "emulator_cpus" => "0-1",
      "iothreads" => 2,
      "iothread_pins" => [%{"iothread" => 1, "host_cpus" => "2"}],
      "numa_cells" => [
        %{"id" => 0, "vcpus" => "0-3", "memory_mib" => 8192, "host_node" => 0},
        %{"id" => 1, "vcpus" => "4-7", "memory_bytes" => 8 * @gib}
      ],
      "hugepage_kib" => 1_048_576,
      "locked_memory" => false,
      "no_balloon" => true,
      "cpu_cache_passthrough" => true,
      "vhostmd" => true
    }

    assert {:ok, %{tuning: t} = spec} = spec(raw)
    assert t.sockets == 1 and t.cores == 4 and t.threads == 2
    assert t.vcpu_pins == [%{vcpu: 0, host_cpus: "4"}, %{vcpu: 1, host_cpus: "5-6"}]
    assert t.iothread_pins == [%{iothread: 1, host_cpus: "2"}]

    assert t.numa_cells == [
             %{id: 0, vcpus: "0-3", memory_bytes: 8 * @gib, host_node: 0},
             %{id: 1, vcpus: "4-7", memory_bytes: 8 * @gib, host_node: nil}
           ]

    assert t.hugepage_kib == 1_048_576 and t.no_balloon and not t.locked_memory and t.vhostmd
    assert VmSpec.valid?(spec)
    assert VmTuning.needs_system?(t)
  end

  test "vhostmd and the vCPU topology alone do not need a system connection" do
    assert {:ok, %{tuning: t}} = spec(%{vhostmd: true, sockets: 2, cores: 2, threads: 2})
    refute VmTuning.needs_system?(t)
    refute VmTuning.needs_system?(nil)
  end

  test "refuses what cannot be right whatever the host" do
    assert %{tuning_topology: _} = errors(%{sockets: 1, cores: 4, threads: 1})
    assert %{tuning_topology: _} = errors(%{sockets: 8})
    assert %{tuning_vcpu_pins: _} = errors(%{vcpu_pins: [%{vcpu: 8, host_cpus: "1"}]})
    assert %{tuning_vcpu_pins: _} = errors(%{vcpu_pins: [%{vcpu: 0, host_cpus: "^1"}]})

    assert %{tuning_vcpu_pins: _} =
             errors(%{vcpu_pins: [%{vcpu: 0, host_cpus: "1"}, %{vcpu: 0, host_cpus: "2"}]})

    assert %{tuning_vcpu_pins: _} = errors(%{vcpu_pins: [%{vcpu: "", host_cpus: "1"}]})
    assert %{tuning_emulator_cpus: _} = errors(%{emulator_cpus: "a-b"})
    assert %{tuning_iothread_pins: _} = errors(%{iothread_pins: [%{iothread: 1, host_cpus: "1"}]})
    assert %{tuning_iothreads: _} = errors(%{iothreads: 100})
    assert %{tuning_hugepage_kib: _} = errors(%{hugepage_kib: 4096})

    assert %{tuning_hugepage_kib: _} =
             errors(%{hugepage_kib: 1_048_576}, %{memory_bytes: @gib + 4096})

    assert %{tuning: _} = errors("nope")
  end

  test "NUMA cells must cover every vCPU and all the memory once" do
    cell = fn id, cpus, gib -> %{id: id, vcpus: cpus, memory_mib: gib * 1024} end

    assert {:ok, _} = spec(%{numa_cells: [cell.(0, "0-3", 8), cell.(1, "4-7", 8)]})
    assert %{tuning_numa_cells: _} = errors(%{numa_cells: [cell.(0, "0-3", 16)]})
    assert %{tuning_numa_cells: _} = errors(%{numa_cells: [cell.(0, "0-7", 4)]})

    assert %{tuning_numa_cells: _} =
             errors(%{numa_cells: [cell.(0, "0-4", 8), cell.(1, "4-7", 8)]})

    assert %{tuning_numa_cells: _} =
             errors(%{numa_cells: [cell.(0, "0-3", 8), cell.(0, "4-7", 8)]})
  end

  test "the tuning waits for valid vCPUs and memory" do
    assert {:error, e} = spec(%{sockets: 2}, %{vcpus: 0})
    assert Map.has_key?(e, :vcpus) and not Map.has_key?(e, :tuning_topology)
  end

  test "cpuset" do
    assert VmTuning.cpuset("4") == [4]
    assert VmTuning.cpuset("4-7, 6,9") == [4, 5, 6, 7, 9]
    assert VmTuning.cpuset("") == :error
    assert VmTuning.cpuset("3-1") == :error
    assert VmTuning.cpuset("1-2-3") == :error
    assert VmTuning.cpuset(5) == :error
  end

  test "locked memory is refused together with huge pages, and fine on its own" do
    both = %{"hugepage_kib" => 2048, "locked_memory" => true}
    assert {:error, %{tuning_locked_memory: text}} = spec(both)
    assert text =~ "never swapped"

    assert {:ok, %{tuning: %{locked_memory: true, hugepage_kib: 0}}} =
             spec(%{"locked_memory" => true})

    assert {:ok, %{tuning: %{locked_memory: false, hugepage_kib: 2048}}} =
             spec(%{"hugepage_kib" => 2048})
  end
end
