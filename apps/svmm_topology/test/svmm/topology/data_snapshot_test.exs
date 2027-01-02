defmodule Svmm.Topology.DataSnapshotTest do
  @moduledoc """
  Upgrades must keep working on the data a released version wrote (architecture §24.1).

  `test/fixtures/data/<release>.etf` is what a release keeps in EKV under `topology/`: a list of
  `{key, value}` made by the code of that release from a small, realistic topology. Every test
  below loads each snapshot into an empty store, runs the migrations of the current code and reads
  the result through the public API. A release that changes how something is stored adds a
  migration (`Svmm.Topology.Migrations`), a new snapshot (the command below) and keeps the old
  ones, so every supported older release is migrated in CI.

  Make the snapshot of the release you are preparing (its data version is whatever the code writes):

      SNAPSHOT=0.12.0 mix test apps/svmm_topology/test/svmm/topology/data_snapshot_test.exs

  from `SVMM/`, or `SNAPSHOT=0.12.0 mix test test/svmm/topology/data_snapshot_test.exs` in the app.
  Other parts of EKV (`auth/`, `workloads/`) have no migration yet; a migration that rewrites them
  adds their prefix to `@prefixes` and populates them in `populate/0`.
  """
  use ExUnit.Case, async: false

  alias Svmm.Topology
  alias Svmm.Topology.Migrations

  @prefixes ["topology/"]
  @dir Path.expand("../../fixtures/data", __DIR__)
  @version_key "topology/meta/data_version"

  setup do
    # The releases run with the Default cluster; the test environment turns it off.
    previous = Application.get_env(:svmm_topology, :default_cluster)
    Application.put_env(:svmm_topology, :default_cluster, true)
    wipe()

    on_exit(fn ->
      wipe()

      if previous == nil,
        do: Application.delete_env(:svmm_topology, :default_cluster),
        else: Application.put_env(:svmm_topology, :default_cluster, previous)
    end)

    :ok
  end

  defp wipe do
    for prefix <- @prefixes, {key, _v, _vsn} <- Enum.to_list(EKV.scan(:topology_test, prefix)) do
      EKV.delete(:topology_test, key)
    end
  end

  defp dump do
    for prefix <- @prefixes,
        {key, value, _vsn} <- Enum.to_list(EKV.scan(:topology_test, prefix)) do
      {key, value}
    end
    |> Enum.sort()
  end

  defp load(entries),
    do: for({key, value} <- entries, do: :ok = EKV.put(:topology_test, key, value))

  defp snapshots do
    for path <- Path.wildcard(Path.join(@dir, "*.etf")) do
      {Path.basename(path, ".etf"), path |> File.read!() |> :erlang.binary_to_term()}
    end
  end

  if release = System.get_env("SNAPSHOT") do
    @now ~U[2027-01-02 12:00:00Z]

    # The topology of the snapshots: two clusters (the Default one and Production), a system agent with
    # two VMs, a session agent on another host, and an agent whose libvirt never worked.
    defp populate do
      host = fn uuid, extra ->
        Map.merge(
          %{
            uuid: uuid,
            hostname: "kvm-" <> uuid,
            os: %{name: "linux", version: "openSUSE Leap 16.0", kernel: "6.12"},
            cpu_model: "EPYC",
            cpu_generation: "EPYC-Rome",
            cpu_vendor: "AMD",
            cpu_count: 16,
            memory_bytes: 64 * 1024 * 1024 * 1024,
            nics: [%{name: "eno1", mac: "aa:bb", link_up: true, addresses: ["10.0.0.2/24"]}],
            capabilities: %{libvirt_version: "11.0.0", hardware_virtualization: true}
          },
          extra
        )
      end

      registration = fn type, user, uuid ->
        %{
          connection_type: type,
          user: user,
          agent_version: "0.11.0",
          proto_version: "0.14.0",
          supported_commands: ["io.svmm.command.ping.v1"],
          host: host.(uuid, %{})
        }
      end

      :ok = Topology.register("svma-kvm1", registration.(:system, "", "host-1"), @now)
      :ok = Topology.register("svma-kvm2-alice", registration.(:session, "alice", "host-2"), @now)

      :ok =
        Topology.register(
          "svma-broken",
          %{
            connection_type: :system,
            user: "",
            agent_version: "0.11.0",
            host: nil,
            libvirt_error: "no libvirt"
          },
          @now
        )

      {:ok, cluster} = Topology.create_cluster("Production", require_vhostmd: false)
      :ok = Topology.assign_host("host-1", cluster.id)

      for n <- 1..2 do
        {:ok, _} =
          Topology.put_vm(
            "svma-kvm1",
            %{
              uuid: "vm-#{n}",
              name: "web-#{n}",
              vcpus: 2,
              memory_bytes: 2_147_483_648,
              xml: "<domain><name>web-#{n}</name></domain>"
            },
            @now
          )
      end

      {:ok, _} =
        Topology.put_vm(
          "svma-kvm2-alice",
          %{uuid: "vm-3", name: "dev", vcpus: 1, memory_bytes: 1_073_741_824, xml: "<domain/>"},
          @now
        )

      :ok = Migrations.run()
    end

    test "writes the snapshot of #{release}" do
      populate()
      File.mkdir_p!(@dir)
      path = Path.join(@dir, "#{unquote(release)}.etf")
      File.write!(path, :erlang.term_to_binary(dump(), compressed: 6))
      IO.puts("wrote #{path} (data version #{Migrations.stored()})")
    end
  end

  test "there is a snapshot, and the newest one is of the current data version" do
    snapshots = snapshots()
    assert snapshots != [], "no snapshot in #{@dir}; make one (see this file)"

    newest =
      snapshots |> Enum.map(fn {_release, entries} -> version_of(entries) end) |> Enum.max()

    assert newest == Migrations.latest(),
           "the code writes data version #{Migrations.latest()} but the newest snapshot is " <>
             "#{newest}: make the snapshot of this release (see this file)"
  end

  for path <- Path.wildcard(Path.join(@dir, "*.etf")), release = Path.basename(path, ".etf") do
    test "the data of #{release} is read and migrated by this code" do
      {_, entries} = List.keyfind!(snapshots(), unquote(release), 0)
      load(entries)

      assert :ok = Migrations.check()
      assert :ok = Migrations.run()
      assert Migrations.stored() == Migrations.latest()

      # What the snapshot holds is still all there, through the public API.
      assert length(Topology.list_hosts()) == 2
      assert length(Topology.list_vms()) == 3
      assert length(Topology.list_connections()) == 3

      assert Enum.map(Topology.list_clusters(), & &1.name) |> Enum.sort() == [
               "Default",
               "Production"
             ]

      assert %{hostname: "kvm-host-1", cluster_id: cluster} = Topology.get_host("host-1")
      assert Topology.get_cluster(cluster).name == "Production"
      assert Topology.get_host("host-2").cluster_id == Topology.default_cluster_id()
      assert %{name: "web-1", vcpus: 2} = Topology.get_vm("svma-kvm1", "vm-1")

      assert %{connection_type: :session, user: "alice"} =
               Topology.get_connection("svma-kvm2-alice")

      assert %{libvirt_status: :unavailable} = Topology.get_connection("svma-broken")
      assert %{clusters: clusters} = Topology.report()
      assert length(clusters) == 3

      # Running it again changes nothing.
      before = dump()
      assert :ok = Migrations.run()
      assert dump() == before
    end

    test "code older than the data of #{release} refuses to start on it" do
      {_, entries} = List.keyfind!(snapshots(), unquote(release), 0)
      load(entries)
      stored = version_of(entries)
      assert {:error, {:data_too_new, ^stored, older}} = Migrations.check([{0, fn -> :ok end}])
      assert older == 0
    end
  end

  defp version_of(entries), do: entries |> List.keyfind(@version_key, 0) |> elem(1)
end
