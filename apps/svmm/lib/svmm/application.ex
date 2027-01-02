defmodule Svmm.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc """
  Starts the application supervision tree, and sets up the node name and cookie for distributed operation.
  It uses helpers and other things to make sure that the node is started with the proper configuration for the role.
  Primary nodes (:primary) will start the EKV database and the Phoenix Endpoint, while replica nodes (:replica) will only start EKV, connect to the primary, and copy the dataabse.
  """

  use Application
  require Logger

  alias Svmm.Auth.EKVBackend
  alias Svmm.StaleStartup
  alias Svmm.Supervisor, as: SvmmSupervisor

  @impl true
  def start(_type, _args) do
    config = Svmm.Config.load()
    role = Svmm.Config.node_role(config)
    check_settings!(config)

    setup_distribution(config)
    Svmm.Startup.log(config)

    if role == :primary do
      # With a floating IP, the address is the guard; otherwise the ping of the old primary.
      if Svmm.FloatingIp.verify(config) == :skipped, do: verify_no_existing_primary(config)
    end

    start_tree = fn ekv_overrides ->
      config
      |> children_for_role(ekv_overrides)
      |> Supervisor.start_link(strategy: :one_for_one, name: SvmmSupervisor)
    end

    # Recovers from EKV refusing stale on-disk data (see Svmm.StaleStartup).
    case StaleStartup.start(start_tree, config) do
      {:ok, pid} ->
        # Credentials and the Default cluster live in EKV; only the primary writes them.
        case migrate(role) do
          :ok ->
            {:ok, pid}

          {:error, refusal} ->
            message = Svmm.Topology.Migrations.message(refusal)
            Logger.error(message)
            Supervisor.stop(pid)
            {:error, {:data_too_new, message}}
        end

      {:error, {:stale_db_refused, message}} ->
        # Logged first: the message is multi-line and meant for the operator,
        # and would be unreadable inside the boot failure report.
        Logger.error(message)
        {:error, {:stale_db_refused, message}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The primary refuses data newer than this code, then migrates older data; a replica only
  # refuses (it stores what the primary writes, and must not be promoted onto newer data).
  defp migrate(:primary) do
    with :ok <- Svmm.Topology.Migrations.check() do
      EKVBackend.bootstrap()
      Svmm.Topology.Migrations.run()
    end
  end

  defp migrate(_role), do: Svmm.Topology.Migrations.check()

  defp check_settings!(config) do
    with true <- Application.get_env(:svmm, :strict_config, false),
         [_ | _] = problems <- Svmm.Config.problems(config) do
      raise "SVMM cannot start, fix the settings (environment or svmm.conf):\n  - " <>
              Enum.join(problems, "\n  - ")
    end

    :ok
  end

  defp topologies(config) do
    if addr = Svmm.Config.primary_address(config) do
      [
        svmm: [
          strategy: Cluster.Strategy.Epmd,
          # Without a timeout the Epmd strategy connects once, at start: a replica would never
          # find the primary again after the primary restarts (an upgrade), or if it starts first.
          config: [hosts: [:"primary@#{addr}"], timeout: 5_000]
        ]
      ]
    else
      []
    end
  end

  defp setup_distribution(config) do
    node_name = Svmm.Config.node_name(config) || Svmm.Config.default_node_name(config)
    cookie = Svmm.Config.cookie(config)

    if node_name && not Node.alive?() do
      case Node.start(node_name, name_domain: :longnames) do
        {:ok, _pid} ->
          Logger.info("Node started with name #{node_name}")

        {:error, {:already_started, _pid}} ->
          Logger.info("Node already started with name #{node_name}")

        {:error, reason} ->
          raise "Failed to start node: #{inspect(reason)}"
      end
    end

    # Set the cookie whenever one is configured and the node is distributed,
    # even when the BEAM was started already-alive (e.g. `iex --name ...`).
    # Otherwise the configured ERLANG_COOKIE is silently ignored and clustering
    # falls back to ~/.erlang.cookie.
    if cookie && Node.alive?() do
      Node.set_cookie(cookie)
      Logger.debug("Configuring node cookie")
    end
  end

  @doc """
  Children of `Svmm.Supervisor` for this node's role. `ekv_overrides` are merged
  into the EKV options (used by `Svmm.StaleStartup`, e.g. `allow_stale_startup: true`).
  """
  @spec children_for_role(map(), keyword()) ::
          [Supervisor.child_spec() | {module(), term()} | module()]
  def children_for_role(config, ekv_overrides \\ []) do
    role = Svmm.Config.node_role(config)

    # Every node joins the Erlang cluster. Only a primary has agents, commands and consoles;
    # a replica runs nothing but clustering and the EKV observer, so it needs few resources.
    cluster = {Cluster.Supervisor, [topologies(config), [name: Svmm.ClusterSupervisor]]}

    runtime_children =
      if role == :primary do
        [
          {Phoenix.PubSub, name: Svmm.PubSub},
          {Svmm.Agents.Registry, []},
          {Svmm.Agents.RuntimeTables, []},
          {Svmm.Agents.Commands, []},
          {Svmm.Console, []}
        ]
      else
        []
      end

    [cluster | runtime_children] ++ role_children(role, config, ekv_overrides)
  end

  defp role_children(:primary, config, ekv_overrides) do
    ekv_config = ekv_config(config, :member, ekv_overrides)

    [
      {EKV, ekv_config},
      {DurableServer.Supervisor,
       name: Svmm.DurableServer.Supervisor,
       prefix: "svmm/",
       backend: {DurableServer.Backends.EKVStore, [name: ekv_config[:name], start: false]}}
    ]
  end

  defp role_children(:replica, config, ekv_overrides) do
    ekv_config = ekv_config(config, :observer, ekv_overrides)

    [
      {EKV, ekv_config},
      # Says in the log why the replica cannot join the primary, when it cannot.
      {Svmm.ClusterLink, config}
    ]
  end

  defp ekv_config(config, mode, overrides) do
    base = [
      name: :svmm_cluster,
      data_dir: Svmm.Config.ekv_data_dir(config),
      cluster_size: Svmm.Config.cluster_size(config),
      shards: Svmm.Config.ekv_shards(config)
    ]

    role_opts =
      case mode do
        :member -> []
        :observer -> [mode: :observer, region: "replica", region_routing: ["default"]]
      end

    Keyword.merge(base ++ role_opts, overrides)
  end

  @spec verify_no_existing_primary(map()) :: :ok
  def verify_no_existing_primary(config) do
    primary_address = Svmm.Config.primary_address(config)

    # Exclude *this* running node, not the operator-declared NODE_NAME. In the
    # documented HA setup NODE_NAME is `primary@<DNS_CLUSTER_QUERY>`, which is
    # exactly the name we build below, so comparing against the configured name
    # always matched and skipped the ping — letting a second primary boot.
    if primary_address && Node.alive?() do
      primary_node = :"primary@#{primary_address}"

      if primary_node != Node.self() and :net_adm.ping(primary_node) == :pong do
        raise """
        Another primary is already running at #{primary_node}.
        Start this node in replica mode instead:

            NODE_ROLE=replica
        """
      end
    end

    :ok
  end
end
