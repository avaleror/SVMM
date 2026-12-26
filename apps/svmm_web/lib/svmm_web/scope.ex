defmodule SvmmWeb.Scope do
  @moduledoc """
  What a logged-in user sees: the inventory narrowed to the clusters their principal may see
  (`Svmm.Auth.Policy.sees_cluster?/2`). Admins see everything; a viewer or power user only the
  clusters an admin gave them. A host, VM or agent connection that belongs to no cluster is
  seen by admins only.

  The LiveViews read the inventory through here, so a page never has to remember to filter.

  Every function takes a principal or a `%SvmmWeb.Scope{}` (the `:current_scope` assign of a
  signed-in page). A scope is the principal plus the cluster the user picked in the header: the
  lists then show that cluster only. The pick narrows what is shown, it never widens it: a cluster
  the principal may not see is dropped when the scope is built.
  """
  alias Svmm.Auth.Policy
  alias Svmm.Inventory

  @type principal :: Policy.principal()
  @type t :: %__MODULE__{
          user: Svmm.Auth.user() | nil,
          principal: principal() | nil,
          cluster_id: String.t() | nil
        }

  defstruct [:user, :principal, :cluster_id]

  @doc """
  The scope of `user`. `cluster_id` is the cluster they picked (`nil`: all of theirs); one that
  does not exist any more, or that the user may not see, counts as no pick.
  """
  @spec new(Svmm.Auth.user(), String.t() | nil) :: t()
  def new(user, cluster_id \\ nil) do
    principal = Policy.principal(user)

    cluster_id =
      with id when is_binary(id) <- cluster_id,
           true <- Policy.sees_cluster?(principal, id),
           %{} <- Inventory.get_cluster(id) do
        id
      else
        _ -> nil
      end

    %__MODULE__{user: user, principal: principal, cluster_id: cluster_id}
  end

  @doc """
  The principal for code that filters by `principal.clusters` itself (`Svmm.StorageVisibility`,
  `Svmm.NetworkVisibility`): with a cluster picked, that cluster is all it sees.
  """
  @spec view_principal(t()) :: principal()
  def view_principal(%__MODULE__{cluster_id: nil, principal: principal}), do: principal

  def view_principal(%__MODULE__{cluster_id: id, principal: principal}),
    do: %{principal | clusters: [id]}

  @doc "The cluster the scope is narrowed to (`%{id, name}`), or `nil` for all."
  @spec selected_cluster(t() | principal()) :: map() | nil
  def selected_cluster(%__MODULE__{cluster_id: nil}), do: nil
  def selected_cluster(%__MODULE__{cluster_id: id}), do: Inventory.get_cluster(id)
  def selected_cluster(_principal), do: nil

  # A scope is its principal, and the picked cluster when there is one.
  defp principal_of(%__MODULE__{principal: principal}), do: principal
  defp principal_of(principal), do: principal

  defp in_scope?(%__MODULE__{cluster_id: nil, principal: p}, id), do: Policy.sees_cluster?(p, id)

  defp in_scope?(%__MODULE__{cluster_id: picked, principal: p}, id),
    do: id == picked and Policy.sees_cluster?(p, id)

  defp in_scope?(principal, id), do: Policy.sees_cluster?(principal, id)

  @doc "The clusters (or cluster summaries) the principal sees."
  @spec clusters([map()], t() | principal()) :: [map()]
  def clusters(list, scope), do: Enum.filter(list, &in_scope?(scope, &1.id))

  @doc "The hosts of the principal's clusters."
  @spec hosts([map()], t() | principal()) :: [map()]
  def hosts(list, scope), do: Enum.filter(list, &in_scope?(scope, &1.cluster_id))

  @doc "The VMs of the principal's clusters."
  @spec vms([map()], t() | principal()) :: [map()]
  def vms(list, scope), do: Enum.filter(list, &in_scope?(scope, &1.cluster_id))

  @doc "A host or VM the principal may see, else `nil` (also for one that does not exist)."
  @spec one(map() | nil, t() | principal()) :: map() | nil
  def one(nil, _principal), do: nil

  def one(%{cluster_id: cluster_id} = item, scope),
    do: if(Policy.sees_cluster?(principal_of(scope), cluster_id), do: item)

  @doc """
  The agent connections of the hosts the principal sees (pass the already scoped `scoped_hosts` to
  save listing them again). A connection without a host (libvirt
  never worked) belongs to no cluster, so only admins see it.
  """
  @spec connections([map()], t() | principal(), [map()] | nil) :: [map()]
  def connections(list, principal, scoped_hosts \\ nil)
  def connections(list, %{clusters: :all}, _scoped_hosts), do: list

  def connections(list, %__MODULE__{cluster_id: nil, principal: principal}, hosts),
    do: connections(list, principal, hosts)

  def connections(list, scope, scoped_hosts) do
    visible = (scoped_hosts || hosts_of(scope)) |> MapSet.new(& &1.uuid)
    Enum.filter(list, &(&1.host_uuid != nil and MapSet.member?(visible, &1.host_uuid)))
  end

  defp hosts_of(scope), do: Inventory.list_hosts() |> hosts(scope)

  @doc """
  What the overview shows, read once: the hosts, VMs and connections the principal sees and
  the numbers counted over them.
  """
  @spec snapshot(t() | principal(), DateTime.t()) :: %{
          hosts: [map()],
          connections: [map()],
          counts: map()
        }
  def snapshot(scope, now \\ DateTime.utc_now()) do
    hosts = Inventory.list_hosts(now) |> hosts(scope)
    vms = Inventory.list_vms(now) |> vms(scope)
    connections = Inventory.list_connections([], now) |> connections(scope, hosts)

    counts = %{
      clusters: length(clusters(Inventory.list_clusters(), scope)),
      connections: length(connections),
      alive_connections: Enum.count(connections, & &1.alive?),
      libvirt_down: Enum.count(connections, &(&1.libvirt_status == :unavailable)),
      hosts: length(hosts),
      alive_hosts: Enum.count(hosts, & &1.alive?),
      vms: length(vms),
      vms_by_state: Enum.frequencies_by(vms, & &1.effective_state)
    }

    %{hosts: hosts, connections: connections, counts: counts}
  end
end
