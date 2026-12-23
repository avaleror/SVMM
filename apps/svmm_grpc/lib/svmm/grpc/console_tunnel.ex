defmodule Svmm.Grpc.ConsoleTunnel do
  @moduledoc """
  Server side of `AgentService/ConsoleTunnel`: the agent's end of a console session.

  The agent's first frame carries the session key it got in the `open_console`
  command. It is redeemed with `Svmm.Console.attach_agent/2`; an unknown, expired
  or already used key ends the stream with an error. After that, every frame's
  bytes go to the browser side of the session and the browser's bytes come back as
  frames. The stream ends when either side does.
  """

  alias Svmm.Agent.V1.ConsoleFrame
  alias Svmm.Console

  # An agent that connects and says nothing is not holding a slot forever.
  @hello_timeout_ms 10_000
  @ack_timeout_ms 60_000

  @spec run(Enumerable.t(), GRPC.Server.Stream.t()) :: :ok
  def run(req_enum, stream) do
    handler = self()

    # One frame at a time: the reader waits until it was handled, so a fast sender cannot grow
    # this process's mailbox.
    reader =
      Task.async(fn ->
        Enum.each(req_enum, fn frame ->
          send(handler, {:frame, frame, self()})

          receive do
            :ack -> :ok
          after
            @ack_timeout_ms -> exit(:no_ack)
          end
        end)

        send(handler, :client_finished)
      end)

    try do
      case hello() do
        {:ok, id} ->
          relay(id, stream)

        :error ->
          raise GRPC.RPCError,
            status: GRPC.Status.unauthenticated(),
            message: "unknown console session"
      end
    after
      Task.shutdown(reader, :brutal_kill)
    end
  end

  defp hello do
    receive do
      {:frame, %ConsoleFrame{session_key: key}, reader} when key != "" ->
        send(reader, :ack)

        case Console.attach_agent(key, self()) do
          {:ok, id} -> {:ok, id}
          {:error, _} -> :error
        end

      {:frame, _other, _reader} ->
        :error

      :client_finished ->
        :error
    after
      @hello_timeout_ms -> :error
    end
  end

  defp relay(id, stream) do
    receive do
      {:frame, %ConsoleFrame{data: data}, reader} ->
        # The browser may not have attached yet: the VNC server speaks first, so
        # those first bytes are dropped by send_to and noVNC asks again.
        if data != "", do: Console.send_to(id, :agent, data)
        send(reader, :ack)
        relay(id, stream)

      {:console_data, ^id, data} ->
        GRPC.Server.send_reply(stream, %ConsoleFrame{data: data})
        relay(id, stream)

      {:console_closed, ^id} ->
        :ok

      :client_finished ->
        Console.close(id)

      {ref, _result} when is_reference(ref) ->
        relay(id, stream)
    end
  end
end
