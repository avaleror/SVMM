defmodule Svmm.AgentCompat do
  @moduledoc """
  What the server may ask of an agent, from what the agent said in its registration (architecture
  §24.2).

    * **No `proto_version`** (an agent built before svmm-proto v0.14.0, or one that did not say):
      *read-only*. Everything it sends is still read, but no command is sent to it. The server
      cannot know what such an agent does, and agents are upgraded together with the server.
    * **Older than `minimum_proto/0`:** read-only too.
    * **Newer than this server** (`server_proto/0`): allowed. The server only sends commands it knows,
      and ignores what it does not know; the UI says the server is the one to upgrade.
    * **A command the agent does not list** in `supported_commands`, or one whose first proto version
      (`first_proto/1`) is newer than the agent's: refused with the reason, and never sent.

  `devel` (an agent built from a branch, not from a release) counts as current.

  Adding a command or a field to `svmm-proto` means a line in `first_proto/1` (a test fails for a
  command without one), so the scheduler refuses it for an agent that is too old.
  """

  alias Svmm.Agents.Command

  # The svmm-proto release this server is built against (`apps/svmm_grpc/mix.exs`); a test in
  # svmm_grpc keeps the two equal.
  @server_proto "0.14.0"
  # The oldest release that sends `proto_version`: older agents are read-only.
  @minimum_proto "0.14.0"

  @type status ::
          :ok
          | {:newer, String.t()}
          | {:read_only, :no_proto_version}
          | {:read_only, {:too_old, String.t()}}

  @doc "The svmm-proto release this server speaks."
  @spec server_proto() :: String.t()
  def server_proto, do: @server_proto

  @doc "The oldest svmm-proto release an agent may be built with and still be commanded."
  @spec minimum_proto() :: String.t()
  def minimum_proto, do: @minimum_proto

  @doc """
  The first svmm-proto release that has `action`. Every release up to v0.14.0 is listed, so the
  table is the record of when each command appeared.
  """
  @spec first_proto(Command.action()) :: String.t() | nil
  def first_proto(:set_autostart), do: "0.2.0"
  def first_proto(:undefine_vm), do: "0.2.0"
  def first_proto(:create_snapshot), do: "0.2.0"
  def first_proto(:revert_snapshot), do: "0.2.0"
  def first_proto(:delete_snapshot), do: "0.2.0"
  def first_proto(:clone_vm), do: "0.7.0"
  def first_proto(:change_vm_settings), do: "0.9.0"

  def first_proto(action) do
    if action in Command.actions(), do: "0.1.0"
  end

  @doc "The state of an agent's connection (`Svmm.Topology` connection map, or `nil`)."
  @spec status(map() | nil) :: status()
  def status(nil), do: :ok

  def status(connection) do
    case Map.get(connection, :proto_version) do
      v when v in [nil, ""] -> {:read_only, :no_proto_version}
      "devel" -> :ok
      v -> classify(v)
    end
  end

  defp classify(v) do
    cond do
      compare(v, @minimum_proto) == :lt -> {:read_only, {:too_old, v}}
      compare(v, @server_proto) == :gt -> {:newer, v}
      true -> :ok
    end
  end

  @doc "True when commands may be sent to an agent in this `status/1`, or to this connection."
  @spec commandable?(status() | map() | nil) :: boolean()
  def commandable?(:ok), do: true
  def commandable?({:newer, _}), do: true
  def commandable?({:read_only, _}), do: false

  def commandable?(connection) when is_map(connection) or is_nil(connection),
    do: connection |> status() |> commandable?()

  @doc "One sentence for an operator about `status`, or `nil` when there is nothing to say."
  @spec message(status()) :: String.t() | nil
  def message(:ok), do: nil

  def message({:newer, v}) do
    "This agent was built with svmm-proto #{v}, newer than this server (#{@server_proto}). " <>
      "It works; what it sends that this server does not know is ignored, so upgrade the server to see it."
  end

  def message({:read_only, :no_proto_version}) do
    "This agent is too old: it does not say which svmm-proto it speaks (it needs #{@minimum_proto} " <>
      "or newer). What it reports is still shown, but no command can be sent to it. Upgrade the agent."
  end

  def message({:read_only, {:too_old, v}}) do
    "This agent is too old: it was built with svmm-proto #{v} and the server needs " <>
      "#{@minimum_proto} or newer. What it reports is still shown, but no command can be sent " <>
      "to it. Upgrade the agent."
  end

  @doc """
  Whether `action` may be sent to the agent of `connection`: `:ok`, or `{:error, {:conflict, reason}}`
  with the reason in words. A missing connection is `:ok`: the transport says the agent is not there.
  """
  @spec check(String.t(), map() | nil, Command.action()) ::
          :ok | {:error, {:conflict, String.t()}}
  def check(_agent_id, nil, _action), do: :ok

  def check(agent_id, connection, action) do
    status = status(connection)

    cond do
      not commandable?(status) ->
        {:error, {:conflict, "#{agent_id} is read-only. " <> message(status)}}

      not listed?(connection, action) ->
        {:error,
         {:conflict,
          "#{agent_id} does not carry out #{action} (its agent #{version(connection)} does not " <>
            "list it). Upgrade the agent."}}

      too_early?(connection, action) ->
        {:error,
         {:conflict,
          "#{agent_id} was built with svmm-proto #{connection.proto_version}; #{action} needs " <>
            "#{first_proto(action)} or newer. Upgrade the agent."}}

      true ->
        :ok
    end
  end

  # An agent that sent no list (an empty one) is not judged by it.
  defp listed?(%{supported_commands: [_ | _] = list}, action),
    do: event_type(action) in list

  defp listed?(_connection, _action), do: true

  defp too_early?(%{proto_version: "devel"}, _action), do: false

  defp too_early?(%{proto_version: v}, action) do
    case first_proto(action) do
      nil -> false
      first -> compare(v, first) == :lt
    end
  end

  defp version(%{agent_version: v}) when v not in [nil, ""], do: v
  defp version(_connection), do: "(unknown version)"

  @doc "The CloudEvent type of the command for `action`."
  @spec event_type(Command.action()) :: String.t()
  def event_type(action), do: "io.svmm.command.#{action}.v1"

  defp compare(a, b) do
    with {:ok, a} <- Version.parse(a), {:ok, b} <- Version.parse(b) do
      Version.compare(a, b)
    else
      :error -> :eq
    end
  end
end
