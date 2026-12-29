defmodule Svmm.InventoryTest do
  use ExUnit.Case, async: false

  alias Svmm.Agents.{Event, Ingress, VmStates}
  alias Svmm.{Inventory, Topology}

  @now ~U[2026-01-01 12:00:00Z]

  setup do
    # EKV is shared by the whole test run: use unique ids and clean up what we create.
    tag = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    on_exit(fn ->
      for prefix <- [
            "topology/hosts/",
            "topology/connections/",
            "topology/vms/",
            "topology/clusters/"
          ],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)) do
        EKV.delete(:svmm_cluster, key)
      end
    end)

    {:ok, host: "host-" <> tag, system: "svma-sys-" <> tag, session: "svma-ses-" <> tag}
  end

  defp ingest(kind, agent, payload, at \\ @now),
    do: Ingress.handle(%Event{kind: kind, agent_id: agent, payload: payload, received_at: at})

  defp register(agent, host, type \\ :system, at \\ @now) do
    ingest(
      :registration,
      agent,
      %{
        connection_type: type,
        user: if(type == :session, do: "alice", else: ""),
        agent_version: "0.2.0",
        host: %{
          uuid: host,
          hostname: "kvm-" <> host,
          os: %{name: "linux", version: "F42", kernel: "6"},
          cpu_model: "EPYC",
          cpu_count: 16,
          memory_bytes: 64 * 1_073_741_824,
          nics: [%{name: "eno1", mac: "aa", link_up: true, addresses: ["10.0.0.2/24"]}]
        }
      },
      at
    )
  end

  defp vm(agent, uuid, attrs \\ %{}, at \\ @now) do
    ingest(
      :vm,
      agent,
      Map.merge(
        %{
          change: :added,
          uuid: uuid,
          name: "vm-" <> uuid,
          state: :running,
          vcpus: 2,
          memory_bytes: 2048,
          xml: "<domain>#{uuid}</domain>"
        },
        attrs
      ),
      at
    )
  end

  describe "agents without libvirt" do
    test "are listed as host-less connections and counted", %{system: a, host: h, session: u} do
      ingest(:registration, a, %{
        host: nil,
        connection_type: :unknown,
        libvirt_status: :unavailable,
        libvirt_error: "no socket"
      })

      register(u, h, :session)
      _ = :sys.get_state(Svmm.Agents.Registry)

      assert [%{agent_id: ^a, alive?: true, libvirt_status: :unavailable, host_uuid: nil}] =
               Inventory.list_connections([host: :none], @now)

      assert length(Inventory.list_connections([], @now)) == 2

      assert %{connections: 2, alive_connections: 2, libvirt_down: 1, hosts: 1} =
               Inventory.counts(@now)
    end
  end

  describe "goodbye" do
    test "an announced absence shows on the connection and the host until it is over",
         %{host: h, system: a} do
      register(a, h)

      ingest(:goodbye, a, %{reason: :reboot, message: "SIGTERM", expected_seconds: 120})
      _ = :sys.get_state(Svmm.Agents.Registry)

      assert %{goodbye: %{reason: :reboot, message: "SIGTERM", expected_seconds: 120}} =
               Inventory.get_host(h, @now)

      assert [%{goodbye: %{reason: :reboot}}] = Inventory.get_host(h, @now).connections

      # Past the expected absence and the grace period it is only offline.
      later = DateTime.add(@now, 120 + 301)
      assert %{goodbye: nil} = Inventory.get_host(h, later)

      # The next heartbeat says the agent is back.
      ingest(:heartbeat, a, %{agent_version: "0.2.0"})
      _ = :sys.get_state(Svmm.Agents.Registry)
      assert %{goodbye: nil} = Inventory.get_host(h, @now)
    end

    test "without an expected duration it stays until the agent is back, a registration clears it",
         %{host: h, system: a} do
      register(a, h)
      ingest(:goodbye, a, %{reason: :poweroff, message: "", expected_seconds: 0})
      _ = :sys.get_state(Svmm.Agents.Registry)
      assert %{goodbye: %{reason: :poweroff}} = Inventory.get_host(h, DateTime.add(@now, 86_400))

      register(a, h)
      _ = :sys.get_state(Svmm.Agents.Registry)
      assert %{goodbye: nil} = Inventory.get_host(h, @now)
    end
  end

  describe "what the agent says about a VM" do
    test "autostart, persistence, the saved definition and the ceilings are kept", %{
      system: a,
      host: h
    } do
      register(a, h)

      vm(a, "v1", %{
        autostart: true,
        persistent: false,
        inactive_xml: "<domain>saved</domain>",
        max_memory_bytes: 4096,
        current_memory_bytes: 2048,
        online_vcpus: 1,
        max_vcpus: 4,
        snapshot_count: 2
      })

      assert %{
               autostart: true,
               persistent: false,
               inactive_xml: "<domain>saved</domain>",
               max_memory_bytes: 4096,
               current_memory_bytes: 2048,
               online_vcpus: 1,
               max_vcpus: 4,
               snapshot_count: 2
             } = Inventory.get_vm(a, "v1", @now)

      # An agent that does not say leaves the flags unknown, not false.
      vm(a, "v2")

      assert %{autostart: nil, persistent: nil, inactive_xml: ""} =
               Inventory.get_vm(a, "v2", @now)
    end

    test "host resources keep the topology, assignable devices and network detail", %{
      system: a,
      host: h
    } do
      register(a, h)

      ingest(:host_resources, a, %{
        networks: [%{name: "default", dhcp_start: "10.0.0.2", leases: []}],
        pools: [],
        devices: [
          %{address: "0000:01:00.0", assignable: false, assignable_reason: "iommu disabled"}
        ],
        topology: %{
          sockets: 1,
          cores_per_socket: 4,
          threads_per_core: 2,
          numa_cells: [],
          hugepages: []
        }
      })

      assert %{
               networks: [%{dhcp_start: "10.0.0.2"}],
               devices: [%{assignable: false}],
               topology: %{cores_per_socket: 4}
             } = Svmm.Agents.HostResources.get(a)

      # An older agent sends none of it.
      ingest(:host_resources, a, %{networks: [], pools: []})
      assert %{topology: nil, devices: []} = Svmm.Agents.HostResources.get(a)
    end
  end

  describe "hosts and liveness (runtime layer)" do
    test "a registered host is alive until the threshold", %{host: h, system: a} do
      register(a, h)
      _ = :sys.get_state(Svmm.Agents.Registry)

      host = Inventory.get_host(h, @now)
      assert host.alive?
      assert host.cluster_name == "Unassigned"
      assert host.cpu_count == 16
      assert [%{agent_id: ^a, connection_type: :system, alive?: true}] = host.connections

      assert Inventory.get_host(h, DateTime.add(@now, 89, :second)).alive?
      refute Inventory.get_host(h, DateTime.add(@now, 91, :second)).alive?
    end

    test "topology is complete but nothing is alive when the runtime layer is empty", %{
      host: h,
      system: a
    } do
      # Simulates a restart: the topology exists, the runtime layer never heard from the agent.
      :ok =
        Topology.register(a, %{connection_type: :system, host: %{uuid: h, hostname: "k"}}, @now)

      {:ok, _} = Topology.put_vm(a, %{uuid: "v1", name: "n", xml: "<d/>"}, @now)

      host = Inventory.get_host(h, @now)
      refute host.alive?
      assert host.last_seen == nil
      assert host.vm_count == 1

      vm = Inventory.get_vm(a, "v1", @now)
      assert vm.effective_state == :unknown_host_offline
      assert vm.xml == "<d/>"
    end

    test "heartbeats keep the host alive", %{host: h, system: a} do
      register(a, h)
      later = DateTime.add(@now, 80, :second)
      ingest(:heartbeat, a, %{agent_version: "1"}, later)
      _ = :sys.get_state(Svmm.Agents.Registry)

      assert Inventory.get_host(h, DateTime.add(@now, 150, :second)).alive?
    end

    test "system and session agents of one machine are one host", %{
      host: h,
      system: s,
      session: u
    } do
      register(s, h)
      register(u, h, :session)

      assert [host] = Enum.filter(Inventory.list_hosts(@now), &(&1.uuid == h))
      assert length(host.connections) == 2
      refute host.limited_visibility?
    end

    test "a session-only host is flagged limited visibility", %{host: h, session: u} do
      register(u, h, :session)
      assert Inventory.get_host(h, @now).limited_visibility?
    end

    test "unknown host" do
      assert Inventory.get_host("nope") == nil
    end
  end

  describe "vms" do
    test "state comes from the runtime layer, definition from the topology", %{host: h, system: a} do
      register(a, h)
      vm(a, "v1")
      vm(a, "v1", %{change: :modified, state: :paused})

      view = Inventory.get_vm(a, "v1", @now)

      assert %{
               state: :paused,
               effective_state: :paused,
               host_uuid: ^h,
               xml: "<domain>v1</domain>"
             } = view

      refute Map.has_key?(Topology.get_vm(a, "v1"), :state)
      assert Inventory.get_host(h, @now).vm_count == 1
    end

    test "a state-only change does not write the topology", %{host: h, system: a} do
      register(a, h)
      vm(a, "v1")
      Topology.subscribe()
      vm(a, "v1", %{change: :modified, state: :shutoff})
      refute_receive :topology_changed, 100
      assert VmStates.get(a, "v1") == :shutoff
    end

    test "state is unknown while the host is offline, XML stays", %{host: h, system: a} do
      register(a, h)
      vm(a, "v1")

      view = Inventory.get_vm(a, "v1", DateTime.add(@now, 600, :second))
      assert view.effective_state == :unknown_host_offline
      assert view.state == :running
      assert view.xml == "<domain>v1</domain>"
    end

    test "removed event deletes the VM and its state", %{host: h, system: a} do
      register(a, h)
      vm(a, "v1")
      ingest(:vm, a, %{change: :removed, uuid: "v1"})

      assert Inventory.get_vm(a, "v1", @now) == nil
      assert VmStates.get(a, "v1") == :unknown
    end

    test "sync_complete removes unlisted VMs of that connection only", %{
      host: h,
      system: a,
      session: u
    } do
      register(a, h)
      register(u, h, :session)
      for id <- ["v1", "v2"], do: vm(a, id)
      vm(u, "v9")

      ingest(:vm_sync_complete, a, %{vm_uuids: ["v1"]})

      uuids = Inventory.list_vms(@now) |> Enum.map(& &1.uuid)
      assert "v1" in uuids
      refute "v2" in uuids
      assert "v9" in uuids
      assert VmStates.get(a, "v2") == :unknown
    end

    test "a cluster without the vhostmd requirement takes a host without vhostmd; turning it on needs it everywhere",
         %{system: a} = ctx do
      broken = %{installed: false, active: false, virtio_transport: false}
      ready = %{installed: true, active: true, virtio_transport: true}

      register_with_vhostmd = fn agent, host, vhostmd ->
        ingest(:registration, agent, %{
          connection_type: :system,
          user: "",
          agent_version: "0.2.0",
          host: %{
            uuid: host,
            hostname: "kvm-" <> host,
            os: %{},
            cpu_model: "EPYC",
            cpu_count: 4,
            capabilities: %{hypervisor_type: "QEMU", vhostmd: vhostmd}
          }
        })
      end

      register_with_vhostmd.(a, ctx.host, broken)

      # Required by default: refused. Not required: accepted.
      {:ok, strict} = Inventory.create_cluster("Strict")
      assert strict.require_vhostmd

      assert {:error, {:incompatible, [%{kind: :host_requirement}]}} =
               Inventory.assign_host(ctx.host, strict.id)

      {:ok, relaxed} = Inventory.create_cluster("Relaxed", require_vhostmd: false)
      refute Inventory.require_vhostmd?(relaxed)
      assert :ok = Inventory.assign_host(ctx.host, relaxed.id)

      assert [] =
               Svmm.ClusterCheck.for_cluster(relaxed.id, @now)
               |> Enum.filter(&(&1.kind == :host_requirement))

      # Turning it on while a host lacks it: refused, nothing changes, the host is named.
      assert {:error, {:requirement, [%{hosts: [host_uuid], message: msg}]}} =
               Inventory.set_cluster_vhostmd(relaxed.id, true)

      assert host_uuid == ctx.host
      assert msg =~ "not installed"
      refute Inventory.require_vhostmd?(Inventory.get_cluster(relaxed.id))

      # Once the host has it, on is allowed, and then the cluster check holds it to it again.
      register_with_vhostmd.(a, ctx.host, ready)
      assert {:ok, %{require_vhostmd: true}} = Inventory.set_cluster_vhostmd(relaxed.id, true)
      register_with_vhostmd.(a, ctx.host, broken)

      assert [%{severity: :error}] =
               Svmm.ClusterCheck.for_cluster(relaxed.id, @now)
               |> Enum.filter(&(&1.kind == :host_requirement))

      # Off is always allowed.
      assert {:ok, %{require_vhostmd: false}} = Inventory.set_cluster_vhostmd(relaxed.id, false)
      assert {:error, :not_found} = Inventory.set_cluster_vhostmd("nope", true)
    end

    test "a cluster stored before the setting existed requires vhostmd" do
      {:ok, c} = Inventory.create_cluster("Old")
      old = c |> Map.delete(:require_vhostmd)
      :ok = EKV.put(:svmm_cluster, "topology/clusters/" <> c.id, old)

      assert Inventory.require_vhostmd?(Inventory.get_cluster(c.id))
      assert {:ok, %{require_vhostmd: false}} = Inventory.set_cluster_vhostmd(c.id, false)
    end

    test "a host only joins a cluster it is alike, and may always leave", %{system: a} = ctx do
      b = "svma-sys-b-" <> ctx.host
      host_b = "host-b-" <> ctx.host
      {:ok, c} = Inventory.create_cluster("Alike")

      for {agent, host, formats} <- [{a, ctx.host, ["qcow2", "raw"]}, {b, host_b, ["raw"]}] do
        ingest(:registration, agent, %{
          connection_type: :system,
          user: "",
          agent_version: "0.2.0",
          host: %{
            uuid: host,
            hostname: "kvm-" <> host,
            os: %{},
            cpu_model: "EPYC",
            cpu_count: 4,
            capabilities: %{hypervisor_type: "QEMU", image_formats: formats}
          }
        })
      end

      assert :ok = Inventory.assign_host(ctx.host, c.id)

      assert {:error, {:incompatible, [%{subject: "disk image formats", hosts: hosts}]}} =
               Inventory.assign_host(host_b, c.id)

      assert Enum.sort(hosts) == Enum.sort([ctx.host, host_b])
      assert %{cluster_id: nil} = Inventory.get_host(host_b, @now) |> Map.take([:cluster_id])
      assert :ok = Inventory.assign_host(host_b, nil)
      assert {:error, :host_not_found} = Inventory.assign_host("nope", c.id)
      assert {:error, :cluster_not_found} = Inventory.assign_host(ctx.host, "nope")

      # The differences are findings of the cluster page once both are there anyway.
      other = %{Inventory.get_host(host_b, @now) | cluster_id: c.id}

      assert Enum.any?(
               Svmm.ClusterCheck.check([Inventory.get_host(ctx.host, @now), other], []),
               &(&1.kind == :host_incompatible)
             )
    end

    test "the Default cluster takes any host and has no checks", %{system: a} = ctx do
      b = "svma-sys-d-" <> ctx.host
      host_b = "host-d-" <> ctx.host
      Application.put_env(:svmm_topology, :default_cluster, true)
      on_exit(fn -> Application.put_env(:svmm_topology, :default_cluster, false) end)
      default = Svmm.Topology.ensure_default_cluster()
      assert default == Svmm.Topology.default_cluster_id()

      for {agent, host, formats} <- [{a, ctx.host, ["qcow2"]}, {b, host_b, ["raw"]}] do
        ingest(:registration, agent, %{
          connection_type: :system,
          user: "",
          agent_version: "0.2.0",
          host: %{
            uuid: host,
            hostname: host,
            os: %{},
            cpu_model: "EPYC",
            cpu_count: 4,
            capabilities: %{hypervisor_type: "QEMU", image_formats: formats}
          }
        })

        :ok = Inventory.assign_host(host, default)
      end

      assert Svmm.ClusterCheck.for_cluster(default) == []
    end

    test "xml is the saved definition, live_xml the running one", %{system: a} = ctx do
      register(a, ctx.host)
      vm(a, "sx1", %{xml: "<domain>live</domain>", inactive_xml: "<domain>saved</domain>"})
      vm(a, "sx2", %{xml: "<domain>same</domain>"})

      assert %{xml: "<domain>saved</domain>", live_xml: "<domain>live</domain>"} =
               Inventory.get_vm(a, "sx1", @now)

      assert %{xml: "<domain>same</domain>", live_xml: "<domain>same</domain>"} =
               Inventory.get_vm(a, "sx2", @now)
    end

    test "vm view carries host, cluster and connection type", %{host: h, session: u} do
      {:ok, c} = Inventory.create_cluster("Lab")
      register(u, h, :session)
      :ok = Inventory.assign_host(h, c.id)
      vm(u, "v1")

      assert %{cluster_name: "Lab", connection_type: :session, host_name: "kvm-" <> _} =
               Inventory.get_vm(u, "v1", @now)
    end

    test "a VM from an unregistered agent has no host", %{system: a} do
      vm(a, "v1")

      assert %{host_uuid: nil, alive?: false, effective_state: :unknown_host_offline} =
               Inventory.get_vm(a, "v1", @now)
    end

    test "a VM whose state was never reported reads as unknown while alive", %{host: h, system: a} do
      register(a, h)
      {:ok, _} = Topology.put_vm(a, %{uuid: "v1", name: "n"}, @now)
      assert %{effective_state: :unknown} = Inventory.get_vm(a, "v1", @now)
    end

    test "get_vm of a missing VM" do
      assert Inventory.get_vm("a", "none") == nil
    end
  end

  describe "clusters and counts" do
    test "summaries count hosts, alive hosts and vms per cluster plus Unassigned", %{
      host: h,
      system: a
    } do
      {:ok, c} = Inventory.create_cluster("Lab")
      register(a, h)
      register("a2-" <> h, "other-" <> h)
      :ok = Inventory.assign_host(h, c.id)
      vm(a, "v1")

      [unassigned, lab] = Inventory.cluster_summaries(@now)
      assert %{id: nil, name: "Unassigned", hosts: 1, alive_hosts: 1, vms: 0} = unassigned
      assert %{name: "Lab", hosts: 1, alive_hosts: 1, vms: 1} = lab
    end

    test "counts", %{host: h, system: a} do
      register(a, h)
      vm(a, "v1")
      vm(a, "v2", %{state: :shutoff})

      assert %{hosts: 1, alive_hosts: 1, vms: 2, vms_by_state: %{running: 1, shutoff: 1}} =
               Inventory.counts(@now)
    end

    test "cluster management is delegated to the topology" do
      {:ok, c} = Inventory.create_cluster("Lab")
      assert Inventory.get_cluster(c.id).name == "Lab"
      assert {:ok, _} = Inventory.rename_cluster(c.id, "Prod")
      assert [%{name: "Prod"}] = Inventory.list_clusters()
      assert :ok = Inventory.delete_cluster(c.id)
    end
  end

  describe "origin of a VM" do
    setup do
      on_exit(fn ->
        for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "workloads/")),
            do: EKV.delete(:svmm_cluster, key)
      end)
    end

    defp track(agent, action, params) do
      id = "cmd-" <> Base.encode16(:crypto.strong_rand_bytes(4))

      :ok =
        Svmm.Agents.Commands.track(
          %Svmm.Agents.Command{id: id, action: action, params: params},
          agent
        )

      id
    end

    @marker "<domain><metadata><svmm:vm xmlns:svmm=\"https://svmm.io/xmlns/vm/1\"><svmm:origin>created</svmm:origin></svmm:vm></metadata></domain>"

    test "a VM nobody recorded is external, adopting makes it managed", %{system: a, host: h} do
      register(a, h)
      vm(a, "ext-1")

      assert %{origin: :external, origin_source: nil} = Inventory.get_vm(a, "ext-1")

      # No cluster, no adoption: the policies are per cluster.
      assert Inventory.adopt_vm(a, "ext-1", "ann") == {:error, :no_cluster}

      {:ok, c} = Inventory.create_cluster("C")
      :ok = Inventory.assign_host(h, c.id)

      assert :ok = Inventory.adopt_vm(a, "ext-1", "ann")
      assert %{origin: :managed, origin_source: :adopted} = Inventory.get_vm(a, "ext-1")
      assert %{by: "ann", source: :adopted} = Svmm.Workloads.get("ext-1")

      assert Inventory.adopt_vm(a, "ext-1") == {:error, :already_managed}
      assert Inventory.adopt_vm(a, "nope") == {:error, :not_found}
    end

    test "the marker in the XML makes a VM managed even without a record", %{system: a, host: h} do
      register(a, h)
      vm(a, "marked-1", %{xml: @marker})
      assert %{origin: :managed, origin_source: :marker} = Inventory.get_vm(a, "marked-1")
    end

    test "a VM SVMM created is recorded from the command's result", %{system: a, host: h} do
      register(a, h)
      id = track(a, :create_vm, %{})

      ingest(:command_result, a, %{
        command_id: id,
        status: :ok,
        data: %{"vm_uuid" => "made-1", "name" => "made"}
      })

      assert %{source: :created} = Svmm.Workloads.get("made-1")
    end

    test "a clone is recorded as created from the command's result", %{system: a, host: h} do
      register(a, h)
      id = track(a, :clone_vm, %{vm_uuid: "src-1", name: "copy"})

      ingest(:command_result, a, %{
        command_id: id,
        status: :ok,
        data: %{"vm_uuid" => "clone-1", "name" => "copy", "volumes" => "/p/a", "notes" => ""}
      })

      assert %{source: :created} = Svmm.Workloads.get("clone-1")
    end

    test "a failed clone records nothing", %{system: a, host: h} do
      register(a, h)
      id = track(a, :clone_vm, %{vm_uuid: "src-1", name: "copy"})

      ingest(:command_result, a, %{
        command_id: id,
        status: :error,
        error_code: :invalid_state,
        message: "running",
        data: %{"vm_uuid" => "clone-2"}
      })

      assert Svmm.Workloads.get("clone-2") == nil
    end

    test "a VM defined from XML by SVMM is recorded too", %{system: a, host: h} do
      register(a, h)
      id = track(a, :define_vm, %{xml: "<domain/>", start: false, new: true})

      ingest(:command_result, a, %{command_id: id, status: :ok, data: %{"vm_uuid" => "defd-1"}})
      assert %{source: :created} = Svmm.Workloads.get("defd-1")
    end

    test "editing the XML of a VM does not adopt it", %{system: a, host: h} do
      register(a, h)
      id = track(a, :define_vm, %{xml: "<domain/>", start: false})

      ingest(:command_result, a, %{
        command_id: id,
        status: :ok,
        data: %{"vm_uuid" => "edited-1", "name" => "x"}
      })

      assert Svmm.Workloads.get("edited-1") == nil
    end

    test "adopting a cluster takes every external VM of it", %{system: a, host: h} do
      register(a, h)
      {:ok, c} = Inventory.create_cluster("C2")
      :ok = Inventory.assign_host(h, c.id)
      vm(a, "x1")
      vm(a, "x2")
      vm(a, "m1", %{xml: @marker})

      assert {:ok, 2} = Inventory.adopt_cluster(c.id, "ann")
      assert {:ok, 0} = Inventory.adopt_cluster(c.id, "ann")
    end

    test "removing a VM forgets its record", %{system: a, host: h} do
      register(a, h)
      {:ok, c} = Inventory.create_cluster("C3")
      :ok = Inventory.assign_host(h, c.id)
      vm(a, "gone-1")
      :ok = Inventory.adopt_vm(a, "gone-1")
      vm(a, "gone-1", %{change: :removed})
      assert Svmm.Workloads.get("gone-1") == nil
    end
  end
end
