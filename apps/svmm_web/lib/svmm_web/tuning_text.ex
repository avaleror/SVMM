defmodule SvmmWeb.TuningText do
  @moduledoc """
  The tuning lists of a form as text, and back. A pin list is `"0=4; 1=5-6"` (vCPU 0 on host CPU
  4, vCPU 1 on CPUs 5 and 6; ";" because a CPU list has commas). A NUMA cell list is
  `"0=0-3/16384/0; 1=4-7/16384/1"`: cell 0 holds vCPUs 0-3 and 16384 MiB, bound to host node 0;
  the node is optional.

  Parsing does not judge: an entry it cannot read becomes one that `Svmm.Agents.VmTuning`
  refuses, so the user gets the usual message.
  """

  @doc "Pins as the form shows them."
  @spec format_pins([map()], atom()) :: String.t()
  def format_pins(pins, key),
    do: Enum.map_join(pins, "; ", &"#{Map.fetch!(&1, key)}=#{&1.host_cpus}")

  @doc "Pins from the form text, as `VmTuning.normalize/3` takes them (`key` is `\"vcpu\"` or `\"iothread\"`)."
  @spec parse_pins(String.t() | nil, String.t()) :: [map()]
  def parse_pins(text, key) do
    for entry <- split(text) do
      case String.split(entry, "=", parts: 2) do
        [n, cpus] -> %{key => String.trim(n), "host_cpus" => String.trim(cpus)}
        _ -> %{key => "", "host_cpus" => entry}
      end
    end
  end

  @doc "NUMA cells as the form shows them."
  @spec format_cells([map()]) :: String.t()
  def format_cells(cells), do: Enum.map_join(cells, "; ", &format_cell/1)

  defp format_cell(c) do
    node = if c.host_node, do: "/#{c.host_node}", else: ""
    "#{c.id}=#{c.vcpus}/#{div(c.memory_bytes, 1_048_576)}#{node}"
  end

  @doc "NUMA cells from the form text, as `VmTuning.normalize/3` takes them."
  @spec parse_cells(String.t() | nil) :: [map()]
  def parse_cells(text) do
    for entry <- split(text) do
      with [id, rest] <- String.split(entry, "=", parts: 2),
           [vcpus, mem | node] when length(node) <= 1 <- String.split(rest, "/") do
        %{
          "id" => String.trim(id),
          "vcpus" => String.trim(vcpus),
          "memory_mib" => String.trim(mem),
          "host_node" => node |> List.first("") |> String.trim()
        }
      else
        _ -> %{"id" => "", "vcpus" => entry, "memory_mib" => "", "host_node" => ""}
      end
    end
  end

  defp split(text),
    do:
      for(
        entry <- String.split(text || "", ";", trim: true),
        entry = String.trim(entry),
        entry != "",
        do: entry
      )
end
