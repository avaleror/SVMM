defmodule SvmmSchedulerTest do
  use ExUnit.Case, async: false

  alias Svmm.Agents.{Event, Ingress, Registry}
  alias SvmmScheduler.Placement

  defmodule StubTransport do
    @moduledoc false
    @behaviour Svmm.Agents.Transport

    @impl true
    def send_command(agent_id, command) do
      send(Application.fetch_env!(:svmm, :stub_pid), {:sent, agent_id, command})
      :ok
    end

    @impl true
    def connected?(_agent_id), do: true

    @impl true
    def connected_count, do: 1
  end

  describe "Placement.target/4" do
    defp vm(agent_id, uuid, alive? \\ true, type \\ :system),
      do: %{agent_id: agent_id, uuid: uuid, alive?: alive?, connection_type: type}

    test "a VM action runs on the agent that owns the VM" do
      vms = [vm("a1", "u1"), vm("a2", "u2")]

      for action <- Placement.vm_actions() do
        assert {:ok, "a2"} = Placement.target(action, %{vm_uuid: "u2"}, nil, vms)
      end
    end

    test "the pinned agent must own the VM" do
      vms = [vm("a1", "u1"), vm("a2", "u1")]

      assert {:error, :ambiguous_vm} = Placement.target(:start_vm, %{vm_uuid: "u1"}, nil, vms)
      assert {:ok, "a2"} = Placement.target(:start_vm, %{vm_uuid: "u1"}, "a2", vms)
      assert {:error, :vm_not_found} = Placement.target(:start_vm, %{vm_uuid: "u1"}, "a3", vms)
    end

    test "unknown VMs, offline hosts and missing uuids are refused" do
      assert {:error, :vm_not_found} = Placement.target(:start_vm, %{vm_uuid: "x"}, nil, [])

      assert {:error, :host_offline} =
               Placement.target(:start_vm, %{vm_uuid: "u1"}, nil, [vm("a1", "u1", false)])

      assert {:error, :invalid_params} = Placement.target(:start_vm, %{}, nil, [])
      assert {:error, :invalid_params} = Placement.target(:start_vm, %{vm_uuid: ""}, nil, [])
    end

    test "a console needs a system connection" do
      assert {:ok, "a1"} =
               Placement.target(:open_console, %{vm_uuid: "u1"}, nil, [vm("a1", "u1")])

      assert {:error, :console_unsupported} =
               Placement.target(:open_console, %{vm_uuid: "u1"}, nil, [
                 vm("a1", "u1", true, :session)
               ])

      # Other actions work over a session connection.
      assert {:ok, "a1"} =
               Placement.target(:reboot_vm, %{vm_uuid: "u1"}, nil, [
                 vm("a1", "u1", true, :session)
               ])
    end

    test "a serial console works over a session connection, a VNC one does not" do
      session_vm = [vm("a1", "u1", true, :session)]

      assert {:ok, "a1"} =
               Placement.target(:open_console, %{vm_uuid: "u1", kind: :serial}, nil, session_vm)

      assert {:error, :console_unsupported} =
               Placement.target(:open_console, %{vm_uuid: "u1", kind: :vnc}, nil, session_vm)
    end

    test "agent actions need the agent named" do
      assert {:ok, "a1"} = Placement.target(:ping, %{}, "a1", [])
      assert {:ok, "a1"} = Placement.target(:full_refresh, %{}, "a1", [])

      for action <- [:define_vm, :create_network, :network_action, :create_pool, :pool_action] do
        assert {:ok, "a1"} = Placement.target(action, %{name: "n"}, "a1", [])
        assert {:error, :agent_required} = Placement.target(action, %{name: "n"}, nil, [])
      end

      assert {:error, :agent_required} = Placement.target(:ping, %{}, nil, [])
    end

    test "unknown actions are refused" do
      assert {:error, :unknown_action} = Placement.target(:create_vm, %{}, nil, [])
    end
  end

  describe "submit/2" do
    setup do
      previous = Application.fetch_env(:svmm, :agent_transport)
      Application.put_env(:svmm, :agent_transport, StubTransport)
      Application.put_env(:svmm, :stub_pid, self())

      n = System.unique_integer([:positive])
      agent = "sched-agent-#{n}"
      uuid = "sched-vm-#{n}"
      host = "sched-host-#{n}"
      register(agent, host)
      add_vm(agent, uuid)

      on_exit(fn ->
        Application.delete_env(:svmm, :stub_pid)

        case previous do
          {:ok, value} -> Application.put_env(:svmm, :agent_transport, value)
          :error -> Application.delete_env(:svmm, :agent_transport)
        end

        Svmm.Topology.delete_vm(agent, uuid)
      end)

      {:ok, agent: agent, uuid: uuid, host: host}
    end

    defp register(agent, host, proto \\ "0.14.0") do
      Ingress.handle(%Event{
        kind: :registration,
        agent_id: agent,
        received_at: DateTime.utc_now(),
        payload: %{
          connection_type: :system,
          user: "",
          agent_version: "0.2.0",
          proto_version: proto,
          host: %{uuid: host, hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
        }
      })
    end

    defp add_vm(agent, uuid) do
      Ingress.handle(%Event{
        kind: :vm,
        agent_id: agent,
        received_at: DateTime.utc_now(),
        payload: %{
          change: :added,
          uuid: uuid,
          name: "vm",
          state: :running,
          vcpus: 1,
          memory_bytes: 1,
          xml: "<domain/>"
        }
      })
    end

    test "network actions go to the agent they name", ctx do
      agent = ctx.agent

      assert {:ok, %{id: id, agent_id: ^agent}} =
               SvmmScheduler.submit(:create_network, %{
                 agent_id: agent,
                 name: "lab",
                 mode: :nat,
                 address: "192.168.150.1/24",
                 dhcp: true
               })

      assert_receive {:sent, ^agent,
                      %{id: ^id, action: :create_network, params: %{name: "lab", dhcp: true}}}

      assert {:ok, _} =
               SvmmScheduler.submit(:network_action, %{agent_id: agent, name: "lab", op: :stop})

      assert_receive {:sent, ^agent, %{action: :network_action, params: %{op: :stop}}}

      # Without the agent named, or with a bad request, nothing is sent.
      assert {:error, :agent_required} =
               SvmmScheduler.submit(:network_action, %{name: "lab", op: :stop})

      assert {:error, :invalid_params} =
               SvmmScheduler.submit(:network_action, %{agent_id: agent, name: "lab", op: :nope})

      refute_receive {:sent, _, _}
    end

    test "create_vm places the VM on a host and sends the agent the command", ctx do
      {:ok, spec} =
        Svmm.Agents.VmSpec.normalize(%{name: "new-vm", memory_bytes: 1_073_741_824, vcpus: 1})

      assert {:ok, %{id: id, agent_id: agent, host_uuid: host}} =
               SvmmScheduler.create_vm({:spec, spec}, host_uuid: ctx.host)

      assert agent == ctx.agent and host == ctx.host

      assert_receive {:sent, ^agent,
                      %{id: ^id, action: :create_vm, params: %{spec: ^spec, start: false}}}

      assert {:ok, %{agent_id: ^agent}} =
               SvmmScheduler.create_vm({:xml, "<domain/>"}, host_uuid: ctx.host, start: true)

      assert_receive {:sent, ^agent,
                      %{action: :define_vm, params: %{xml: "<domain/>", start: true}}}

      assert {:error, :host_not_found} =
               SvmmScheduler.create_vm({:xml, "<domain/>"}, host_uuid: "nope")

      assert {:error, :invalid_params} = SvmmScheduler.create_vm({:xml, ""}, host_uuid: ctx.host)
    end

    test "create_vm gives a spec the devices of the host chosen, and holds them while in flight" do
      n = System.unique_integer([:positive])
      agent = "pt-agent-#{n}"
      host = "pt-host-#{n}"

      Ingress.handle(%Event{
        kind: :registration,
        agent_id: agent,
        received_at: DateTime.utc_now(),
        payload: %{
          connection_type: :system,
          user: "",
          agent_version: "0.6.0",
          proto_version: "0.14.0",
          host: %{uuid: host, hostname: "gpu", os: %{}, cpu_model: "x", cpu_count: 8}
        }
      })

      nic = fn address, group ->
        %{
          address: address,
          iommu_group: group,
          vendor_id: "8086",
          product_id: "1572",
          class: "0x020000",
          assignable: true,
          assignable_reason: ""
        }
      end

      Ingress.handle(%Event{
        kind: :host_resources,
        agent_id: agent,
        received_at: DateTime.utc_now(),
        payload: %{
          networks: [],
          pools: [],
          interfaces: [],
          devices: [nic.("0000:41:00.0", 21), nic.("0000:42:00.0", 22)]
        }
      })

      {:ok, spec} =
        Svmm.Agents.VmSpec.normalize(%{
          name: "nic-vm",
          memory_bytes: 1_073_741_824,
          vcpus: 1,
          device_requests: [%{vendor_id: "8086", product_id: "1572", count: 1}]
        })

      # The first create is still in flight when the second is placed: it gets the other NIC.
      assert {:ok, %{agent_id: ^agent}} = SvmmScheduler.create_vm({:spec, spec}, host_uuid: host)

      assert_receive {:sent, ^agent,
                      %{action: :create_vm, params: %{spec: %{host_devices: ["0000:41:00.0"]}}}}

      assert {:ok, _} = SvmmScheduler.create_vm({:spec, spec}, host_uuid: host)

      assert_receive {:sent, ^agent,
                      %{action: :create_vm, params: %{spec: %{host_devices: ["0000:42:00.0"]}}}}

      assert {:error, {:devices_unavailable, text}} =
               SvmmScheduler.create_vm({:spec, spec}, host_uuid: host)

      assert text =~ "0 free assignable"
      refute_receive {:sent, _, _}
    end

    test "change_vm_settings refuses a tuning that takes another VM's pinned CPUs", ctx do
      pinned =
        ~s(<domain><name>hana</name><cputune><vcpupin vcpu="0" cpuset="2"/></cputune></domain>)

      other = "sched-hana-#{System.unique_integer([:positive])}"

      Ingress.handle(%Event{
        kind: :vm,
        agent_id: ctx.agent,
        received_at: DateTime.utc_now(),
        payload: %{
          change: :added,
          uuid: other,
          name: "hana",
          state: :shutoff,
          vcpus: 1,
          memory_bytes: 1,
          xml: pinned
        }
      })

      on_exit(fn -> Svmm.Topology.delete_vm(ctx.agent, other) end)

      tuning = fn cpus ->
        %{Svmm.Agents.VmTuning.empty() | vcpu_pins: [%{vcpu: 0, host_cpus: cpus}]}
      end

      assert {:error, {:resources_taken, "Host CPU 2 is pinned to VM hana."}} =
               SvmmScheduler.submit(:change_vm_settings, %{
                 vm_uuid: ctx.uuid,
                 tuning: tuning.("2")
               })

      refute_receive {:sent, _, _}

      # Its own CPUs are not in its way: hana may keep 2.
      assert {:ok, _} =
               SvmmScheduler.submit(:change_vm_settings, %{vm_uuid: other, tuning: tuning.("2")})

      assert {:ok, _} =
               SvmmScheduler.submit(:change_vm_settings, %{
                 vm_uuid: ctx.uuid,
                 tuning: tuning.("3")
               })
    end

    test "chooses the owning agent and dispatches the command", ctx do
      assert {:ok, %{id: id, agent_id: agent}} =
               SvmmScheduler.submit(:reboot_vm, %{vm_uuid: ctx.uuid})

      assert agent == ctx.agent
      uuid = ctx.uuid
      assert_receive {:sent, ^agent, %{id: ^id, action: :reboot_vm, params: %{vm_uuid: ^uuid}}}
      assert %{status: :pending, agent_id: ^agent} = Svmm.Agents.command_status(id)
    end

    test "the agent hint is not part of the command", ctx do
      assert {:ok, _} = SvmmScheduler.submit(:stop_vm, %{vm_uuid: ctx.uuid, agent_id: ctx.agent})
      agent = ctx.agent
      assert_receive {:sent, ^agent, %{params: params}}
      refute Map.has_key?(params, :agent_id)
      assert %{force: false} = params
    end

    test "open_console creates a session and sends the agent only its key", ctx do
      assert {:ok, %{session_id: sid, command_id: id, agent_id: agent}} =
               SvmmScheduler.open_console(ctx.uuid, owner: "alice", agent_id: ctx.agent)

      assert agent == ctx.agent
      assert_receive {:sent, ^agent, %{id: ^id, action: :open_console, params: params}}
      assert %{vm_uuid: _, session_key: key} = params
      assert key != sid

      # The key attaches the agent's side; the browser's id does not.
      assert {:ok, ^sid} = Svmm.Console.attach_agent(key, self())
      Svmm.Console.close(sid)
    end

    test "open_console can ask for the serial console", ctx do
      assert {:ok, %{agent_id: agent}} =
               SvmmScheduler.open_console(ctx.uuid, owner: "alice", kind: :serial)

      assert_receive {:sent, ^agent, %{action: :open_console, params: %{kind: :serial}}}
      assert Svmm.Console.count() >= 1
    end

    test "open_console refuses what cannot be placed and leaves no session", ctx do
      before = Svmm.Console.count()
      assert {:error, :vm_not_found} = SvmmScheduler.open_console("nope", owner: "alice")
      assert Svmm.Console.count() == before
      refute_received {:sent, _, _}
      _ = ctx
    end

    test "open_console drops its session when the command cannot be sent", ctx do
      Application.put_env(:svmm, :agent_transport, Svmm.Agents.Transport.Noop)
      before = Svmm.Console.count()

      assert {:error, :no_transport} = SvmmScheduler.open_console(ctx.uuid, owner: "alice")
      assert Svmm.Console.count() == before
    end

    test "an agent that is too old gets no new VM and no console", ctx do
      register(ctx.agent, ctx.host, "")
      before = Svmm.Console.count()

      for result <- [
            SvmmScheduler.create_vm({:xml, "<domain/>"}, host_uuid: ctx.host),
            SvmmScheduler.create_vm({:xml, "<domain/>"},
              host_uuid: ctx.host,
              agent_id: ctx.agent
            ),
            SvmmScheduler.open_console(ctx.uuid, owner: "alice")
          ] do
        assert {:error, {:conflict, message}} = result
        assert message =~ "too old"
      end

      assert Svmm.Console.count() == before
      refute_received {:sent, _, _}
    end

    test "a new VM goes past the hosts whose agent is too old", ctx do
      {:ok, cluster} = Svmm.Topology.create_cluster("compat-#{ctx.host}")
      old = ctx.agent <> "-old"
      register(ctx.agent, ctx.host)
      register(old, ctx.host <> "-old", "0.13.0")
      for h <- [ctx.host, ctx.host <> "-old"], do: :ok = Svmm.Topology.assign_host(h, cluster.id)

      create = fn -> SvmmScheduler.create_vm({:xml, "<domain/>"}, cluster_id: cluster.id) end
      # Without the version, the old one would win: same memory, and the higher uuid.
      assert {:ok, %{agent_id: agent}} = create.()
      assert agent == ctx.agent

      register(ctx.agent, ctx.host, "0.13.0")
      assert {:error, {:conflict, message}} = create.()
      assert message =~ "svmm-proto 0.13.0"

      # Another reason is not hidden: these hosts have no memory at all.
      {:ok, spec} =
        Svmm.Agents.VmSpec.normalize(%{name: "big", memory_bytes: 1_073_741_824, vcpus: 1})

      assert {:error, :insufficient_memory} =
               SvmmScheduler.create_vm({:spec, spec}, cluster_id: cluster.id)
    end

    test "nothing is sent when placement refuses", ctx do
      assert {:error, :vm_not_found} = SvmmScheduler.submit(:start_vm, %{vm_uuid: "nope"})
      assert {:error, :unknown_action} = SvmmScheduler.submit(:create_vm, %{})
      refute_received {:sent, _, _}

      # The host went silent: the scheduler will not place work on it.
      Registry.touch_at(ctx.agent, %{}, DateTime.add(DateTime.utc_now(), -3600))

      assert {:error, :host_offline} =
               SvmmScheduler.submit(:start_vm, %{vm_uuid: ctx.uuid, agent_id: ctx.agent})

      refute_received {:sent, _, _}
    end
  end
end
