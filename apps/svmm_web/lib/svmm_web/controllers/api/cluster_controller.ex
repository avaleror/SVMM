defmodule SvmmWeb.API.ClusterController do
  use SvmmWeb.API.Controller

  alias Svmm.Inventory

  def index(conn, _params) do
    with :ok <- authorize(conn, :read) do
      summaries = Map.new(Inventory.cluster_summaries(), &{&1.id, &1})

      clusters =
        Inventory.list_clusters()
        |> visible(conn, & &1.id)
        |> Enum.map(&Serializer.cluster(&1, summaries[&1.id]))

      json(conn, %{clusters: clusters})
    end
  end

  def show(conn, %{"id" => id}) do
    with :ok <- authorize(conn, :read),
         {:ok, cluster} <- visible_cluster(conn, id) do
      summary = Enum.find(Inventory.cluster_summaries(), &(&1.id == id))
      json(conn, %{cluster: Serializer.cluster(cluster, summary)})
    end
  end

  @doc "The networking and storage findings of a cluster (`Svmm.ClusterCheck`)."
  def checks(conn, %{"id" => id}) do
    with :ok <- authorize(conn, :read),
         {:ok, _cluster} <- visible_cluster(conn, id) do
      json(conn, %{checks: Svmm.ClusterCheck.for_cluster(id)})
    end
  end

  @doc "The networks and storage pools of a cluster, one row per name with what each host has."
  def resources(conn, %{"id" => id}) do
    with :ok <- authorize(conn, :read),
         {:ok, _cluster} <- visible_cluster(conn, id) do
      resources = Svmm.ClusterResources.for_cluster(id)

      hosts =
        for h <- resources.hosts,
            do: %{uuid: h.uuid, name: h.name, alive: h.alive?, reported: h.reported?}

      json(conn, %{resources | hosts: hosts})
    end
  end

  @doc "Adopts every VM of the cluster that was not made by SVMM. Answers how many."
  def adopt(conn, %{"id" => id}) do
    conn = audit(conn, "cluster.adopt", id)

    with :ok <- authorize(conn, :manage),
         {:ok, _cluster} <- visible_cluster(conn, id),
         {:ok, n} <- Inventory.adopt_cluster(id, principal(conn).username) do
      json(conn, %{adopted: n})
    end
  end

  def create(conn, %{"name" => name} = params) do
    conn = audit(conn, "cluster.create", name, Map.take(params, ["require_vhostmd"]))

    with :ok <- authorize(conn, :admin),
         {:ok, opts} <- vhostmd_option(params),
         {:ok, cluster} <- Inventory.create_cluster(name, opts) |> map_error() do
      conn |> put_status(201) |> json(%{cluster: Serializer.cluster(cluster)})
    end
  end

  def create(_conn, _params), do: {:error, {:invalid, %{name: "is required"}}}

  @doc """
  Renames the cluster (`name`) and/or turns its vhostmd requirement on or off
  (`require_vhostmd`). Turning it on needs vhostmd working on every host of the cluster, else 409
  `requirement_not_met` and nothing changes.
  """
  def update(conn, %{"id" => id} = params)
      when is_map_key(params, "name") or is_map_key(params, "require_vhostmd") do
    conn = audit(conn, "cluster.update", id, Map.take(params, ["name", "require_vhostmd"]))

    with :ok <- authorize(conn, :admin),
         {:ok, _cluster} <- visible_cluster(conn, id),
         {:ok, opts} <- vhostmd_option(params),
         {:ok, cluster} <- Inventory.update_cluster(id, changes(params, opts)) |> map_error() do
      json(conn, %{cluster: Serializer.cluster(cluster)})
    end
  end

  def update(_conn, _params),
    do: {:error, {:invalid, %{name: "or require_vhostmd is required"}}}

  defp changes(params, opts),
    do: Keyword.merge(opts, Enum.map(Map.take(params, ["name"]), fn {_, v} -> {:name, v} end))

  # `[]` when the request does not say, else `[require_vhostmd: boolean]`.
  defp vhostmd_option(%{"require_vhostmd" => value}) when is_boolean(value),
    do: {:ok, [require_vhostmd: value]}

  defp vhostmd_option(%{"require_vhostmd" => _}),
    do: {:error, {:invalid, %{require_vhostmd: "must be true or false"}}}

  defp vhostmd_option(_params), do: {:ok, []}

  def delete(conn, %{"id" => id}) do
    conn = audit(conn, "cluster.delete", id)

    with :ok <- authorize(conn, :admin),
         :ok <- Inventory.delete_cluster(id) |> map_error() do
      send_resp(conn, 204, "")
    end
  end

  defp visible_cluster(conn, id) do
    case Inventory.get_cluster(id) do
      nil ->
        {:error, :not_found}

      cluster ->
        if Svmm.Auth.Policy.sees_cluster?(principal(conn), id),
          do: {:ok, cluster},
          else: {:error, :not_found}
    end
  end

  defp map_error({:error, :blank_name}), do: {:error, {:invalid, %{name: "can't be blank"}}}
  defp map_error({:error, :duplicate_name}), do: {:error, :conflict}

  defp map_error({:error, :builtin}),
    do: {:error, {:invalid, "The Default cluster is built in and cannot be deleted."}}

  defp map_error(other), do: other
end
