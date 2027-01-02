defmodule Svmm.Grpc.AgentServerTest do
  use ExUnit.Case, async: false

  alias Io.Cloudevents.V1.CloudEvent
  alias Svmm.Agent.V1.AgentService.Stub
  alias Svmm.Agents.{Event, Registry}
  alias Svmm.Grpc.{AgentServer, CommandDispatcher}
  alias SvmmProto.Events

  setup do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    start_supervised!(
      {GRPC.Server.Supervisor, endpoint: Svmm.Grpc.Endpoint, port: port, start_server: true}
    )

    {:ok, channel} = GRPC.Stub.connect("localhost:#{port}")
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)

    on_exit(fn ->
      for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "topology/connections/agent-")),
          do: EKV.delete(:svmm_cluster, key)
    end)

    Phoenix.PubSub.subscribe(Svmm.PubSub, "agents")
    %{channel: channel}
  end

  # A stream speaks for its agent from its registration on; this one has no libvirt.
  defp open(channel, id) do
    stream = Stub.connect(channel)

    GRPC.Stub.send_request(
      stream,
      Events.new_registration("svmm-agent/#{id}", %Svmm.Agent.V1.Registration{
        agent_version: "0.1.0",
        libvirt_status: :LIBVIRT_STATUS_UNAVAILABLE
      })
    )

    stream
  end

  test "a heartbeat marks the agent online and is broadcast", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)

    GRPC.Stub.send_request(stream, Events.new_heartbeat("svmm-agent/#{id}", "0.1.0"))

    assert_receive %Event{kind: :heartbeat, agent_id: ^id, payload: %{agent_version: "0.1.0"}},
                   5_000

    _ = :sys.get_state(Registry)
    assert %{status: :online} = Registry.get_agent(id)
    assert CommandDispatcher.connected?(id)

    GRPC.Stub.end_stream(stream)
  end

  test "unknown event types and bad sources are dropped without killing the stream", %{
    channel: channel
  } do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)

    GRPC.Stub.send_request(stream, %CloudEvent{
      id: "1",
      source: "svmm-agent/#{id}",
      spec_version: "1.0",
      type: "io.svmm.unknown.v9"
    })

    GRPC.Stub.send_request(stream, %CloudEvent{id: "2", source: "bogus", type: "x"})
    GRPC.Stub.send_request(stream, Events.new_heartbeat("svmm-agent/#{id}", "0.1.0"))

    assert_receive %Event{kind: :heartbeat, agent_id: ^id}, 5_000
    GRPC.Stub.end_stream(stream)
  end

  test "registration, vm and sync events reach the inventory", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    host = "host-#{id}"
    source = "svmm-agent/#{id}"
    stream = Stub.connect(channel)

    on_exit(fn ->
      for prefix <- ["topology/hosts/", "topology/connections/", "topology/vms/"],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)),
          String.contains?(key, id) do
        EKV.delete(:svmm_cluster, key)
      end
    end)

    reg = %Svmm.Agent.V1.Registration{
      connection_type: :CONNECTION_TYPE_SESSION,
      user: "alice",
      agent_version: "0.2.0",
      host: %Svmm.Agent.V1.HostHardware{uuid: host, hostname: "kvm1", cpu_count: 8}
    }

    vm = fn uuid ->
      %Svmm.Agent.V1.Vm{
        change: :CHANGE_ADDED,
        uuid: uuid,
        name: "n-#{uuid}",
        state: :STATE_RUNNING,
        vcpus: 2,
        memory_bytes: 1024,
        xml: "<domain/>"
      }
    end

    for ev <- [
          Events.new_registration(source, reg),
          Events.new_vm(source, vm.("v1")),
          Events.new_vm(source, vm.("v2")),
          Events.new_vm_sync_complete(source, ["v1"])
        ] do
      GRPC.Stub.send_request(stream, ev)
    end

    assert_receive %Event{kind: :vm_sync_complete, agent_id: ^id}, 5_000

    assert %{connections: [%{connection_type: :session, user: "alice"}], vm_count: 1} =
             Svmm.Inventory.get_host(host)

    assert %{state: :running, vcpus: 2, xml: "<domain/>"} = Svmm.Inventory.get_vm(id, "v1")
    refute Svmm.Inventory.get_vm(id, "v2")
    assert CommandDispatcher.connected_count() >= 1

    GRPC.Stub.end_stream(stream)
  end

  # A host first seen by an agent that could not say what guests can use, then by one that
  # says why: the host the page reads carries the reason (the update reaches the stored host).
  test "the reason an agent could not describe guests reaches the host", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    host = "host-#{id}"
    source = "svmm-agent/#{id}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, "agents")

    on_exit(fn ->
      for prefix <- ["topology/hosts/", "topology/connections/"],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)),
          String.contains?(key, id) do
        EKV.delete(:svmm_cluster, key)
      end
    end)

    registration = fn caps ->
      Events.new_registration(source, %Svmm.Agent.V1.Registration{
        connection_type: :CONNECTION_TYPE_SYSTEM,
        agent_version: "0.3.0",
        libvirt_status: :LIBVIRT_STATUS_OK,
        host: %Svmm.Agent.V1.HostHardware{uuid: host, hostname: "kvm1", cpu_count: 8},
        capabilities: caps
      })
    end

    old = %Svmm.Agent.V1.HostCapabilities{libvirt_version: "10.0.0"}
    stream = Stub.connect(channel)
    GRPC.Stub.send_request(stream, registration.(old))
    assert_receive %Event{kind: :registration, agent_id: ^id}, 5_000
    assert %{capabilities: caps} = Svmm.Inventory.get_host(host)
    refute Map.has_key?(caps, :domain_error)

    why = "libvirt could not describe x86_64 guests: no emulator binary"
    GRPC.Stub.send_request(stream, registration.(%{old | domain_error: why}))
    assert_receive %Event{kind: :registration, agent_id: ^id}, 5_000

    # The inventory is read from EKV, which can take a moment to show a write.
    caps =
      eventually(
        fn -> Svmm.Inventory.get_host(host).capabilities end,
        &(&1[:domain_error] == why)
      )

    assert %{libvirt_version: "10.0.0", domain_error: ^why} = caps
    refute Map.has_key?(caps, :domain)
    GRPC.Stub.end_stream(stream)
  end

  # Calls `fun` until `ok?` accepts its value, for at most two seconds; returns the last value.
  defp eventually(fun, ok?, tries \\ 40) do
    value = fun.()

    if ok?.(value) or tries == 0 do
      value
    else
      receive do
      after
        50 -> eventually(fun, ok?, tries - 1)
      end
    end
  end

  test "usage reports reach the usage store", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)
    Phoenix.PubSub.subscribe(Svmm.PubSub, "agents")

    sample = %Svmm.Agent.V1.VmUsage.Sample{
      vm_uuid: "u1",
      vcpus: 2,
      cpu_time_ns: 10,
      memory_total_bytes: 2048,
      memory_used_bytes: 1024,
      memory_used_known: true
    }

    GRPC.Stub.send_request(stream, Events.new_vm_usage("svmm-agent/#{id}", [sample]))

    assert_receive %Event{kind: :vm_usage, agent_id: ^id}, 5_000
    assert %{memory_used_bytes: 1024, vcpus: 2} = Svmm.Agents.VmUsage.get(id, "u1")
    GRPC.Stub.end_stream(stream)
  end

  test "the use of the host reaches the store", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)

    usage = %Svmm.Agent.V1.HostUsage{memory_total_bytes: 1000, memory_available_bytes: 400}
    GRPC.Stub.send_request(stream, Events.new_host_usage("svmm-agent/#{id}", usage))

    assert_receive %Event{kind: :host_usage, agent_id: ^id}, 5_000
    assert %{memory_used_bytes: 600, cpu_percent: nil} = Svmm.Agents.HostUsage.get(id)
    GRPC.Stub.end_stream(stream)
  end

  test "host resources reach the store", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)
    Phoenix.PubSub.subscribe(Svmm.PubSub, "agents")

    res = %Svmm.Agent.V1.HostResources{
      networks: [%Svmm.Agent.V1.HostResources.Network{name: "default"}]
    }

    GRPC.Stub.send_request(stream, Events.new_host_resources("svmm-agent/#{id}", res))

    assert_receive %Event{kind: :host_resources, agent_id: ^id}, 5_000
    assert %{networks: [%{name: "default"}], pools: []} = Svmm.Agents.HostResources.get(id)
    GRPC.Stub.end_stream(stream)
  end

  test "goodbye is kept on the agent until its next heartbeat", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)
    source = "svmm-agent/#{id}"

    goodbye = %Svmm.Agent.V1.Goodbye{
      reason: :REASON_REBOOT,
      message: "SIGTERM",
      expected_seconds: 120
    }

    GRPC.Stub.send_request(stream, Events.new_goodbye(source, goodbye))

    assert_receive %Event{kind: :goodbye, agent_id: ^id}, 5_000

    assert %{
             goodbye: %{
               reason: :reboot,
               message: "SIGTERM",
               expected_seconds: 120,
               at: %DateTime{}
             }
           } =
             Registry.get_agent(id)

    GRPC.Stub.send_request(stream, Events.new_heartbeat(source, "0.2.0"))
    assert_receive %Event{kind: :heartbeat, agent_id: ^id}, 5_000
    refute Map.has_key?(Registry.get_agent(id), :goodbye)
    GRPC.Stub.end_stream(stream)
  end

  test "snapshots reach the store and a removed VM forgets them", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)
    source = "svmm-agent/#{id}"

    snaps = %Svmm.Agent.V1.VmSnapshots{
      vm_uuid: "u9",
      snapshots: [%Svmm.Agent.V1.VmSnapshots.Snapshot{name: "s1", current: true}]
    }

    GRPC.Stub.send_request(stream, Events.new_vm_snapshots(source, snaps))
    assert_receive %Event{kind: :vm_snapshots, agent_id: ^id}, 5_000
    assert [%{name: "s1", current: true}] = Svmm.Agents.VmSnapshots.get(id, "u9")

    GRPC.Stub.send_request(
      stream,
      Events.new_vm(source, %Svmm.Agent.V1.Vm{change: :CHANGE_REMOVED, uuid: "u9"})
    )

    assert_receive %Event{kind: :vm, agent_id: ^id}, 5_000
    assert Svmm.Agents.VmSnapshots.get(id, "u9") == []
    GRPC.Stub.end_stream(stream)
  end

  test "pool volumes reach the store", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)
    Phoenix.PubSub.subscribe(Svmm.PubSub, "agents")

    report = %Svmm.Agent.V1.PoolVolumes{
      pool: "images",
      volumes: [
        %Svmm.Agent.V1.PoolVolumes.Volume{name: "a.qcow2", path: "/i/a.qcow2", capacity_bytes: 9}
      ]
    }

    GRPC.Stub.send_request(stream, Events.new_pool_volumes("svmm-agent/#{id}", report))

    assert_receive %Event{kind: :pool_volumes, agent_id: ^id}, 5_000

    assert %{volumes: [%{name: "a.qcow2", capacity_bytes: 9}]} =
             Svmm.Agents.PoolVolumes.get(id, "images")

    GRPC.Stub.end_stream(stream)
  end

  test "a payload that cannot be decoded is dropped", %{channel: channel} do
    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
    stream = open(channel, id)

    GRPC.Stub.send_request(stream, %CloudEvent{
      id: "1",
      source: "svmm-agent/#{id}",
      spec_version: "1.0",
      type: Events.type_vm()
    })

    GRPC.Stub.send_request(stream, Events.new_heartbeat("svmm-agent/#{id}", "0.1.0"))
    assert_receive %Event{kind: :heartbeat, agent_id: ^id}, 5_000
    GRPC.Stub.end_stream(stream)
  end

  describe "commands" do
    alias Svmm.Agent.V1.CommandResult
    alias Svmm.Agents.Commands

    defp connect_agent(channel) do
      id = "agent-#{System.unique_integer([:positive])}"
      Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))
      stream = open(channel, id)
      GRPC.Stub.send_request(stream, Events.new_heartbeat("svmm-agent/#{id}", "0.1.0"))
      assert_receive %Event{kind: :heartbeat, agent_id: ^id}, 5_000
      {id, stream}
    end

    # The progress goes through the stream asynchronously: wait for it to land on the command.
    defp wait_for_progress(cmd_id, tries \\ 50) do
      case Commands.get(cmd_id) do
        %{progress: %{percent: 30}} ->
          :ok

        _ when tries > 0 ->
          Process.sleep(20)
          wait_for_progress(cmd_id, tries - 1)

        other ->
          flunk("no progress arrived: #{inspect(other)}")
      end
    end

    defp next_command(stream) do
      {:ok, replies} = GRPC.Stub.recv(stream)
      [{:ok, %CloudEvent{} = ev}] = replies |> Stream.take(1) |> Enum.to_list()
      ev
    end

    test "a command reaches the agent and its result completes it", %{channel: channel} do
      {id, stream} = connect_agent(channel)

      assert {:ok, cmd_id} = Svmm.Agents.command(id, :ping, %{echo: "hi"})
      assert %{status: :pending} = Commands.get(cmd_id)

      ev = next_command(stream)
      assert ev.id == cmd_id
      assert ev.type == Events.type_ping()
      assert {:ok, %{echo: "hi"}} = Events.parse_ping(ev)

      result = %CommandResult{status: :STATUS_OK, data: %{"echo" => "hi"}}

      GRPC.Stub.send_request(
        stream,
        Events.new_command_result("svmm-agent/#{id}", cmd_id, result)
      )

      assert_receive %Event{
                       kind: :command_result,
                       agent_id: ^id,
                       payload: %{command_id: ^cmd_id}
                     },
                     5_000

      assert %{status: :ok, result: %{data: %{"echo" => "hi"}}} = Commands.get(cmd_id)

      GRPC.Stub.end_stream(stream)
    end

    test "start_vm, stop_vm and full_refresh are encoded for the agent", %{channel: channel} do
      {id, stream} = connect_agent(channel)

      {:ok, start_id} = Svmm.Agents.command(id, :start_vm, %{vm_uuid: "vm-1"})
      {:ok, stop_id} = Svmm.Agents.command(id, :stop_vm, %{vm_uuid: "vm-1", force: true})
      {:ok, _} = Svmm.Agents.command(id, :full_refresh)

      # One recv per stream; the replies then come out in order.
      {:ok, replies} = GRPC.Stub.recv(stream)
      [{:ok, start}, {:ok, stop}, {:ok, refresh}] = replies |> Stream.take(3) |> Enum.to_list()

      assert start.id == start_id
      assert {:ok, %{vm_uuid: "vm-1"}} = Events.parse_start_vm(start)
      assert stop.id == stop_id
      assert {:ok, %{vm_uuid: "vm-1", force: true}} = Events.parse_stop_vm(stop)
      assert {:ok, _} = Events.parse_full_refresh(refresh)

      GRPC.Stub.end_stream(stream)
    end

    test "progress is recorded on the command until its result arrives", %{channel: channel} do
      alias Svmm.Agent.V1.CommandProgress

      {id, stream} = connect_agent(channel)
      {:ok, cmd_id} = Svmm.Agents.command(id, :start_vm, %{vm_uuid: "vm-1"})
      _ = next_command(stream)

      progress = %CommandProgress{
        step: "copying",
        message: "Copying a",
        percent: 30,
        bytes_done: 3,
        bytes_total: 10
      }

      GRPC.Stub.send_request(
        stream,
        Events.new_command_progress("svmm-agent/#{id}", cmd_id, progress)
      )

      wait_for_progress(cmd_id)

      assert %{status: :pending, progress: %{step: "copying", bytes_total: 10}} =
               Commands.get(cmd_id)

      GRPC.Stub.send_request(
        stream,
        Events.new_command_result("svmm-agent/#{id}", cmd_id, %CommandResult{status: :STATUS_OK})
      )

      assert_receive %Event{kind: :command_result}, 5_000
      assert %{status: :ok} = Commands.get(cmd_id)

      GRPC.Stub.end_stream(stream)
    end

    test "an error result marks the command as failed", %{channel: channel} do
      {id, stream} = connect_agent(channel)
      {:ok, cmd_id} = Svmm.Agents.command(id, :start_vm, %{vm_uuid: "missing"})
      _ = next_command(stream)

      result = %CommandResult{
        status: :STATUS_ERROR,
        error_code: :ERROR_CODE_NOT_FOUND,
        message: "no such vm"
      }

      GRPC.Stub.send_request(
        stream,
        Events.new_command_result("svmm-agent/#{id}", cmd_id, result)
      )

      assert_receive %Event{kind: :command_result}, 5_000

      assert %{status: :error, result: %{error_code: :not_found, message: "no such vm"}} =
               Commands.get(cmd_id)

      GRPC.Stub.end_stream(stream)
    end

    test "a result without a correlation id is dropped", %{channel: channel} do
      {id, stream} = connect_agent(channel)
      {:ok, cmd_id} = Svmm.Agents.command(id, :ping)
      _ = next_command(stream)

      bad =
        Events.new_command_result("svmm-agent/#{id}", cmd_id, %CommandResult{status: :STATUS_OK})

      GRPC.Stub.send_request(stream, %{
        bad
        | attributes: Map.delete(bad.attributes, "correlationid")
      })

      GRPC.Stub.send_request(stream, Events.new_heartbeat("svmm-agent/#{id}", "0.1.0"))

      assert_receive %Event{kind: :heartbeat, agent_id: ^id}, 5_000
      refute_received %Event{kind: :command_result}
      assert %{status: :pending} = Commands.get(cmd_id)
      GRPC.Stub.end_stream(stream)
    end

    test "a result from another agent does not complete the command", %{channel: channel} do
      {id, stream} = connect_agent(channel)
      {other, other_stream} = connect_agent(channel)
      {:ok, cmd_id} = Svmm.Agents.command(id, :ping)
      _ = next_command(stream)

      result = %CommandResult{status: :STATUS_OK}

      GRPC.Stub.send_request(
        other_stream,
        Events.new_command_result("svmm-agent/#{other}", cmd_id, result)
      )

      assert_receive %Event{kind: :command_result, agent_id: ^other}, 5_000

      assert %{status: :pending} = Commands.get(cmd_id)
      GRPC.Stub.end_stream(stream)
      GRPC.Stub.end_stream(other_stream)
    end

    test "commands to an agent without a stream fail fast and are not tracked" do
      assert {:error, :not_connected} = Svmm.Agents.command("nobody-home", :ping)
      assert Commands.list("nobody-home") == []
    end

    test "a command the server cannot encode is failed at once, not left pending", %{
      channel: channel
    } do
      {id, stream} = connect_agent(channel)
      Phoenix.PubSub.subscribe(Svmm.PubSub, Commands.topic())

      cmd = %Svmm.Agents.Command{id: "enc-#{id}", action: :reboot, params: %{}}
      :ok = Commands.track(cmd, id)
      assert :ok = CommandDispatcher.send_command(id, cmd)

      assert_receive {:command_updated, %{id: cmd_id, status: :error}} when cmd_id == cmd.id,
                     5_000

      assert %{result: %{error_code: :unsupported}} = Commands.get(cmd.id)
      GRPC.Stub.end_stream(stream)
    end
  end

  test "agent_id_from_source/1" do
    assert AgentServer.agent_id_from_source("svmm-agent/host-1") == "host-1"
    assert AgentServer.agent_id_from_source("svmm-agent/") == nil
    assert AgentServer.agent_id_from_source("other/host-1") == nil
    assert AgentServer.agent_id_from_source(nil) == nil
  end
end
