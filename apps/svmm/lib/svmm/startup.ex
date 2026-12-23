defmodule Svmm.Startup do
  @moduledoc """
  Logs the effective configuration once at boot, so an operator sees at a glance
  what this node is running with: config file, role, listeners and data folder.

  Secrets (the Erlang cookie) are never printed, only whether one is set.
  """
  require Logger

  @epmd_port 4369

  @doc "Logs the startup summary at `:info` level."
  @spec log(map()) :: :ok
  def log(config) do
    Logger.info(config |> summary() |> Enum.join("\n"))
  end

  @doc "The startup summary as a list of lines (pure apart from reading node state)."
  @spec summary(map()) :: [String.t()]
  def summary(config) do
    role = Svmm.Config.node_role(config)

    ["SVMM #{version()} starting"] ++
      config_lines() ++
      [
        "  Server role:      #{role}",
        "  Node:             #{node_line(config)}",
        "  Cluster link:     #{Svmm.ClusterLink.summary(config)}",
        "  Data folder:      #{Svmm.Config.ekv_data_dir(config)}  " <>
          "(EKV shards=#{Svmm.Config.ekv_shards(config)}, cluster_size=#{Svmm.Config.cluster_size(config)})"
      ] ++
      primary_line(config, role) ++
      stale_line(config) ++
      listener_lines(config, role)
  end

  defp config_lines do
    case Svmm.Config.config_source() do
      {:ok, files} ->
        ["  Configuration:    #{Enum.join(files, ", then ")} (later files override earlier ones)"]

      :none ->
        [
          "  Configuration:    no svmm.conf found in #{Enum.join(Svmm.Config.search_paths(), ", ")}; " <>
            "using environment variables and defaults"
        ]
    end
  end

  defp node_line(config) do
    cookie = if Svmm.Config.cookie(config), do: "cookie set", else: "no cookie configured"

    if Node.alive?() do
      "#{Node.self()} (#{cookie})"
    else
      "not distributed (#{cookie})"
    end
  end

  defp primary_line(config, :replica) do
    [
      "  Replicating from: #{primary_with_port(config)}"
    ]
  end

  defp primary_line(config, :primary) do
    case Svmm.Config.primary_address(config) do
      nil -> []
      addr -> ["  Primary address:  #{addr}"] ++ floating_line(config)
    end
  end

  defp primary_with_port(config) do
    case Svmm.Config.primary_address(config) do
      nil -> "(SERVER_IP or DNS_CLUSTER_QUERY not set)"
      addr -> "#{addr}, port #{Svmm.ClusterLink.port()} (CLUSTER_PORT)"
    end
  end

  defp floating_line(config) do
    case Svmm.Config.floating_ip(config) do
      nil -> []
      ip -> ["  Floating IP:      #{ip} (moved by the operator with svmm-promote)"]
    end
  end

  defp stale_line(config) do
    case config["EKV_STALE_STARTUP"] do
      v when v in [nil, ""] -> []
      v -> ["  Stale start:      EKV_STALE_STARTUP=#{v} (one start only)"]
    end
  end

  defp listener_lines(config, role) do
    ["  Listening:"] ++
      server_to_server_lines() ++
      grpc_lines(config, role) ++
      http_lines(role)
  end

  defp server_to_server_lines do
    if Node.alive?() do
      host = Node.self() |> Atom.to_string() |> String.split("@") |> List.last()

      [
        "    server-to-server: Erlang distribution on #{host}, #{dist_ports()}"
      ]
    else
      ["    server-to-server: disabled (node is not distributed)"]
    end
  end

  # The release runs without epmd, on the one port CLUSTER_PORT (-erl_epmd_port). Started some
  # other way (mix, iex), the node registers with epmd on 4369 and takes any free port.
  defp dist_ports do
    case :init.get_argument(:erl_epmd_port) do
      {:ok, _} -> "port #{Svmm.ClusterLink.port()} (CLUSTER_PORT; no epmd)"
      :error -> "EPMD port #{@epmd_port}, node port #{dist_port() || "(unknown)"}"
    end
  end

  # The port this node registered with EPMD, if it can be found.
  defp dist_port do
    with {:ok, names} <- :net_adm.names(),
         name =
           Node.self() |> Atom.to_string() |> String.split("@") |> hd() |> String.to_charlist(),
         {_, port} <- List.keyfind(names, name, 0) do
      port
    else
      _ -> nil
    end
  end

  defp grpc_lines(config, role) do
    cond do
      not Svmm.Config.grpc_enabled?(config) ->
        ["    gRPC (agents):    disabled (GRPC_ENABLED=false)"]

      role != :primary ->
        ["    gRPC (agents):    not listening (replica)"]

      true ->
        ["    gRPC (agents):    0.0.0.0:#{Svmm.Config.grpc_port(config)} (all interfaces)"]
    end
  end

  defp http_lines(:replica), do: ["    HTTP (web/API):   not listening (replica)"]

  defp http_lines(:primary) do
    endpoint = Application.get_env(:svmm_web, SvmmWeb.Endpoint, [])
    http = Keyword.get(endpoint, :http, [])
    ip = http |> Keyword.get(:ip, {0, 0, 0, 0}) |> format_ip()
    port = Keyword.get(http, :port, 4000)
    settings = Application.get_env(:svmm_web, :web_tls, [])

    case Keyword.get(settings, :mode, :off) do
      :on ->
        https = Keyword.get(endpoint, :https, [])
        https_port = Keyword.get(https, :port, 4443)

        [
          "    HTTPS (web/API):  #{ip}:#{https_port}",
          "    HTTP (redirect):  #{ip}:#{port}, sends browsers to HTTPS"
        ]

      :proxy ->
        ["    HTTP (web/API):   #{ip}:#{port}, for a TLS proxy in front (WEB_TLS=proxy)"]

      :off ->
        ["    HTTP (web/API):   #{ip}:#{port}, no TLS (WEB_TLS=false): trying it out only"]
    end
  end

  defp format_ip(ip) when is_tuple(ip) do
    case :inet.ntoa(ip) do
      {:error, _} -> inspect(ip)
      chars -> "#{chars}"
    end
  end

  defp format_ip(other), do: inspect(other)

  defp version do
    case Application.spec(:svmm, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end
end
