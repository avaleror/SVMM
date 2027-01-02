defmodule Svmm.AgentCompatTest do
  use ExUnit.Case, async: true

  alias Svmm.Agents.Command
  alias Svmm.AgentCompat

  defp conn(extra), do: Map.merge(%{agent_version: "0.11.0", proto_version: "0.14.0"}, extra)

  test "every command has a first proto version, none newer than the server's" do
    for action <- Command.actions() do
      first = AgentCompat.first_proto(action)
      assert is_binary(first), "#{action} needs a line in Svmm.AgentCompat.first_proto/1"
      assert Version.compare(first, AgentCompat.server_proto()) != :gt
    end

    assert AgentCompat.first_proto(:no_such_command) == nil
  end

  test "status by proto version" do
    assert AgentCompat.status(nil) == :ok
    assert AgentCompat.status(conn(%{})) == :ok
    assert AgentCompat.status(conn(%{proto_version: "devel"})) == :ok
    assert AgentCompat.status(conn(%{proto_version: ""})) == {:read_only, :no_proto_version}
    assert AgentCompat.status(%{agent_version: "0.10.0"}) == {:read_only, :no_proto_version}

    assert AgentCompat.status(conn(%{proto_version: "0.13.0"})) ==
             {:read_only, {:too_old, "0.13.0"}}

    assert AgentCompat.status(conn(%{proto_version: "0.99.0"})) == {:newer, "0.99.0"}
  end

  test "messages say what is and is not possible" do
    assert AgentCompat.message(:ok) == nil
    assert AgentCompat.message({:read_only, :no_proto_version}) =~ "no command can be sent"
    assert AgentCompat.message({:read_only, {:too_old, "0.13.0"}}) =~ "0.13.0"
    assert AgentCompat.message({:newer, "0.99.0"}) =~ "upgrade the server"
    refute AgentCompat.commandable?({:read_only, :no_proto_version})
    assert AgentCompat.commandable?({:newer, "0.99.0"})
    assert AgentCompat.commandable?(conn(%{}))
    refute AgentCompat.commandable?(%{agent_version: "0.10.0"})
  end

  test "an agent without a proto version is refused every command" do
    assert {:error, {:conflict, text}} =
             AgentCompat.check("a1", %{agent_version: "0.10.0"}, :start_vm)

    assert text =~ "a1 is read-only"
  end

  test "a newer agent may be commanded" do
    assert :ok = AgentCompat.check("a1", conn(%{proto_version: "0.99.0"}), :start_vm)
  end

  test "a command the agent does not list is refused" do
    list = [AgentCompat.event_type(:start_vm)]
    assert :ok = AgentCompat.check("a1", conn(%{supported_commands: list}), :start_vm)

    assert {:error, {:conflict, text}} =
             AgentCompat.check("a1", conn(%{supported_commands: list}), :clone_vm)

    assert text =~ "does not carry out clone_vm"
    # No list at all judges nothing.
    assert :ok = AgentCompat.check("a1", conn(%{supported_commands: []}), :clone_vm)
  end

  test "no connection is not judged" do
    assert :ok = AgentCompat.check("a1", nil, :start_vm)
  end
end
