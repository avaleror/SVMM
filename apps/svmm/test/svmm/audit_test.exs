defmodule Svmm.AuditTest do
  use ExUnit.Case, async: false

  alias Svmm.Audit

  # Other apps' tests leave audit entries in the same store: start from nothing, and leave nothing.
  setup do
    clean = fn ->
      for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "audit/")),
          do: EKV.delete(:svmm_cluster, key)
    end

    clean.()
    on_exit(clean)
  end

  test "entries come back newest first and can be filtered" do
    now = DateTime.utc_now()
    Audit.record(%{at: DateTime.add(now, -2), actor: "a", action: "vm.delete", outcome: :ok})
    Audit.record(%{at: DateTime.add(now, -1), actor: "b", action: "vm.start", outcome: :denied})
    Audit.record(%{at: now, actor: "a", action: "user.create"})

    assert Enum.map(Audit.list(), & &1.action) == ["user.create", "vm.start", "vm.delete"]
    assert Enum.map(Audit.list(actor: "a"), & &1.action) == ["user.create", "vm.delete"]
    assert Enum.map(Audit.list(action: "vm."), & &1.actor) == ["b", "a"]
    assert [%{actor: "b"}] = Audit.list(outcome: :denied)
    assert length(Audit.list(limit: 1)) == 1
  end

  test "defaults are filled in" do
    Audit.record(%{action: "x"})
    assert [%{actor: nil, via: :none, outcome: :ok, detail: %{}}] = Audit.list()
  end

  test "prune drops what is older than the retention" do
    now = DateTime.utc_now()
    Audit.record(%{at: DateTime.add(now, -400 * 86_400), action: "old"})
    Audit.record(%{at: now, action: "new"})
    Audit.prune(now)
    assert Enum.map(Audit.list(), & &1.action) == ["new"]
  end

  describe "what nobody in particular was refused" do
    setup do
      :ets.delete_all_objects(Audit)
      :ok
    end

    defp refuse(source, now, target \\ "/x"),
      do:
        Audit.record_anonymous(
          {:api, source},
          %{action: "http.get", remote_ip: "ip", target: target},
          now
        )

    test "has an entry at 1, 10, 100... times, for each group and hour" do
      now = ~U[2027-01-01 12:00:00.000000Z]
      for s <- 1..150, do: refuse(:a, DateTime.add(now, s), "/#{s}")
      refuse(:b, DateTime.add(now, 200))
      refuse(:a, DateTime.add(now, 3600))

      assert [next_hour, b, a100, a10, a1] = Audit.list()

      # Each one is about its own request.
      for {entry, n} <- [{a1, 1}, {a10, 10}, {a100, 100}],
          do: assert(entry.at == DateTime.add(now, n) and entry.target == "/#{n}")

      assert Enum.map([a1, a10, a100], & &1.detail) == [%{}, %{times: 10}, %{times: 100}]
      assert b.detail == %{} and next_hour.detail == %{}
    end

    test "has a limit of entries in an hour, also with requests at the same time" do
      now = ~U[2027-01-01 12:00:00.000000Z]

      1..2_000
      |> Task.async_stream(&refuse({:ip, &1}, now), max_concurrency: 200)
      |> Stream.run()

      # 20 addresses, and the others at 1, 10, 100 and 1000 times.
      {others, alone} = Enum.split_with(Audit.list(limit: 10_000), &(&1.remote_ip == "several"))
      assert length(alone) == 20
      assert Enum.sort(Enum.map(others, & &1.detail[:times])) == [10, 100, 1000, nil]
      assert Enum.all?(others, &(&1.target == "several"))

      # Another kind has its own places.
      Audit.record_anonymous({:login, :x}, %{action: "user.login", remote_ip: "ip"}, now)
      assert [%{remote_ip: "ip"}] = Audit.list(action: "user.login")

      # The next hour starts again, and the counts of this one are gone.
      refuse({:ip, 2_000}, DateTime.add(now, 3600))
      assert [%{remote_ip: "ip", target: "/x"} | _] = Audit.list()
      assert :ets.info(Audit, :size) == 2
    end
  end
end
