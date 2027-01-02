defmodule Svmm.Agents.RuntimeTables do
  @moduledoc """
  Owns the in-memory tables of the runtime layer that have no process of their own:
  `Svmm.Agents.VmStates` (power state), `Svmm.Agents.VmUsage` (CPU and memory use),
  `Svmm.Agents.HostUsage` (the same for the whole host) and
  `Svmm.Agents.HostResources` (virtual networks and storage pools) and `Svmm.Agents.PoolVolumes`
  (the volumes of a pool, when asked for) and `Svmm.Agents.VmAddresses` (IP addresses of the VMs) and `Svmm.Agents.VmSnapshots` (snapshots of the VMs)
  and `Svmm.Audit` (what nobody in particular was refused this hour).

  Those modules are plain functions over public ETS tables, so reads never go through
  a process. A table dies with its owner, which is why one small process owns all of
  them; it does nothing else.
  """
  use GenServer

  @tables [
    Svmm.Agents.VmStates,
    Svmm.Agents.VmUsage,
    Svmm.Agents.HostUsage,
    Svmm.Agents.HostResources,
    Svmm.Agents.PoolVolumes,
    Svmm.Agents.VmAddresses,
    Svmm.Agents.VmSnapshots,
    Svmm.Audit
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    for table <- @tables,
        do: :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

    {:ok, nil}
  end
end
