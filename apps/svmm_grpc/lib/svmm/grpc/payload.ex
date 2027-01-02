defmodule Svmm.Grpc.Payload do
  @moduledoc """
  Converts decoded `svmm-proto` messages into the plain maps the core expects
  in `Svmm.Agents.Event` payloads (see `Svmm.Agents.Ingress`). The core never
  sees protobuf structs.
  """

  alias Svmm.Agent.V1.{
    CommandProgress,
    CommandResult,
    DomainCapabilities,
    Goodbye,
    Heartbeat,
    HostCapabilities,
    HostHardware,
    HostResources,
    HostUsage,
    NetworkInterface,
    OperatingSystem,
    PoolVolumes
  }

  alias Svmm.Agent.V1.{Registration, Vm, VmAddresses, VmSnapshots, VmSyncComplete, VmUsage}

  @spec from_proto(atom(), struct()) :: map()
  def from_proto(:heartbeat, %Heartbeat{} = hb),
    do: %{agent_version: hb.agent_version, sent_at: hb.sent_at}

  def from_proto(:registration, %Registration{} = reg) do
    host = reg.host |> host() |> with_capabilities(reg.capabilities)
    libvirt = libvirt_status(reg.libvirt_status, host)

    %{
      connection_type: connection_type(reg.connection_type, libvirt),
      user: reg.user,
      agent_version: reg.agent_version,
      proto_version: reg.proto_version,
      supported_commands: reg.supported_commands,
      libvirt_status: libvirt,
      libvirt_error: reg.libvirt_error,
      host: host
    }
  end

  def from_proto(:vm, %Vm{} = vm) do
    %{
      change: change(vm.change),
      uuid: vm.uuid,
      name: vm.name,
      state: state(vm.state),
      vcpus: vm.vcpus,
      memory_bytes: vm.memory_bytes,
      xml: vm.xml,
      observed_at: timestamp(vm.observed_at),
      autostart: vm.autostart,
      persistent: vm.persistent,
      inactive_xml: vm.inactive_xml,
      max_memory_bytes: vm.max_memory_bytes,
      current_memory_bytes: vm.current_memory_bytes,
      online_vcpus: vm.online_vcpus,
      max_vcpus: vm.max_vcpus,
      snapshot_count: vm.snapshot_count
    }
  end

  def from_proto(:goodbye, %Goodbye{} = g) do
    %{reason: goodbye_reason(g.reason), message: g.message, expected_seconds: g.expected_seconds}
  end

  def from_proto(:vm_snapshots, %VmSnapshots{} = s) do
    %{vm_uuid: s.vm_uuid, snapshots: Enum.map(s.snapshots, &snapshot/1)}
  end

  def from_proto(:vm_sync_complete, %VmSyncComplete{vm_uuids: uuids}), do: %{vm_uuids: uuids}

  def from_proto(:vm_usage, %VmUsage{samples: samples}),
    do: %{samples: Enum.map(samples, &usage_sample/1)}

  def from_proto(:host_usage, %HostUsage{} = u) do
    %{
      observed_at: timestamp(u.observed_at),
      cpu_total_ns: u.cpu_total_ns,
      cpu_idle_ns: u.cpu_idle_ns,
      memory_total_bytes: u.memory_total_bytes,
      memory_available_bytes: u.memory_available_bytes
    }
  end

  def from_proto(:vm_addresses, %VmAddresses{vms: vms}) do
    %{
      vms:
        Enum.map(vms, fn vm ->
          %{vm_uuid: vm.vm_uuid, interfaces: Enum.map(vm.interfaces, &guest_interface/1)}
        end)
    }
  end

  def from_proto(:host_resources, %HostResources{} = res) do
    %{
      networks: Enum.map(res.networks, &network/1),
      pools: Enum.map(res.pools, &pool/1),
      devices: Enum.map(res.devices, &node_device/1),
      interfaces: Enum.map(res.interfaces, &host_interface/1),
      topology: topology(res.topology),
      default_route: default_route(res.default_route)
    }
  end

  def from_proto(:pool_volumes, %PoolVolumes{} = res) do
    %{
      pool: res.pool,
      truncated: res.truncated,
      volumes:
        Enum.map(res.volumes, fn v ->
          %{
            name: v.name,
            path: v.path,
            format: v.format,
            capacity_bytes: v.capacity_bytes,
            allocation_bytes: v.allocation_bytes
          }
        end)
    }
  end

  # The id of the command being answered is a CloudEvent attribute, so the caller adds
  # `:command_id` (see `Svmm.Grpc.AgentServer`).
  def from_proto(:command_result, %CommandResult{} = result) do
    %{
      status: result_status(result.status),
      error_code: error_code(result.error_code),
      message: result.message,
      data: result.data
    }
  end

  # How far a long command has got. The command's id is a CloudEvent attribute: the caller adds
  # `:command_id`. `percent` is nil when the agent cannot tell.
  def from_proto(:command_progress, %CommandProgress{} = p) do
    %{
      step: p.step,
      message: p.message,
      percent: p.percent,
      bytes_done: p.bytes_done,
      bytes_total: p.bytes_total,
      step_index: p.step_index,
      step_count: p.step_count
    }
  end

  defp guest_interface(%VmAddresses.Interface{} = i) do
    %{
      name: i.name,
      mac: i.mac,
      addresses:
        Enum.map(i.addresses, fn a ->
          %{ip: a.ip, prefix: a.prefix, family: a.family, source: a.source}
        end)
    }
  end

  defp node_device(%HostResources.NodeDevice{} = d) do
    %{
      name: d.name,
      type: d.type,
      address: d.address,
      vendor_id: d.vendor_id,
      product_id: d.product_id,
      vendor: d.vendor,
      product: d.product,
      class: d.class,
      iommu_group: d.iommu_group,
      driver: d.driver,
      numa_node: d.numa_node,
      assignable: d.assignable,
      assignable_reason: d.assignable_reason
    }
  end

  defp host_interface(%HostResources.HostInterface{} = i) do
    %{
      name: i.name,
      kind: i.kind,
      mac: i.mac,
      mtu: i.mtu,
      link_up: i.link_up,
      speed_mbps: i.speed_mbps,
      addresses: i.addresses,
      master: i.master,
      driver: i.driver
    }
  end

  defp network(%HostResources.Network{} = n) do
    %{
      name: n.name,
      uuid: n.uuid,
      active: n.active,
      persistent: n.persistent,
      autostart: n.autostart,
      bridge: n.bridge,
      forward_mode: n.forward_mode,
      address: n.address,
      dhcp: n.dhcp,
      dhcp_start: n.dhcp_start,
      dhcp_end: n.dhcp_end,
      domain: n.domain,
      ipv6_address: n.ipv6_address,
      static_hosts: Enum.map(n.static_hosts, &%{mac: &1.mac, name: &1.name, ip: &1.ip}),
      leases:
        Enum.map(
          n.leases,
          &%{
            mac: &1.mac,
            ip: &1.ip,
            hostname: &1.hostname,
            expires_at: if(&1.expires_at > 0, do: DateTime.from_unix!(&1.expires_at))
          }
        )
    }
  end

  defp snapshot(%VmSnapshots.Snapshot{} = s) do
    %{
      name: s.name,
      parent: s.parent,
      description: s.description,
      state: s.state,
      created_at: timestamp(s.created_at),
      current: s.current,
      kind: s.kind,
      memory: s.memory
    }
  end

  # nil: the agent does not report it (an older agent).
  defp default_route(nil), do: nil

  defp default_route(%HostResources.DefaultRoute{} = r) do
    %{
      present: r.present,
      gateway: r.gateway,
      interface: r.interface,
      gateway_resolved: r.gateway_resolved
    }
  end

  defp topology(nil), do: nil

  defp topology(%HostResources.HostTopology{} = t) do
    %{
      sockets: t.sockets,
      cores_per_socket: t.cores_per_socket,
      threads_per_core: t.threads_per_core,
      cpu_mhz: t.cpu_mhz,
      memory_bytes: t.memory_bytes,
      numa_cells: Enum.map(t.numa_cells, &numa_cell/1),
      hugepages: Enum.map(t.hugepages, &hugepages/1)
    }
  end

  defp numa_cell(%HostResources.NumaCell{} = c) do
    %{
      id: c.id,
      memory_bytes: c.memory_bytes,
      free_bytes: c.free_bytes,
      cpus: c.cpus,
      hugepages: Enum.map(c.hugepages, &hugepages/1),
      distances: c.distances
    }
  end

  defp hugepages(%HostResources.HugePages{} = h),
    do: %{size_kib: h.size_kib, total: h.total, free: h.free}

  defp goodbye_reason(:REASON_REBOOT), do: :reboot
  defp goodbye_reason(:REASON_POWEROFF), do: :poweroff
  defp goodbye_reason(:REASON_MAINTENANCE), do: :maintenance
  defp goodbye_reason(:REASON_AGENT_RESTART), do: :agent_restart
  defp goodbye_reason(_), do: :unspecified

  defp pool(%HostResources.StoragePool{} = p) do
    %{
      name: p.name,
      uuid: p.uuid,
      active: p.active,
      persistent: p.persistent,
      autostart: p.autostart,
      type: p.type,
      path: p.path,
      source: p.source,
      capacity_bytes: p.capacity_bytes,
      allocation_bytes: p.allocation_bytes,
      available_bytes: p.available_bytes,
      volume_count: p.volume_count,
      outside_pool_roots: p.outside_pool_roots
    }
  end

  # Memory use is nil when the guest does not tell (no balloon driver yet).
  defp usage_sample(%VmUsage.Sample{} = s) do
    %{
      vm_uuid: s.vm_uuid,
      observed_at: timestamp(s.observed_at),
      vcpus: s.vcpus,
      cpu_time_ns: s.cpu_time_ns,
      memory_total_bytes: s.memory_total_bytes,
      memory_used_bytes: if(s.memory_used_known, do: s.memory_used_bytes)
    }
  end

  defp result_status(:STATUS_OK), do: :ok
  defp result_status(_), do: :error

  defp error_code(:ERROR_CODE_NOT_FOUND), do: :not_found
  defp error_code(:ERROR_CODE_INVALID_PARAMS), do: :invalid_params
  defp error_code(:ERROR_CODE_HYPERVISOR_ERROR), do: :hypervisor_error
  defp error_code(:ERROR_CODE_UNSUPPORTED), do: :unsupported
  defp error_code(:ERROR_CODE_TIMEOUT), do: :timeout
  defp error_code(:ERROR_CODE_INTERNAL), do: :internal
  defp error_code(:ERROR_CODE_INVALID_STATE), do: :invalid_state
  defp error_code(:ERROR_CODE_ALREADY_EXISTS), do: :already_exists
  defp error_code(:ERROR_CODE_IN_USE), do: :in_use
  defp error_code(:ERROR_CODE_BUSY), do: :busy
  defp error_code(:ERROR_CODE_NO_SPACE), do: :no_space
  defp error_code(:ERROR_CODE_PERMISSION_DENIED), do: :permission_denied
  defp error_code(:ERROR_CODE_CANCELLED), do: :cancelled
  defp error_code(_), do: nil

  defp host(nil), do: nil

  defp host(%HostHardware{} = hw) do
    %{
      uuid: hw.uuid,
      hostname: hw.hostname,
      os: os(hw.os),
      cpu_model: hw.cpu_model,
      cpu_generation: hw.cpu_generation,
      cpu_vendor: hw.cpu_vendor,
      cpu_count: hw.cpu_count,
      memory_bytes: hw.memory_bytes,
      nics: Enum.map(hw.nics, &nic/1)
    }
  end

  # Capabilities describe the host, so they travel inside it; a registration
  # without a host (libvirt down) has none.
  defp with_capabilities(nil, _caps), do: nil
  defp with_capabilities(host, caps), do: Map.put(host, :capabilities, capabilities(caps))

  defp capabilities(nil), do: %{}

  defp capabilities(%HostCapabilities{} = c) do
    %{
      libvirt_version: c.libvirt_version,
      hypervisor_type: c.hypervisor_type,
      hypervisor_version: c.hypervisor_version,
      hardware_virtualization: c.hardware_virtualization,
      max_vcpus: c.max_vcpus,
      guest_architectures: c.guest_architectures,
      available_tools: c.available_tools,
      tuned_profile: c.tuned_profile,
      image_formats: c.image_formats
    }
    |> put_vhostmd(c.vhostmd)
    |> put_domain(c.domain)
    |> put_domain_error(c.domain_error)
  end

  # Left out when the agent does not report it (an older one, or a session connection), so that it
  # reads as unknown and not as "not installed".
  defp put_vhostmd(caps, nil), do: caps

  defp put_vhostmd(caps, v) do
    Map.put(caps, :vhostmd, %{
      installed: v.installed,
      active: v.active,
      virtio_transport: v.virtio_transport,
      channel_path: v.channel_path,
      libvirt_channel_dir: v.libvirt_channel_dir
    })
  end

  # What a guest can use. Left out when the agent could not say, so that the feature
  # gates read it as unknown and not as "nothing supported".
  defp put_domain(caps, nil), do: caps

  defp put_domain(caps, %DomainCapabilities{} = d) do
    Map.put(caps, :domain, %{
      arch: d.arch,
      machine: d.machine,
      max_vcpus: d.max_vcpus,
      uefi: d.uefi,
      firmware_values: d.firmware_values,
      cpu_models: d.cpu_models,
      cpu_host_model: d.cpu_host_model,
      disk_bus_types: d.disk_bus_types,
      spice: d.spice,
      vnc: d.vnc,
      tpm: d.tpm,
      interface_backends: d.interface_backends,
      disk_snapshot: d.disk_snapshot,
      external_snapshot: d.external_snapshot,
      disk_devices: d.disk_devices,
      disk_models: d.disk_models,
      # nil when the agent does not say (an older one, or a libvirt without the element).
      filesystem: d.filesystem,
      filesystem_drivers: d.filesystem_drivers,
      memory_backing_sources: d.memory_backing_sources
    })
  end

  # Why the agent could not say what a guest can use, in libvirt's own words.
  defp put_domain_error(caps, ""), do: caps
  defp put_domain_error(caps, reason), do: Map.put(caps, :domain_error, reason)

  defp os(nil), do: %{}

  defp os(%OperatingSystem{} = os) do
    %{name: os.name, version: os.version, kernel: os.kernel, id: os.id, version_id: os.version_id}
  end

  defp nic(%NetworkInterface{} = n),
    do: %{name: n.name, mac: n.mac, link_up: n.link_up, addresses: n.addresses}

  # An agent whose libvirt is down cannot say how it is connected.
  defp connection_type(:CONNECTION_TYPE_SESSION, _libvirt), do: :session
  defp connection_type(:CONNECTION_TYPE_SYSTEM, _libvirt), do: :system
  defp connection_type(_, :unavailable), do: :unknown
  defp connection_type(_, _), do: :system

  defp libvirt_status(:LIBVIRT_STATUS_OK, _host), do: :ok
  defp libvirt_status(:LIBVIRT_STATUS_UNAVAILABLE, _host), do: :unavailable
  # Agents that predate the field: a host means libvirt answered.
  defp libvirt_status(_, nil), do: :unavailable
  defp libvirt_status(_, _host), do: :ok

  defp change(:CHANGE_ADDED), do: :added
  defp change(:CHANGE_REMOVED), do: :removed
  defp change(_), do: :modified

  defp state(:STATE_RUNNING), do: :running
  defp state(:STATE_BLOCKED), do: :blocked
  defp state(:STATE_PAUSED), do: :paused
  defp state(:STATE_SHUTDOWN), do: :shutdown
  defp state(:STATE_SHUTOFF), do: :shutoff
  defp state(:STATE_CRASHED), do: :crashed
  defp state(:STATE_PMSUSPENDED), do: :pmsuspended
  defp state(_), do: :unknown

  defp timestamp(nil), do: nil

  defp timestamp(%Google.Protobuf.Timestamp{seconds: s, nanos: n}) do
    DateTime.from_unix!(s * 1_000_000 + div(n, 1000), :microsecond)
  end
end
