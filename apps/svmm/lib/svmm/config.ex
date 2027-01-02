defmodule Svmm.Config do
  @moduledoc """
  Reads configuration from a dotenv-style svmm.conf file.
  The configuration file allows for you to provide configuration in different ways, for different use cases.

  Reads these files, **every one that exists**, from the lowest priority to the highest:

    1. `/usr/etc/svmm/svmm.conf`: the defaults the package ships (openSUSE UsrEtc: `/usr/etc` belongs to the
       package and can be read-only, so it is never edited),
    2. `/etc/svmm.conf`,
    3. `/etc/svmm/svmm.conf`: the administrator's settings and the secrets made at the first install,
    4. `./svmm.conf`: for development.

  Next to each file, the files of its `.d` directory (`svmm.conf.d/*.conf`) are read after it, in
  alphabetical order: this is the way the openSUSE UsrEtc page recommends to change a setting
  (`/etc/svmm/svmm.conf.d/50-local.conf`), because an update never touches it.

  The files are merged key by key: a key in a later file replaces the same key of an earlier one, and a key
  it does not have keeps the earlier value (the page's "variant 2", plus drop-ins). So
  `/etc/svmm/svmm.conf` needs only the settings that differ, and a copy of the whole shipped file works as
  well. Environment variables take precedence over the files, and the
  application environment takes precedence over both.

  Falls back to environment variables if no file is found.

  The same file can be used as a systemd EnvironmentFile.
  """
  require Logger

  @default_shards 2
  @default_cluster_size 1
  @default_grpc_port 1_139

  @keys [
    {"NODE_NAME", :node_name},
    {"ERLANG_COOKIE", :erlang_cookie},
    # Password of the admin user (only to create it, at the first boot of a primary). See Svmm.Auth.EKVBackend.
    {"SVMM_ADMIN_PASSWORD", :admin_password},
    {"NODE_ROLE", :node_role},
    {"EKV_DATA_DIR", :ekv_data_dir},
    {"DNS_CLUSTER_QUERY", :dns_cluster_query},
    # Alias of DNS_CLUSTER_QUERY: the address of the primary.
    {"SERVER_IP", :server_ip},
    # The floating IP of the primary (optional). Moved by the operator (`svmm-promote`), never by SVMM.
    # See Svmm.FloatingIp.
    {"FLOATING_IP", :floating_ip},
    {"CLUSTER_SIZE", :cluster_size},
    {"EKV_SHARDS", :ekv_shards},
    {"GRPC_PORT", :grpc_port},
    {"GRPC_ENABLED", :grpc_enabled},
    # TLS of the agent channel (mTLS): on unless GRPC_TLS=false (development only). See Svmm.Grpc.TLS.
    {"GRPC_TLS", :grpc_tls},
    {"GRPC_TLS_CERT", :grpc_tls_cert},
    {"GRPC_TLS_KEY", :grpc_tls_key},
    {"GRPC_TLS_CA", :grpc_tls_ca},
    # TLS of the cluster link (primary and replicas): auto, on or off. Applied by the release
    # scripts (rel/env.sh.eex) when the VM starts; see Svmm.ClusterLink.
    {"CLUSTER_PORT", :cluster_port},
    {"CLUSTER_TLS", :cluster_tls},
    {"CLUSTER_TLS_CERT", :cluster_tls_cert},
    {"CLUSTER_TLS_KEY", :cluster_tls_key},
    {"CLUSTER_TLS_CA", :cluster_tls_ca},
    # Operator decision when a multi-member primary finds stale EKV data at
    # startup: "trust" or "wipe". Set for one start only. See Svmm.StaleStartup.
    {"EKV_STALE_STARTUP", :ekv_stale_startup}
  ]

  @spec load() :: %{String.t() => String.t()}
  def load do
    file_config =
      case config_files() do
        [] ->
          Logger.debug(
            "No svmm.conf found at #{inspect(config_paths())}, using environment variables"
          )

          %{}

        files ->
          Enum.reduce(files, %{}, &Map.merge(&2, parse_file(&1)))
      end

    # Precedence (highest first), matching the moduledoc: application
    # environment, then OS environment variables, then the config file.
    Map.new(@keys, fn {env_key, app_key} ->
      value =
        app_env_as_string(app_key) ||
          System.get_env(env_key) ||
          Map.get(file_config, env_key)

      {env_key, value}
    end)
  end

  defp app_env_as_string(key) do
    case Application.get_env(:svmm, key) do
      nil -> nil
      val when is_binary(val) -> val
      val when is_atom(val) -> Atom.to_string(val)
      val -> to_string(val)
    end
  end

  @spec node_role(%{String.t() => String.t() | nil}) :: :primary | :replica
  def node_role(config) do
    case config["NODE_ROLE"] do
      role when is_binary(role) ->
        if String.downcase(String.trim(role)) == "replica", do: :replica, else: :primary

      _ ->
        :primary
    end
  end

  @spec node_name(%{String.t() => String.t() | nil}) :: atom() | nil
  def node_name(config) do
    case config["NODE_NAME"] do
      nil -> nil
      "" -> nil
      name -> String.to_atom(name)
    end
  end

  @doc """
  The name a node takes when `NODE_NAME` is not set, so it is always distributed (long names)
  and replicas can join. A primary is `primary@<DNS_CLUSTER_QUERY>` (the name replicas look
  for; `127.0.0.1` without it); a replica is `replica@<its first non-loopback IPv4 address>`.
  `nil` when `config :svmm, default_node_name: false` (tests).
  """
  @spec default_node_name(%{String.t() => String.t() | nil}) :: atom() | nil
  def default_node_name(config) do
    if Application.get_env(:svmm, :default_node_name, true) do
      host =
        case node_role(config) do
          :primary -> primary_address(config) || "127.0.0.1"
          :replica -> local_address()
        end

      :"#{node_role(config)}@#{host}"
    end
  end

  defp local_address do
    with {:ok, ifs} <- :inet.getifaddrs(),
         {_name, opts} <-
           Enum.find(ifs, fn {_n, o} ->
             :up in Keyword.get(o, :flags, []) and non_loopback_ipv4(o) != nil
           end) do
      opts |> non_loopback_ipv4() |> :inet.ntoa() |> to_string()
    else
      _ -> "127.0.0.1"
    end
  end

  defp non_loopback_ipv4(opts) do
    opts
    |> Keyword.get_values(:addr)
    |> Enum.find(&(tuple_size(&1) == 4 and elem(&1, 0) != 127))
  end

  @min_cookie 16

  @doc """
  What is wrong with the settings of a production node, as messages (empty when fine): the
  address of the primary, a long node name, the primary's name `primary@<address>` (the one
  replicas look for), a long cookie and a data directory. `Svmm.Application` refuses to start
  when this is not empty and `config :svmm, strict_config: true` (production).
  """
  @spec problems(%{String.t() => String.t() | nil}) :: [String.t()]
  def problems(config) do
    role = node_role(config)
    addr = primary_address(config)
    name = node_name(config) || default_node_name(config)
    cookie = config["ERLANG_COOKIE"] || ""

    [
      is_nil(addr) and "SERVER_IP (or DNS_CLUSTER_QUERY) is required: the address of the primary",
      address_port_problem(addr),
      not valid_long_name?(name) and
        "NODE_NAME must be <name>@<ip or fully qualified host>, not #{name}",
      primary_name_problem(role, addr, name),
      floating_ip_problem(config, role, addr),
      cluster_port_problem(config["CLUSTER_PORT"]),
      Svmm.ClusterLink.setting(config) == :invalid and
        "CLUSTER_TLS must be auto, on or off, not #{config["CLUSTER_TLS"]}",
      String.starts_with?(cookie, "REPLACE_WITH") and
        "ERLANG_COOKIE still has the placeholder of /usr/etc/svmm/svmm.conf: set it in /etc/svmm/svmm.conf (openssl rand -hex 32)",
      byte_size(cookie) < @min_cookie and
        "ERLANG_COOKIE is required, at least #{@min_cookie} characters (openssl rand -base64 32)",
      is_nil(config["EKV_DATA_DIR"]) and
        "EKV_DATA_DIR is required (for example /var/lib/svmm/ekv)"
    ]
    |> Enum.filter(& &1)
  end

  # With a floating IP the primary is known by it: replicas and agents follow the address.
  defp floating_ip_problem(config, role, addr) do
    raw = config["FLOATING_IP"]

    case floating_ip(config) do
      nil when raw in [nil, ""] ->
        false

      nil ->
        "FLOATING_IP must be an IPv4 or IPv6 address, not #{raw}"

      ip ->
        role == :primary and addr != nil and addr != ip and
          "with FLOATING_IP=#{ip}, SERVER_IP (or DNS_CLUSTER_QUERY) must be the same address, not #{addr}"
    end
  end

  @doc """
  The floating IP as text (normalised), or `nil` when none is set or it is not an address.
  """
  @spec floating_ip(%{String.t() => String.t() | nil}) :: String.t() | nil
  def floating_ip(config) do
    with value when is_binary(value) <- config["FLOATING_IP"],
         {:ok, ip} <-
           value |> String.trim() |> String.to_charlist() |> :inet.parse_strict_address() do
      ip |> :inet.ntoa() |> to_string()
    else
      _ -> nil
    end
  end

  # "10.0.0.1:9100" would make the node name primary@10.0.0.1:9100. The ports are settings of
  # their own: CLUSTER_PORT (primary and replicas, 9100) and GRPC_PORT (agents, 1139).
  defp address_port_problem(nil), do: false

  defp address_port_problem(addr) do
    with [host, port] <- String.split(addr, ":"),
         {_, ""} <- Integer.parse(port) do
      "SERVER_IP (or DNS_CLUSTER_QUERY) must be an address without a port, not #{addr}: write " <>
        "SERVER_IP=#{host}. The primary and the replicas use CLUSTER_PORT (default 9100), the " <>
        "agents GRPC_PORT (default 1139)"
    else
      _ -> false
    end
  end

  defp cluster_port_problem(value) when value in [nil, ""], do: false

  defp cluster_port_problem(value) do
    case Integer.parse(to_string(value)) do
      {port, ""} when port in 1024..65_535 -> false
      _ -> "CLUSTER_PORT must be a TCP port between 1024 and 65535, not #{value}"
    end
  end

  defp primary_name_problem(:primary, addr, name) when addr != nil and name != nil do
    to_string(name) != "primary@#{addr}" and
      "a primary's NODE_NAME must be primary@#{addr}: replicas look for exactly that"
  end

  defp primary_name_problem(_role, _addr, _name), do: false

  defp valid_long_name?(nil), do: false

  defp valid_long_name?(name),
    do: Regex.match?(~r/^[A-Za-z0-9_]+@[A-Za-z0-9.-]*\.[A-Za-z0-9.-]+$/, to_string(name))

  @spec cookie(%{String.t() => String.t() | nil}) :: atom() | nil
  def cookie(config) do
    case config["ERLANG_COOKIE"] do
      nil -> nil
      "" -> nil
      cookie -> String.to_atom(cookie)
    end
  end

  @spec primary_address(%{String.t() => String.t() | nil}) :: String.t() | nil
  def primary_address(config), do: config["DNS_CLUSTER_QUERY"] || config["SERVER_IP"]

  @spec ekv_data_dir(%{String.t() => String.t() | nil}) :: String.t()
  def ekv_data_dir(config) do
    config["EKV_DATA_DIR"] || Path.expand("data/ekv_store")
  end

  @spec cluster_size(%{String.t() => String.t() | nil}) :: integer()
  def cluster_size(config) do
    with value when is_binary(value) <- config["CLUSTER_SIZE"],
         {int_value, ""} <- Integer.parse(value) do
      int_value
    else
      value when is_integer(value) -> value
      _ -> @default_cluster_size
    end
  end

  @spec ekv_shards(%{String.t() => String.t() | nil}) :: integer()
  def ekv_shards(config) do
    with value when is_binary(value) <- config["EKV_SHARDS"],
         {int_value, ""} <- Integer.parse(value) do
      int_value
    else
      value when is_integer(value) -> value
      _ -> @default_shards
    end
  end

  @spec grpc_port(%{String.t() => String.t() | nil}) :: integer()
  def grpc_port(config) do
    with value when is_binary(value) <- config["GRPC_PORT"],
         {int_value, ""} <- Integer.parse(value) do
      int_value
    else
      value when is_integer(value) -> value
      _ -> @default_grpc_port
    end
  end

  @spec grpc_enabled?(%{String.t() => String.t() | nil}) :: boolean()
  def grpc_enabled?(config) do
    case config["GRPC_ENABLED"] do
      nil ->
        true

      val when is_boolean(val) ->
        val

      val when is_binary(val) ->
        String.downcase(String.trim(val)) not in ["false", "0", "no"]

      _ ->
        true
    end
  end

  @default_pki_dir "/etc/svmm/pki"

  @doc """
  Whether the agent channel uses mutual TLS. On unless `GRPC_TLS` is `false`, `0` or `no`;
  without the setting, `config :svmm, :grpc_tls_default` decides (true; the dev and test
  environments turn it off).
  """
  @spec grpc_tls?(%{String.t() => String.t() | nil}) :: boolean()
  def grpc_tls?(config) do
    case config["GRPC_TLS"] do
      nil -> Application.get_env(:svmm, :grpc_tls_default, true)
      val when is_boolean(val) -> val
      val when is_binary(val) -> String.downcase(String.trim(val)) not in ["false", "0", "no"]
      _ -> true
    end
  end

  @doc "The server certificate, its key and the CA that signs agent certificates."
  @spec grpc_tls_files(%{String.t() => String.t() | nil}) :: %{
          cert: String.t(),
          key: String.t(),
          ca: String.t()
        }
  def grpc_tls_files(config) do
    %{
      cert: config["GRPC_TLS_CERT"] || Path.join(@default_pki_dir, "server.crt"),
      key: config["GRPC_TLS_KEY"] || Path.join(@default_pki_dir, "server.key"),
      ca: config["GRPC_TLS_CA"] || Path.join(@default_pki_dir, "ca.crt")
    }
  end

  # From the lowest priority to the highest (see the moduledoc). `:config_paths` lets a test use others.
  defp config_paths do
    Application.get_env(:svmm, :config_paths) ||
      [
        "/usr/etc/svmm/svmm.conf",
        "/etc/svmm.conf",
        "/etc/svmm/svmm.conf",
        Path.expand("svmm.conf")
      ]
  end

  @doc """
  The configuration files in use, from the lowest priority to the highest, or `:none` when only
  environment variables and defaults apply. `load/0` is called from several places, so it stays
  silent; `Svmm.Startup` reports this once at boot.
  """
  @spec config_source() :: {:ok, [String.t()]} | :none
  def config_source do
    case config_files() do
      [] -> :none
      files -> {:ok, files}
    end
  end

  @doc "The locations searched for `svmm.conf`, from the lowest priority to the highest."
  @spec search_paths() :: [String.t()]
  def search_paths, do: config_paths()

  # Each file, then the files of its `.d` directory in alphabetical order.
  defp config_files do
    config_paths()
    |> Enum.flat_map(&[&1 | Enum.sort(Path.wildcard(&1 <> ".d/*.conf"))])
    |> Enum.filter(&File.regular?/1)
  end

  @doc false
  @spec parse_file(String.t()) :: %{String.t() => String.t()}
  def parse_file(path) do
    path
    |> File.read!()
    |> parse_string()
  end

  @doc false
  @spec parse_string(String.t()) :: %{String.t() => String.t()}
  def parse_string(content) do
    content
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      line = String.trim(line)

      case line do
        "" -> acc
        "#" <> _ -> acc
        _ -> parse_line(line, acc)
      end
    end)
  end

  @doc false
  defp parse_line(line, acc) do
    case String.split(line, "=", parts: 2) do
      [key, value] ->
        Map.put(acc, String.trim(key), String.trim(value))

      _ ->
        acc
    end
  end
end
