defmodule Svmm.Grpc.SessionOrSystemTest do
  use ExUnit.Case, async: false

  alias Svmm.Agent.V1.AgentService.Stub
  alias Svmm.Agents.Registry
  alias Svmm.Grpc.CommandDispatcher
  alias Svmm.{Audit, Inventory, Topology}
  alias SvmmProto.Events

  # The agents of one machine: "sys" is the system one, the others are session ones.
  setup do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    start_supervised!(
      {GRPC.Server.Supervisor, endpoint: Svmm.Grpc.Endpoint, port: port, start_server: true}
    )

    tag = "#{System.unique_integer([:positive])}"

    on_exit(fn ->
      for prefix <- ["topology/hosts/", "topology/connections/", "topology/vms/", "audit/"],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)),
          String.contains?(key, tag) or prefix == "audit/",
          do: EKV.delete(:svmm_cluster, key)
    end)

    %{
      port: port,
      host: "host-#{tag}",
      sys: "sys-#{tag}",
      alice: "alice-#{tag}",
      bob: "bob-#{tag}"
    }
  end

  test "session agents of several users share a host until the system agent comes", ctx do
    alice = come(ctx, ctx.alice, "alice")
    bob = come(ctx, ctx.bob, "bob")
    vm(ctx.alice, "vm-#{ctx.alice}")

    come(ctx, ctx.sys)

    for {stream, id} <- [{alice, ctx.alice}, {bob, ctx.bob}] do
      assert {:error, %GRPC.RPCError{status: 9, message: message}} = closed(stream)
      assert message =~ "the system agent #{ctx.sys} is connected"
      refute CommandDispatcher.connected?(id)
      assert {:error, :not_connected} = Svmm.Agents.command(id, :ping)
      assert %{status: :offline} = Registry.get_agent(id)

      assert [%{detail: %{system_agent: system}}] =
               Audit.list(action: "agent.session_closed", actor: id)

      assert system == ctx.sys
    end

    assert CommandDispatcher.connected?(ctx.sys)

    # The VM of the session is still known, as one nothing can be asked of.
    assert %{alive?: false, closed_session?: true, effective_state: :unknown_session_closed} =
             vm = Inventory.get_vm(ctx.alice, "vm-#{ctx.alice}")

    assert vm.connection_user == "alice"
    assert %{closed_session?: true, alive?: false} = connection(ctx, ctx.alice)
    assert %{closed_session?: false, alive?: true} = connection(ctx, ctx.sys)
  end

  test "a session agent is refused while the system one is connected, and not after", ctx do
    system = come(ctx, ctx.sys)

    # Not without a host either, once it has one.
    for _ <- 1..2 do
      session = try_in(ctx, ctx.alice, "alice")
      assert {:error, %GRPC.RPCError{status: 9}} = closed(session)
      refute CommandDispatcher.connected?(ctx.alice)
    end

    leave(ctx.sys, system)
    alice = come(ctx, ctx.alice, "alice")
    assert %{closed_session?: false, alive?: true} = connection(ctx, ctx.alice)
    leave(ctx.alice, alice)

    system = come(ctx, ctx.sys)
    down = try_in(ctx, ctx.alice, "alice", nil)
    assert {:error, %GRPC.RPCError{status: 9}} = closed(down)

    # The system one stays when its libvirt goes down, and still keeps the others out.
    register(system, ctx.sys, nil, "")
    again = try_in(ctx, ctx.alice, "alice")
    assert {:error, %GRPC.RPCError{status: 9}} = closed(again)
    assert CommandDispatcher.connected?(ctx.sys)
  end

  test "it does not matter how a session agent gets to the host of the system one", ctx do
    # In without a host, and then it says which one.
    alice = come(ctx, ctx.alice, "alice", nil)
    come(ctx, ctx.sys)
    assert CommandDispatcher.connected?(ctx.alice)
    register(alice, ctx.alice, ctx.host, "alice")
    assert {:error, %GRPC.RPCError{status: 9}} = closed(alice)
    refute CommandDispatcher.connected?(ctx.alice)
  end

  test "a session agent that turns into the system one sends the others away", ctx do
    alice = come(ctx, ctx.alice, "alice")
    bob = come(ctx, ctx.bob, "bob")
    register(alice, ctx.alice, ctx.host, "")
    assert {:error, %GRPC.RPCError{status: 9}} = closed(bob)
    assert CommandDispatcher.connected?(ctx.alice)
  end

  test "agents of another host are left alone", ctx do
    come(ctx, ctx.alice, "alice", "other-#{ctx.host}")
    come(ctx, ctx.sys)
    assert CommandDispatcher.connected?(ctx.alice)
    assert Audit.list(action: "agent.session_closed", actor: ctx.alice) == []
  end

  test "a system agent that has been silent for long keeps nobody out", ctx do
    system = come(ctx, ctx.sys)
    Registry.touch_at(ctx.sys, %{}, DateTime.add(DateTime.utc_now(), -121))

    alice = come(ctx, ctx.alice, "alice")
    assert {:error, %GRPC.RPCError{status: 9, message: "nothing was heard" <> _}} = closed(system)

    # It was alive after all: it comes back and the session ends.
    come(ctx, ctx.sys)
    assert {:error, %GRPC.RPCError{status: 9}} = closed(alice)
  end

  test "of the two that come at once, the system one stays", ctx do
    for n <- 1..10 do
      {sys, alice} = {"#{ctx.sys}-#{n}", "#{ctx.alice}-#{n}"}
      host = "#{ctx.host}-#{n}"

      # Both wait for the same decision about the host.
      {system, session} =
        Topology.one_host_at_a_time(host, fn ->
          session = try_in(ctx, alice, "alice", host)
          system = try_in(ctx, sys, nil, host)
          Process.sleep(30)
          {system, session}
        end)

      assert {:error, %GRPC.RPCError{status: 9}} = closed(session)
      assert eventually(fn -> CommandDispatcher.connected?(sys) end)
      refute CommandDispatcher.connected?(alice)
      leave(sys, system)
    end
  end

  test "an event that was waiting does not hide why the session ended", ctx do
    alice = come(ctx, ctx.alice, "alice")
    pid = CommandDispatcher.stream(ctx.alice)
    suspend(pid)
    GRPC.Stub.send_request(alice, Events.new_heartbeat("svmm-agent/#{ctx.alice}", "0.9.0"))
    assert eventually(fn -> Process.info(pid, :message_queue_len) != {:message_queue_len, 0} end)

    come(ctx, ctx.sys)
    :erlang.resume_process(pid)
    assert {:error, %GRPC.RPCError{status: 9}} = closed(alice)
  end

  test "an event that was being taken does not put the agent online again", ctx do
    alice = come(ctx, ctx.alice, "alice")
    pid = CommandDispatcher.stream(ctx.alice)
    suspend(pid)
    come(ctx, ctx.sys)
    # What the event does when it ends after the stream lost its place.
    Registry.touch(ctx.alice)
    assert Registry.online?(ctx.alice)

    :erlang.resume_process(pid)
    assert {:error, %GRPC.RPCError{status: 9}} = closed(alice)
    refute Registry.online?(ctx.alice)
  end

  test "a session that ended is not alive when the system agent leaves before it is back", ctx do
    come(ctx, ctx.alice, "alice")
    vm(ctx.alice, "vm-#{ctx.alice}")
    system = come(ctx, ctx.sys)
    leave(ctx.sys, system)
    assert eventually(fn -> not Registry.online?(ctx.sys) end)

    assert %{closed_session?: false, alive?: false} = connection(ctx, ctx.alice)
    assert %{alive?: false} = Inventory.get_vm(ctx.alice, "vm-#{ctx.alice}")
  end

  defp come(ctx, id, user \\ nil, host \\ :own) do
    stream = try_in(ctx, id, user, host)
    assert eventually(fn -> CommandDispatcher.connected?(id) end)
    stream
  end

  defp try_in(ctx, id, user, host \\ :own) do
    {:ok, channel} = GRPC.Stub.connect("localhost:#{ctx.port}")
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)
    stream = Stub.connect(channel)
    register(stream, id, if(host == :own, do: ctx.host, else: host), user || "")
    stream
  end

  defp register(stream, id, uuid, user) do
    host = uuid && %Svmm.Agent.V1.HostHardware{uuid: uuid, hostname: uuid, cpu_count: 8}
    type = if user == "", do: :CONNECTION_TYPE_SYSTEM, else: :CONNECTION_TYPE_SESSION

    GRPC.Stub.send_request(
      stream,
      Events.new_registration("svmm-agent/#{id}", %Svmm.Agent.V1.Registration{
        connection_type: type,
        user: user,
        agent_version: "0.9.0",
        libvirt_status: if(host, do: :LIBVIRT_STATUS_OK, else: :LIBVIRT_STATUS_UNAVAILABLE),
        host: host
      })
    )
  end

  defp vm(agent, uuid) do
    vm = %{uuid: uuid, name: uuid, vcpus: 2, memory_bytes: 2048, xml: "<domain/>"}
    {:ok, :created} = Topology.put_vm(agent, vm, DateTime.utc_now())
  end

  defp connection(ctx, id) do
    # The registry is told with casts.
    _ = Registry.get_agent(id)
    Enum.find(Inventory.get_host(ctx.host).connections, &(&1.agent_id == id))
  end

  defp leave(id, stream) do
    GRPC.Stub.end_stream(stream)
    assert eventually(fn -> not CommandDispatcher.connected?(id) end)
  end

  # Stops the process of a stream when it is done with what it got.
  defp suspend(pid) do
    idle = {:current_function, {Svmm.Grpc.AgentServer, :loop, 3}}
    assert eventually(fn -> Process.info(pid, :current_function) == idle end)
    :erlang.suspend_process(pid)
  end

  # The error the server closed the stream with.
  defp closed(stream) do
    with {:ok, replies} <- GRPC.Stub.recv(stream, timeout: 5_000),
         do: Enum.find(replies, &match?({:error, _}, &1))
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end
end
