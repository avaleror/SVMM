defmodule SvmmWeb.TreeData do
  @moduledoc """
  Constructs the hierarchical navigation tree data:
  Clusters -> Hosts -> VMs, plus unassigned hosts.
  """

  alias Svmm.Inventory
  alias SvmmWeb.Scope

  @doc """
  Builds the topology tree for a principal or a `SvmmWeb.Scope` (which also narrows it to the
  cluster picked in the header).
  """
  @spec build_tree(SvmmWeb.Scope.t() | map() | nil, DateTime.t()) :: %{
          clusters: list(),
          unassigned_hosts: list()
        }
  def build_tree(principal, now \\ DateTime.utc_now()) do
    clusters =
      Inventory.list_clusters()
      |> Scope.clusters(principal)
      |> Enum.sort_by(&String.downcase(&1.name))

    hosts =
      Inventory.list_hosts(now)
      |> Scope.hosts(principal)
      |> Enum.sort_by(&String.downcase(&1.hostname || &1.uuid))

    vms =
      Inventory.list_vms(now)
      |> Scope.vms(principal)
      |> Enum.sort_by(&String.downcase(&1.name))

    vms_by_host = Enum.group_by(vms, & &1.host_uuid)

    hosts_with_vms =
      Enum.map(hosts, fn host ->
        Map.put(host, :vms, Map.get(vms_by_host, host.uuid, []))
      end)

    hosts_by_cluster = Enum.group_by(hosts_with_vms, & &1.cluster_id)

    nested_clusters =
      Enum.map(clusters, fn cluster ->
        Map.put(cluster, :hosts, Map.get(hosts_by_cluster, cluster.id, []))
      end)

    unassigned_hosts = Map.get(hosts_by_cluster, nil, [])

    %{
      clusters: nested_clusters,
      unassigned_hosts: unassigned_hosts
    }
  end
end
