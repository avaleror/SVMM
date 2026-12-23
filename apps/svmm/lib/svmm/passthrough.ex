defmodule Svmm.Passthrough do
  @moduledoc """
  Which host PCI devices a new VM gets (VFIO passthrough, SVMM_ARCHITECTURE.md §23.7).

  A VM asks for devices in one of two ways, and may use both:

    * **by address** (`host_devices`, `["0000:41:00.0"]`): that device of the host, for a VM that
      lives on one host (a pinned workload);
    * **by kind** (`device_requests`, `[%{vendor_id: "10de", product_id: "2684", count: 1}]`):
      that many free devices of that vendor (and product, when given) on whichever host the
      scheduler chooses, for a cluster-managed VM. `product_id` `""` takes any product of the vendor.

  The devices come from the host's report (`HostResources.devices`, with `assignable` and the
  reason when not). A device is free when no VM on the host holds it (`Svmm.HostClaims`).
  A device's whole IOMMU group goes to the VM together (VFIO refuses a group whose other devices
  still have host drivers), so each pick brings the rest of its group along, except PCI bridges;
  every device brought along must be assignable and free as well.

  Passthrough needs an agent that knows `VmSpec.host_devices` (svmm-agent 0.6.0 or later, or a
  development build): an older one would create the VM without the devices.
  """

  @bridge_class "0x0604"
  @min_agent {0, 6, 0}

  @type request :: %{vendor_id: String.t(), product_id: String.t(), count: pos_integer()}

  @doc "True when the VM asks for any device."
  @spec wanted?([String.t()], [request()]) :: boolean()
  def wanted?(addresses, requests), do: addresses != [] or requests != []

  @doc """
  The PCI devices of `host` (a `Svmm.Inventory` host map), from the first connection that reported
  them; `nil` when none did.
  """
  @spec devices(map()) :: [map()] | nil
  def devices(%{connections: connections}) do
    Enum.find_value(connections, fn
      %{resources: %{devices: [_ | _] = devices}} -> devices
      _ -> nil
    end)
  end

  def devices(_host), do: nil

  @doc "True when the agent of `connection` builds `<hostdev>` from `VmSpec.host_devices`."
  @spec agent_supports?(map() | nil) :: boolean()
  def agent_supports?(%{agent_version: version}) when is_binary(version) do
    case Version.parse(String.trim_leading(version, "v")) do
      {:ok, v} -> {v.major, v.minor, v.patch} >= @min_agent
      :error -> version == "dev"
    end
  end

  def agent_supports?(_connection), do: false

  @doc """
  The addresses `host` gives a VM that asks for `addresses` and `requests`, with every IOMMU group
  completed, or the reason it cannot. `taken` are the addresses other VMs on the host hold.
  """
  @spec resolve(map(), [String.t()], [request()], MapSet.t(String.t())) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def resolve(host, addresses, requests, taken) do
    case devices(host) do
      nil ->
        {:error, "The host has not reported its PCI devices."}

      devices ->
        by_address = Map.new(devices, &{String.downcase(&1.address), &1})

        with {:ok, chosen} <- explicit(addresses, by_address, taken),
             {:ok, chosen} <- by_kind(requests, devices, taken, chosen) do
          complete_groups(chosen, devices, taken)
        end
    end
  end

  defp explicit(addresses, by_address, taken) do
    Enum.reduce_while(addresses, {:ok, []}, fn address, {:ok, acc} ->
      address = String.downcase(address)

      case usable(Map.get(by_address, address), address, taken) do
        :ok -> {:cont, {:ok, acc ++ [address]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp usable(nil, address, _taken), do: {:error, "The host has no PCI device #{address}."}

  defp usable(device, address, taken) do
    cond do
      MapSet.member?(taken, address) ->
        {:error, "Host device #{address} is given to another VM."}

      Map.get(device, :assignable) != true ->
        {:error, "Host device #{address} cannot be given to a VM: #{reason(device)}."}

      true ->
        :ok
    end
  end

  defp reason(%{assignable: false, assignable_reason: r}) when r not in [nil, ""], do: r
  defp reason(%{assignable: false}), do: "the host reports it as not assignable"
  defp reason(_device), do: "the host does not say whether it can (no IOMMU information)"

  defp by_kind(requests, devices, taken, chosen) do
    Enum.reduce_while(requests, {:ok, chosen}, fn req, {:ok, acc} ->
      free =
        devices
        |> Enum.filter(&(matches?(&1, req) and Map.get(&1, :assignable) == true))
        |> Enum.map(&String.downcase(&1.address))
        |> Enum.reject(&(MapSet.member?(taken, &1) or &1 in acc))
        |> Enum.sort()

      if length(free) >= req.count,
        do: {:cont, {:ok, acc ++ Enum.take(free, req.count)}},
        else: {:halt, {:error, short_text(req, length(free))}}
    end)
  end

  defp matches?(device, %{vendor_id: v, product_id: p}),
    do:
      String.downcase(device.vendor_id || "") == String.downcase(v) and
        (p in [nil, ""] or String.downcase(device.product_id || "") == String.downcase(p))

  defp short_text(%{vendor_id: v, product_id: p, count: n}, free) do
    kind = if p in [nil, ""], do: "vendor #{v}", else: "#{v}:#{p}"

    "The host has #{free} free assignable #{kind} #{if free == 1, do: "device", else: "devices"}; the VM needs #{n}."
  end

  defp complete_groups(chosen, devices, taken) do
    Enum.reduce_while(chosen, {:ok, chosen}, fn address, {:ok, acc} ->
      device = Enum.find(devices, &(String.downcase(&1.address) == address))

      members =
        devices
        |> Enum.filter(&(&1.iommu_group == device.iommu_group and &1.iommu_group >= 0))
        |> Enum.reject(&String.starts_with?(&1.class || "", @bridge_class))
        |> Enum.map(&String.downcase(&1.address))
        |> Enum.reject(&(&1 in acc))

      case Enum.find_value(members, &group_problem(&1, devices, taken, address)) do
        nil -> {:cont, {:ok, acc ++ Enum.sort(members)}}
        text -> {:halt, {:error, text}}
      end
    end)
  end

  defp group_problem(member, devices, taken, address) do
    device = Enum.find(devices, &(String.downcase(&1.address) == member))

    case usable(device, member, taken) do
      :ok ->
        nil

      {:error, text} ->
        "Host device #{address} shares its IOMMU group with #{member}, which goes to the VM with it. " <>
          text
    end
  end
end
