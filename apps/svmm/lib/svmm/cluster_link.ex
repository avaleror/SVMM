defmodule Svmm.ClusterLink do
  @moduledoc """
  The cluster link: the Erlang distribution between the primary and the replicas.

  With `CLUSTER_TLS` on (or `auto` and `/etc/svmm/pki/node.crt` present), the release starts the VM
  with `-proto_dist inet_tls` (`rel/env.sh.eex`): the link is encrypted and both ends must show a
  certificate of the cluster CA (`svmm-pki node <addr>`), on top of the cookie. Without it the
  link is plain TCP, authenticated by the cookie only.

  The link uses one port, `CLUSTER_PORT` (default 9100), and no epmd: every node listens on it
  and reaches the others on it (`-erl_epmd_port`), so it must be the same on every node.

  When distribution fails, Erlang only answers `pang`, which says nothing about the cause.
  `diagnose/2` finds out the cause step by step, the way the VM would connect: the primary's
  port, the TLS handshake in both directions, and finally the cookie. `explain/1` turns the result into a message that says what
  to do. On a replica this process runs the diagnosis when the primary is not connected, and
  logs it (once per cause, and again every ten minutes while it lasts).
  """
  use GenServer
  require Logger

  @default_port 9100
  @timeout 5_000
  @first_check 15_000
  @recheck 60_000
  @repeat_after 600_000

  @type tls :: {:on, %{cert: String.t(), key: String.t(), ca: String.t()}} | :off

  @type cause ::
          {:port_unreachable, :inet.port_number(), term()}
          | {:local_files, String.t(), term()}
          | {:primary_rejected_us, atom()}
          | {:we_rejected_primary, atom(), String.t()}
          | :hostname_mismatch
          | :primary_without_tls
          | :primary_with_tls
          | :handshake_refused
          | {:tls_error, term()}

  # --- the state of this node ---

  @doc """
  The TLS settings this VM was started with, from its `-proto_dist` and `-ssl_dist_opt`
  arguments: `{:on, %{cert, key, ca}}` or `:off`.
  """
  @spec tls() :: tls()
  def tls do
    with {:ok, protos} <- :init.get_argument(:proto_dist),
         true <- Enum.any?(protos, &(hd(&1) in [~c"inet_tls", ~c"inet6_tls"])) do
      {:on, dist_files()}
    else
      _ -> :off
    end
  end

  defp dist_files do
    opts =
      case :init.get_argument(:ssl_dist_opt) do
        {:ok, lists} ->
          lists
          |> Enum.concat()
          |> Enum.chunk_every(2, 2, :discard)
          |> Map.new(fn [k, v] -> {to_string(k), to_string(v)} end)

        :error ->
          %{}
      end

    %{
      cert: opts["client_certfile"] || opts["server_certfile"],
      key: opts["client_keyfile"] || opts["server_keyfile"],
      ca: opts["client_cacertfile"] || opts["server_cacertfile"]
    }
  end

  @doc """
  The line of the startup summary: whether the link is encrypted, with which files, and the
  certificate's expiry. Warns when `CLUSTER_TLS=on` is set but the VM runs without TLS (started
  some other way than `bin/svmm`).
  """
  @spec summary(map(), tls()) :: String.t()
  def summary(config, tls \\ tls()) do
    case {tls, setting(config)} do
      {{:on, files}, _} ->
        "TLS (#{files.cert}, CA #{files.ca}#{expiry(files.cert)}); " <>
          "only nodes with a certificate of that CA can join"

      {:off, :on} ->
        "NOT ENCRYPTED although CLUSTER_TLS=on: this VM was started without TLS distribution " <>
          "(only bin/svmm and the svmm service apply it)"

      {:off, :off} ->
        "not encrypted (CLUSTER_TLS=off): authenticated by the cookie only"

      {:off, _auto} ->
        "not encrypted: authenticated by the cookie only. For TLS give every node a " <>
          "certificate (sudo svmm-pki node <addr>); with CLUSTER_TLS=auto it is used from the next start"
    end
  end

  @doc "`CLUSTER_TLS` as `:auto`, `:on`, `:off` or `:invalid`."
  @spec setting(map()) :: :auto | :on | :off | :invalid
  def setting(config) do
    case config["CLUSTER_TLS"] |> to_string() |> String.trim() |> String.downcase() do
      v when v in ["", "auto"] -> :auto
      v when v in ["on", "true", "yes", "1"] -> :on
      v when v in ["off", "false", "no", "0"] -> :off
      _ -> :invalid
    end
  end

  defp expiry(path) do
    with {:ok, pem} <- File.read(path),
         [{:Certificate, der, _} | _] <- :public_key.pem_decode(pem),
         {:ok, not_after} <- not_after(der) do
      days = DateTime.diff(not_after, DateTime.utc_now(), :day)

      cond do
        days < 0 -> "; EXPIRED on #{Date.to_iso8601(DateTime.to_date(not_after))}"
        days < 30 -> "; expires in #{days} days: renew it with svmm-pki node --force"
        true -> "; valid until #{Date.to_iso8601(DateTime.to_date(not_after))}"
      end
    else
      _ -> ""
    end
  end

  defp not_after(der) do
    {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)
    {:Validity, _from, to} = elem(tbs, 5)
    parse_time(to)
  rescue
    _ -> :error
  end

  # X.509 times: UTCTime YYMMDDHHMMSSZ (years 1950-2049) or GeneralizedTime YYYYMMDDHHMMSSZ.
  defp parse_time({:utcTime, chars}) do
    <<yy::binary-2, rest::binary>> = to_string(chars)
    year = String.to_integer(yy)
    parse_time({:generalTime, ~c"#{if year < 50, do: 2000 + year, else: 1900 + year}#{rest}"})
  end

  defp parse_time({:generalTime, chars}) do
    <<y::binary-4, mo::binary-2, d::binary-2, h::binary-2, mi::binary-2, s::binary-2, "Z">> =
      to_string(chars)

    DateTime.new(
      Date.new!(String.to_integer(y), String.to_integer(mo), String.to_integer(d)),
      Time.new!(String.to_integer(h), String.to_integer(mi), String.to_integer(s))
    )
  end

  # --- the diagnosis ---

  @doc """
  Why this node cannot join the primary at `host`. Connects the way the VM would and stops at
  the first step that fails. `:handshake_refused` means that the network (and TLS) work and the
  primary closed the connection after them: the cookie differs, or it is not the primary.

  Options: `:port` (default `port/0`), `:tls` (default `tls/0`), `:timeout` per step.
  """
  @spec diagnose(String.t(), keyword()) :: cause()
  def diagnose(host, opts \\ []) do
    port = Keyword.get_lazy(opts, :port, &port/0)
    tls = Keyword.get_lazy(opts, :tls, &tls/0)
    timeout = Keyword.get(opts, :timeout, @timeout)
    host_cl = String.to_charlist(host)

    with :ok <- tcp_check(host_cl, port, timeout, &{:port_unreachable, port, &1}) do
      tls_check(tls, host_cl, port, timeout)
    end
  end

  @doc """
  The cluster port of this VM: its `-erl_epmd_port` argument (set from `CLUSTER_PORT` by the
  release scripts), else 9100.
  """
  @spec port() :: :inet.port_number()
  def port do
    with {:ok, [[value | _] | _]} <- :init.get_argument(:erl_epmd_port),
         {port, ""} <- Integer.parse(to_string(value)) do
      port
    else
      _ -> @default_port
    end
  end

  defp tcp_check(host, port, timeout, on_error) do
    case :gen_tcp.connect(host, port, [:binary, active: false], timeout) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, reason} ->
        on_error.(reason)
    end
  end

  defp tls_check({:on, files}, host, port, timeout) do
    opts = [
      certfile: String.to_charlist(files.cert),
      keyfile: String.to_charlist(files.key),
      cacertfile: String.to_charlist(files.ca),
      verify: :verify_peer,
      server_name_indication: host,
      # A resumed session skips the certificate checks this probe is about.
      reuse_sessions: false,
      active: false,
      mode: :binary,
      log_level: :none
    ]

    host |> ssl_session(port, opts, timeout) |> classify_tls()
  end

  # This node has no TLS: does the primary speak TLS? A plain distribution port closes on a
  # ClientHello, a TLS one answers it (and asks for a certificate we do not have).
  defp tls_check(:off, host, port, timeout) do
    opts = [
      verify: :verify_none,
      reuse_sessions: false,
      active: false,
      mode: :binary,
      log_level: :none
    ]

    case ssl_session(host, port, opts, timeout) do
      {:error, reason} when reason in [:closed, :timeout] -> :handshake_refused
      {:error, {:tls_alert, _}} -> :primary_with_tls
      :ok -> :primary_with_tls
      {:error, other} -> {:tls_error, other}
    end
  end

  # TLS 1.3: the client finishes its handshake before the server has checked the client's
  # certificate, so the server's refusal arrives on the first read. A read that only times out
  # means the primary took the certificate and is waiting for the distribution handshake.
  defp ssl_session(host, port, opts, timeout) do
    {:ok, _} = Application.ensure_all_started(:ssl)

    case :ssl.connect(host, port, opts, timeout) do
      {:ok, socket} ->
        result =
          case :ssl.recv(socket, 0, min(timeout, 1_500)) do
            {:error, :timeout} -> :ok
            {:ok, _data} -> :ok
            {:error, reason} -> {:error, reason}
          end

        :ssl.close(socket)
        result

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp classify_tls(:ok), do: :handshake_refused

  defp classify_tls({:error, {:options, {_opt, path, reason}}}),
    do: {:local_files, to_string(path), reason}

  defp classify_tls({:error, {:options, other}}), do: {:local_files, "", other}

  defp classify_tls({:error, {:tls_alert, {alert, text}}}) do
    text = to_string(text)

    cond do
      text =~ "hostname_check_failed" -> :hostname_mismatch
      text =~ "received SERVER ALERT" -> {:primary_rejected_us, alert}
      true -> {:we_rejected_primary, alert, text}
    end
  end

  defp classify_tls({:error, reason}) when reason in [:closed, :timeout],
    do: :primary_without_tls

  defp classify_tls({:error, other}), do: {:tls_error, other}

  @doc "What a cause of `diagnose/2` means and what to do about it, for the log."
  @spec explain(cause(), String.t(), tls()) :: String.t()
  def explain(cause, host, tls \\ :off)

  def explain({:port_unreachable, _port, :nxdomain}, host, _tls) do
    "the name #{host} does not resolve on this node: fix SERVER_IP (or DNS_CLUSTER_QUERY) " <>
      "here, or the DNS or /etc/hosts entry of the primary."
  end

  def explain({:port_unreachable, port, :econnrefused}, host, _tls) do
    "nothing listens on #{host}:#{port} (connection refused): svmm is stopped there, " <>
      "#{host} is not the primary's address (SERVER_IP or DNS_CLUSTER_QUERY here), or " <>
      "CLUSTER_PORT differs between the nodes: it must be the same on every node (here #{port})."
  end

  def explain({:port_unreachable, port, reason}, host, _tls) do
    "cannot reach #{host}:#{port} (#{format_reason(reason)}): a firewall is in the way, or " <>
      "#{host} is not the primary's address. On the primary open #{port}/tcp to this node " <>
      "(firewalld service svmm-cluster, or the CLUSTER_PORT you chose)."
  end

  def explain({:local_files, path, reason}, _host, _tls) do
    "this node's cluster certificate cannot be used: #{path} #{format_reason(reason)}. " <>
      "Install node.crt, node.key and cluster-ca.crt in /etc/svmm/pki as 'svmm-pki node' says, then restart svmm."
  end

  def explain({:primary_rejected_us, alert}, host, tls) do
    "the primary #{host} refused this node's certificate (#{alert}#{cert_of(tls)}): it is not " <>
      "from the primary's cluster CA, or it has expired. On the primary run " <>
      "'sudo svmm-pki node <this node's address>', install the files here as it says " <>
      "(node.crt, node.key and the primary's cluster-ca.crt), then restart svmm."
  end

  def explain({:we_rejected_primary, alert, _text}, host, tls) do
    "this node does not trust the certificate of the primary #{host} (#{alert}): it is not " <>
      "signed by#{ca_of(tls)}, or it has expired. Both nodes need the same cluster-ca.crt: copy " <>
      "/etc/svmm/pki/cluster-ca.crt from the primary here (and node.crt and node.key made by it), then restart svmm."
  end

  def explain(:hostname_mismatch, host, _tls) do
    "the primary's certificate does not cover #{host}, the address this node connects to. On " <>
      "the primary run 'sudo svmm-pki node #{host} --local --force' (with --additional-node-addr " <>
      "for its other addresses) and restart svmm there."
  end

  def explain(:primary_without_tls, host, _tls) do
    "this node uses cluster TLS but the primary #{host} does not. Give the primary its " <>
      "certificate (on it: sudo svmm-pki node #{host} --local) and restart svmm there, or set " <>
      "CLUSTER_TLS=off on every node."
  end

  def explain(:primary_with_tls, host, _tls) do
    "the primary #{host} uses cluster TLS and this node does not. On the primary run " <>
      "'sudo svmm-pki node <this node's address>', install the three files here as it says, " <>
      "then restart svmm."
  end

  def explain(:handshake_refused, host, tls) do
    via = if match?({:on, _}, tls), do: "the network and TLS work", else: "the network works"

    "#{via}, but the node at #{host} refused this one after them: ERLANG_COOKIE differs " <>
      "between the two nodes (copy it from the primary's /etc/svmm/svmm.conf here and restart " <>
      "svmm), or the node at #{host} is not the primary (it runs with NODE_ROLE=replica)."
  end

  def explain({:tls_error, reason}, host, _tls) do
    "cannot open the cluster link to #{host}: #{inspect(reason)}."
  end

  defp cert_of({:on, %{cert: cert}}), do: ", #{cert}"
  defp cert_of(_), do: ""

  defp ca_of({:on, %{ca: ca}}), do: " the CA in #{ca}"
  defp ca_of(_), do: " this node's cluster CA"

  defp format_reason(:econnrefused), do: "connection refused"
  defp format_reason(:timeout), do: "no answer (timeout)"
  defp format_reason(:ehostunreach), do: "host unreachable"
  defp format_reason(:nxdomain), do: "the name does not resolve"
  defp format_reason(:enoent), do: "does not exist"
  defp format_reason(:eacces), do: "cannot be read (permission denied)"
  defp format_reason({:error, reason}), do: format_reason(reason)
  defp format_reason(other), do: inspect(other)

  # --- the watcher of a replica ---

  @doc """
  Starts the watcher of a replica. Options (for tests): `:name`, `:first_check` (ms) and the
  `diagnose/2` options `:port` and `:tls`.
  """
  @spec start_link(map(), keyword()) :: GenServer.on_start()
  def start_link(config, opts \\ []) do
    GenServer.start_link(__MODULE__, {config, opts}, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init({config, opts}) do
    case Svmm.Config.primary_address(config) do
      nil ->
        :ignore

      host ->
        :ok = :net_kernel.monitor_nodes(true)
        Process.send_after(self(), :check, Keyword.get(opts, :first_check, @first_check))

        {:ok,
         %{
           host: host,
           primary: :"primary@#{host}",
           probe: Keyword.take(opts, [:port, :tls]),
           last: nil,
           logged_at: nil
         }}
    end
  end

  @impl true
  def handle_info(:check, state) do
    Process.send_after(self(), :check, @recheck)
    {:noreply, check(state)}
  end

  def handle_info({:nodeup, node}, %{primary: node} = state) do
    Logger.info("Cluster link: connected to #{node} (#{tls_word(tls())})")
    {:noreply, %{state | last: nil, logged_at: nil}}
  end

  def handle_info({:nodedown, node}, %{primary: node} = state) do
    Logger.warning("Cluster link: lost #{node}; checking why in #{div(@first_check, 1000)}s")
    Process.send_after(self(), :check, @first_check)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp check(%{primary: primary} = state) do
    if primary in Node.list() do
      state
    else
      tls = Keyword.get_lazy(state.probe, :tls, &tls/0)
      cause = diagnose(state.host, Keyword.put(state.probe, :tls, tls))
      now = System.monotonic_time(:millisecond)

      if cause != state.last or now - state.logged_at >= @repeat_after do
        Logger.error(
          "Cluster link: this replica cannot join #{primary}: #{explain(cause, state.host, tls)}"
        )

        %{state | last: cause, logged_at: now}
      else
        state
      end
    end
  end

  defp tls_word({:on, _}), do: "TLS"
  defp tls_word(:off), do: "not encrypted"
end
