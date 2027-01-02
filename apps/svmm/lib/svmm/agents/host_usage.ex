defmodule Svmm.Agents.HostUsage do
  @moduledoc """
  Runtime layer: how much CPU and memory a whole host uses, also outside SVMM, in memory only.

  Works like `Svmm.Agents.VmUsage`: agents report counters every few seconds (`:host_usage`
  events) and two reports make a CPU percentage. The first one has none yet, and neither has the
  first after a reboot or after a silence. A report nobody refreshed for
  `VmUsage.stale_after/0` seconds reads as absent.
  """
  alias Svmm.Agents.VmUsage

  @table __MODULE__

  @type usage :: %{
          cpu_percent: float() | nil,
          memory_total_bytes: non_neg_integer(),
          memory_used_bytes: non_neg_integer(),
          observed_at: DateTime.t()
        }

  @doc "Stores the report of one agent: the two CPU counters, and the total and available memory."
  @spec put(String.t(), map(), DateTime.t()) :: :ok
  def put(agent_id, report, now \\ DateTime.utc_now()) do
    usage = %{
      cpu_percent: cpu_percent(fresh(agent_id, now), report),
      memory_total_bytes: report.memory_total_bytes,
      memory_used_bytes: max(report.memory_total_bytes - report.memory_available_bytes, 0),
      observed_at: report.observed_at || now
    }

    counters = Map.take(report, [:cpu_total_ns, :cpu_idle_ns])
    :ets.insert(@table, {agent_id, %{usage: usage, counters: counters, received_at: now}})
    :ok
  end

  @doc "The latest usage of the host of this agent, or `nil` when it was not reported lately."
  @spec get(String.t(), DateTime.t()) :: usage() | nil
  def get(agent_id, now \\ DateTime.utc_now()) do
    with %{usage: usage} <- fresh(agent_id, now), do: usage
  end

  defp cpu_percent(nil, _report), do: nil

  # The kernel may take back a little of the time it counted as waiting for I/O.
  defp cpu_percent(%{counters: before}, report) do
    total = report.cpu_total_ns - before.cpu_total_ns
    idle = max(report.cpu_idle_ns - before.cpu_idle_ns, 0)
    if total > 0, do: 100.0 * max(total - idle, 0) / total
  end

  defp fresh(agent_id, now) do
    with [{_id, entry}] <- :ets.lookup(@table, agent_id),
         true <- DateTime.diff(now, entry.received_at) <= VmUsage.stale_after() do
      entry
    else
      _ -> nil
    end
  end
end
