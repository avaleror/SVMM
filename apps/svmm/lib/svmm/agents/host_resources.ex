defmodule Svmm.Agents.HostResources do
  @moduledoc """
  Runtime layer: the virtual networks and storage pools of each agent connection, as
  last reported, in memory only.

  They are kept per connection (agent), not per host: a system and a session libvirt
  of one machine have different networks and pools. Each report replaces the previous
  one, so what was removed on the host disappears. Capacity and state change all the
  time and agents report again after every reconnect, which is why they are not
  persisted in the topology.
  """

  @table __MODULE__

  # One agent can report this much, and no more is kept: every open Networks page reads all of it.
  @max_networks 256
  @max_pools 256
  @max_devices 1024
  @max_interfaces 512

  @type t :: %{
          networks: [map()],
          pools: [map()],
          devices: [map()],
          interfaces: [map()],
          topology: map() | nil,
          default_route: map() | nil,
          reported_at: DateTime.t()
        }

  @doc """
  Stores a report: `%{networks: [map()], pools: [map()]}`, and the host's `devices` (PCI) and its
  own network `interfaces` when the agent sends them (see `Svmm.Grpc.Payload` for the fields).
  """
  @spec put(String.t(), map(), DateTime.t()) :: :ok
  def put(agent_id, %{networks: networks, pools: pools} = report, now \\ DateTime.utc_now()) do
    entry = %{
      networks: Enum.take(networks, @max_networks),
      pools: Enum.take(pools, @max_pools),
      devices: report |> Map.get(:devices, []) |> Enum.take(@max_devices),
      interfaces: report |> Map.get(:interfaces, []) |> Enum.take(@max_interfaces),
      topology: Map.get(report, :topology),
      default_route: Map.get(report, :default_route),
      reported_at: now
    }

    :ets.insert(@table, {agent_id, entry})
    :ok
  end

  @doc "The last report of a connection, or `nil` when it has not sent one."
  @spec get(String.t()) :: t() | nil
  def get(agent_id) do
    case :ets.lookup(@table, agent_id) do
      [{_agent, report}] -> report
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec delete(String.t()) :: :ok
  def delete(agent_id) do
    :ets.delete(@table, agent_id)
    :ok
  end
end
