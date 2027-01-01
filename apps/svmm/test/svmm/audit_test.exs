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

    test "is one entry per group and hour, with how many times" do
      now = ~U[2027-01-01 12:00:00.000000Z]
      for s <- 1..150, do: refuse(:a, DateTime.add(now, s))
      refuse(:b, DateTime.add(now, 200))
      refuse(:a, DateTime.add(now, 3600))

      assert [next_hour, b, a] = Audit.list()
      assert a.at == DateTime.add(now, 1) and a.detail == %{times: "100 or more"}
      assert b.detail == %{} and next_hour.detail == %{}
      refute Map.has_key?(a, :suffix)
    end

    test "has a limit of entries in an hour, also with requests at the same time" do
      now = ~U[2027-01-01 12:00:00.000000Z]

      1..2_000
      |> Task.async_stream(&refuse({:ip, &1}, now), max_concurrency: 50)
      |> Stream.run()

      entries = Audit.list(limit: 10_000)
      assert length(entries) in 21..70
      assert Enum.any?(entries, &(&1.remote_ip == "several" and &1.detail[:times]))

      # Another kind does not get lost in that entry.
      Audit.record_anonymous({:login, :x}, %{action: "user.login"}, now)
      assert [%{remote_ip: "several"}] = Audit.list(action: "user.login")
    end
  end
end
