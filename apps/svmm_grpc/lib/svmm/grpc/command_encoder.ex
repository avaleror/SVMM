defmodule Svmm.Grpc.CommandEncoder do
  @moduledoc """
  Turns a `Svmm.Agents.Command` into the CloudEvent sent on the agent's stream.

  The command id becomes the CloudEvent id; the agent answers with it as the
  result's `correlationid`.
  """

  alias Io.Cloudevents.V1.CloudEvent

  alias Svmm.Agent.V1.{
    ChangeDiskCommand,
    ChangeFilesystemCommand,
    ChangeInterfaceCommand,
    ChangeVolumeCommand,
    CreateNetworkCommand,
    CreatePoolCommand,
    CreateSnapshotCommand,
    DeleteSnapshotCommand,
    RevertSnapshotCommand,
    SetAutostartCommand,
    UndefineVmCommand,
    VmSpec
  }

  alias Svmm.Agents.Command
  alias SvmmProto.Events

  @spec to_cloud_event(Command.t()) :: {:ok, CloudEvent.t()} | {:error, :unsupported_action}
  def to_cloud_event(%Command{id: id, action: :ping, params: params}),
    do: {:ok, Events.new_ping(id, Map.get(params, :echo, ""))}

  def to_cloud_event(%Command{id: id, action: :start_vm, params: %{vm_uuid: uuid}}),
    do: {:ok, Events.new_start_vm(id, uuid)}

  def to_cloud_event(%Command{id: id, action: :stop_vm, params: %{vm_uuid: uuid} = params}),
    do: {:ok, Events.new_stop_vm(id, uuid, Map.get(params, :force, false))}

  def to_cloud_event(%Command{id: id, action: :delete_vm, params: %{vm_uuid: uuid} = params}),
    do:
      {:ok,
       Events.new_delete_vm_with(id, %Svmm.Agent.V1.DeleteVmCommand{
         vm_uuid: uuid,
         remove_storage: Map.get(params, :remove_storage, false),
         remove_paths: Map.get(params, :remove_paths, []),
         remove_snapshot_files: Map.get(params, :remove_snapshot_files, false)
       })}

  def to_cloud_event(%Command{id: id, action: :clone_vm, params: %{vm_uuid: uuid} = params}),
    do:
      {:ok,
       Events.new_clone_vm(id, %Svmm.Agent.V1.CloneVmCommand{
         source_uuid: uuid,
         name: Map.get(params, :name, ""),
         uuid: Map.get(params, :uuid, ""),
         pool: Map.get(params, :pool, "")
       })}

  def to_cloud_event(%Command{id: id, action: :list_volumes, params: %{pool: pool}}),
    do: {:ok, Events.new_list_volumes(id, pool)}

  def to_cloud_event(%Command{id: id, action: :delete_volume, params: %{pool: pool, name: name}}),
    do: {:ok, Events.new_delete_volume(id, pool, name)}

  def to_cloud_event(%Command{
        id: id,
        action: :change_media,
        params: %{vm_uuid: uuid, target: target, path: path}
      }),
      do: {:ok, Events.new_change_media(id, uuid, target, path)}

  def to_cloud_event(%Command{id: id, action: :reboot_vm, params: %{vm_uuid: uuid}}),
    do: {:ok, Events.new_reboot_vm(id, uuid)}

  def to_cloud_event(%Command{id: id, action: :pause_vm, params: %{vm_uuid: uuid}}),
    do: {:ok, Events.new_pause_vm(id, uuid)}

  def to_cloud_event(%Command{id: id, action: :resume_vm, params: %{vm_uuid: uuid}}),
    do: {:ok, Events.new_resume_vm(id, uuid)}

  def to_cloud_event(%Command{
        id: id,
        action: :open_console,
        params: %{vm_uuid: uuid, session_key: key} = params
      }),
      do: {:ok, Events.new_open_console(id, uuid, key, Map.get(params, :kind, :vnc))}

  def to_cloud_event(%Command{id: id, action: :define_vm, params: %{xml: xml} = params}),
    do: {:ok, Events.new_define_vm(id, xml, Map.get(params, :start, false))}

  def to_cloud_event(%Command{id: id, action: :create_vm, params: %{spec: spec} = params}),
    do: {:ok, Events.new_create_vm(id, to_proto_spec(spec), Map.get(params, :start, false))}

  def to_cloud_event(%Command{id: id, action: :create_network, params: params}) do
    cmd = %CreateNetworkCommand{
      name: params.name,
      mode: network_mode(params.mode),
      bridge: params.bridge,
      address: params.address,
      dhcp: params.dhcp,
      autostart: params.autostart,
      start: params.start
    }

    {:ok, Events.new_create_network(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :network_action, params: %{name: name, op: op}}),
    do: {:ok, Events.new_network_action(id, name, network_op(op))}

  def to_cloud_event(%Command{id: id, action: :create_pool, params: params}) do
    cmd = %CreatePoolCommand{
      name: params.name,
      type: pool_type(params.type),
      target_path: params.target_path,
      source_host: params.source_host,
      source_dir: params.source_dir,
      nfs_version: params.nfs_version,
      owner: params.owner,
      group: params.group,
      mode: params.mode,
      autostart: params.autostart,
      start: params.start
    }

    {:ok, Events.new_create_pool(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :pool_action, params: params}),
    do: {:ok, Events.new_pool_action(id, params.name, pool_op(params.op), params.delete_volumes)}

  def to_cloud_event(%Command{id: id, action: :change_interface, params: params}) do
    cmd = %ChangeInterfaceCommand{
      vm_uuid: params.vm_uuid,
      op: interface_op(params.op),
      mac: params.mac,
      new_mac: params.new_mac,
      type: params.type,
      source: params.source,
      model: params.model,
      link_up: params.link_up
    }

    {:ok, Events.new_change_interface(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :change_disk, params: p}) do
    cmd = %ChangeDiskCommand{
      vm_uuid: p.vm_uuid,
      op: edit_op(p.op),
      target: p.target,
      pool: p.pool,
      volume: p.volume,
      path: p.path,
      size_bytes: p.size_bytes,
      format: p.format,
      bus: p.bus,
      cache: p.cache,
      discard: p.discard,
      io: p.io,
      readonly: p.readonly,
      shareable: p.shareable,
      delete_image: p.delete_image
    }

    {:ok, Events.new_change_disk(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :change_filesystem, params: p}) do
    cmd = %ChangeFilesystemCommand{
      vm_uuid: p.vm_uuid,
      op: edit_op(p.op),
      source_dir: p.source_dir,
      target: p.target,
      readonly: p.readonly
    }

    {:ok, Events.new_change_filesystem(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :set_autostart, params: p}),
    do:
      {:ok,
       Events.new_set_autostart(id, %SetAutostartCommand{
         vm_uuid: p.vm_uuid,
         autostart: p.autostart
       })}

  def to_cloud_event(%Command{id: id, action: :change_vm_settings, params: p}) do
    {:ok,
     Events.new_change_vm_settings(id, %Svmm.Agent.V1.ChangeVmSettingsCommand{
       vm_uuid: p.vm_uuid,
       name: Map.get(p, :name),
       memory_bytes: Map.get(p, :memory_bytes),
       vcpus: Map.get(p, :vcpus),
       firmware: p |> Map.get(:firmware) |> firmware_enum(),
       secure_boot: Map.get(p, :secure_boot),
       boot_order:
         case Map.get(p, :boot_order) do
           nil -> nil
           devices -> %Svmm.Agent.V1.ChangeVmSettingsCommand.BootOrder{devices: devices}
         end,
       device_boot_order: device_boot_order(Map.get(p, :device_boot_order)),
       tuning: tuning(Map.get(p, :tuning))
     })}
  end

  def to_cloud_event(%Command{id: id, action: :undefine_vm, params: p}) do
    cmd = %UndefineVmCommand{
      vm_uuid: p.vm_uuid,
      require_shutoff: p.require_shutoff,
      remove_nvram: p.remove_nvram,
      remove_snapshot_metadata: p.remove_snapshot_metadata,
      remove_managed_save: p.remove_managed_save
    }

    {:ok, Events.new_undefine_vm(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :create_snapshot, params: p}) do
    cmd = %CreateSnapshotCommand{
      vm_uuid: p.vm_uuid,
      name: p.name,
      description: p.description,
      kind: snapshot_kind(p.kind),
      memory: p.memory,
      quiesce: p.quiesce
    }

    {:ok, Events.new_create_snapshot(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :revert_snapshot, params: p}) do
    cmd = %RevertSnapshotCommand{vm_uuid: p.vm_uuid, name: p.name, start: p.start, force: p.force}
    {:ok, Events.new_revert_snapshot(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :delete_snapshot, params: p}) do
    cmd = %DeleteSnapshotCommand{
      vm_uuid: p.vm_uuid,
      name: p.name,
      with_children: p.with_children,
      children_only: p.children_only,
      metadata_only: p.metadata_only
    }

    {:ok, Events.new_delete_snapshot(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :change_volume, params: p}) do
    cmd = %ChangeVolumeCommand{
      op: volume_op(p.op),
      pool: p.pool,
      name: p.name,
      format: p.format,
      capacity_bytes: p.capacity_bytes,
      backing: p.backing,
      new_name: p.new_name,
      new_pool: p.new_pool,
      url: p.url,
      sha256: p.sha256,
      max_bytes: p.max_bytes
    }

    {:ok, Events.new_change_volume(id, cmd)}
  end

  def to_cloud_event(%Command{id: id, action: :full_refresh}),
    do: {:ok, Events.new_full_refresh(id)}

  def to_cloud_event(%Command{}), do: {:error, :unsupported_action}

  # A normalized `Svmm.Agents.VmSpec` map to the wire message.
  defp to_proto_spec(spec) do
    %VmSpec{
      name: spec.name,
      memory_bytes: spec.memory_bytes,
      vcpus: spec.vcpus,
      os_variant: spec.os_variant,
      firmware: firmware(spec.firmware),
      disk: %VmSpec.Disk{
        kind: disk_kind(spec.disk.kind),
        size_bytes: spec.disk.size_bytes,
        pool: spec.disk.pool,
        path: spec.disk.path
      },
      source: %VmSpec.InstallSource{kind: source_kind(spec.source.kind), path: spec.source.path},
      network: spec.network,
      vnc: spec.vnc,
      serial: spec.serial,
      tuning: tuning(Map.get(spec, :tuning)),
      uuid: Map.get(spec, :uuid, ""),
      # The addresses the scheduler chose (Svmm.Passthrough), each IOMMU group whole.
      host_devices: Enum.map(Map.get(spec, :host_devices, []), &%VmSpec.HostDevice{address: &1})
    }
  end

  defp tuning(nil), do: nil

  defp tuning(t) do
    %VmSpec.Tuning{
      sockets: t.sockets,
      cores: t.cores,
      threads: t.threads,
      vcpu_pins: Enum.map(t.vcpu_pins, &%VmSpec.VcpuPin{vcpu: &1.vcpu, host_cpus: &1.host_cpus}),
      emulator_cpus: t.emulator_cpus,
      iothreads: t.iothreads,
      iothread_pins:
        Enum.map(
          t.iothread_pins,
          &%VmSpec.IothreadPin{iothread: &1.iothread, host_cpus: &1.host_cpus}
        ),
      numa_cells:
        Enum.map(
          t.numa_cells,
          &%VmSpec.NumaCell{
            id: &1.id,
            vcpus: &1.vcpus,
            memory_bytes: &1.memory_bytes,
            host_node: &1.host_node
          }
        ),
      hugepage_kib: t.hugepage_kib,
      locked_memory: t.locked_memory,
      no_balloon: t.no_balloon,
      cpu_cache_passthrough: t.cpu_cache_passthrough,
      vhostmd: t.vhostmd
    }
  end

  defp network_mode(:nat), do: :MODE_NAT
  defp network_mode(:isolated), do: :MODE_ISOLATED
  defp network_mode(:bridge), do: :MODE_BRIDGE

  defp network_op(:start), do: :ACTION_START
  defp network_op(:stop), do: :ACTION_STOP
  defp network_op(:delete), do: :ACTION_DELETE
  defp network_op(:autostart_on), do: :ACTION_AUTOSTART_ON
  defp network_op(:autostart_off), do: :ACTION_AUTOSTART_OFF

  defp pool_type(:dir), do: :TYPE_DIR
  defp pool_type(:netfs), do: :TYPE_NETFS

  defp pool_op(:start), do: :ACTION_START
  defp pool_op(:stop), do: :ACTION_STOP
  defp pool_op(:delete), do: :ACTION_DELETE
  defp pool_op(:autostart_on), do: :ACTION_AUTOSTART_ON
  defp pool_op(:autostart_off), do: :ACTION_AUTOSTART_OFF
  defp pool_op(:refresh), do: :ACTION_REFRESH

  defp edit_op(:add), do: :OP_ADD
  defp edit_op(:edit), do: :OP_EDIT
  defp edit_op(:remove), do: :OP_REMOVE

  defp snapshot_kind(:external), do: :KIND_EXTERNAL
  defp snapshot_kind(_), do: :KIND_INTERNAL

  defp volume_op(:create), do: :OP_CREATE
  defp volume_op(:resize), do: :OP_RESIZE
  defp volume_op(:clone), do: :OP_CLONE
  defp volume_op(:download), do: :OP_DOWNLOAD

  defp interface_op(:add), do: :OP_ADD
  defp interface_op(:edit), do: :OP_EDIT
  defp interface_op(:remove), do: :OP_REMOVE
  defp interface_op(:set_link), do: :OP_SET_LINK

  defp firmware_enum(nil), do: nil
  defp firmware_enum(value), do: firmware(value)

  defp firmware(:uefi), do: :FIRMWARE_UEFI
  defp firmware(_bios), do: :FIRMWARE_BIOS

  defp disk_kind(:new_qcow2), do: :KIND_NEW_QCOW2
  defp disk_kind(:new_raw), do: :KIND_NEW_RAW
  defp disk_kind(:existing), do: :KIND_EXISTING
  defp disk_kind(:none), do: :KIND_NONE

  defp source_kind(:iso), do: :KIND_ISO
  defp source_kind(:pxe), do: :KIND_PXE
  defp source_kind(:none), do: :KIND_NONE

  defp device_boot_order(nil), do: nil

  defp device_boot_order(entries) do
    devices =
      for entry <- entries do
        [kind, id] = String.split(entry, ":", parts: 2)

        %Svmm.Agent.V1.ChangeVmSettingsCommand.DeviceBoot{
          kind: if(kind == "interface", do: :KIND_INTERFACE, else: :KIND_DISK),
          id: id
        }
      end

    %Svmm.Agent.V1.ChangeVmSettingsCommand.DeviceBootOrder{devices: devices}
  end
end
