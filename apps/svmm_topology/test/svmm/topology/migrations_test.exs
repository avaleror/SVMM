defmodule Svmm.Topology.MigrationsTest do
  use ExUnit.Case, async: false

  alias Svmm.Topology.Migrations

  @key "topology/meta/data_version"

  setup do
    EKV.delete(:topology_test, @key)
    on_exit(fn -> EKV.delete(:topology_test, @key) end)
    :ok
  end

  defp counting(n) do
    test = self()
    for v <- 1..n, do: {v, fn -> send(test, {:ran, v}) end}
  end

  test "the data version starts at 0 and the latest is the last migration" do
    assert Migrations.stored() == 0
    assert Migrations.latest(counting(3)) == 3
    assert Migrations.latest([]) == 0
  end

  test "run applies the pending migrations in order and stores the version" do
    assert :ok = Migrations.run(counting(3))
    assert_received {:ran, 1}
    assert_received {:ran, 2}
    assert_received {:ran, 3}
    assert Migrations.stored() == 3
  end

  test "run skips what is done and is repeatable" do
    EKV.put(:topology_test, @key, 2)
    assert :ok = Migrations.run(counting(3))
    refute_received {:ran, 1}
    refute_received {:ran, 2}
    assert_received {:ran, 3}
    assert :ok = Migrations.run(counting(3))
    refute_received {:ran, 3}
  end

  test "a failing migration keeps the version of the last one that finished" do
    migrations = [{1, fn -> :ok end}, {2, fn -> raise "boom" end}]
    assert_raise RuntimeError, fn -> Migrations.run(migrations) end
    assert Migrations.stored() == 1
  end

  test "data newer than the code is refused and nothing runs" do
    EKV.put(:topology_test, @key, 4)
    assert {:error, {:data_too_new, 4, 3}} = Migrations.run(counting(3))
    assert {:error, {:data_too_new, 4, 3}} = Migrations.check(counting(3))
    refute_received {:ran, _}
    assert Migrations.stored() == 4
    assert Migrations.message({:data_too_new, 4, 3}) =~ "data version 4"
  end

  test "the real migrations run on empty data" do
    assert :ok = Migrations.run()
    assert Migrations.stored() == Migrations.latest()
  end
end
