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
end
