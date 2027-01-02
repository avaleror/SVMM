defmodule Svmm.Inventory do
  @moduledoc """
  Read model for the UI: the persistent topology (`Svmm.Topology`) combined with
  runtime information (`Svmm.Agents.Registry` for liveness, `Svmm.Agents.VmStates`
  for power state).

  It stores nothing itself. After a restart the topology is complete at once, but
  every connection reads as offline and every VM state as unknown until the
  agents report again.

  Cluster management is delegated to `Svmm.Topology`.
  """

  alias Svmm.Agents.{HostResources, HostUsage, Liveness, Registry, VmStates, VmUsage}
  alias Svmm.Topology

  @type host_view :: map()
  @type vm_view :: map()

  defdelegate create_cluster(name), to: Topology
  defdelegate create_cluster(name, opts), to: Topology
  defdelegate require_vhostmd?(cluster), to: Topology
  defdelegate rename_cluster(id, name), to: Topology
  defdelegate delete_cluster(id), to: Topology
  defdelegate get_cluster(id), to: Topology
  defdelegate list_clusters(), to: Topology

  @default_cluster Svmm.Topology.default_cluster_id()

  @doc """
  Assigns a host to a cluster, or to none with `nil`. A host may only join a cluster it is
  compatible with (`Svmm.ClusterCompat.join/2`): `{:error, {:incompatible, findings}}` says
  how it differs. Moving it out of every cluster, or into the Default cluster (which has no cluster features), is always allowed.
  """
  @spec assign_host(String.t(), String.t() | nil) ::
          :ok
          | {:error, :host_not_found | :cluster_not_found | {:incompatible, [map()]}}
  def assign_host(host_uuid, nil), do: Topology.assign_host(host_uuid, nil)

  # The Default cluster takes any host: it is where they wait, with no cluster features.
  def assign_host(host_uuid, @default_cluster),
    do: Topology.assign_host(host_uuid, @default_cluster)

  def assign_host(host_uuid, cluster_id) do
    membership_locked(fn ->
      with %{} = host <- get_host(host_uuid),
           %{} = cluster <- get_cluster(cluster_id) || {:error, :cluster_not_found},
           members = Enum.filter(list_hosts(), &(&1.cluster_id == cluster_id)),
           :ok <- compatible(host, members, require_vhostmd: require_vhostmd?(cluster)) do
        Topology.assign_host(host_uuid, cluster_id)
      else
        nil -> {:error, :host_not_found}
        {:error, _} = error -> error
      end
    end)
  end

  # Joining a cluster and turning its requirement on both read the members and then write, so
  # they run one at a time: otherwise a host could join just as the requirement is switched on.
  # Failover is manual, so one node holds the lock.
  defp membership_locked(fun),
    do: :global.trans({:svmm_cluster_membership, self()}, fun, [node()])

  @doc """
  Puts a host in a cluster like `assign_host/2` and, with `adopt: true` (the default), adopts
  the VMs of the host that are safe to adopt (`Svmm.Adoption`). Answers
  `{:ok, %{adopted: n, held: [%{uuid, agent_id, name, reasons}]}}`; `held` are VMs left external
  for an operator to look at. `by` (option) is who did it.
  """
  @spec import_host(String.t(), String.t() | nil, keyword()) ::
          {:ok, Svmm.Adoption.report()}
          | {:error, :host_not_found | :cluster_not_found | {:incompatible, [map()]}}
  def import_host(host_uuid, cluster_id, opts \\ []) do
    with :ok <- assign_host(host_uuid, cluster_id) do
      if Keyword.get(opts, :adopt, true),
        do: {:ok, Svmm.Adoption.import_host(host_uuid, opts[:by])},
        else: {:ok, %{adopted: 0, held: []}}
    end
  end

  @doc """
  Stops managing an adopted VM (it becomes external again). A VM SVMM created cannot be
  un-adopted. `{:error, :not_found | :not_adopted}`.
  """
  @spec unadopt_vm(String.t(), String.t()) :: :ok | {:error, :not_found | :not_adopted}
  def unadopt_vm(agent_id, uuid) do
    case get_vm(agent_id, uuid) do
      nil -> {:error, :not_found}
      %{origin: :managed, origin_source: :adopted} -> Svmm.Workloads.unmark(uuid)
      _ -> {:error, :not_adopted}
    end
  end

  @doc """
  Turns the vhostmd requirement of a cluster on or off. Off is always allowed. On is allowed
  only when every host of the cluster has vhostmd working: otherwise
  `{:error, {:requirement, findings}}`, one finding for each host that lacks it, and nothing
  changes. A host whose agent does not report vhostmd is not counted against the cluster, as
  when a host joins.
  """
  @spec set_cluster_vhostmd(String.t(), boolean()) ::
          {:ok, Svmm.Topology.Cluster.t()} | {:error, :not_found | {:requirement, [map()]}}
  def set_cluster_vhostmd(id, value), do: update_cluster(id, require_vhostmd: value)

  @doc """
  Renames a cluster (`name`) and/or sets its vhostmd requirement (`require_vhostmd`) as one
  change: both are checked before anything is written, so a refusal changes nothing.
  """
  @spec update_cluster(String.t(), keyword()) ::
          {:ok, Svmm.Topology.Cluster.t()}
          | {:error, :not_found | :blank_name | :duplicate_name | {:requirement, [map()]}}
  def update_cluster(id, changes) do
    membership_locked(fn ->
      with %{} <- get_cluster(id) || {:error, :not_found},
           :ok <- check_requirement(id, Keyword.get(changes, :require_vhostmd)),
           :ok <- check_name(id, Keyword.get(changes, :name)),
           {:ok, _} <- maybe_put(changes, :name, &Topology.rename_cluster(id, &1)),
           {:ok, _} <- maybe_put(changes, :require_vhostmd, &Topology.put_require_vhostmd(id, &1)) do
        {:ok, get_cluster(id)}
      else
        {:error, _} = error -> error
      end
    end)
  end

  defp maybe_put(changes, key, fun) do
    case Keyword.fetch(changes, key) do
      {:ok, value} -> fun.(value)
      :error -> {:ok, nil}
    end
  end

  defp check_requirement(id, true) do
    members = Enum.filter(list_hosts(), &(&1.cluster_id == id))

    case Svmm.ClusterCompat.requirement_findings(members) do
      [] -> :ok
      findings -> {:error, {:requirement, findings}}
    end
  end

  defp check_requirement(_id, _value), do: :ok

  defp check_name(_id, nil), do: :ok
  defp check_name(id, name), do: Topology.validate_cluster_name(name, id)

  defp compatible(host, members, opts) do
    case Svmm.ClusterCompat.join(host, members, opts) do
      :ok -> :ok
      {:error, findings} -> {:error, {:incompatible, findings}}
    end
  end

  @spec list_hosts(DateTime.t()) :: [host_view()]
  def list_hosts(now \\ DateTime.utc_now()) do
    ctx = context(now)
    Enum.map(Topology.list_hosts(), &host_view(&1, ctx))
  end

  @spec get_host(String.t(), DateTime.t()) :: host_view() | nil
  def get_host(uuid, now \\ DateTime.utc_now()) do
    case Topology.get_host(uuid) do
      nil -> nil
      host -> host_view(host, context(now))
    end
  end

  @spec list_vms(DateTime.t()) :: [vm_view()]
  def list_vms(now \\ DateTime.utc_now()) do
    ctx = context(now)

    Topology.list_vms()
    |> Enum.map(&vm_view(&1, ctx))
    |> Enum.sort_by(&{String.downcase(&1.name), &1.uuid})
  end

  @spec get_vm(String.t(), String.t(), DateTime.t()) :: vm_view() | nil
  def get_vm(agent_id, uuid, now \\ DateTime.utc_now()) do
    case Topology.get_vm(agent_id, uuid) do
      nil -> nil
      vm -> vm_view(vm, context(now))
    end
  end

  @doc """
  Adopts an external VM: from now on SVMM manages it. The VM must be on a host of a cluster,
  since the policies are per cluster. `{:error, :not_found | :no_cluster | :already_managed}`.
  """
  @spec adopt_vm(String.t(), String.t(), String.t() | nil) ::
          :ok | {:error, :not_found | :no_cluster | :already_managed}
  def adopt_vm(agent_id, uuid, by \\ nil) do
    case get_vm(agent_id, uuid) do
      nil -> {:error, :not_found}
      %{origin: :managed} -> {:error, :already_managed}
      %{cluster_id: nil} -> {:error, :no_cluster}
      vm -> Svmm.Workloads.mark(vm.uuid, :adopted, agent_id: agent_id, by: by)
    end
  end

  @doc "Adopts every external VM of a cluster. Answers how many."
  @spec adopt_cluster(String.t(), String.t() | nil) :: {:ok, non_neg_integer()}
  def adopt_cluster(cluster_id, by \\ nil) do
    vms = for %{cluster_id: ^cluster_id, origin: :external} = vm <- list_vms(), do: vm
    for vm <- vms, do: Svmm.Workloads.mark(vm.uuid, :adopted, agent_id: vm.agent_id, by: by)
    {:ok, length(vms)}
  end

  @doc """
  Every agent connection with its liveness, host name and libvirt status.
  With `host: :none` only the connections that have no host (libvirt never worked).
  """
  @spec list_connections(keyword(), DateTime.t()) :: [map()]
  def list_connections(opts \\ [], now \\ DateTime.utc_now()) do
    ctx = context(now)

    ctx.connections
    |> Enum.map(&connection_view(&1, ctx))
    |> then(fn conns ->
      if opts[:host] == :none, do: Enum.filter(conns, &is_nil(&1.host_uuid)), else: conns
    end)
    |> Enum.sort_by(& &1.agent_id)
  end

  @doc "The cluster of the host an agent connection belongs to, or `nil`."
  @spec cluster_of_agent(String.t()) :: String.t() | nil
  def cluster_of_agent(agent_id) do
    with %{host_uuid: host_uuid} when is_binary(host_uuid) <- Topology.get_connection(agent_id),
         %{cluster_id: cluster_id} <- Topology.get_host(host_uuid) do
      cluster_id
    else
      _ -> nil
    end
  end

  @doc "The capabilities the host of an agent connection reported, or `nil`."
  @spec capabilities_of_agent(String.t()) :: map() | nil
  def capabilities_of_agent(agent_id) do
    with %{host_uuid: host_uuid} when is_binary(host_uuid) <- Topology.get_connection(agent_id),
         %{capabilities: caps} when is_map(caps) <- Topology.get_host(host_uuid) do
      caps
    else
      _ -> nil
    end
  end

  @doc "One row per cluster plus Unassigned, with host, alive-host and VM counts."
  @spec cluster_summaries(DateTime.t()) :: [map()]
  def cluster_summaries(now \\ DateTime.utc_now()) do
    alive_by_host = list_hosts(now) |> Map.new(&{&1.uuid, &1.alive?})

    for entry <- Topology.report().clusters do
      %{
        id: entry.id,
        name: entry.name,
        hosts: entry.host_count,
        alive_hosts: Enum.count(entry.hosts, &Map.get(alive_by_host, &1.uuid, false)),
        vms: entry.vm_count
      }
    end
  end

  @spec counts(DateTime.t()) :: map()
  def counts(now \\ DateTime.utc_now()) do
    hosts = list_hosts(now)
    vms = list_vms(now)

    connections = list_connections([], now)

    %{
      clusters: length(list_clusters()),
      connections: length(connections),
      alive_connections: Enum.count(connections, & &1.alive?),
      libvirt_down: Enum.count(connections, &(&1.libvirt_status == :unavailable)),
      hosts: length(hosts),
      alive_hosts: Enum.count(hosts, & &1.alive?),
      vms: length(vms),
      vms_by_state: Enum.frequencies_by(vms, & &1.effective_state)
    }
  end

  # --- View building ---

  defp context(now) do
    %{
      now: now,
      clusters: Map.new(Topology.list_clusters(), &{&1.id, &1}),
      hosts: Map.new(Topology.list_hosts(), &{&1.uuid, &1}),
      connections: Topology.list_connections(),
      last_seen: registry_last_seen(),
      online: registry_online(),
      goodbyes: registry_goodbyes(),
      vm_counts: Enum.frequencies_by(Topology.list_vms(), & &1.agent_id),
      workloads: Svmm.Workloads.all()
    }
  end

  defp host_view(host, ctx) do
    connections =
      ctx.connections
      |> Enum.filter(&(&1.host_uuid == host.uuid))
      |> Enum.map(&connection_view(&1, ctx))
      |> Enum.sort_by(& &1.agent_id)

    last_seen = connections |> Enum.map(& &1.last_seen) |> Enum.reject(&is_nil/1) |> latest()

    Map.merge(host, %{
      cluster_name: cluster_name(host.cluster_id, ctx),
      connections: connections,
      alive?: Enum.any?(connections, & &1.alive?),
      last_seen: last_seen,
      # Every agent of a host reports the whole host, so the first that is there will do.
      usage: Enum.find_value(connections, &(&1.alive? && HostUsage.get(&1.agent_id, ctx.now))),
      goodbye:
        connections
        |> Enum.map(& &1.goodbye)
        |> Enum.reject(&is_nil/1)
        |> Enum.max_by(& &1.at, DateTime, fn -> nil end),
      limited_visibility?:
        connections != [] and Enum.all?(connections, &(&1.connection_type == :session)),
      vm_count: connections |> Enum.map(&Map.get(ctx.vm_counts, &1.agent_id, 0)) |> Enum.sum()
    })
  end

  defp connection_view(conn, ctx) do
    last_seen = Map.get(ctx.last_seen, conn.agent_id)

    conn
    |> Map.put_new(:libvirt_status, :ok)
    |> Map.put_new(:libvirt_error, "")
    |> Map.put(:last_seen, last_seen)
    |> Map.put(:resources, HostResources.get(conn.agent_id))
    |> Map.put(:closed_session?, closed_session?(conn, ctx))
    |> Map.put(:alive?, Liveness.alive?(last_seen, ctx.now) and not session_away?(conn, ctx))
    |> Map.put(:goodbye, announced(Map.get(ctx.goodbyes, conn.agent_id), ctx.now))
  end

  # A session agent that is out because the system agent of its host is connected (the rule is in
  # `Svmm.Grpc.AgentServer`). Its VMs are still known, and nothing can be asked of them.
  defp closed_session?(%{connection_type: :session, host_uuid: host, agent_id: id}, ctx)
       when is_binary(host) do
    not MapSet.member?(ctx.online, id) and
      Enum.any?(ctx.connections, fn conn ->
        conn.host_uuid == host and conn.connection_type != :session and
          MapSet.member?(ctx.online, conn.agent_id) and
          Liveness.alive?(Map.get(ctx.last_seen, conn.agent_id), ctx.now)
      end)
  end

  defp closed_session?(_conn, _ctx), do: false

  # Also after the system agent left, until the session one is back.
  defp session_away?(conn, ctx),
    do: conn.connection_type == :session and not MapSet.member?(ctx.online, conn.agent_id)

  # How long past its expected absence a goodbye still explains an offline agent.
  @goodbye_grace 300

  # The goodbye of an agent while it still explains its absence: an agent that said it would be away
  # for 2 minutes and is not back after that and a grace period is just offline.
  defp announced(nil, _now), do: nil
  defp announced(%{expected_seconds: s} = g, _now) when s in [nil, 0], do: g

  defp announced(g, now),
    do: if(DateTime.diff(now, g.at) <= g.expected_seconds + @goodbye_grace, do: g)

  defp vm_view(vm, ctx) do
    conn = Enum.find(ctx.connections, &(&1.agent_id == vm.agent_id))
    host = conn && Map.get(ctx.hosts, conn.host_uuid)
    alive? = takes_work?(conn, ctx)
    closed? = closed_session?(conn, ctx)

    cluster_id = host && host.cluster_id
    state = VmStates.get(vm.agent_id, vm.uuid)

    Map.merge(vm, %{
      xml: saved_xml(vm),
      live_xml: vm.xml,
      state: state,
      host_uuid: host && host.uuid,
      host_name: host && display_name(host),
      cluster_id: cluster_id,
      cluster_name: cluster_name(cluster_id, ctx),
      connection_type: conn && conn.connection_type,
      connection_user: conn && Map.get(conn, :user),
      closed_session?: closed?,
      alive?: alive?,
      usage: usage(vm, alive?, state, ctx),
      effective_state: effective_state(alive?, closed?, state)
    })
    |> put_origin(ctx)
  end

  # An agent that was refused (a host claim, a changed identity) is not one to send work to.
  defp takes_work?(nil, _ctx), do: false

  defp takes_work?(conn, ctx),
    do: not is_binary(Map.get(conn, :refused_uuid)) and connection_view(conn, ctx).alive?

  defp effective_state(true, _closed?, state), do: state
  defp effective_state(false, true, _state), do: :unknown_session_closed
  defp effective_state(false, false, _state), do: :unknown_host_offline

  # `xml` is the saved definition, as every consumer expects (edit, devices, checks); the agent
  # sends the running one in `xml` and the saved one in `inactive_xml` when they differ.
  defp saved_xml(vm) do
    if Map.get(vm, :inactive_xml) in [nil, ""], do: vm.xml, else: vm.inactive_xml
  end

  defp usage(vm, true, state, ctx) when state in [:running, :blocked],
    do: VmUsage.get(vm.agent_id, vm.uuid, ctx.now)

  defp usage(_vm, _alive?, _state, _ctx), do: nil

  # `origin`: `:managed` or `:external` (see `Svmm.Workloads`); `origin_source` says why.
  defp put_origin(vm, ctx) do
    case Svmm.Workloads.origin(vm.uuid, vm.xml, ctx.workloads) do
      {:managed, source} -> Map.merge(vm, %{origin: :managed, origin_source: source})
      :external -> Map.merge(vm, %{origin: :external, origin_source: nil})
    end
  end

  defp display_name(%{hostname: name}) when name not in [nil, ""], do: name
  defp display_name(%{uuid: uuid}), do: uuid

  defp cluster_name(nil, _ctx), do: "Unassigned"

  defp cluster_name(id, ctx) do
    case Map.get(ctx.clusters, id) do
      nil -> "Unassigned"
      cluster -> cluster.name
    end
  end

  defp latest([]), do: nil
  defp latest(dates), do: Enum.max(dates, DateTime)

  defp registry_goodbyes do
    Registry.list_agents()
    |> Enum.filter(&Map.has_key?(&1, :goodbye))
    |> Map.new(&{&1.agent_id, &1.goodbye})
  catch
    :exit, _ -> %{}
  end

  defp registry_online do
    for %{status: :online, agent_id: id} <- Registry.list_agents(), into: MapSet.new(), do: id
  catch
    :exit, _ -> MapSet.new()
  end

  defp registry_last_seen do
    Map.new(Registry.list_agents(), &{&1.agent_id, &1.last_seen})
  catch
    :exit, _ -> %{}
  end
end
