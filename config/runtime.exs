import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# Settings come from the OS environment first, then from svmm.conf. Every svmm.conf that exists is read,
# from the lowest priority to the highest, and merged key by key (the same files and order as
# Svmm.Config): /usr/etc/svmm/svmm.conf (what the package ships; UsrEtc, read-only), /etc/svmm.conf,
# /etc/svmm/svmm.conf (the administrator's, with the secrets of the first install) and ./svmm.conf; after
# each file, the files of its `.d` directory (svmm.conf.d/*.conf) in alphabetical order.
# Anything set in neither place keeps the default of the current environment:
# dev and test need no secret or host, prod requires SECRET_KEY_BASE.
# The files are not read in the test environment, so tests do not depend on the
# machine they run on.
file_config =
  if config_env() == :test do
    %{}
  else
    ["/usr/etc/svmm/svmm.conf", "/etc/svmm.conf", "/etc/svmm/svmm.conf", Path.expand("svmm.conf")]
    |> Enum.flat_map(&[&1 | Enum.sort(Path.wildcard(&1 <> ".d/*.conf"))])
    |> Enum.filter(&File.regular?/1)
    |> Enum.reduce(%{}, fn path, merged ->
      path
      |> File.read!()
      |> String.split("\n")
      |> Enum.reduce(merged, fn line, acc ->
        case String.split(String.trim(line), "=", parts: 2) do
          ["#" <> _, _] -> acc
          [key, value] when key != "" -> Map.put(acc, String.trim(key), String.trim(value))
          _ -> acc
        end
      end)
    end)
  end

setting = fn key, default ->
  case System.get_env(key) || Map.get(file_config, key) do
    nil -> default
    "" -> default
    value -> value
  end
end

# Address the web UI listens on, for dev and prod alike.
#
#   LISTEN_IP unset   dev: 127.0.0.1 (this machine only), prod: all interfaces
#   LISTEN_IP=0.0.0.0 all IPv4 interfaces
#   LISTEN_IP=::      all interfaces, IPv4 and IPv6
#   LISTEN_IP=10.1.2.3 only that interface (use the server's external IP)
#
# runtime.exs runs after dev.exs, so this overrides the `ip:` set there.
default_listen_ip = if config_env() == :prod, do: "::", else: "127.0.0.1"
listen_ip_value = setting.("LISTEN_IP", default_listen_ip)

listen_ip =
  case :inet.parse_address(String.to_charlist(listen_ip_value)) do
    {:ok, ip} -> ip
    {:error, _} -> raise "LISTEN_IP is not a valid IP address: #{inspect(listen_ip_value)}"
  end

config :svmm_web, SvmmWeb.Endpoint,
  http: [ip: listen_ip, port: String.to_integer(setting.("PORT", "4000"))]

if config_env() == :prod do
  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    case setting.("SECRET_KEY_BASE", nil) do
      "REPLACE_WITH" <> _ ->
        raise """
        SECRET_KEY_BASE still has the placeholder of /usr/etc/svmm/svmm.conf.
        Set it in /etc/svmm/svmm.conf: SECRET_KEY_BASE=<the output of openssl rand -hex 64>
        """

      nil ->
        raise """
        SECRET_KEY_BASE is missing (set it in the environment or in svmm.conf).
        You can generate one by calling: mix phx.gen.secret
        """

      key ->
        key
    end

  # Make it possiblle to configure the cluster and the host in an HA environment, using DNS records.
  host =
    setting.("PHX_HOST", nil) || setting.("DNS_CLUSTER_QUERY", nil) || setting.("SERVER_IP", nil) ||
      "localhost"

  config :svmm_web, SvmmWeb.Endpoint, url: [host: host], secret_key_base: secret_key_base

  # More names browsers may use for the UI (PHX_HOST_ALIASES, comma separated): a name, an IP
  # address or a wildcard such as *.internal. The live pages and the console sockets refuse a
  # page whose host is not PHX_HOST or one of these (the origin check, which protects a logged-in
  # user from other websites). A scheme or path in an entry is dropped (any scheme is accepted); a port is kept, so an
  # entry with a port accepts only that port. Without aliases Phoenix keeps its own check against PHX_HOST.
  phx_host_aliases =
    setting.("PHX_HOST_ALIASES", "")
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.replace(~r{^[a-zA-Z][a-zA-Z0-9+.-]*://}, "")))
    |> Enum.map(&String.replace(&1, ~r{/.*$}, ""))
    |> Enum.reject(&(&1 == ""))

  if phx_host_aliases != [] do
    config :svmm_web, SvmmWeb.Endpoint,
      check_origin: Enum.map(Enum.uniq([host | phx_host_aliases]), &("//" <> &1))
  end

  # HTTPS of the web UI and the API (WEB_TLS):
  #
  #   true   (default) the server has its own HTTPS listener on HTTPS_PORT (4443) and redirects
  #          plain HTTP on PORT (4000) to it. Needs the certificate and key: WEB_TLS_CERT and
  #          WEB_TLS_KEY, by default the same files as the agent channel (GRPC_TLS_CERT/KEY).
  #   proxy  plain HTTP behind a reverse proxy that ends TLS and sets X-Forwarded-Proto.
  #   false  plain HTTP, nothing redirected. For trying it out; never for a real installation.
  #
  # The redirect itself is SvmmWeb.Plugs.ForceHTTPS, which reads this at start.
  web_tls =
    case setting.("WEB_TLS", "true") |> String.trim() |> String.downcase() do
      v when v in ["true", "on", "yes", "1"] -> :on
      "proxy" -> :proxy
      v when v in ["false", "off", "no", "0"] -> :off
      other -> raise "WEB_TLS must be true, proxy or false, not #{inspect(other)}"
    end

  http_port = String.to_integer(setting.("PORT", "4000"))
  https_port = String.to_integer(setting.("HTTPS_PORT", "4443"))

  config :svmm_web, :web_tls, mode: web_tls, https_port: https_port

  case web_tls do
    :on ->
      pki = "/etc/svmm/pki"
      cert = setting.("WEB_TLS_CERT", setting.("GRPC_TLS_CERT", Path.join(pki, "server.crt")))
      key = setting.("WEB_TLS_KEY", setting.("GRPC_TLS_KEY", Path.join(pki, "server.key")))

      # A replica has no web server, so only a primary needs the files.
      unreadable = Enum.reject([cert: cert, key: key], fn {_, path} -> File.regular?(path) end)

      if setting.("NODE_ROLE", "primary") != "replica" and unreadable != [] do
        raise """
        the web UI needs TLS but these files cannot be read: #{Enum.map_join(unreadable, ", ", fn {n, p} -> "#{n} (#{p})" end)}.
        Set WEB_TLS_CERT and WEB_TLS_KEY, or WEB_TLS=proxy behind a TLS proxy, or WEB_TLS=false
        to run without TLS (trying it out only).
        """
      end

      config :svmm_web, SvmmWeb.Endpoint,
        url: [host: host, scheme: "https", port: https_port],
        https: [
          ip: listen_ip,
          port: https_port,
          cipher_suite: :strong,
          certfile: cert,
          keyfile: key
        ]

    :proxy ->
      config :svmm_web, SvmmWeb.Endpoint, url: [host: host, scheme: "https", port: 443]

    :off ->
      config :svmm_web, SvmmWeb.Endpoint, url: [host: host, scheme: "http", port: http_port]
  end

  # The same secret encrypts the BMC passwords of the fencing settings.
  config :svmm, secret_key_base: secret_key_base

  # A release has no `mix phx.server`: start the endpoint (only a primary has one).
  config :svmm_web, SvmmWeb.Endpoint, server: true

  # ## Using releases
  #
  # If you are doing OTP releases, you need to instruct Phoenix
  # to start each relevant endpoint:
  #
  #     config :svmm_web, SvmmWeb.Endpoint, server: true
  #
  # Then you can assemble a release by calling `mix release`.
  # See `mix help release` for more information.

  config :svmm, :dns_cluster_query, setting.("DNS_CLUSTER_QUERY", nil)

  # Node configuration - also read from svmm.conf
  # Only set if the env var is present, to avoid overwriting compile-time config (e.g. test)

  for {env_key, app_key} <- [
        # :primary or :replica
        {"NODE_ROLE", :node_role},
        # :long node name for distributed Erlang
        {"NODE_NAME", :node_name},
        # Required to communicate BEAM instances
        {"ERLANG_COOKIE", :erlang_cookie},
        # Path to the directory where the EKV database is stored
        {"EKV_DATA_DIR", :ekv_data_dir}
      ] do
    if value = setting.(env_key, nil) do
      config :svmm, [{app_key, value}]
    end
  end
end
