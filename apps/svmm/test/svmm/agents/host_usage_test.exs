defmodule Svmm.Agents.HostUsageTest do
  use ExUnit.Case, async: true

  alias Svmm.Agents.HostUsage

  @now ~U[2027-01-01 12:00:00Z]

  defp put(agent, total, idle, now \\ @now) do
    HostUsage.put(
      agent,
      %{
        observed_at: nil,
        cpu_total_ns: total,
        cpu_idle_ns: idle,
        memory_total_bytes: 1000,
        memory_available_bytes: 400
      },
      now
    )

    HostUsage.get(agent, now)
  end

  test "two reports make a percentage, a reboot starts again" do
    agent = "host-usage-#{System.unique_integer([:positive])}"
    assert HostUsage.get(agent, @now) == nil

    assert %{cpu_percent: nil, memory_used_bytes: 600, observed_at: @now} = put(agent, 1000, 900)
    assert %{cpu_percent: 25.0} = put(agent, 1400, 1200)
    # The idle counter may go back a little, and there may be no time between two reports.
    assert %{cpu_percent: 100.0} = put(agent, 1500, 1190)
    assert %{cpu_percent: nil} = put(agent, 1500, 1190)
    assert %{cpu_percent: nil} = put(agent, 10, 5)

    assert HostUsage.get(agent, DateTime.add(@now, 60))
    assert HostUsage.get(agent, DateTime.add(@now, 61)) == nil

    # After a silence the average of that time is not the use of now.
    assert %{cpu_percent: nil} = put(agent, 9000, 20, DateTime.add(@now, 3600))
  end
end
