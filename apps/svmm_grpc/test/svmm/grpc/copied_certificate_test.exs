defmodule Svmm.Grpc.CopiedCertificateTest do
  use ExUnit.Case, async: false

  alias Svmm.Agent.V1.AgentService.Stub
  alias Svmm.Agents.{Event, Registry}
  alias Svmm.Grpc.CommandDispatcher
  alias Svmm.{Audit, Topology}
  alias SvmmProto.Events

  # Two machines with the same agent id, which is what a copied certificate gives.
  setup do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    start_supervised!(
      {GRPC.Server.Supervisor, endpoint: Svmm.Grpc.Endpoint, port: port, start_server: true}
    )

    id = "agent-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))

    on_exit(fn ->
      for prefix <- ["topology/hosts/", "topology/connections/", "audit/"],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)),
          String.contains?(key, id) or prefix == "audit/",
          do: EKV.delete(:svmm_cluster, key)
    end)

    good = connect(port)
    register(good, id, "good-#{id}")
    assert_receive %Event{kind: :registration, agent_id: ^id}, 5_000
    good_pid = stream_of(id)
    %{id: id, port: port, good: good, good_pid: good_pid, host: "good-#{id}"}
  end

  test "another host with the agent's id is refused and changes nothing of the agent", ctx do
    before = Topology.get_connection(ctx.id)
    copy = connect(ctx.port)
    register(copy, ctx.id, "copy-#{ctx.id}")

    assert {:error, %GRPC.RPCError{status: 7, message: message}} = closed(copy)
    assert message =~ "duplicate agent id or certificate"
    assert stream_of(ctx.id) == ctx.good_pid
    assert %{status: :online} = Registry.get_agent(ctx.id)

    assert Map.delete(Topology.get_connection(ctx.id), :refusals) == before
    refute Topology.refused?(ctx.id)
    assert %{refusals: [%{host: "copy-" <> _, kind: :system}]} = Topology.get_connection(ctx.id)

    # The agent still gets commands, and what it says is still taken.
    assert {:ok, _} = Svmm.Agents.command(ctx.id, :ping)
    heartbeat(ctx.good, ctx.id)
    assert_receive %Event{kind: :heartbeat}, 5_000
  end

  test "the attempts are recorded once", ctx do
    for _ <- 1..3 do
      copy = connect(ctx.port)
      register(copy, ctx.id, "copy-#{ctx.id}")
      assert {:error, _} = closed(copy)
    end

    assert [%{outcome: :denied, detail: %{duplicate: "agent id or certificate"} = detail}] =
             Audit.list(action: "agent.identity_changed", actor: ctx.id)

    assert detail.bound_host == ctx.host
  end

  test "what another stream sends before it says its host is dropped", ctx do
    copy = connect(ctx.port)
    heartbeat(copy, ctx.id)
    register(copy, ctx.id, "copy-#{ctx.id}")

    assert {:error, _} = closed(copy)
    refute_received %Event{kind: :heartbeat}
    assert stream_of(ctx.id) == ctx.good_pid
  end

  test "a restarted agent takes the place of its older stream", ctx do
    again = connect(ctx.port)
    register(again, ctx.id, ctx.host)
    assert_receive %Event{kind: :registration}, 5_000

    assert {:error, %GRPC.RPCError{status: 10}} = closed(ctx.good)
    assert stream_of(ctx.id) not in [nil, ctx.good_pid]
    assert %{status: :online} = Registry.get_agent(ctx.id)
  end

  test "a stream that cannot say its host waits while the first one is alive", ctx do
    second = connect(ctx.port)
    register(second, ctx.id, nil)
    assert {:error, %GRPC.RPCError{status: 14}} = closed(second)
    assert stream_of(ctx.id) == ctx.good_pid
    assert %{libvirt_status: :ok} = Topology.get_connection(ctx.id)

    ref = Process.monitor(ctx.good_pid)
    GRPC.Stub.end_stream(ctx.good)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000

    third = connect(ctx.port)
    register(third, ctx.id, nil)
    assert_receive %Event{kind: :registration}, 5_000
    assert stream_of(ctx.id) != nil
    assert %{host_uuid: host, libvirt_status: :unavailable} = Topology.get_connection(ctx.id)
    assert host == ctx.host
  end

  test "it does not wait for a stream that has been silent for long", ctx do
    Registry.touch_at(ctx.id, %{}, DateTime.add(DateTime.utc_now(), -121))
    second = connect(ctx.port)
    register(second, ctx.id, nil)

    assert_receive %Event{kind: :registration}, 5_000
    assert {:error, %GRPC.RPCError{status: 10}} = closed(ctx.good)
    assert stream_of(ctx.id) not in [nil, ctx.good_pid]
  end

  test "another host is refused too when the agent has been silent for long", ctx do
    Registry.touch_at(ctx.id, %{}, DateTime.add(DateTime.utc_now(), -121))
    copy = connect(ctx.port)
    register(copy, ctx.id, "copy-#{ctx.id}")

    assert {:error, %GRPC.RPCError{status: 7}} = closed(copy)
    assert {:error, %GRPC.RPCError{status: 10}} = closed(ctx.good)
    assert Topology.refused?(ctx.id)
    refute CommandDispatcher.connected?(ctx.id)
    assert %{status: :offline} = Registry.get_agent(ctx.id)
  end

  test "a refused copy never has the stream, not even for a moment", ctx do
    ref = Process.monitor(ctx.good_pid)
    GRPC.Stub.end_stream(ctx.good)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000

    {test, id} = {self(), ctx.id}

    :sys.install(
      CommandDispatcher,
      {:claims,
       fn state, event, _name ->
         with {:in, {:"$gen_call", _from, {:register_stream, ^id, _pid}}} <- event,
              do: send(test, :claimed)

         state
       end, nil}
    )

    on_exit(fn -> :sys.remove(CommandDispatcher, :claims) end)

    copy = connect(ctx.port)
    register(copy, ctx.id, "copy-#{ctx.id}")
    assert {:error, %GRPC.RPCError{status: 7}} = closed(copy)
    refute_received :claimed
  end

  test "an older stream does not take its place back with a late registration", ctx do
    suspend(ctx.good_pid)
    register(ctx.good, ctx.id, ctx.host)

    assert eventually(fn ->
             Process.info(ctx.good_pid, :message_queue_len) != {:message_queue_len, 0}
           end)

    again = connect(ctx.port)
    register(again, ctx.id, ctx.host)
    assert_receive %Event{kind: :registration}, 5_000
    newer = stream_of(ctx.id)
    assert newer != ctx.good_pid

    :erlang.resume_process(ctx.good_pid)
    assert {:error, %GRPC.RPCError{status: 10}} = closed(ctx.good)
    assert stream_of(ctx.id) == newer
    assert Process.alive?(newer)
  end

  test "a stream that ends waits for a decision about its agent", ctx do
    ref = Process.monitor(ctx.good_pid)

    Topology.one_agent_at_a_time(ctx.id, fn ->
      GRPC.Stub.end_stream(ctx.good)
      refute_receive {:DOWN, ^ref, _, _, _}, 300
      assert stream_of(ctx.id) == ctx.good_pid
    end)

    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    refute CommandDispatcher.connected?(ctx.id)
    assert eventually(fn -> match?(%{status: :offline}, Registry.get_agent(ctx.id)) end)
  end

  test "an older stream writes nothing after it was replaced", ctx do
    suspend(ctx.good_pid)
    heartbeat(ctx.good, ctx.id)

    assert eventually(fn ->
             Process.info(ctx.good_pid, :message_queue_len) != {:message_queue_len, 0}
           end)

    again = connect(ctx.port)
    register(again, ctx.id, ctx.host)
    assert_receive %Event{kind: :registration}, 5_000

    # The newer one ends too: the place is free, and still not the older one's.
    ref = Process.monitor(stream_of(ctx.id))
    GRPC.Stub.end_stream(again)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000

    :erlang.resume_process(ctx.good_pid)
    assert {:error, %GRPC.RPCError{status: 10}} = closed(ctx.good)
    refute_received %Event{kind: :heartbeat}
    refute CommandDispatcher.connected?(ctx.id)
  end

  test "a refused copy does not get in by saying its libvirt is down", ctx do
    leave(ctx)
    copy = connect(ctx.port)
    register(copy, ctx.id, "copy-#{ctx.id}")
    assert {:error, %GRPC.RPCError{status: 7}} = closed(copy)

    copy = connect(ctx.port)
    register(copy, ctx.id, nil)
    assert {:error, %GRPC.RPCError{status: 7, message: message}} = closed(copy)
    assert message =~ "waits for an administrator"
    refute CommandDispatcher.connected?(ctx.id)
    assert {:error, :not_connected} = Svmm.Agents.command(ctx.id, :ping)

    # The agent itself comes back with its host.
    good = connect(ctx.port)
    register(good, ctx.id, ctx.host)
    assert eventually(fn -> CommandDispatcher.connected?(ctx.id) end)
    refute Topology.refused?(ctx.id)
  end

  test "an agent that claims the host of another gets no commands, and is reported once", ctx do
    id = "new-#{ctx.id}"

    for _ <- 1..3 do
      rogue = connect(ctx.port)
      register(rogue, id, ctx.host)

      assert {:error, %GRPC.RPCError{status: 7, message: "duplicate host UUID" <> _}} =
               closed(rogue)

      refute CommandDispatcher.connected?(id)
    end

    assert Topology.refused?(id)
    refute Registry.online?(id)
    assert [_once] = Audit.list(action: "agent.host_claim_refused", actor: id)
    assert stream_of(ctx.id) == ctx.good_pid

    :ok = Topology.bind(id, ctx.host)
    allowed = connect(ctx.port)
    register(allowed, id, ctx.host)
    assert eventually(fn -> CommandDispatcher.connected?(id) end)
  end

  test "a session agent that turns into a second system agent loses its commands", ctx do
    # The host still belongs to the system agent, which is away.
    leave(ctx)
    id = "ses-#{ctx.id}"
    session = connect(ctx.port)
    register(session, id, ctx.host, :CONNECTION_TYPE_SESSION)
    assert eventually(fn -> CommandDispatcher.connected?(id) end)
    pid = stream_of(id)

    # On another stream, while the accepted one is alive: that one keeps its place.
    other = connect(ctx.port)
    register(other, id, ctx.host)
    assert {:error, %GRPC.RPCError{status: 7}} = closed(other)
    assert stream_of(id) == pid
    refute Topology.refused?(id)

    # On its own stream: it is out.
    register(session, id, ctx.host)
    assert {:error, %GRPC.RPCError{status: 7}} = closed(session)
    refute CommandDispatcher.connected?(id)
    assert Topology.refused?(id)
  end

  test "a second connection of another kind is recorded once, and does not get in later", ctx do
    # The host still belongs to the system agent, which is away.
    leave(ctx)
    id = "ses-#{ctx.id}"
    session = connect(ctx.port)
    register(session, id, ctx.host, :CONNECTION_TYPE_SESSION)
    assert eventually(fn -> CommandDispatcher.connected?(id) end)
    before = Topology.get_connection(id)

    for _ <- 1..2 do
      other = connect(ctx.port)
      register(other, id, ctx.host)
      assert {:error, %GRPC.RPCError{status: 7}} = closed(other)
    end

    assert [_once] = Audit.list(action: "agent.host_claim_refused", actor: id)
    assert %{refusals: [%{host: host, kind: :system}]} = Topology.get_connection(id)
    assert host == ctx.host
    assert Map.delete(Topology.get_connection(id), :refusals) == before

    # The accepted one says its libvirt is down, on its own stream: it stays, and so does the record.
    register(session, id, nil, :CONNECTION_TYPE_SESSION)

    assert eventually(fn ->
             match?(%{libvirt_status: :unavailable}, Topology.get_connection(id))
           end)

    assert CommandDispatcher.connected?(id)

    leave(%{good_pid: stream_of(id), good: session})
    other = connect(ctx.port)
    register(other, id, nil)
    assert {:error, %GRPC.RPCError{status: 7}} = closed(other)
    refute CommandDispatcher.connected?(id)

    # With its own host and kind it is the agent again.
    again = connect(ctx.port)
    register(again, id, ctx.host, :CONNECTION_TYPE_SESSION)
    assert eventually(fn -> CommandDispatcher.connected?(id) end)
    refute is_map_key(Topology.get_connection(id), :refusals)
  end

  test "a copy seen while the agent was connected does not get in without a host later", ctx do
    copy = connect(ctx.port)
    register(copy, ctx.id, "copy-#{ctx.id}")
    assert {:error, _} = closed(copy)
    leave(ctx)

    copy = connect(ctx.port)
    register(copy, ctx.id, nil)
    assert {:error, %GRPC.RPCError{status: 7}} = closed(copy)
    refute CommandDispatcher.connected?(ctx.id)

    good = connect(ctx.port)
    register(good, ctx.id, ctx.host)
    assert eventually(fn -> CommandDispatcher.connected?(ctx.id) end)
  end

  test "two copies that take turns are recorded once each, with the agent there or away", ctx do
    try_both = fn ->
      for name <- ["copy1", "copy2", "copy1", "copy2"] do
        copy = connect(ctx.port)
        register(copy, ctx.id, "#{name}-#{ctx.id}")
        assert {:error, %GRPC.RPCError{status: 7}} = closed(copy)
      end
    end

    try_both.()
    assert length(Audit.list(action: "agent.identity_changed", actor: ctx.id)) == 2
    leave(ctx)
    try_both.()
    assert length(Audit.list(action: "agent.identity_changed", actor: ctx.id)) == 2
  end

  test "nothing but a registration makes a stream the agent's", ctx do
    id = "new-#{ctx.id}"
    early = connect(ctx.port)
    heartbeat(early, id)

    GRPC.Stub.send_request(early, %Io.Cloudevents.V1.CloudEvent{
      id: "1",
      source: "svmm-agent/#{id}",
      spec_version: "1.0",
      type: "io.svmm.unknown.v9"
    })

    refute eventually(fn -> CommandDispatcher.connected?(id) end, 6)

    genuine = connect(ctx.port)
    register(genuine, id, "host-#{id}")
    assert eventually(fn -> CommandDispatcher.connected?(id) end)
    pid = stream_of(id)
    heartbeat(early, id)
    register(early, id, "copy-#{id}")
    assert {:error, %GRPC.RPCError{status: 7}} = closed(early)
    assert stream_of(id) == pid
  end

  test "a copy that comes together with the returning agent never marks it as refused", ctx do
    ref = Process.monitor(ctx.good_pid)
    GRPC.Stub.end_stream(ctx.good)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000

    for _ <- 1..15 do
      [copy, good] = [connect(ctx.port), connect(ctx.port)]
      # Both wait for the same decision, then go one right after the other.
      Topology.one_agent_at_a_time(ctx.id, fn ->
        register(copy, ctx.id, "copy-#{ctx.id}")
        register(good, ctx.id, ctx.host)
        Process.sleep(30)
      end)

      assert {:error, %GRPC.RPCError{status: 7}} = closed(copy)
      assert_receive %Event{kind: :registration}, 5_000
      refute Topology.refused?(ctx.id)
      assert CommandDispatcher.connected?(ctx.id)
      pid = stream_of(ctx.id)
      ref = Process.monitor(pid)
      GRPC.Stub.end_stream(good)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end
  end

  test "a refused copy leaves what the agent said when it left", ctx do
    goodbye = %Svmm.Agent.V1.Goodbye{reason: :REASON_REBOOT, expected_seconds: 120}
    GRPC.Stub.send_request(ctx.good, Events.new_goodbye("svmm-agent/#{ctx.id}", goodbye))
    ref = Process.monitor(ctx.good_pid)
    GRPC.Stub.end_stream(ctx.good)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    before = Registry.get_agent(ctx.id)
    assert %{status: :offline, goodbye: %{reason: :reboot}} = before

    copy = connect(ctx.port)
    register(copy, ctx.id, "copy-#{ctx.id}")
    assert {:error, _} = closed(copy)
    assert Registry.get_agent(ctx.id) == before
  end

  test "with the agent away, another host waits for an administrator and gets no stream", ctx do
    ref = Process.monitor(ctx.good_pid)
    GRPC.Stub.end_stream(ctx.good)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    new_host = "copy-#{ctx.id}"

    for _ <- 1..2 do
      copy = connect(ctx.port)
      register(copy, ctx.id, new_host)
      assert {:error, %GRPC.RPCError{status: 7}} = closed(copy)
    end

    assert Topology.refused?(ctx.id)
    refute CommandDispatcher.connected?(ctx.id)
    assert [_once] = Audit.list(action: "agent.identity_changed", actor: ctx.id)

    :ok = Topology.bind(ctx.id, new_host)
    allowed = connect(ctx.port)
    register(allowed, ctx.id, new_host)
    assert eventually(fn -> CommandDispatcher.connected?(ctx.id) end)
    assert eventually(fn -> match?(%{libvirt_status: :ok}, Topology.get_connection(ctx.id)) end)
    refute Topology.refused?(ctx.id)
  end

  test "an agent whose host changes while it is connected loses its stream", ctx do
    register(ctx.good, ctx.id, "other-#{ctx.id}")
    assert {:error, %GRPC.RPCError{status: 7}} = closed(ctx.good)
    refute CommandDispatcher.connected?(ctx.id)
    assert Topology.refused?(ctx.id)
  end

  defp connect(port) do
    {:ok, channel} = GRPC.Stub.connect("localhost:#{port}")
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)
    Stub.connect(channel)
  end

  defp leave(ctx) do
    ref = Process.monitor(ctx.good_pid)
    GRPC.Stub.end_stream(ctx.good)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  defp heartbeat(stream, id),
    do: GRPC.Stub.send_request(stream, Events.new_heartbeat("svmm-agent/#{id}", "0.9.0"))

  defp register(stream, id, uuid, type \\ :CONNECTION_TYPE_SYSTEM) do
    host = uuid && %Svmm.Agent.V1.HostHardware{uuid: uuid, hostname: uuid, cpu_count: 8}

    GRPC.Stub.send_request(
      stream,
      Events.new_registration("svmm-agent/#{id}", %Svmm.Agent.V1.Registration{
        connection_type: type,
        agent_version: "0.9.0",
        libvirt_status: if(host, do: :LIBVIRT_STATUS_OK, else: :LIBVIRT_STATUS_UNAVAILABLE),
        host: host
      })
    )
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

  defp stream_of(id) do
    case :sys.get_state(CommandDispatcher).streams[id] do
      {pid, _ref} -> pid
      nil -> nil
    end
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end
end
