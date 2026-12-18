defmodule SvmmScheduler.ReservationsTest do
  use ExUnit.Case, async: true

  alias SvmmScheduler.Reservations

  @now ~U[2026-12-17 12:00:00Z]

  defp hold(opts \\ []) do
    %{
      host_uuid: Keyword.get(opts, :host, "h"),
      bytes: Keyword.get(opts, :bytes, 10),
      command_id: Keyword.get(opts, :id, "c"),
      at: DateTime.add(@now, -Keyword.get(opts, :age, 0))
    }
  end

  defp done(seconds_ago, vm_uuid \\ "vm") do
    fn _ ->
      %{
        status: :ok,
        result: %{data: %{"vm_uuid" => vm_uuid}},
        completed_at: DateTime.add(@now, -seconds_ago)
      }
    end
  end

  test "holds add up per host" do
    holds = [hold(), hold(bytes: 5, id: "d"), hold(host: "g", bytes: 1)]

    assert Reservations.totals(holds, fn _ -> %{status: :pending} end, [], @now) ==
             %{"h" => 15, "g" => 1}
  end

  test "an unknown, failed or timed out command holds nothing" do
    for status <- [nil, %{status: :error}, %{status: :timeout}] do
      assert Reservations.totals([hold()], fn _ -> status end, [], @now) == %{}
    end
  end

  test "a done command holds until its VM is reported, at most 2 minutes" do
    assert Reservations.totals([hold(age: 100)], done(90), [], @now) == %{"h" => 10}
    assert Reservations.totals([hold(age: 100)], done(90), [%{uuid: "vm"}], @now) == %{}
    assert Reservations.totals([hold(age: 200)], done(121), [], @now) == %{}
    # Another VM showing up does not end it.
    assert Reservations.totals([hold()], done(1), [%{uuid: "other"}], @now) == %{"h" => 10}
  end

  test "a VM with the same uuid on another agent does not end a hold" do
    held = Map.put(hold(), :agent_id, "a1")

    assert Reservations.totals([held], done(1), [%{agent_id: "a2", uuid: "vm"}], @now) == %{
             "h" => 10
           }

    assert Reservations.totals([held], done(1), [%{agent_id: "a1", uuid: "vm"}], @now) == %{}
  end

  test "an arity 2 place gets the VMs the holds were pruned with" do
    me = self()

    assert {:error, :nope} =
             Reservations.reserve(1, fn totals, vms ->
               send(me, {:placed, totals, vms})
               {:error, :nope}
             end)

    assert_received {:placed, %{}, vms} when is_list(vms)
  end

  test "any hold older than 15 minutes is dropped" do
    pending = fn _ -> %{status: :pending} end
    assert Reservations.totals([hold(age: 15 * 60)], pending, [], @now) == %{"h" => 10}
    assert Reservations.totals([hold(age: 15 * 60 + 1)], pending, [], @now) == %{}
  end

  @tag capture_log: true
  test "a create that raises or exits keeps the other holds" do
    id = "keep-#{System.unique_integer([:positive])}"

    # A pending command keeps its hold; it must survive the failures below.
    Svmm.Agents.Commands.track(
      %Svmm.Agents.Command{id: id, action: :ping, params: %{}},
      "keep-agent"
    )

    {:ok, _} = Reservations.reserve(7, fn _ -> {:ok, %{id: id, host_uuid: "keep-host"}} end)

    assert {:error, :placement_failed} = Reservations.reserve(1, fn _ -> raise "boom" end)
    assert {:error, :placement_failed} = Reservations.reserve(1, fn _ -> exit(:timeout) end)
    assert Reservations.reserved()["keep-host"] == 7
  end
end
