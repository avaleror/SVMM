defmodule Svmm.Fencing.Redfish do
  @moduledoc """
  Power control through a Redfish service (iDRAC, iLO, OpenBMC, ...).

  Basic authentication over HTTPS. The BMC of one server lists one computer system in
  `/redfish/v1/Systems`, and that one is used. A controller of several servers (a chassis) lists
  more: then the settings must name the system by its id, the last part of its path. Without it
  no action is sent, because the wrong server could be powered off. Options for the HTTP client
  can be added with `config :svmm, :fencing_req_options` (the tests use it to answer without a
  network).
  """

  @timeout 10_000

  # Present when the list goes on in another page.
  @next_page "Members@odata.nextLink"

  @resets %{on: "On", off: "ForceOff", reset: "ForceRestart", cycle: "PowerCycle"}

  @type config :: %{
          address: String.t(),
          system: String.t(),
          username: String.t(),
          password: String.t(),
          verify_tls: boolean()
        }

  @typedoc "A `t:config/0` with the `:path` of its system."
  @type resolved :: map()

  @doc "The config with the path of its system, so that later calls go to that same one."
  @spec resolve(config()) :: {:ok, resolved()} | {:error, term()}
  def resolve(cfg) do
    with {:ok, path} <- system_path(cfg), do: {:ok, Map.put(cfg, :path, path)}
  end

  @doc "The power state, `:on`, `:off` or the text the BMC gave (`\"PoweringOn\"`)."
  @spec status(config() | resolved()) :: {:ok, :on | :off | String.t()} | {:error, term()}
  def status(cfg) do
    with {:ok, system} <- system_path(cfg),
         {:ok, %{"PowerState" => state}} when is_binary(state) <- get(cfg, system) do
      {:ok, normalize(state)}
    else
      {:ok, _no_state} -> {:error, {:unexpected, "the system reports no PowerState"}}
      {:error, _} = error -> error
    end
  end

  @doc "Sends `:on`, `:off` (forced), `:reset` (forced restart) or `:cycle`."
  @spec power(config() | resolved(), :on | :off | :reset | :cycle) :: :ok | {:error, term()}
  def power(cfg, action) when is_map_key(@resets, action) do
    with {:ok, system} <- system_path(cfg),
         {:ok, _body} <-
           request(
             cfg,
             :post,
             String.trim_trailing(system, "/") <> "/Actions/ComputerSystem.Reset",
             json: %{"ResetType" => Map.fetch!(@resets, action)}
           ) do
      :ok
    end
  end

  defp normalize("On"), do: :on
  defp normalize("Off"), do: :off
  defp normalize(other), do: to_string(other)

  defp system_path(%{path: path}), do: {:ok, path}

  defp system_path(cfg) do
    case get(cfg, "/redfish/v1/Systems") do
      {:ok, body} ->
        members = Map.get(body, "Members", [])

        more? =
          Map.has_key?(body, @next_page) or (is_list(members) and length(members) > 1)

        choose(cfg.system, systems(body), more?)

      {:error, _} = error ->
        error
    end
  end

  # The systems as `{id, path}`.
  defp systems(%{"Members" => members}) when is_list(members) do
    for %{"@odata.id" => path} when is_binary(path) <- members, do: {Path.basename(path), path}
  end

  defp systems(_body), do: []

  defp choose(_id, [], _more?), do: {:error, {:unexpected, "the BMC lists no computer system"}}
  defp choose("", [{_id, path}], false), do: {:ok, path}
  defp choose("", systems, _more?), do: {:error, {:several_systems, ids(systems)}}

  defp choose(id, systems, _more?) do
    case for {^id, path} <- systems, do: path do
      [path] -> {:ok, path}
      _ -> {:error, {:unknown_system, id, ids(systems)}}
    end
  end

  defp ids(systems), do: Enum.map(systems, &elem(&1, 0))

  defp get(cfg, path), do: request(cfg, :get, path, [])

  defp request(cfg, method, path, opts) do
    req = client(cfg)

    case Req.request(req, [method: method, url: path] ++ opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, if(is_map(body), do: body, else: %{})}

      {:ok, %Req.Response{status: status}} when status in [401, 403] ->
        {:error, :unauthorized}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http, status}}

      {:error, exception} ->
        {:error, {:unreachable, Exception.message(exception)}}
    end
  end

  defp client(cfg) do
    [
      base_url: base_url(cfg.address),
      auth: {:basic, cfg.username <> ":" <> cfg.password},
      retry: false,
      receive_timeout: @timeout,
      connect_options: [timeout: @timeout, transport_opts: tls(cfg.verify_tls)]
    ]
    |> Keyword.merge(Application.get_env(:svmm, :fencing_req_options, []))
    |> Req.new()
  end

  defp tls(true), do: []
  defp tls(false), do: [verify: :verify_none]

  defp base_url("http" <> _ = url), do: url
  defp base_url(address), do: "https://" <> address
end
