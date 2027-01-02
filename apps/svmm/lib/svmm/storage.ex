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
  A file under the directory of a shared pool is a volume of it, and a disk may name its pool and
  volume instead of a path.

  The pools of a host are only known once its agent has reported them, which after a restart of
  the server waits for the host to be back. Until then a disk there with the same file name may be
  the same image, and counts as one (`unsure?`). Nothing is deleted or attached by the name of a pool
  on a host like that.
  """

  alias Svmm.Agents.HostResources
  alias Svmm.{Inventory, VmDevices}

  # Pool types whose data is the same on every host that defines them the same way. `zfs` and
  # `logical` are local to the host, so they are not here.
  @shared_types ~w(netfs iscsi iscsi-direct rbd gluster sheepdog)

  @typedoc "Another VM that has the volume as a disk."
  @type user :: %{
          agent_id: String.t(),
          vm_uuid: String.t(),
          vm_name: String.t(),
          writable?: boolean(),
          unsure?: boolean()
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
    pools = pools_by_agent(connections)
    own = pools[agent_id] || []

    with %{} = pool <- find_pool(own, pool_name),
         [{:shared, _, _} | _] = images <- volume_images(agent_id, own, pool, volume) do
      Enum.reject(users_of(images, used_images(vms, pools)), &(&1.agent_id == agent_id))
    else
      _ -> []
    end
  end

  @doc """
  Each of `disks` (of `agent_id`, as `Svmm.VmDevices` reads them) with those of `vms` that have the
  same image: VMs of the same host, and of any host when the image is on shared storage.
  """
  @spec image_users(String.t(), [map()], [map()], [map()]) :: [{map(), [user()]}]
  def image_users(agent_id, disks, connections, vms) do
    pools = pools_by_agent(connections)
    images = Enum.map(disks, &{&1, disk_images(agent_id, pools[agent_id], &1)})
    local? = Enum.all?(images, fn {_, all} -> Enum.all?(all, &match?({:local, _, _}, &1)) end)
    used = vms |> Enum.filter(&(not local? or &1.agent_id == agent_id)) |> used_images(pools)

    for {disk, images} <- images, do: {disk, users_of(images, used)}
  end

  @doc "Refuses deleting the images of `disks` when a VM of another host, one of `vms`, uses one."
  @spec check_delete_disks(String.t(), [map()], [map()]) ::
          :ok | {:error, {:conflict, String.t()}}
  def check_delete_disks(_agent_id, [], _vms), do: :ok

  def check_delete_disks(agent_id, disks, vms) do
    others = Enum.reject(vms, &(&1.agent_id == agent_id))

    refuse_taken(
      for {disk, [_ | _] = users} <-
            image_users(agent_id, disks, Inventory.list_connections(), others),
          do: {disk.source, users}
    )
  end

  @doc "Refuses deleting every volume of a pool when a VM of another host, one of `vms`, uses one."
  @spec check_delete_pool(String.t(), String.t(), [map()]) ::
          :ok | {:error, {:conflict, String.t()}}
  def check_delete_pool(agent_id, pool_name, vms) do
    pools = pools_by_agent(Inventory.list_connections())
    own = pools[agent_id] || []
    pool = find_pool(own, pool_name)
    others = Enum.reject(vms, &(pool == nil or &1.agent_id == agent_id))

    # Only what is directly in the pool is a volume of it, and deleted with it.
    taken =
      for {{_, _, place} = image, user} <- used_images(others, pools),
          name = Path.basename(place),
          Enum.any?(volume_images(agent_id, own, pool, name), &same_image?(&1, image)),
          do: {name, user}

    with :ok <- check_reported(agent_id),
         do: taken |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> refuse_taken()
  end

  # Without the pools of the host nobody knows what the name of one of them means.
  defp check_reported(agent_id) do
    if HostResources.get(agent_id),
      do: :ok,
      else:
        {:error,
         {:conflict, "The storage pools of this host are not known yet. Try again in a minute."}}
  end

  defp refuse_taken(taken) do
    case Enum.map(taken, fn {image, users} -> "#{image} is used by #{describe(users)}" end) do
      [] -> :ok
      parts -> {:error, {:conflict, Enum.join(parts, "; ") <> ": it cannot be deleted."}}
    end
  end

  @doc """
  The sentence that says why `volume` cannot be deleted, or `:ok`: another host's VM uses it.
  """
  @spec check_delete(String.t(), String.t(), String.t()) ::
          :ok | {:error, {:conflict, String.t()}}
  def check_delete(agent_id, pool, volume) do
    with :ok <- check_reported(agent_id),
         [_ | _] = users <- other_users(agent_id, pool, volume) do
      {:error, {:conflict, "The volume is used by #{describe(users)}."}}
    else
      [] -> :ok
      error -> error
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
    with :ok <- check_reported(agent_id),
         do: check_attach(agent_id, other_users(agent_id, pool, volume), flags)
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

  @doc "The names of the users, with their agent unless it is `agent_id`."
  @spec describe([user()], String.t() | nil) :: String.t()
  def describe(users, agent_id \\ nil) do
    users
    |> Enum.map(fn
      %{agent_id: ^agent_id} = user -> user.vm_name
      %{unsure?: true} = user -> "#{user.vm_name} (#{user.agent_id}, its pools are not known yet)"
      user -> "#{user.vm_name} (#{user.agent_id})"
    end)
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  defp find_pool(pools, name), do: Enum.find(pools, &(&1.name == name))

  defp pools_by_agent(connections), do: Map.new(connections, &{&1.agent_id, pools(&1)})

  defp pools(%{resources: %{pools: pools}}) when is_list(pools), do: pools
  defp pools(_conn), do: nil

  # Every image the VMs have as a disk, with the VM.
  defp used_images(vms, pools) do
    for vm <- vms,
        d <- disks(vm),
        image <- disk_images(vm.agent_id, pools[vm.agent_id], d) do
      {image,
       %{
         agent_id: vm.agent_id,
         vm_uuid: vm.uuid,
         vm_name: vm.name,
         writable?: writable?(d),
         unsure?: elem(image, 0) == :unknown
       }}
    end
  end

  defp users_of(images, used) do
    for({other, user} <- used, Enum.any?(images, &same_image?(&1, other)), do: user)
    |> Enum.uniq()
  end

  defp same_image?(image, image), do: true
  defp same_image?({:unknown, agent_id, _}, {:unknown, agent_id, _}), do: false

  defp same_image?({a, _, place}, {b, _, other})
       when (a == :unknown and b != :local) or (b == :unknown and a != :local),
       do: Path.basename(place) == Path.basename(other)

  defp same_image?(_image, _other), do: false

  # A VM that runs may still write to a disk that its saved definition no longer has.
  defp disks(vm) do
    [vm.xml, Map.get(vm, :live_xml)]
    |> Enum.uniq()
    |> Enum.flat_map(fn xml ->
      case VmDevices.parse(xml) do
        {:ok, %{disks: disks}} -> disks
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  # What identifies the image of a disk on all hosts: `{:shared, type, place}` on shared storage,
  # `{:local, agent_id, path}` elsewhere, and `{:unknown, agent_id, path}` while the pools of the
  # host (nil) are not known. The place is the source and the volume in one string, so a host that
  # mounts only a directory of an export is understood too. None for a disk without an image, and
  # several when a pool that is not active hides which one it is.
  defp disk_images(agent_id, nil, %{type: type, source: source})
       when type in ["file", "volume"] and source != "",
       do: [{:unknown, agent_id, source}]

  defp disk_images(_agent_id, nil, _disk), do: []

  defp disk_images(agent_id, pools, %{type: "volume", source: source}) do
    with [name, volume] when volume != "" <- String.split(source, "/", parts: 2),
         %{} = pool <- find_pool(pools, name) do
      volume_images(agent_id, pools, pool, volume)
    else
      _ -> []
    end
  end

  defp disk_images(agent_id, pools, %{source: "/" <> _ = path}),
    do: path_images(agent_id, pools, path)

  defp disk_images(_agent_id, _pools, _disk), do: []

  defp volume_images(agent_id, pools, pool, volume) do
    path = volume_path(pool, volume)

    cond do
      shared?(pool) -> [shared_image(pool, volume)]
      path == "" -> []
      true -> path_images(agent_id, pools, path)
    end
  end

  defp path_images(agent_id, pools, path) do
    path = Path.expand(path)

    case for {pool, dir} <- mounts(pools, path), shared?(pool), do: {pool, dir} do
      [] ->
        [{:local, agent_id, path}]

      shared ->
        for {pool, dir} <- shared, do: shared_image(pool, String.replace_prefix(path, dir, ""))
    end
  end

  defp shared_image(pool, volume) do
    {type, source} = key(pool)
    {:shared, type, source <> "/" <> volume}
  end

  # The pools that may be mounted where the file is, with their directory: the deepest active one,
  # and those under it that are not active now but may be when the VM starts. An `fs` pool is a
  # local disk, and hides the shared one around it. The directory of an iSCSI pool is
  # /dev/disk/by-path, which has the local disks too, so only file pools count.
  defp mounts(pools, path) do
    {active, idle} =
      pools
      |> Enum.filter(&(Map.get(&1, :type) in ["fs", "netfs"]))
      |> Enum.map(&{&1, volume_path(&1, "")})
      |> Enum.filter(fn {_pool, dir} -> dir != "" and String.starts_with?(path, dir) end)
      |> Enum.split_with(fn {pool, _dir} -> Map.get(pool, :active, true) end)

    size = fn {_pool, dir} -> byte_size(dir) end
    mounted = Enum.max_by(active, size, fn -> nil end)
    deeper = Enum.filter(idle, &(mounted == nil or size.(&1) > size.(mounted)))
    List.wrap(mounted) ++ deeper
  end

  # A disk writes to its image unless it is read-only or a CD-ROM or floppy.
  defp writable?(d), do: d.device == "disk" and not d.readonly? and not d.shareable?
end
