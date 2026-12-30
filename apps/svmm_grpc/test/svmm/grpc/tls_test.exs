defmodule Svmm.Grpc.TLSTest do
  use ExUnit.Case, async: false

  alias Svmm.Agent.V1.AgentService.Stub
  alias Svmm.Agents.Event
  alias Svmm.Grpc.TLS
  alias SvmmProto.Events

  # What OTP's test data calls the certificate of the client chain.
  @client_cn "client Peer cert"

  setup do
    # RSA and SHA-256: the defaults of the test data (ECDSA, SHA-1) have no TLS 1.3 signature scheme.
    rsa = [digest: :sha256, key: {:rsa, 2048, 65_537}]

    chains =
      :public_key.pkix_test_data(%{
        server_chain: %{root: rsa, intermediates: [], peer: rsa},
        client_chain: %{root: rsa, intermediates: [], peer: rsa}
      })

    dir = Path.join(System.tmp_dir!(), "svmm-tls-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    server = chains.server_config
    {key_type, key_der} = server[:key]

    files = %{
      "GRPC_TLS" => "true",
      "GRPC_TLS_CERT" =>
        write(dir, "server.crt", [{:Certificate, server[:cert], :not_encrypted}]),
      "GRPC_TLS_KEY" => write(dir, "server.key", [{key_type, key_der, :not_encrypted}]),
      # What the server trusts to sign agents: the root of the client chain.
      "GRPC_TLS_CA" =>
        write(
          dir,
          "ca.crt",
          for(der <- server[:cacerts], do: {:Certificate, der, :not_encrypted})
        )
    }

    %{files: files, client: chains.client_config}
  end

  defp write(dir, name, entries) do
    path = Path.join(dir, name)
    File.write!(path, :public_key.pem_encode(entries))
    path
  end

  defp start_server(files) do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    {:ok, cred} = TLS.credential(files)

    start_supervised!(
      {GRPC.Server.Supervisor,
       endpoint: Svmm.Grpc.Endpoint, port: port, start_server: true, adapter_opts: [cred: cred]}
    )

    port
  end

  defp connect(port, ssl) do
    {:ok, channel} =
      GRPC.Stub.connect("localhost:#{port}", cred: GRPC.Credential.new(ssl: ssl))

    on_exit(fn -> GRPC.Stub.disconnect(channel) end)
    channel
  end

  defp client_ssl(client),
    do: [verify: :verify_none, cert: client[:cert], key: client[:key]]

  test "an agent with a certificate of the CA connects and is known by its common name",
       %{files: files, client: client} do
    Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(@client_cn))
    port = start_server(files)
    stream = Stub.connect(connect(port, client_ssl(client)))

    on_exit(fn -> EKV.delete(:svmm_cluster, "topology/connections/" <> @client_cn) end)

    GRPC.Stub.send_request(
      stream,
      Events.new_registration("svmm-agent/#{@client_cn}", %Svmm.Agent.V1.Registration{
        agent_version: "0.1.0",
        libvirt_status: :LIBVIRT_STATUS_UNAVAILABLE
      })
    )

    assert_receive %Event{kind: :registration, agent_id: @client_cn}, 5_000
    GRPC.Stub.end_stream(stream)
  end

  test "an event that claims another agent is refused and the stream closed",
       %{files: files, client: client} do
    Phoenix.PubSub.subscribe(Svmm.PubSub, "agents")
    port = start_server(files)
    stream = Stub.connect(connect(port, client_ssl(client)))

    GRPC.Stub.send_request(stream, Events.new_heartbeat("svmm-agent/someone-else", "0.1.0"))
    refute_receive %Event{agent_id: "someone-else"}, 500

    assert {:error, %GRPC.RPCError{status: status}} = GRPC.Stub.recv(stream)
    assert status == GRPC.Status.permission_denied()
  end

  test "a client without a certificate is turned away", %{files: files} do
    port = start_server(files)

    outcome =
      case :ssl.connect(~c"localhost", port, [verify: :verify_none, active: false], 5_000) do
        # TLS 1.3 reports the missing certificate after the handshake, on the first read.
        {:ok, socket} -> :ssl.recv(socket, 0, 5_000)
        error -> error
      end

    assert {:error, _} = outcome
  end

  describe "credential/1" do
    test "plain gRPC when TLS is off" do
      assert {:ok, nil} = TLS.credential(%{"GRPC_TLS" => "false"})
    end

    test "TLS 1.3 with a required client certificate", %{files: files} do
      assert {:ok, %GRPC.Credential{ssl: ssl}} = TLS.credential(files)
      assert ssl[:verify] == :verify_peer
      assert ssl[:fail_if_no_peer_cert] == true
      assert ssl[:versions] == [:"tlsv1.3"]
    end

    test "missing files are named" do
      assert {:error, message} =
               TLS.credential(%{"GRPC_TLS" => "true", "GRPC_TLS_CERT" => "/nope/server.crt"})

      assert message =~ "/nope/server.crt"
      assert message =~ "GRPC_TLS=false"
    end
  end

  test "common_name reads the subject, and gives nil for garbage", %{client: client} do
    assert TLS.common_name(client[:cert]) == @client_cn
    assert TLS.common_name("not a certificate") == nil
  end
end
