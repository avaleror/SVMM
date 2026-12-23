defmodule Svmm.Agents.Command do
  @moduledoc """
  Outbound command sent to an agent.

  Supported actions and their params (atom keys):

    * `:ping` - `echo` (string, optional); the agent echoes it back
    * `:start_vm` - `vm_uuid` (required)
    * `:stop_vm` - `vm_uuid` (required), `force` (boolean, default `false`)
    * `:delete_vm` - `vm_uuid` (required), `remove_storage` (boolean, default `false`) and `remove_paths` (a list of image paths, which
      wins over `remove_storage`) and `remove_snapshot_files` (boolean, default `false`: also delete the files its
      snapshots left); destroys the VM and removes its definition and its snapshots, and the disk images only it uses
      when asked. The result data
      has `removed` and `kept` (comma separated paths).
    * `:clone_vm` - `vm_uuid` (the source, required), `name` (the clone's, required), `uuid` (the clone's, optional; the
      server chooses it so it knows the identity before the answer) and `pool` (where the new disks go, default the
      source's own pools). A full copy of a shut-off VM on its own host; the clone stays shut off. The result data has
      `vm_uuid`, `name`, `volumes` (comma separated) and `notes` (one per line).
    * `:list_volumes` - `pool` (required); the agent reports the pool's volumes (`Svmm.Agents.PoolVolumes`)
    * `:delete_volume` - `pool` and `name` (required); the agent refuses a volume a VM uses
    * `:change_media` - `vm_uuid` and `target` (the CD-ROM drive, required), `path` (an absolute image
      path, or `""` to eject)
    * `:reboot_vm` - `vm_uuid` (required); graceful reboot of a running VM
    * `:pause_vm` - `vm_uuid` (required); suspends a running VM in memory
    * `:resume_vm` - `vm_uuid` (required); resumes a paused VM
    * `:open_console` - `vm_uuid` and `session_key` (both required) and `kind` (`:vnc`, the
      default, or `:serial`); the agent opens a console tunnel to the server. Create the session with `Svmm.Console` first; the
      scheduler does (`SvmmScheduler.open_console/2`).
    * `:define_vm` - `xml` (required, at most 1 MiB), `start` (boolean, default `false`) and `new` (boolean, default `false`: the VM is created by SVMM, not an edit of one that exists, so it becomes managed; it is not sent to the agent); the agent
      defines a VM from raw libvirt XML, untouched. The result data has `vm_uuid` and `name`.
    * `:create_vm` - `spec` (a normalized `Svmm.Agents.VmSpec`), `start` (boolean, default `false`);
      the agent builds the XML and the disk itself. Same result data.
    * `:create_network` - `name`, `mode` (`:nat`, `:isolated` or `:bridge`), `bridge`, `address` (CIDR),
      `dhcp`, `autostart`, `start` (booleans, default `false`); defines a libvirt virtual network.
      System connections only.
    * `:network_action` - `name` and `op` (`:start`, `:stop`, `:delete`, `:autostart_on` or
      `:autostart_off`); acts on a virtual network. Deleting an active one is refused by the agent.
    * `:create_pool` - `name`, `type` (`:dir` or `:netfs`), `target_path` (absolute), `source_host` and
      `source_dir` and `nfs_version` (`3` or `4`; NFS only, default 0 = the mount negotiates),
      `owner`, `group` (numeric ids) and `mode` (octal, e.g. "0755") of the target directory (all optional),
      `autostart`, `start` (booleans, default `false`); defines a storage pool.
    * `:pool_action` - `name` and `op` (`:start`, `:stop`, `:delete`, `:autostart_on`, `:autostart_off` or
      `:refresh`), `delete_volumes` (boolean, default `false`, with `:delete`). The agent refuses to
      delete a pool a VM has a disk in.
    * `:change_interface` - `vm_uuid`, `op` (`:add`, `:edit`, `:remove` or `:set_link`) and the NIC:
      `mac` (empty on `:add` for a generated one), `new_mac` (`:edit`, shut-off VMs only), `type`
      (`"network"`, `"bridge"` or `"user"`), `source`, `model` (default virtio), `link_up` (`:set_link`).
      Applied to the running VM and the saved definition; `:edit` changes the definition only.
    * `:change_disk` - `vm_uuid`, `op` (`:add`, `:edit` or `:remove`), `target` (device name, `""` on `:add` for the next free one),
      `path` (an absolute image) or `pool` + `volume` (a volume of the pool; a new one of `size_bytes` when that is given) on `:add`, `format`, `bus`, `cache`,
      `discard`, `io` (allow-listed, `""` is the default), `readonly` and `shareable` (`nil` leaves it), `delete_image` (`:remove`).
    * `:change_filesystem` - `vm_uuid`, `op` (`:add` or `:remove`), `source_dir` (absolute), `target` (the mount tag), `readonly`;
      the saved definition of a shut-off VM only (virtiofs).
    * `:change_volume` - `op` (`:create`, `:resize`, `:clone` or `:download`), `pool`, `name`, `format`, `capacity_bytes` (`:create`, `:resize`),
      `backing` (`:create`; a volume of the same pool, by name or path), `new_name` and `new_pool` (`:clone`, optional `format` converts).
      `:download` fetches `url` (https only) into the volume `name` of a file pool: `format` (`qcow2`, `raw` or `iso`), `sha256` (64 hex digits) and optional `max_bytes` are required/accepted.
    * `:change_vm_settings` - `vm_uuid` (required) and any of `name`, `memory_bytes`, `vcpus`, `firmware`
      (`:bios` or `:uefi`), `secure_boot` (boolean) and `boot_order` (a list of `"hd"`, `"cdrom"`, `"network"`,
      `"fd"`), `device_boot_order` (the boot order of single devices, first to last: strings
      `"disk:vda"`, `"cdrom:sda"`, `"floppy:fda"` or `"interface:<mac>"`; replaces any other order and cannot be
      sent together with `boot_order`) and `tuning` (a full `Svmm.Agents.VmTuning` map, which replaces all of the VM's tuning;
      `VmTuning.empty/0` removes it); only the keys present change. The saved definition changes and a running VM keeps what it
      runs until its next start; `name` and `firmware` need a shut-off VM. The result data has `vm_uuid`, `name`,
      `changed` (comma separated) and `notes` (one per line).
    * `:set_autostart` - `vm_uuid`, `autostart` (boolean, required); the VM must be persistent.
    * `:undefine_vm` - `vm_uuid`, `require_shutoff` (default `true`), `remove_nvram`, `remove_snapshot_metadata`, `remove_managed_save`
      (booleans, default `false`): removes only the saved definition, the disks stay.
    * `:create_snapshot` - `vm_uuid`, `name` (optional), `description`, `kind` (`:internal` default, or `:external`), `memory`, `quiesce`.
    * `:revert_snapshot` - `vm_uuid`, `name` (required), `start`, `force`.
    * `:delete_snapshot` - `vm_uuid`, `name` (required), `with_children`, `children_only`, `metadata_only`.
    * `:full_refresh` - none; the agent resends registration, VMs and sync

  Build commands with `build/3`, which validates them. The `id` identifies the
  command end to end: it is what the agent echoes back in its result.
  """

  alias Svmm.Agents.VmSpec

  @enforce_keys [:action]
  defstruct [:action, params: %{}, id: nil]

  @type action ::
          :ping
          | :start_vm
          | :stop_vm
          | :delete_vm
          | :clone_vm
          | :list_volumes
          | :delete_volume
          | :change_media
          | :reboot_vm
          | :pause_vm
          | :resume_vm
          | :open_console
          | :define_vm
          | :create_vm
          | :create_network
          | :network_action
          | :create_pool
          | :pool_action
          | :change_interface
          | :change_disk
          | :change_filesystem
          | :change_volume
          | :set_autostart
          | :change_vm_settings
          | :undefine_vm
          | :create_snapshot
          | :revert_snapshot
          | :delete_snapshot
          | :full_refresh
  @type t :: %__MODULE__{
          action: action() | atom() | String.t(),
          params: map(),
          id: String.t() | nil
        }

  @actions [
    :ping,
    :start_vm,
    :stop_vm,
    :delete_vm,
    :clone_vm,
    :list_volumes,
    :delete_volume,
    :change_media,
    :reboot_vm,
    :pause_vm,
    :resume_vm,
    :open_console,
    :define_vm,
    :create_vm,
    :create_network,
    :network_action,
    :create_pool,
    :pool_action,
    :change_interface,
    :change_disk,
    :change_filesystem,
    :change_volume,
    :set_autostart,
    :change_vm_settings,
    :undefine_vm,
    :create_snapshot,
    :revert_snapshot,
    :delete_snapshot,
    :full_refresh
  ]
  @max_xml 1_048_576
  @network_modes [:nat, :isolated, :bridge]
  @network_ops [:start, :stop, :delete, :autostart_on, :autostart_off]
  @network_name ~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/
  @uuid ~r/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/
  @pool_types [:dir, :netfs]
  @pool_ops [:start, :stop, :delete, :autostart_on, :autostart_off, :refresh]
  @interface_ops [:add, :edit, :remove, :set_link]
  @interface_types ["", "network", "bridge", "user"]
  @disk_ops [:add, :edit, :remove]
  @disk_buses ["", "virtio", "scsi", "sata", "ide", "usb"]
  @disk_caches ["", "default", "none", "writeback", "writethrough", "directsync", "unsafe"]
  @disk_discards ["", "default", "unmap", "ignore"]
  @disk_ios ["", "default", "native", "threads", "io_uring"]
  @volume_ops [:create, :resize, :clone, :download]
  @max_bytes 1_099_511_627_776 * 64
  @word ~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/
  @format ~r/^[a-z0-9]{1,16}$/
  @mac ~r/^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$/
  @vm_actions [:start_vm, :reboot_vm, :pause_vm, :resume_vm]
  @snapshot_name ~r/^[A-Za-z0-9][A-Za-z0-9._ -]{0,63}$/
  @max_description 512

  @doc "The actions the protocol supports."
  @spec actions() :: [action()]
  def actions, do: @actions

  @doc "Validates `action` and `params` and returns the command with its params normalized."
  @spec build(String.t(), action() | term(), map()) ::
          {:ok, t()} | {:error, :unknown_action | :invalid_params}
  def build(id, action, params) when is_binary(id) and action in @actions and is_map(params) do
    with {:ok, params} <- normalize(action, params) do
      {:ok, %__MODULE__{id: id, action: action, params: params}}
    end
  end

  def build(_id, action, _params) when action in @actions, do: {:error, :invalid_params}
  def build(_id, _action, _params), do: {:error, :unknown_action}

  # Owner and group are numeric ids, the mode is octal; all optional.
  defp pool_permissions(params) do
    owner = Map.get(params, :owner, "")
    group = Map.get(params, :group, "")
    mode = Map.get(params, :mode, "")

    with true <- is_binary(owner) and (owner == "" or Regex.match?(~r/^\d{1,10}$/, owner)),
         true <- is_binary(group) and (group == "" or Regex.match?(~r/^\d{1,10}$/, group)),
         true <- is_binary(mode) and (mode == "" or Regex.match?(~r/^0?[0-7]{3,4}$/, mode)) do
      {:ok, %{owner: owner, group: group, mode: mode}}
    else
      _ -> :error
    end
  end

  # A download names a https URL (no password in it), the SHA-256 the file must have and what the
  # file is. The agent checks all of it again; refusing here saves a round trip.
  defp download_params(:download, format, params) do
    url = Map.get(params, :url, "")
    sha = Map.get(params, :sha256, "")
    max = Map.get(params, :max_bytes, 0)

    with true <- format in ~w(qcow2 raw iso),
         true <- is_binary(url) and byte_size(url) <= 2048,
         %URI{scheme: "https", host: host, userinfo: nil} when host not in [nil, ""] <-
           URI.parse(url),
         true <- is_binary(sha) and Regex.match?(~r/^[0-9a-fA-F]{64}$/, sha),
         true <- is_integer(max) and max >= 0 and max <= @max_bytes do
      {:ok, %{url: url, sha256: String.downcase(sha), max_bytes: max}}
    else
      _ -> :error
    end
  end

  defp download_params(_op, _format, _params), do: {:ok, %{url: "", sha256: "", max_bytes: 0}}

  defp normalize(:ping, params) do
    case Map.get(params, :echo, "") do
      echo when is_binary(echo) -> {:ok, %{echo: echo}}
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(action, params) when action in @vm_actions do
    with {:ok, uuid} <- vm_uuid(params), do: {:ok, %{vm_uuid: uuid}}
  end

  defp normalize(:stop_vm, params) do
    with {:ok, uuid} <- vm_uuid(params),
         force when is_boolean(force) <- Map.get(params, :force, false) do
      {:ok, %{vm_uuid: uuid, force: force}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:delete_vm, params) do
    with {:ok, uuid} <- vm_uuid(params),
         remove when is_boolean(remove) <- Map.get(params, :remove_storage, false),
         true <- paths?(Map.get(params, :remove_paths, [])),
         snaps when is_boolean(snaps) <- Map.get(params, :remove_snapshot_files, false) do
      {:ok,
       %{
         vm_uuid: uuid,
         remove_storage: remove,
         remove_paths: Map.get(params, :remove_paths, []),
         remove_snapshot_files: snaps
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:clone_vm, params) do
    with {:ok, uuid} <- vm_uuid(params),
         name when is_binary(name) <- Map.get(params, :name),
         true <- Regex.match?(@network_name, name),
         new_uuid when is_binary(new_uuid) <- Map.get(params, :uuid, ""),
         true <- new_uuid == "" or Regex.match?(@uuid, new_uuid),
         pool when is_binary(pool) <- Map.get(params, :pool, ""),
         true <- byte_size(pool) <= 255 do
      {:ok, %{vm_uuid: uuid, name: name, uuid: String.downcase(new_uuid), pool: pool}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:open_console, params) do
    with {:ok, uuid} <- vm_uuid(params),
         key when is_binary(key) and key != "" <- Map.get(params, :session_key),
         kind when kind in [:vnc, :serial] <- Map.get(params, :kind, :vnc) do
      {:ok, %{vm_uuid: uuid, session_key: key, kind: kind}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:define_vm, params) do
    with xml when is_binary(xml) <- Map.get(params, :xml),
         true <- String.trim(xml) != "" and byte_size(xml) <= @max_xml,
         start when is_boolean(start) <- Map.get(params, :start, false),
         new when is_boolean(new) <- Map.get(params, :new, false) do
      {:ok, %{xml: xml, start: start, new: new}}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:create_vm, params) do
    with spec when is_map(spec) <- Map.get(params, :spec),
         true <- VmSpec.valid?(spec),
         start when is_boolean(start) <- Map.get(params, :start, false) do
      {:ok, %{spec: spec, start: start}}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:list_volumes, params) do
    with {:ok, pool} <- text_param(params, :pool), do: {:ok, %{pool: pool}}
  end

  defp normalize(:delete_volume, params) do
    with {:ok, pool} <- text_param(params, :pool),
         {:ok, name} <- text_param(params, :name) do
      {:ok, %{pool: pool, name: name}}
    end
  end

  defp normalize(:change_media, params) do
    with {:ok, uuid} <- vm_uuid(params),
         {:ok, target} <- text_param(params, :target),
         path when is_binary(path) <- Map.get(params, :path, ""),
         true <- path == "" or path?(path) do
      {:ok, %{vm_uuid: uuid, target: target, path: path}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:create_network, params) do
    with {:ok, name} <- network_name(params),
         mode when mode in @network_modes <- Map.get(params, :mode),
         bridge when is_binary(bridge) <- Map.get(params, :bridge, ""),
         address when is_binary(address) <- Map.get(params, :address, ""),
         {:ok, flags} <- booleans(params, [:dhcp, :autostart, :start]) do
      {:ok, Map.merge(%{name: name, mode: mode, bridge: bridge, address: address}, flags)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:network_action, params) do
    with {:ok, name} <- network_name(params),
         op when op in @network_ops <- Map.get(params, :op) do
      {:ok, %{name: name, op: op}}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:create_pool, params) do
    with {:ok, name} <- network_name(params),
         type when type in @pool_types <- Map.get(params, :type),
         target when is_binary(target) <- Map.get(params, :target_path, ""),
         true <- target == "" or path?(target),
         host when is_binary(host) and byte_size(host) <= 253 <- Map.get(params, :source_host, ""),
         dir when is_binary(dir) <- Map.get(params, :source_dir, ""),
         true <- dir == "" or path?(dir),
         true <- type == :netfs or (host == "" and dir == ""),
         true <- type == :dir or (host != "" and dir != ""),
         nfs when nfs in [0, 3, 4] <- Map.get(params, :nfs_version, 0),
         true <- type == :netfs or nfs == 0,
         {:ok, perms} <- pool_permissions(params),
         {:ok, flags} <- booleans(params, [:autostart, :start]) do
      {:ok,
       %{name: name, type: type, target_path: target, source_host: host, source_dir: dir}
       |> Map.put(:nfs_version, nfs)
       |> Map.merge(perms)
       |> Map.merge(flags)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:pool_action, params) do
    with {:ok, name} <- network_name(params),
         op when op in @pool_ops <- Map.get(params, :op),
         {:ok, flags} <- booleans(params, [:delete_volumes]) do
      {:ok, Map.merge(%{name: name, op: op}, flags)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:change_interface, params) do
    with {:ok, uuid} <- vm_uuid(params),
         op when op in @interface_ops <- Map.get(params, :op),
         {:ok, mac} <- mac_param(params, :mac),
         {:ok, new_mac} <- mac_param(params, :new_mac),
         true <- op == :add or mac != "",
         type when type in @interface_types <- Map.get(params, :type, ""),
         source when is_binary(source) and byte_size(source) <= 64 <- Map.get(params, :source, ""),
         model when is_binary(model) and byte_size(model) <= 64 <- Map.get(params, :model, ""),
         {:ok, flags} <- booleans(params, [:link_up]) do
      {:ok,
       Map.merge(
         %{
           vm_uuid: uuid,
           op: op,
           mac: mac,
           new_mac: new_mac,
           type: type,
           source: source,
           model: model
         },
         flags
       )}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:change_disk, params) do
    with {:ok, uuid} <- vm_uuid(params),
         op when op in @disk_ops <- Map.get(params, :op),
         {:ok, target} <- optional_text(params, :target, &Regex.match?(~r/^[a-z]{2,5}$/, &1)),
         true <- target != "" or op == :add,
         {:ok, pool} <- optional_text(params, :pool, &plain_text?/1),
         {:ok, volume} <- optional_text(params, :volume, &plain_text?/1),
         {:ok, path} <- optional_text(params, :path, &path?/1),
         size when is_integer(size) and size >= 0 and size <= @max_bytes <-
           Map.get(params, :size_bytes, 0),
         {:ok, format} <- optional_text(params, :format, &Regex.match?(@format, &1)),
         bus when bus in @disk_buses <- Map.get(params, :bus, ""),
         cache when cache in @disk_caches <- Map.get(params, :cache, ""),
         discard when discard in @disk_discards <- Map.get(params, :discard, ""),
         io when io in @disk_ios <- Map.get(params, :io, ""),
         {:ok, readonly} <- optional_boolean(params, :readonly),
         {:ok, shareable} <- optional_boolean(params, :shareable),
         {:ok, flags} <- booleans(params, [:delete_image]),
         true <- op != :add or disk_source?(pool, volume, path, size) do
      {:ok,
       Map.merge(
         %{
           vm_uuid: uuid,
           op: op,
           target: target,
           pool: pool,
           volume: volume,
           path: path,
           size_bytes: size,
           format: format,
           bus: bus,
           cache: cache,
           discard: discard,
           io: io,
           readonly: readonly,
           shareable: shareable
         },
         flags
       )}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:change_filesystem, params) do
    with {:ok, uuid} <- vm_uuid(params),
         op when op in [:add, :remove] <- Map.get(params, :op),
         dir when is_binary(dir) <- Map.get(params, :source_dir, ""),
         true <- op == :remove or path?(dir),
         target when is_binary(target) <- Map.get(params, :target, ""),
         true <- Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,35}$/, target),
         {:ok, flags} <- booleans(params, [:readonly]) do
      {:ok, Map.merge(%{vm_uuid: uuid, op: op, source_dir: dir, target: target}, flags)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:change_volume, params) do
    with op when op in @volume_ops <- Map.get(params, :op),
         {:ok, pool} <- text_param(params, :pool),
         {:ok, name} <- text_param(params, :name),
         {:ok, format} <- optional_text(params, :format, &Regex.match?(@format, &1)),
         cap when is_integer(cap) and cap >= 0 and cap <= @max_bytes <-
           Map.get(params, :capacity_bytes, 0),
         true <- op in [:clone, :download] or cap > 0,
         {:ok, backing} <-
           optional_text(params, :backing, &(op == :create and (path?(&1) or word?(&1)))),
         {:ok, new_name} <- optional_text(params, :new_name, &word?/1),
         true <- op != :clone or new_name != "",
         {:ok, new_pool} <- optional_text(params, :new_pool, &word?/1),
         {:ok, download} <- download_params(op, format, params) do
      {:ok,
       %{
         op: op,
         pool: pool,
         name: name,
         format: format,
         capacity_bytes: cap,
         backing: backing,
         new_name: new_name,
         new_pool: new_pool
       }
       |> Map.merge(download)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  @boot_devices ~w(hd cdrom network fd)
  @settings_keys [
    :name,
    :memory_bytes,
    :vcpus,
    :firmware,
    :secure_boot,
    :boot_order,
    :device_boot_order,
    :tuning
  ]
  @device_boot ~r/\A(disk|cdrom|floppy|interface):[A-Za-z0-9:._-]{1,64}\z/

  defp normalize(:change_vm_settings, params) do
    with {:ok, uuid} <- vm_uuid(params),
         given = Map.take(params, @settings_keys),
         true <- map_size(given) > 0,
         false <- is_map_key(given, :boot_order) and is_map_key(given, :device_boot_order),
         true <- Enum.all?(given, fn {key, value} -> setting?(key, value) end) do
      {:ok, Map.put(given, :vm_uuid, uuid)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:set_autostart, params) do
    with {:ok, uuid} <- vm_uuid(params),
         autostart when is_boolean(autostart) <- Map.get(params, :autostart) do
      {:ok, %{vm_uuid: uuid, autostart: autostart}}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:undefine_vm, params) do
    with {:ok, uuid} <- vm_uuid(params),
         require when is_boolean(require) <- Map.get(params, :require_shutoff, true),
         {:ok, flags} <-
           booleans(params, [:remove_nvram, :remove_snapshot_metadata, :remove_managed_save]) do
      {:ok, Map.merge(%{vm_uuid: uuid, require_shutoff: require}, flags)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:create_snapshot, params) do
    with {:ok, uuid} <- vm_uuid(params),
         name when is_binary(name) <- Map.get(params, :name, ""),
         true <- name == "" or Regex.match?(@snapshot_name, name),
         desc when is_binary(desc) <- Map.get(params, :description, ""),
         true <- byte_size(desc) <= @max_description,
         kind when kind in [:internal, :external] <- Map.get(params, :kind, :internal),
         {:ok, flags} <- booleans(params, [:memory, :quiesce]) do
      {:ok, Map.merge(%{vm_uuid: uuid, name: name, description: desc, kind: kind}, flags)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:revert_snapshot, params) do
    with {:ok, uuid} <- vm_uuid(params),
         {:ok, name} <- snapshot_name(params),
         {:ok, flags} <- booleans(params, [:start, :force]) do
      {:ok, Map.merge(%{vm_uuid: uuid, name: name}, flags)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:delete_snapshot, params) do
    with {:ok, uuid} <- vm_uuid(params),
         {:ok, name} <- snapshot_name(params),
         {:ok, flags} <- booleans(params, [:with_children, :children_only, :metadata_only]) do
      {:ok, Map.merge(%{vm_uuid: uuid, name: name}, flags)}
    else
      _ -> {:error, :invalid_params}
    end
  end

  defp normalize(:full_refresh, _params), do: {:ok, %{}}

  defp snapshot_name(params) do
    case Map.get(params, :name) do
      name when is_binary(name) ->
        if Regex.match?(@snapshot_name, name), do: {:ok, name}, else: {:error, :invalid_params}

      _ ->
        {:error, :invalid_params}
    end
  end

  # A new disk is an image path alone, or a volume of a pool (a new one when `size` > 0).
  defp disk_source?(pool, volume, path, size) do
    if path != "" do
      pool == "" and volume == "" and size == 0
    else
      pool != "" and volume != ""
    end
  end

  defp optional_boolean(params, key) do
    case Map.get(params, key) do
      nil -> {:ok, nil}
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, :invalid_params}
    end
  end

  defp mac_param(params, key) do
    case Map.get(params, key, "") do
      "" ->
        {:ok, ""}

      mac when is_binary(mac) ->
        if Regex.match?(@mac, mac), do: {:ok, mac}, else: {:error, :invalid_params}

      _ ->
        {:error, :invalid_params}
    end
  end

  defp network_name(params) do
    case Map.get(params, :name) do
      name when is_binary(name) ->
        if Regex.match?(@network_name, name), do: {:ok, name}, else: {:error, :invalid_params}

      _ ->
        {:error, :invalid_params}
    end
  end

  defp booleans(params, keys) do
    values = for key <- keys, do: {key, Map.get(params, key, false)}

    if Enum.all?(values, fn {_key, value} -> is_boolean(value) end),
      do: {:ok, Map.new(values)},
      else: {:error, :invalid_params}
  end

  # Absolute image paths, a bounded number of them, with nothing odd in them.
  defp paths?(paths) when is_list(paths) and length(paths) <= 64, do: Enum.all?(paths, &path?/1)

  defp paths?(_other), do: false

  defp path?(path) do
    is_binary(path) and byte_size(path) in 2..4096 and String.starts_with?(path, "/") and
      not String.contains?(path, [<<0>>, "\n"])
  end

  # A pool, volume or drive name: short, with no path separator or control characters.
  # A string param that may be left out (""), and otherwise must satisfy `valid?`.
  defp optional_text(params, key, valid?) do
    case Map.get(params, key, "") do
      "" -> {:ok, ""}
      value when is_binary(value) -> if valid?.(value), do: {:ok, value}, else: :error
      _ -> :error
    end
  end

  defp word?(value), do: Regex.match?(@word, value)

  defp plain_text?(value),
    do: byte_size(value) in 1..255 and not String.contains?(value, ["/", <<0>>, "\n"])

  defp setting?(:name, value), do: is_binary(value) and Regex.match?(@network_name, value)
  defp setting?(:memory_bytes, value), do: is_integer(value) and value > 0 and value <= @max_bytes
  defp setting?(:vcpus, value), do: is_integer(value) and value in 1..1024
  defp setting?(:firmware, value), do: value in [:bios, :uefi]
  defp setting?(:secure_boot, value), do: is_boolean(value)

  defp setting?(:tuning, value), do: Svmm.Agents.VmTuning.shape?(value)

  defp setting?(:device_boot_order, value) do
    is_list(value) and length(value) in 1..32 and Enum.all?(value, &device_boot?/1) and
      length(Enum.uniq(value)) == length(value)
  end

  defp setting?(:boot_order, value),
    do: is_list(value) and value != [] and Enum.all?(value, &(&1 in @boot_devices))

  defp device_boot?(value), do: is_binary(value) and Regex.match?(@device_boot, value)

  defp text_param(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and byte_size(value) in 1..255 ->
        if String.contains?(value, ["/", <<0>>, "\n"]),
          do: {:error, :invalid_params},
          else: {:ok, value}

      _ ->
        {:error, :invalid_params}
    end
  end

  defp vm_uuid(params) do
    case Map.get(params, :vm_uuid) do
      uuid when is_binary(uuid) and uuid != "" -> {:ok, uuid}
      _ -> {:error, :invalid_params}
    end
  end
end
