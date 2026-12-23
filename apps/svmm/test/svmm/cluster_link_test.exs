defmodule Svmm.ClusterLinkTest do
  # Starts peer nodes on a free port; not async, like the other cluster tests.
  use ExUnit.Case, async: false

  alias Svmm.ClusterLink

  @cookie ~c"cluster-link-test-cookie-0123456789abcdef"
  @pki Path.expand("../../../../scripts/dev-pki.sh", __DIR__)

  # --- pure parts ---

  describe "setting/1" do
    test "reads auto, on and off, and refuses anything else" do
      assert ClusterLink.setting(%{}) == :auto
      assert ClusterLink.setting(%{"CLUSTER_TLS" => " Auto "}) == :auto
      assert ClusterLink.setting(%{"CLUSTER_TLS" => "on"}) == :on
      assert ClusterLink.setting(%{"CLUSTER_TLS" => "true"}) == :on
      assert ClusterLink.setting(%{"CLUSTER_TLS" => "off"}) == :off
      assert ClusterLink.setting(%{"CLUSTER_TLS" => "no"}) == :off
      assert ClusterLink.setting(%{"CLUSTER_TLS" => "maybe"}) == :invalid
    end

    test "Svmm.Config.problems names a wrong CLUSTER_TLS or CLUSTER_PORT" do
      base = %{"SERVER_IP" => "10.0.0.1", "ERLANG_COOKIE" => String.duplicate("c", 40)}
      problems = &Svmm.Config.problems(Map.merge(base, &1))

      assert Enum.any?(problems.(%{"CLUSTER_TLS" => "maybe"}), &(&1 =~ "CLUSTER_TLS must be"))
      assert Enum.any?(problems.(%{"CLUSTER_PORT" => "80"}), &(&1 =~ "CLUSTER_PORT must be"))
      assert Enum.any?(problems.(%{"CLUSTER_PORT" => "x"}), &(&1 =~ "CLUSTER_PORT must be"))
      refute Enum.any?(problems.(%{"CLUSTER_PORT" => "9200"}), &(&1 =~ "CLUSTER_"))
    end

    test "Svmm.Config.problems refuses a port in the primary's address, not an IPv6 address" do
      base = %{"ERLANG_COOKIE" => String.duplicate("c", 40)}
      problems = &Svmm.Config.problems(Map.put(base, "SERVER_IP", &1))

      assert Enum.any?(problems.("10.0.0.1:9100"), &(&1 =~ "write SERVER_IP=10.0.0.1"))
      refute Enum.any?(problems.("fd00::1"), &(&1 =~ "without a port"))
      refute Enum.any?(problems.("10.0.0.1"), &(&1 =~ "without a port"))
    end

    test "Svmm.Config.problems refuses the cookie placeholder of the shipped defaults" do
      config = %{"SERVER_IP" => "10.0.0.1", "ERLANG_COOKIE" => "REPLACE_WITH_A_SECRET"}

      assert Enum.any?(
               Svmm.Config.problems(config),
               &(&1 =~ "ERLANG_COOKIE still has the placeholder")
             )
    end
  end

  describe "summary/2" do
    test "says when the link is not encrypted and how to change it" do
      assert ClusterLink.summary(%{}, :off) =~ "sudo svmm-pki node <addr>"
      assert ClusterLink.summary(%{"CLUSTER_TLS" => "off"}, :off) =~ "CLUSTER_TLS=off"

      assert ClusterLink.summary(%{"CLUSTER_TLS" => "on"}, :off) =~
               "NOT ENCRYPTED although CLUSTER_TLS=on"
    end

    @tag :tmp_dir
    test "names the files and the expiry when TLS is on", %{tmp_dir: dir} do
      pki = make_pki(dir)
      line = ClusterLink.summary(%{}, {:on, files(pki.good, "node")})

      assert line =~ "TLS (#{pki.good}/node.crt, CA #{pki.good}/cluster-ca.crt"
      assert line =~ ~r/valid until \d{4}-\d{2}-\d{2}/
    end
  end

  describe "explain/3" do
    test "every cause says what to do" do
      host = "10.0.0.1"

      for {cause, text} <- [
            {{:port_unreachable, 9100, :econnrefused}, "CLUSTER_PORT differs"},
            {{:port_unreachable, 9100, :timeout}, "open 9100/tcp"},
            {{:port_unreachable, 9100, :nxdomain}, "does not resolve"},
            {{:local_files, "/x/node.crt", {:error, :enoent}}, "/x/node.crt does not exist"},
            {{:local_files, "/x/node.key", {:error, :eacces}}, "permission denied"},
            {{:primary_rejected_us, :unknown_ca}, "sudo svmm-pki node <this node's address>"},
            {{:we_rejected_primary, :unknown_ca, ""}, "the same cluster-ca.crt"},
            {:hostname_mismatch, "sudo svmm-pki node 10.0.0.1 --local --force"},
            {:primary_without_tls, "CLUSTER_TLS=off on every node"},
            {:primary_with_tls, "install the three files"},
            {:handshake_refused, "ERLANG_COOKIE differs"},
            {{:tls_error, :weird}, ":weird"}
          ] do
        assert ClusterLink.explain(cause, host) =~ text
      end
    end
  end

  test "port/0 is 9100 in a VM started without -erl_epmd_port" do
    assert ClusterLink.port() == 9100
  end

  describe "the watcher of a replica" do
    import ExUnit.CaptureLog

    test "logs why it cannot join, once per cause" do
      port = free_port()

      log =
        capture_log(fn ->
          {:ok, pid} =
            ClusterLink.start_link(%{"SERVER_IP" => "127.0.0.1"},
              name: :cluster_link_test,
              first_check: 0,
              port: port,
              tls: :off
            )

          Process.sleep(300)
          send(pid, :check)
          Process.sleep(300)
          GenServer.stop(pid)
        end)

      assert log =~ "Cluster link: this replica cannot join primary@127.0.0.1"
      assert log =~ "nothing listens on 127.0.0.1:#{port}"
      assert length(String.split(log, "cannot join")) == 2
    end

    test "does not start without the primary's address" do
      assert ClusterLink.start_link(%{}, name: :cluster_link_none) == :ignore
    end
  end

  # --- against real TLS nodes ---

  describe "with a primary that uses cluster TLS" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      pki = make_pki(dir)
      port = free_port()
      primary = start_node(:tlsprimary, port, tls_args(pki.good, "node"))
      on_exit(fn -> stop_node(primary) end)
      %{pki: pki, port: port}
    end

    test "a node with a certificate of the cluster CA joins, others do not", ctx do
      %{pki: pki, port: port} = ctx
      target = :"tlsprimary@127.0.0.1"

      member = start_node(:member, port, tls_args(pki.good, "node-127.0.0.1"), listen: false)
      assert :peer.call(member, :net_adm, :ping, [target]) == :pong
      stop_node(member)

      for args <- [tls_args(pki.rogue, "node-127.0.0.1"), []] do
        outsider = start_node(:outsider, port, args, listen: false)
        assert :peer.call(outsider, :net_adm, :ping, [target]) == :pang
        stop_node(outsider)
      end
    end

    test "the diagnosis names each cause", %{pki: pki, port: port} do
      diagnose = &ClusterLink.diagnose("127.0.0.1", tls: &1, port: &2, timeout: 3_000)
      good = {:on, files(pki.good, "node-127.0.0.1")}

      # Network and TLS fine: what is left is the cookie (or the role) of the node.
      assert diagnose.(good, port) == :handshake_refused

      # This node trusts another CA than the one that signed the primary.
      assert {:we_rejected_primary, :unknown_ca, _} =
               diagnose.(
                 {:on, %{files(pki.good, "node") | ca: pki.rogue <> "/cluster-ca.crt"}},
                 port
               )

      # The primary does not know the CA of this node's certificate.
      assert {:primary_rejected_us, _alert} =
               diagnose.(
                 {:on, %{files(pki.rogue, "node-127.0.0.1") | ca: pki.good <> "/cluster-ca.crt"}},
                 port
               )

      assert {:local_files, "/nonexistent/node.crt", _} =
               diagnose.({:on, %{files(pki.good, "node") | cert: "/nonexistent/node.crt"}}, port)

      # This node has no TLS, the primary has.
      assert diagnose.(:off, port) == :primary_with_tls

      # Nothing on that port: CLUSTER_PORT differs, or svmm is stopped.
      assert {:port_unreachable, _, :econnrefused} = diagnose.(good, free_port())
    end

    test "a primary whose certificate does not cover the address it is reached by", ctx do
      %{pki: pki, tmp_dir: dir} = ctx
      openssl_node(pki.good, Path.join(dir, "elsewhere"), "IP:10.9.9.9")
      port = free_port()
      other = start_node(:tlsother, port, tls_args(pki.good, "elsewhere", dir))
      on_exit(fn -> stop_node(other) end)

      assert ClusterLink.diagnose("127.0.0.1",
               tls: {:on, files(pki.good, "node-127.0.0.1")},
               port: port,
               timeout: 3_000
             ) == :hostname_mismatch
    end
  end

  test "a primary without TLS, reached by a node with TLS" do
    dir = Path.join(System.tmp_dir!(), "cluster-link-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    pki = make_pki(dir)
    port = free_port()
    plain = start_node(:plainprimary, port, [])
    on_exit(fn -> stop_node(plain) end)

    assert ClusterLink.diagnose("127.0.0.1",
             tls: {:on, files(pki.good, "node")},
             port: port,
             timeout: 3_000
           ) == :primary_without_tls
  end

  # --- helpers ---

  # Two cluster CAs made by svmm-pki itself: the cluster's, and a stranger's.
  defp make_pki(dir) do
    good = Path.join(dir, "good")
    rogue = Path.join(dir, "rogue")

    for d <- [good, rogue] do
      pki!(["node", "127.0.0.1", "--dir", d])
    end

    pki!(["node", "10.0.0.12", "--local", "--dir", good])
    %{good: good, rogue: rogue}
  end

  defp pki!(args) do
    env = [{"SVMM_PKI_CONF", "/nonexistent"}, {"SVMM_PKI_GROUP", ""}]
    {out, status} = System.cmd("bash", [@pki | args], env: env, stderr_to_stdout: true)
    assert status == 0, out
    out
  end

  # A node certificate of the cluster CA in `ca_dir` for other names than svmm-pki would give.
  defp openssl_node(ca_dir, base, san) do
    ext = base <> ".ext"
    File.write!(ext, "extendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=#{san}\n")

    for args <- [
          ~w(ecparam -name prime256v1 -genkey -noout -out #{base}.key),
          ~w(req -new -key #{base}.key -subj /CN=elsewhere -out #{base}.csr),
          ~w(x509 -req -in #{base}.csr -CA #{ca_dir}/cluster-ca.crt -CAkey #{ca_dir}/cluster-ca.key
             -CAcreateserial -days 30 -extfile #{ext} -out #{base}.crt)
        ] do
      {out, 0} = System.cmd("openssl", args, stderr_to_stdout: true)
      out
    end
  end

  defp files(dir, name),
    do: %{cert: "#{dir}/#{name}.crt", key: "#{dir}/#{name}.key", ca: "#{dir}/cluster-ca.crt"}

  # The options rel/env.sh.eex gives the VM.
  defp tls_args(dir, name, cert_dir \\ nil) do
    cert_dir = cert_dir || dir
    cert = ~c"#{cert_dir}/#{name}.crt"
    key = ~c"#{cert_dir}/#{name}.key"
    ca = ~c"#{dir}/cluster-ca.crt"

    [~c"-proto_dist", ~c"inet_tls", ~c"-ssl_dist_opt"] ++
      Enum.flat_map(
        [
          server_certfile: cert,
          server_keyfile: key,
          server_cacertfile: ca,
          server_verify: ~c"verify_peer",
          server_fail_if_no_peer_cert: ~c"true",
          client_certfile: cert,
          client_keyfile: key,
          client_cacertfile: ca,
          client_verify: ~c"verify_peer"
        ],
        fn {k, v} -> [Atom.to_charlist(k), v] end
      )
  end

  # A node on `port` and no epmd, like the release; controlled over stdio, because a TLS node
  # cannot talk to the plain test node. `listen: false` is how `svmm rpc` and friends run.
  defp start_node(name, port, args, opts \\ []) do
    listen = if Keyword.get(opts, :listen, true), do: [], else: [~c"-dist_listen", ~c"false"]

    {:ok, pid, _node} =
      :peer.start(%{
        name: name,
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        wait_boot: 30_000,
        args:
          [~c"-setcookie", @cookie, ~c"-start_epmd", ~c"false"] ++
            [~c"-kernel", ~c"logger_level", ~c"warning"] ++
            [~c"-erl_epmd_port", ~c"#{port}"] ++ listen ++ args
      })

    pid
  end

  defp stop_node(pid) do
    :peer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
