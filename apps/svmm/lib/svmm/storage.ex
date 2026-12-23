defmodule Svmm.Storage do
  @moduledoc """
  Storage that more than one host sees: NFS exports, iSCSI targets and the like.

  The agent only knows the VMs of its own host, so it cannot tell that a volume on an NFS
  export is also a disk of a VM on another host. The server can, because it holds every VM's
  definition. This module answers that, so a delete or an attach is refused before it can
  corrupt an image that two hosts would write at once.

  Two pools are the same storage when their type and source are (`key/1`), whatever each host
  calls the pool and wherever it mounts it. The path of a volume on a host is the pool's
  target path plus the volume's name.
  """

  alias Svmm.{Inventory, VmDevices}

  # Pool types whose data is the same on every host that defines them the same way. `zfs` and
  # `logical` are local to the host, so they are not here.
  @shared_types ~w(netfs iscsi iscsi-direct rbd gluster sheepdog)

  @typedoc "Another VM that has the volume as a disk."
  @type user :: %{
          agent_id: String.t(),
          vm_uuid: String.t(),
          vm_name: String.t(),
          writable?: boolean()
        }

  @file_types ~w(dir fs netfs)

  @doc "Whether files (ISOs, images) can be put in the pool: active and keeping files in a directory."
  @spec file_pool?(map()) :: boolean()
  def file_pool?(pool), do: Map.get(pool, :active) == true and Map.get(pool, :type) in @file_types

  @doc "Whether the pool's data is shared between hosts."
  @spec shared?(map()) :: boolean()
  def shared?(pool), do: Map.get(pool, :type) in @shared_types

  @doc """
  What identifies the storage behind a pool: its type and its source, with the case of the host
  name and a trailing slash ignored (`NAS:/export/` is `nas:/export`). The case of the path is kept:
  `nas:/Data` and `nas:/data` are two exports.
  """
  @spec key(map()) :: {String.t(), String.t()}
  def key(pool) do
    type = Map.get(pool, :type, "")
    source = pool |> Map.get(:source, "") |> to_string() |> String.trim()
    {type, source |> lower_host(type) |> String.trim_trailing("/")}
  end

  # NFS is host:/export and iSCSI host/target: only the host part is case-insensitive.
  defp lower_host(source, "netfs") do
    case String.split(source, ":", parts: 2) do
      [host, rest] -> String.downcase(host) <> ":" <> rest
      _ -> source
    end
  end

  defp lower_host(source, "iscsi") do
    case String.split(source, "/", parts: 2) do
      [host, rest] -> String.downcase(host) <> "/" <> rest
      _ -> String.downcase(source)
    end
  end

  defp lower_host(source, _type), do: source

  @doc "Where a volume of a pool is on its host."
  @spec volume_path(map(), String.t()) :: String.t()
  def volume_path(%{path: path}, name) when is_binary(path) and path != "",
    do: String.trim_trailing(path, "/") <> "/" <> name

  def volume_path(_pool, _name), do: ""

  @doc """
  The VMs of *other* agents that have this volume as a disk. Empty for a pool that is not
  shared: an agent checks its own host.
  """
  @spec other_users(String.t(), String.t(), String.t()) :: [user()]
  def other_users(agent_id, pool_name, volume),
    do:
      other_users(agent_id, pool_name, volume, Inventory.list_connections(), Inventory.list_vms())

  @doc "As `other_users/3`, from the given connections and VMs (for tests)."
  @spec other_users(String.t(), String.t(), String.t(), [map()], [map()]) :: [user()]
  def other_users(agent_id, pool_name, volume, connections, vms) do
    with %{} = conn <- Enum.find(connections, &(&1.agent_id == agent_id)),
         %{} = pool <- find_pool(conn, pool_name),
         true <- shared?(pool) do
      key = key(pool)

      paths =
        for c <- connections, c.agent_id != agent_id, p <- pools(c), key(p) == key, into: %{} do
          {c.agent_id, volume_path(p, volume)}
        end

      for vm <- vms,
          path = Map.get(paths, vm.agent_id),
          path not in [nil, ""],
          d <- disks(vm),
          d.source == path do
        %{
          agent_id: vm.agent_id,
          vm_uuid: vm.uuid,
          vm_name: vm.name,
          writable?: writable?(d)
        }
      end
    else
      _ -> []
    end
  end

  @doc """
  The sentence that says why `volume` cannot be deleted, or `:ok`: another host's VM uses it.
  """
  @spec check_delete(String.t(), String.t(), String.t()) ::
          :ok | {:error, {:conflict, String.t()}}
  def check_delete(agent_id, pool, volume) do
    case other_users(agent_id, pool, volume) do
      [] -> :ok
      users -> {:error, {:conflict, "The volume is used by #{describe(users)}."}}
    end
  end

  @doc """
  Checks attaching `volume` to a VM of `agent_id`: a writable disk must be the only user of an
  image, and nothing may attach next to a VM that writes to it. Read-only and shareable disks
  (an installation ISO) may be used by many. `flags` has `:readonly` and `:shareable`.
  """
  @spec check_attach(String.t(), String.t(), String.t(), map()) ::
          :ok | {:error, {:conflict, String.t()}}
  def check_attach(agent_id, pool, volume, flags) do
    check_attach(agent_id, other_users(agent_id, pool, volume), flags)
  end

  @doc "As `check_attach/4`, given the other users already."
  @spec check_attach(String.t(), [user()], map()) :: :ok | {:error, {:conflict, String.t()}}
  def check_attach(_agent_id, users, flags) do
    new_writes? = not (flags[:readonly] == true or flags[:shareable] == true)

    case {new_writes?, Enum.filter(users, & &1.writable?)} do
      {true, [_ | _]} ->
        {:error, {:conflict, "The volume is already used by #{describe(users)}."}}

      {true, []} when users != [] ->
        {:error,
         {:conflict,
          "The volume is used by #{describe(users)}: attach it read-only, or shareable."}}

      {false, [_ | _] = writers} ->
        {:error, {:conflict, "#{describe(writers)} writes to the volume."}}

      _ ->
        :ok
    end
  end

  defp describe(users) do
    users
    |> Enum.map(&"#{&1.vm_name} (#{&1.agent_id})")
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  defp find_pool(conn, name), do: conn |> pools() |> Enum.find(&(&1.name == name))

  defp pools(%{resources: %{pools: pools}}) when is_list(pools), do: pools
  defp pools(_conn), do: []

  defp disks(vm) do
    case VmDevices.parse(vm.xml) do
      {:ok, %{disks: disks}} -> Enum.filter(disks, &(&1.type == "file" and &1.source != ""))
      _ -> []
    end
  end

  # A disk writes to its image unless it is read-only or a CD-ROM or floppy.
  defp writable?(d), do: d.device == "disk" and not d.readonly? and not d.shareable?
end
