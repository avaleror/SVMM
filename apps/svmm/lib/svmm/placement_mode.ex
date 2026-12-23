defmodule Svmm.PlacementMode do
  @moduledoc """
  Whether a VM is **pinned** to its host or **cluster-managed** (SVMM_ARCHITECTURE.md §23.4,
  §23.7), read from its saved definition.

  A VM is pinned when its definition names resources of one host:

    * `:cpu_pinning` - its vCPUs, emulator or I/O threads are pinned to host CPUs (`<cputune>`);
    * `:numa_binding` - its memory is bound to host NUMA nodes (`<numatune>`);
    * `:host_devices` - it has host PCI devices by address (`<hostdev>`).

  A pinned VM only runs where it is: it is not live migrated, and it is not started on another host
  when its own fails; when its host reboots, libvirt starts it again if its autostart is on. Every
  other VM is cluster-managed: the scheduler may place it on any host of its cluster that can take
  it. Huge pages, locked memory, `host-passthrough` and the vhostmd channel do not pin a VM: another
  host can give them too, and the scheduler checks that it does.

  A cluster-managed VM that needs PCI devices asks for them by kind when it is created
  (`device_requests`, `Svmm.Passthrough`); its definition then has the addresses of the host
  chosen, so it reads as pinned here until the workload store (§23.1) keeps the request itself.
  """

  alias Svmm.HostClaims

  @type reason :: :cpu_pinning | :numa_binding | :host_devices
  @type t :: %{mode: :pinned | :cluster, reasons: [reason()], held: map()}

  @doc """
  The placement mode of a domain XML, why, and what the VM holds on its host
  (`Svmm.HostClaims.summary/1`).
  """
  @spec of(String.t() | nil) :: t()
  def of(xml) do
    claim = HostClaims.from_xml(xml)

    reasons =
      [
        {:cpu_pinning, MapSet.size(claim.vcpu_cpus) + MapSet.size(claim.other_cpus) > 0},
        {:numa_binding, numa_bound?(xml)},
        {:host_devices, MapSet.size(claim.devices) > 0}
      ]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    %{
      mode: if(reasons == [], do: :cluster, else: :pinned),
      reasons: reasons,
      held: HostClaims.summary(claim)
    }
  end

  @doc "A reason, in a few words for the VM page."
  @spec describe(reason(), map()) :: String.t()
  def describe(:cpu_pinning, held) do
    cpus = Enum.reject([held.vcpu_cpus, held.other_cpus], &(&1 == "")) |> Enum.join(", ")
    "pinned to host CPUs #{cpus}"
  end

  def describe(:numa_binding, _held), do: "memory bound to host NUMA nodes"

  def describe(:host_devices, held),
    do:
      "host PCI #{if length(held.devices) == 1, do: "device", else: "devices"} " <>
        Enum.join(held.devices, ", ")

  defp numa_bound?(xml) when is_binary(xml),
    do: Regex.match?(~r{<numatune\b.*?(nodeset=|<memnode\b).*?</numatune>}s, xml)

  defp numa_bound?(_xml), do: false
end
