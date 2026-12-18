defmodule SvmmScheduler.ReservationsFailureTest do
  # Suspends the shared command registry, so it cannot run next to other tests.
  use ExUnit.Case, async: false

  alias SvmmScheduler.Reservations

  @tag capture_log: true
  test "holds survive a command registry that does not answer" do
    id = "slow-#{System.unique_integer([:positive])}"
    Svmm.Agents.Commands.track(%Svmm.Agents.Command{id: id, action: :ping, params: %{}}, "a")
    {:ok, _} = Reservations.reserve(4, fn _ -> {:ok, %{id: id, host_uuid: "slow-host"}} end)

    commands = Process.whereis(Svmm.Agents.Commands)
    :sys.suspend(commands)

    try do
      # Pruning reads the command and times out; the holds must stay and the create go on.
      assert {:error, :nope} =
               Reservations.reserve(1, fn totals ->
                 assert totals["slow-host"] == 4
                 {:error, :nope}
               end)
    after
      :sys.resume(commands)
    end

    assert Process.whereis(Reservations) != nil
    assert Reservations.reserved()["slow-host"] == 4
  end
end
