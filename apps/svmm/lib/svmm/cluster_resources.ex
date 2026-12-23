defmodule Svmm.ClusterResources do
  @moduledoc """
  The networks and storage pools of a cluster side by side: one row per name, one column per
  host, so what is missing or different on a host shows at a glance.

  `Svmm.ClusterCheck` says what is wrong; this says what is there. Both read what each host's
  *system* connection reported (a session connection sees one user's networks and pools).

      %{hosts: [%{uuid, name, alive?, reported?}],
        networks: [%{name, hosts: %{host_uuid => network | nil}}],
        pools: [%{name, shared, hosts: %{host_uuid => pool | nil}}]}

  A host that has not reported is in `hosts` with `reported?: false` and has no entry. `nil` for
  a reported host means that it has no network or pool of that name.
  """

  alias Svmm.ClusterCheck
  alias Svmm.Inventory

  @doc "The resources of a cluster, from the current inventory."
  @spec for_cluster(String.t(), DateTime.t()) :: map()
  def for_cluster(cluster_id, now \\ DateTime.utc_now()) do
    Inventory.list_hosts(now)
    |> Enum.filter(&(&1.cluster_id == cluster_id))
    |> build()
  end

  @doc "The resources of these host views (see `Svmm.Inventory`)."
  @spec build([map()]) :: map()
  def build(hosts) do
    views =
      hosts |> Enum.map(&ClusterCheck.host_view/1) |> Enum.sort_by(&String.downcase(&1.name))

    reported = Enum.filter(views, & &1.reported?)

    %{
      hosts: Enum.map(views, &Map.take(&1, [:uuid, :name, :alive?, :reported?])),
      networks: rows(reported, :networks),
      pools: rows(reported, :pools)
    }
  end

  @typedoc """
  Somewhere a file can be downloaded to: `id` names it (for a form), `agent_id` is the connection
  that does the work, `hosts` the names of the hosts that see the pool.
  """
  @type target :: %{
          id: String.t(),
          pool: String.t(),
          type: String.t(),
          shared?: boolean(),
          agent_id: String.t(),
          host: String.t(),
          hosts: [String.t()],
          path: String.t(),
          free_bytes: non_neg_integer()
        }

  @doc """
  The pools of a cluster a file (an ISO, an image) can be downloaded into: one entry per host
  and pool, and the entry names the host that will do the download (its name and agent id).
  Which host runs it is the administrator's choice and never the server's: the download URL
  (which may carry a token) and the checksum go to that agent, and a host that reports a pool
  with the same type and source as another's is only *said* to share it. For a shared pool
  (NFS, the same type and source on several hosts) every host that has it is an entry, and
  the file shows on all of them. The Default cluster is not trusted to share: its hosts have
  nothing to do with each other, so every pool there is local to its host. Only system
  connections that are up, with libvirt working, count.
  """
  @spec download_targets(String.t(), DateTime.t()) :: [target()]
  def download_targets(cluster_id, now \\ DateTime.utc_now()) do
    candidates =
      for host <- Inventory.list_hosts(now),
          host.cluster_id == cluster_id,
          conn <- host.connections,
          conn.connection_type == :system and conn.alive? and conn.libvirt_status == :ok,
          conn.resources != nil,
          pool <- conn.resources.pools,
          Svmm.Storage.file_pool?(pool) do
        {String.downcase(host.hostname || host.uuid), host.hostname || host.uuid, conn.agent_id,
         pool}
      end
      |> Enum.sort_by(fn {sort, _name, agent, pool} -> {sort, agent, pool.name} end)

    default? = cluster_id == Svmm.Topology.default_cluster_id()

    {shared, local} =
      Enum.split_with(candidates, fn {_s, _n, _a, pool} ->
        not default? and Svmm.Storage.shared?(pool)
      end)

    shared_targets =
      shared
      |> Enum.group_by(fn {_s, _n, _a, pool} -> Svmm.Storage.key(pool) end)
      |> Enum.flat_map(fn {{type, source}, group} ->
        for {_s, name, agent, pool} <- group,
            do: target("shared:#{type}:#{source}:#{agent}", pool, agent, name, true, group)
      end)
      |> Enum.sort_by(&{&1.pool, &1.host, &1.id})

    local_targets =
      for {_s, name, agent, pool} = entry <- local,
          do: target("local:#{agent}:#{pool.name}", pool, agent, name, false, [entry])

    shared_targets ++ local_targets
  end

  defp target(id, pool, agent, host, shared?, group) do
    %{
      id: id,
      pool: pool.name,
      type: pool.type,
      shared?: shared?,
      agent_id: agent,
      host: host,
      hosts: group |> Enum.map(fn {_s, name, _a, _p} -> name end) |> Enum.uniq(),
      path: Map.get(pool, :path) || "",
      free_bytes: max((pool.capacity_bytes || 0) - (pool.allocation_bytes || 0), 0)
    }
  end

  # One row per name, with what each reported host has under it.
  defp rows(views, key) do
    views
    |> Enum.flat_map(&Map.fetch!(&1, key))
    |> Enum.map(& &1.name)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn name ->
      by_host =
        Map.new(views, fn v ->
          {v.uuid, v |> Map.fetch!(key) |> Enum.find(&(&1.name == name))}
        end)

      %{name: name, shared: shared?(by_host), hosts: by_host}
    end)
  end

  defp shared?(by_host),
    do: Enum.any?(by_host, fn {_uuid, i} -> i && Svmm.Storage.shared?(i) end)
end
