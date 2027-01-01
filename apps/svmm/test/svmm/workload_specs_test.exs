defmodule Svmm.WorkloadSpecsTest do
  use ExUnit.Case, async: false

  alias Svmm.WorkloadSpecs

  @spec_a %{"name" => "web", "memory_mib" => 1024, "vcpus" => 1}

  setup do
    hex = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    {:ok, id: "11111111-1111-4111-8111-#{hex}"}
  end

  test "a delete is invisible, and the next generation follows the last one", %{id: id} do
    {nil, version} = WorkloadSpecs.read(id)
    assert {:ok, %{generation: 1}} = WorkloadSpecs.put(id, @spec_a, "a", nil, version)
    assert id in Enum.map(WorkloadSpecs.list(), & &1.id)

    {_, version} = WorkloadSpecs.read(id)
    assert :ok = WorkloadSpecs.delete(id, version)
    assert WorkloadSpecs.get(id) == nil
    refute id in Enum.map(WorkloadSpecs.list(), & &1.id)

    # A version read before the delete is stale for both writes.
    assert {:error, :generation_mismatch} = WorkloadSpecs.put(id, @spec_a, "a", nil, version)
    assert {:error, :generation_mismatch} = WorkloadSpecs.delete(id, version)

    {nil, version} = WorkloadSpecs.read(id)
    assert {:ok, %{generation: 2}} = WorkloadSpecs.put(id, @spec_a, "a", nil, version)
  end

  test "a write without an answer is unconfirmed, and a later read tells", %{id: id} do
    key = "workload_specs/" <> id
    shards = EKV.Supervisor.get_config(:svmm_cluster).num_shards
    shard = EKV.Replica.shard_name(:svmm_cluster, EKV.Replica.shard_index_for(key, shards))
    {nil, version} = WorkloadSpecs.read(id)

    Application.put_env(:svmm, :workload_write_timeout, 50)
    on_exit(fn -> Application.delete_env(:svmm, :workload_write_timeout) end)
    :sys.suspend(shard)

    try do
      assert {:error, :unconfirmed} = WorkloadSpecs.put(id, @spec_a, "a", nil, version)
    after
      :sys.resume(shard)
    end

    # Now the shard handles the write it was sent: done, or dropped because it is too late.
    _ = :sys.get_state(shard)
    Application.delete_env(:svmm, :workload_write_timeout)
    {current, version} = WorkloadSpecs.read(id)
    next = if current, do: current.generation + 1, else: 1
    assert {:ok, %{generation: ^next}} = WorkloadSpecs.put(id, @spec_a, "a", nil, version)
  end

  test "a pinned workload is in the cluster its host has now, others where they were put", %{
    id: id
  } do
    host = "host-" <> id
    on_exit(fn -> EKV.delete(:svmm_cluster, "topology/hosts/" <> host) end)
    EKV.put(:svmm_cluster, "topology/hosts/" <> host, %{uuid: host, cluster_id: "c1"})

    pinned = Map.put(@spec_a, "placement", %{"pinned" => host})
    {nil, version} = WorkloadSpecs.read(id)
    assert {:ok, %{cluster_id: "c1"}} = WorkloadSpecs.put(id, pinned, "a", "c1", version)

    EKV.put(:svmm_cluster, "topology/hosts/" <> host, %{uuid: host, cluster_id: "c2"})
    assert %{cluster_id: "c2"} = WorkloadSpecs.get(id)
    assert "c2" == Enum.find(WorkloadSpecs.list(), &(&1.id == id)).cluster_id

    {_, version} = WorkloadSpecs.read(id)
    assert {:ok, %{cluster_id: "c1"}} = WorkloadSpecs.put(id, @spec_a, "a", "c1", version)
  end

  test "a field of the wrong type is refused by name, a number as text is not", %{id: id} do
    good = %{"memory_mib" => "1024", "vcpus" => " 2 ", "disk_size_gib" => "20", "vnc" => "off"}
    assert :ok = WorkloadSpecs.check(id, Map.merge(@spec_a, good))
    assert :ok = WorkloadSpecs.check(id, Map.merge(@spec_a, %{"network" => nil, "tuning" => nil}))

    for {key, value} <- [
          {"disk_size_gib", "big"},
          {"memory_mib", 1024.5},
          {"serial", 1},
          {"firmware", "efi"},
          {"disk_kind", 5},
          {"tuning", []},
          {"host_devices", %{}},
          {"device_requests", "10de"}
        ] do
      assert {:error, errors} = WorkloadSpecs.check(id, Map.put(@spec_a, key, value))
      assert Map.keys(errors) == [key]
    end
  end

  test "a spec is at most 64 KiB of JSON", %{id: id} do
    sized = fn n -> Map.put(@spec_a, "tuning", %{"x" => String.duplicate("x", n)}) end
    rest = byte_size(JSON.encode!(sized.(0)))
    assert :ok = WorkloadSpecs.check(id, sized.(64 * 1024 - rest))
    assert {:error, %{"spec" => _}} = WorkloadSpecs.check(id, sized.(64 * 1024 - rest + 1))
  end

  test "a uuid in the spec must be the id", %{id: id} do
    assert :ok = WorkloadSpecs.check(id, Map.put(@spec_a, "uuid", id))
    other = "22222222-2222-4222-8222-222222222222"
    assert {:error, %{"uuid" => _}} = WorkloadSpecs.check(id, Map.put(@spec_a, "uuid", other))
  end
end
