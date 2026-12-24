defmodule Svmm.TopologyTest do
  use ExUnit.Case, async: false

  alias Svmm.Topology

  @now ~U[2026-01-01 12:00:00Z]

  setup do
    on_exit(fn ->
      for prefix <- [
            "topology/hosts/",
            "topology/connections/",
            "topology/vms/",
            "topology/clusters/"
          ],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:topology_test, prefix)) do
        EKV.delete(:topology_test, key)
      end
    end)

    :ok
  end

  defp registration(host, type \\ :system, extra \\ %{}) do
    %{
      connection_type: type,
      user: if(type == :session, do: "alice", else: ""),
      agent_version: "0.2.0",
      host:
        Map.merge(
          %{
            uuid: host,
            hostname: "kvm-" <> host,
            os: %{name: "linux", version: "Fedora 42", kernel: "6.14"},
            cpu_model: "EPYC",
            cpu_generation: "EPYC-Rome",
            cpu_vendor: "AMD",
            cpu_count: 16,
            memory_bytes: 64 * 1024 * 1024 * 1024,
            nics: [%{name: "eno1", mac: "aa:bb", link_up: true, addresses: ["10.0.0.2/24"]}]
          },
          extra
        )
    }
  end

  defp vm(uuid, attrs \\ %{}) do
    Map.merge(
      %{
        uuid: uuid,
        name: "vm-" <> uuid,
        vcpus: 2,
        memory_bytes: 2048,
        xml: "<domain>#{uuid}</domain>"
      },
      attrs
    )
  end

  describe "host capabilities" do
    test "are stored with the host and replaced by the next registration" do
      caps = %{libvirt_version: "10.10.2", hardware_virtualization: true}
      :ok = Topology.register("a1", registration("h1", :system, %{capabilities: caps}), @now)
      assert %{capabilities: ^caps} = Topology.get_host("h1")

      later = %{libvirt_version: "11.0.0", hardware_virtualization: true}
      :ok = Topology.register("a1", registration("h1", :system, %{capabilities: later}), @now)
      assert %{capabilities: ^later} = Topology.get_host("h1")
    end

    test "default to empty for an agent that reports none" do
      :ok = Topology.register("a1", registration("h1"), @now)
      assert %{capabilities: %{}} = Topology.get_host("h1")
    end
  end

  describe "a host belongs to the agent that registered it" do
    test "another system agent claiming the host changes nothing and is refused" do
      :ok = Topology.register("a1", registration("h1", :system, %{cpu_count: 16}), @now)

      assert {:error, :host_claimed} =
               Topology.register("rogue", registration("h1", :system, %{cpu_count: 99}), @now)

      # The host keeps what the first agent said, and the rogue connection has no host.
      assert Topology.get_host("h1").cpu_count == 16
      assert %{host_uuid: nil, refused_uuid: "h1"} = Topology.get_connection("rogue")
      assert Topology.refused?("rogue")
      refute Topology.refused?("a1")

      assert [%{agent_id: "a1"}] =
               Enum.filter(Topology.list_connections(), &(&1.host_uuid == "h1"))
    end

    test "the first agent can register again, and so can a session agent of the machine" do
      :ok = Topology.register("a1", registration("h1"), @now)
      assert :ok = Topology.register("a1", registration("h1"), @now)
      assert :ok = Topology.register("s1", registration("h1", :session), @now)
      # Another user's session agent is another connection, not another claim.
      assert {:error, :host_claimed} = Topology.register("s2", registration("h1", :session), @now)
    end

    test "what the agent says about its connection type does not let it take a host" do
      :ok = Topology.register("a1", registration("h1", :system, %{cpu_count: 16}), @now)

      for type <- [:unknown, :bogus, nil] do
        assert {:error, :host_claimed} =
                 Topology.register("rogue", registration("h1", type, %{cpu_count: 99}), @now)

        assert Topology.refused?("rogue")
        assert Topology.get_host("h1").cpu_count == 16
      end

      # Nor does the type of the holder: a host held by an agent of an unknown kind is not open.
      :ok = Topology.register("a2", registration("h2", :unknown), @now)
      assert {:error, :host_claimed} = Topology.register("rogue", registration("h2"), @now)
    end

    test "a session agent that is new to a known host adds a connection and writes nothing" do
      :ok = Topology.register("a1", registration("h1", :system, %{cpu_count: 16}), @now)

      other = Map.put(registration("h1", :session, %{cpu_count: 99}), :user, "bob")
      assert :ok = Topology.register("ses", other, @now)
      assert %{host_uuid: "h1", connection_type: :session} = Topology.get_connection("ses")
      assert Topology.get_host("h1").cpu_count == 16

      # A host held by a session agent of one user is not rewritten by another user's agent either.
      :ok = Topology.register("s1", registration("h3", :session, %{cpu_count: 8}), @now)
      other = Map.put(registration("h3", :session, %{cpu_count: 99}), :user, "bob")
      assert :ok = Topology.register("s2", other, @now)
      assert Topology.get_host("h3").cpu_count == 8
    end

    test "an administrator can allow the refused agent, which then registers" do
      :ok = Topology.register("a1", registration("h1"), @now)
      {:error, :host_claimed} = Topology.register("a2", registration("h1"), @now)

      assert :ok = Topology.bind("a2", "h1")
      refute Topology.refused?("a2")
      assert :ok = Topology.register("a2", registration("h1"), @now)
      assert %{host_uuid: "h1"} = Topology.get_connection("a2")
      assert {:error, :not_found} = Topology.bind("nobody", "h1")
    end

    test "a host with no connection left can be taken by a new agent" do
      :ok = Topology.register("a1", registration("h1"), @now)
      EKV.delete(:topology_test, "topology/connections/a1")
      assert :ok = Topology.register("a9", registration("h1"), @now)
    end
  end

  describe "a certificate stays with the host it first registered" do
    test "the same agent with another host UUID is refused and keeps its host" do
      :ok = Topology.register("a1", registration("h1", :system, %{cpu_count: 16}), @now)

      assert {:error, :identity_changed} =
               Topology.register("a1", registration("h2", :system, %{cpu_count: 99}), @now)

      # Nothing was taken from it: not the old host, not a new one.
      assert Topology.get_host("h2") == nil
      assert Topology.get_host("h1").cpu_count == 16
      assert %{host_uuid: "h1", refused_uuid: "h2"} = Topology.get_connection("a1")
      assert Topology.refused?("a1")
    end

    test "the host may change its name and its hardware, the UUID stays" do
      :ok =
        Topology.register(
          "a1",
          registration("h1", :system, %{hostname: "old", cpu_count: 8}),
          @now
        )

      assert :ok =
               Topology.register(
                 "a1",
                 registration("h1", :system, %{hostname: "new", cpu_count: 16}),
                 @now
               )

      assert %{hostname: "new", cpu_count: 16} = Topology.get_host("h1")
      refute Topology.refused?("a1")
    end

    test "an administrator can allow the new UUID, and the agent then registers with it" do
      :ok = Topology.register("a1", registration("h1"), @now)
      {:error, :identity_changed} = Topology.register("a1", registration("h2"), @now)

      assert :ok = Topology.bind("a1", "h2")
      assert :ok = Topology.register("a1", registration("h2"), @now)
      assert %{host_uuid: "h2"} = Topology.get_connection("a1")
      refute Topology.refused?("a1")
    end
  end

  describe "system connection priority" do
    defp richer,
      do: %{capabilities: %{libvirt_version: "10.10.2", domain: %{uefi: true}}, cpu_count: 16}

    defp poorer, do: %{capabilities: %{libvirt_version: "10.10.2"}, cpu_count: 4}

    test "a session registration after a system one does not overwrite the host" do
      :ok = Topology.register("sys", registration("hp", :system, richer()), @now)
      :ok = Topology.register("ses", registration("hp", :session, poorer()), @now)

      assert %{
               cpu_count: 16,
               cpu_generation: "EPYC-Rome",
               cpu_vendor: "AMD",
               capabilities: %{domain: %{uefi: true}}
             } =
               Topology.get_host("hp")

      # The session connection is still recorded, on the same host.
      assert %{host_uuid: "hp", connection_type: :session} = Topology.get_connection("ses")
    end

    test "a system registration after a session one replaces the host data" do
      :ok = Topology.register("ses", registration("hq", :session, poorer()), @now)
      assert %{cpu_count: 4} = Topology.get_host("hq")

      :ok = Topology.register("sys", registration("hq", :system, richer()), @now)
      assert %{cpu_count: 16} = Topology.get_host("hq")

      # And a later session registration keeps it.
      :ok = Topology.register("ses", registration("hq", :session, poorer()), @now)
      assert %{cpu_count: 16} = Topology.get_host("hq")
    end

    test "the system agent itself and other hosts' session agents are unaffected" do
      :ok = Topology.register("sys", registration("hr", :system, richer()), @now)
      :ok = Topology.register("sys", registration("hr", :system, poorer()), @now)
      assert %{cpu_count: 4} = Topology.get_host("hr")

      :ok = Topology.register("sys2", registration("hs", :system, richer()), @now)
      :ok = Topology.register("ses", registration("ht", :session, poorer()), @now)
      assert %{cpu_count: 4} = Topology.get_host("ht")
    end
  end

  describe "clusters" do
    test "create, rename, list and name rules" do
      assert {:ok, c} = Topology.create_cluster("  Prod  ")
      assert c.name == "Prod"
      assert {:error, :duplicate_name} = Topology.create_cluster("prod")
      assert {:error, :blank_name} = Topology.create_cluster("   ")
      assert {:error, :blank_name} = Topology.create_cluster(nil)

      assert {:ok, renamed} = Topology.rename_cluster(c.id, "Production")
      assert renamed.name == "Production"
      assert {:ok, _same} = Topology.rename_cluster(c.id, "Production")
      assert {:error, :not_found} = Topology.rename_cluster("nope", "x")
      assert [%{name: "Production"}] = Topology.list_clusters()
    end

    test "delete only when empty" do
      {:ok, c} = Topology.create_cluster("Lab")
      :ok = Topology.register("a1", registration("h1"), @now)
      :ok = Topology.assign_host("h1", c.id)

      assert {:error, :not_empty} = Topology.delete_cluster(c.id)
      :ok = Topology.assign_host("h1", nil)
      assert :ok = Topology.delete_cluster(c.id)
      assert {:error, :not_found} = Topology.delete_cluster(c.id)
    end

    test "assign_host validates host and cluster" do
      assert {:error, :host_not_found} = Topology.assign_host("missing", nil)
      :ok = Topology.register("a1", registration("h1"), @now)
      assert {:error, :cluster_not_found} = Topology.assign_host("h1", "missing")
    end
  end

  describe "registration" do
    test "new host is Unassigned and keeps its hardware" do
      assert :ok = Topology.register("a1", registration("h1"), @now)
      host = Topology.get_host("h1")

      assert host.cluster_id == nil
      assert host.cpu_count == 16
      assert [%{name: "eno1"}] = host.nics
      assert host.first_seen == @now

      assert %{host_uuid: "h1", connection_type: :system} = Topology.get_connection("a1")
      refute Map.has_key?(Topology.get_connection("a1"), :last_seen)
    end

    test "re-registration keeps the cluster and first_seen, and updates hardware" do
      {:ok, c} = Topology.create_cluster("Lab")
      :ok = Topology.register("a1", registration("h1"), @now)
      :ok = Topology.assign_host("h1", c.id)
      later = DateTime.add(@now, 60, :second)
      :ok = Topology.register("a1", registration("h1", :system, %{cpu_count: 32}), later)

      host = Topology.get_host("h1")
      assert host.cluster_id == c.id
      assert host.cpu_count == 32
      assert host.first_seen == @now
    end

    test "an identical registration writes and broadcasts nothing" do
      :ok = Topology.register("a1", registration("h1"), @now)
      Topology.subscribe()
      :ok = Topology.register("a1", registration("h1"), DateTime.add(@now, 600, :second))
      refute_receive :topology_changed, 100
    end

    test "system and session agents of one machine share a host" do
      :ok = Topology.register("a-sys", registration("h1"), @now)
      :ok = Topology.register("a-ses", registration("h1", :session), @now)

      assert [_one] = Topology.list_hosts()
      assert length(Topology.list_connections()) == 2
    end

    test "rejects registration without host uuid" do
      assert {:error, :invalid_registration} = Topology.register("a", %{host: %{uuid: ""}}, @now)
      assert {:error, :invalid_registration} = Topology.register("a", %{}, @now)
    end

    test "an agent without libvirt is stored as a connection with no host" do
      down = %{
        host: nil,
        connection_type: :unknown,
        libvirt_status: :unavailable,
        libvirt_error: "no socket"
      }

      assert :ok = Topology.register("a1", down, @now)

      assert %{host_uuid: nil, libvirt_status: :unavailable, libvirt_error: "no socket"} =
               Topology.get_connection("a1")

      assert Topology.list_hosts() == []
      assert Topology.report().totals.connections == 1
    end

    test "when libvirt goes down the connection keeps its host and connection type" do
      :ok = Topology.register("a1", registration("h1", :session), @now)

      :ok =
        Topology.register("a1", %{host: nil, connection_type: :unknown, libvirt_error: "x"}, @now)

      assert %{host_uuid: "h1", connection_type: :session, libvirt_status: :unavailable} =
               Topology.get_connection("a1")

      :ok = Topology.register("a1", registration("h1", :session), @now)
      assert %{libvirt_status: :ok, libvirt_error: ""} = Topology.get_connection("a1")
    end
  end

  describe "vms" do
    test "created, updated and unchanged" do
      assert {:ok, :created} = Topology.put_vm("a1", vm("v1"), @now)
      assert {:ok, :unchanged} = Topology.put_vm("a1", vm("v1"), DateTime.add(@now, 5, :second))
      assert Topology.get_vm("a1", "v1").updated_at == @now

      later = DateTime.add(@now, 10, :second)
      assert {:ok, :updated} = Topology.put_vm("a1", vm("v1", %{xml: "<new/>"}), later)
      assert %{xml: "<new/>", updated_at: ^later} = Topology.get_vm("a1", "v1")
      refute Map.has_key?(Topology.get_vm("a1", "v1"), :state)
    end

    test "unchanged definitions do not broadcast" do
      {:ok, :created} = Topology.put_vm("a1", vm("v1"), @now)
      Topology.subscribe()
      {:ok, :unchanged} = Topology.put_vm("a1", vm("v1"), @now)
      refute_receive :topology_changed, 100
    end

    test "delete" do
      {:ok, :created} = Topology.put_vm("a1", vm("v1"), @now)
      assert :ok = Topology.delete_vm("a1", "v1")
      assert Topology.get_vm("a1", "v1") == nil
    end

    test "sync removes this connection's VMs that are not listed and reports them" do
      for id <- ["v1", "v2"], do: Topology.put_vm("a1", vm(id), @now)
      Topology.put_vm("a2", vm("v9"), @now)

      assert ["v2"] = Topology.sync_vms("a1", ["v1"])
      assert [] = Topology.sync_vms("a1", ["v1"])

      uuids = Topology.list_vms() |> Enum.map(& &1.uuid) |> Enum.sort()
      assert uuids == ["v1", "v9"]
    end

    test "invalid vm is rejected" do
      assert {:error, :invalid_vm} = Topology.put_vm("a1", %{uuid: ""}, @now)
    end
  end

  describe "report" do
    test "totals, hosts per cluster and VM counts" do
      {:ok, lab} = Topology.create_cluster("Lab")
      {:ok, _empty} = Topology.create_cluster("Empty")
      :ok = Topology.register("a1", registration("h1"), @now)
      :ok = Topology.register("a1s", registration("h1", :session), @now)
      :ok = Topology.register("a2", registration("h2"), @now)
      :ok = Topology.assign_host("h1", lab.id)
      Topology.put_vm("a1", vm("v1"), @now)
      Topology.put_vm("a1s", vm("v2"), @now)
      Topology.put_vm("a2", vm("v3"), @now)

      report = Topology.report()
      assert %{clusters: 2, hosts: 2, connections: 3, vms: 3} = report.totals
      assert %{system: 2, session: 1} = report.connections_by_type

      assert [unassigned, empty, lab_entry] = report.clusters
      assert %{id: nil, name: "Unassigned", host_count: 1, vm_count: 1} = unassigned
      assert %{name: "Empty", host_count: 0, vm_count: 0, hosts: []} = empty

      assert %{
               name: "Lab",
               host_count: 1,
               vm_count: 2,
               hosts: [%{uuid: "h1", hostname: "kvm-h1"}]
             } = lab_entry
    end

    test "empty topology" do
      assert %{totals: %{hosts: 0, vms: 0, clusters: 0}, clusters: [%{id: nil, host_count: 0}]} =
               Topology.report()
    end
  end

  test "changes broadcast :topology_changed" do
    Topology.subscribe()
    {:ok, _} = Topology.create_cluster("Lab")
    assert_receive :topology_changed
  end

  describe "the Default cluster" do
    setup do
      Application.put_env(:svmm_topology, :default_cluster, true)

      on_exit(fn ->
        Application.put_env(:svmm_topology, :default_cluster, false)
        EKV.delete(:topology_test, "topology/meta/default_cluster_migrated")
      end)
    end

    test "a host that registers for the first time lands in it, and stays where it is moved" do
      :ok = Topology.register("agent-d1", registration("host-d1"), @now)
      id = Topology.default_cluster_id()
      assert %{name: "Default"} = Topology.get_cluster(id)
      assert Topology.get_host("host-d1").cluster_id == id

      :ok = Topology.assign_host("host-d1", nil)
      :ok = Topology.register("agent-d1", registration("host-d1"), @now)
      assert Topology.get_host("host-d1").cluster_id == nil

      {:ok, other} = Topology.create_cluster("Prod")
      :ok = Topology.assign_host("host-d1", other.id)
      :ok = Topology.register("agent-d1", registration("host-d1"), @now)
      assert Topology.get_host("host-d1").cluster_id == other.id
      :ok = Topology.assign_host("host-d1", nil)
      :ok = Topology.delete_cluster(other.id)
    end

    test "it cannot be deleted" do
      id = Topology.ensure_default_cluster()
      assert Topology.delete_cluster(id) == {:error, :builtin}
      assert Topology.get_cluster(id)
    end

    test "the migration moves the hosts without a cluster once" do
      Application.put_env(:svmm_topology, :default_cluster, false)
      :ok = Topology.register("agent-d2", registration("host-d2"), @now)
      assert Topology.get_host("host-d2").cluster_id == nil
      Application.put_env(:svmm_topology, :default_cluster, true)

      :ok = Topology.migrate_default_cluster()
      assert Topology.get_host("host-d2").cluster_id == Topology.default_cluster_id()

      # An operator takes it out again: the next start leaves it out.
      :ok = Topology.assign_host("host-d2", nil)
      :ok = Topology.migrate_default_cluster()
      assert Topology.get_host("host-d2").cluster_id == nil
    end

    test "a name already taken does not stop it from existing" do
      {:ok, taken} = Topology.create_cluster("Default")
      id = Topology.ensure_default_cluster()
      assert Topology.get_cluster(id).name == "Default (built-in)"
      :ok = Topology.delete_cluster(taken.id)
      EKV.delete(:topology_test, "topology/clusters/default")
    end
  end
end
