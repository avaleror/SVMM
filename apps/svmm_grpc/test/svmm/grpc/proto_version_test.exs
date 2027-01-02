defmodule Svmm.Grpc.ProtoVersionTest do
  use ExUnit.Case, async: true

  alias Svmm.Agent.V1.Registration
  alias Svmm.Grpc.Payload

  test "the server's own proto version is the svmm_proto it is built with" do
    assert Svmm.AgentCompat.server_proto() == SvmmProto.Events.proto_version()
  end

  test "the registration's proto version and command list reach the payload" do
    reg = %Registration{
      agent_version: "0.11.0",
      proto_version: "0.14.0",
      supported_commands: ["io.svmm.command.ping.v1"]
    }

    payload = Payload.from_proto(:registration, reg)
    assert payload.proto_version == "0.14.0"
    assert payload.supported_commands == ["io.svmm.command.ping.v1"]
  end

  test "an agent built before v0.14.0 sends neither" do
    payload = Payload.from_proto(:registration, %Registration{agent_version: "0.10.0"})
    assert payload.proto_version == ""
    assert payload.supported_commands == []
  end
end
