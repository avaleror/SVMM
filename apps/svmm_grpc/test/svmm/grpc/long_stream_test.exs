defmodule Svmm.Grpc.LongStreamTest do
  @moduledoc """
  A console or an agent stream lives for hours and carries far more than 4 MiB, the default of
  `grpc_server`'s `max_body_size`, which it counts over the whole life of a stream. The listener
  must be started with the options of production (`SvmmGrpc.Application.children/1`), not the
  library defaults, or a VNC console is cut off after a few minutes with "Request body too large".
  """
  use ExUnit.Case, async: false

  alias Svmm.Agent.V1.AgentService.Stub
  alias Svmm.Agent.V1.ConsoleFrame
  alias Svmm.Console

  @chunk 64 * 1024
  @chunks 100

  setup do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    [{GRPC.Server.Supervisor, opts}] =
      %{"GRPC_PORT" => Integer.to_string(port)}
      |> SvmmGrpc.Application.children()
      |> Enum.filter(&match?({GRPC.Server.Supervisor, _}, &1))

    start_supervised!({GRPC.Server.Supervisor, opts})

    {:ok, channel} = GRPC.Stub.connect("localhost:#{port}")
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)

    {:ok, session} = Console.create(%{agent_id: "a-#{port}", vm_uuid: "vm-1", owner: "alice"})
    on_exit(fn -> Console.close(session.id) end)
    %{channel: channel, session: session}
  end

  defp received(session_id, 0, _timeout), do: {:ok, session_id}

  defp received(session_id, left, timeout) do
    receive do
      {:console_data, ^session_id, data} -> received(session_id, left - byte_size(data), timeout)
      {:console_closed, ^session_id} -> {:closed, left}
    after
      timeout -> {:timeout, left}
    end
  end

  test "a console stream carries far more than 4 MiB", %{channel: channel, session: session} do
    {:ok, _} = Console.attach_browser(session.id, "alice", self())

    stream = Stub.console_tunnel(channel)
    GRPC.Stub.send_request(stream, %ConsoleFrame{session_key: session.agent_key})

    data = :binary.copy("x", @chunk)
    for _ <- 1..@chunks, do: GRPC.Stub.send_request(stream, %ConsoleFrame{data: data})

    # 100 x 64 KiB = 6.25 MiB; the old default limit cut the stream at 4 MiB
    assert {:ok, _} = received(session.id, @chunk * @chunks, 10_000)

    GRPC.Stub.end_stream(stream)
  end
end
