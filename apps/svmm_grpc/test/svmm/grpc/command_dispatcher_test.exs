defmodule Svmm.Grpc.CommandDispatcherTest do
  use ExUnit.Case, async: true

  alias Svmm.Agents.Command
  alias Svmm.Grpc.CommandDispatcher
  alias Svmm.Grpc.Transport

  setup do
    name = :"dispatcher_#{System.unique_integer([:positive])}"
    dispatcher = start_supervised!({CommandDispatcher, name: name})
    %{dispatcher: dispatcher, name: name}
  end

  test "register_stream and send_command", %{name: name} do
    refute CommandDispatcher.connected?("agent-test", name)

    assert CommandDispatcher.register_stream("agent-test", self(), name) == :ok
    assert CommandDispatcher.connected?("agent-test", name)

    cmd = %Command{id: "cmd-1", action: :start_vm, params: %{"vm_id" => "123"}}
    assert CommandDispatcher.send_command("agent-test", cmd, name) == :ok

    assert_receive {:push_command, ^cmd}

    assert CommandDispatcher.unregister_stream("agent-test", self(), name)
    refute CommandDispatcher.connected?("agent-test", name)

    assert CommandDispatcher.send_command("agent-test", cmd, name) == {:error, :not_connected}
  end

  test "the last stream to register has the agent, and the one before is told", %{name: name} do
    [first, second] = for _ <- 1..2, do: spawn_link(fn -> Process.sleep(:infinity) end)

    assert CommandDispatcher.stream("a", name) == nil
    assert CommandDispatcher.register_stream("a", first, name) == :ok
    refute CommandDispatcher.unregister_stream("a", second, name)
    assert CommandDispatcher.stream("a", name) == first

    assert CommandDispatcher.register_stream("a", self(), name) == :ok
    assert CommandDispatcher.register_stream("a", self(), name) == :ok
    refute_received :stream_replaced
    assert CommandDispatcher.register_stream("a", second, name) == :ok
    assert_received :stream_replaced
    assert CommandDispatcher.connected_count(name) == 1
  end

  test "a dropped stream leaves the agent without one, and is told unless it asked", %{name: name} do
    :ok = CommandDispatcher.register_stream("a", self(), name)
    assert CommandDispatcher.drop_stream("a", name) == :ok
    refute CommandDispatcher.connected?("a", name)
    refute_received :stream_replaced

    :ok = CommandDispatcher.register_stream("a", self(), name)
    Task.await(Task.async(fn -> CommandDispatcher.drop_stream("a", name) end))
    refute CommandDispatcher.connected?("a", name)
    assert_received :stream_replaced
  end

  test "demonitors on stream process termination", %{name: name} do
    pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    CommandDispatcher.register_stream("ephemeral-agent", pid, name)
    assert CommandDispatcher.connected?("ephemeral-agent", name)

    ref = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    # The dispatcher's own DOWN was sent before ours; this call is handled after it.
    _ = :sys.get_state(Process.whereis(name))

    refute CommandDispatcher.connected?("ephemeral-agent", name)
  end

  test "Transport exposes connection state of the dispatcher" do
    assert Transport.connected_count() == CommandDispatcher.connected_count()
    refute Transport.connected?("nobody")

    assert {:error, _} =
             Transport.send_command("nobody", %Command{
               id: "1",
               action: :start_vm
             })
  end
end
