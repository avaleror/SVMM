defmodule SvmmScheduler.Placement do
  @moduledoc """
  Chooses the agent that runs an action. Pure: it reads the VM list it is given.

    * VM actions (`:start_vm`, `:stop_vm`, `:delete_vm`, `:clone_vm`, `:change_media`, `:change_interface`, `:change_disk`, `:change_filesystem`, `:set_autostart`, `:change_vm_settings`, `:undefine_vm`, `:create_snapshot`, `:revert_snapshot`, `:delete_snapshot`, `:reboot_vm`, `:pause_vm`, `:resume_vm`)
      run on the agent that owns the VM. The VM must be known, and its host alive.
    * `:open_console` runs on the agent that owns the VM too. A VNC console needs a **system**
      connection (a user-level libvirt does not offer one we can relay); a serial console
      works on either, since it goes through libvirt and not a local socket.
    * `:ping`, `:full_refresh`, `:define_vm` (changing the XML of a VM that exists),
      `:create_network`, `:network_action`, `:create_pool`, `:pool_action` and `:change_volume` are about one agent (its
      libvirt connection), so the caller must name it
      (`agent_id`).

  Creating a VM has no owner yet: `choose_host/4` picks the host among the live ones.
  Anything else is refused by `target/4`.
  """

  @vm_actions [
    :start_vm,
    :stop_vm,
    :delete_vm,
    :clone_vm,
    :change_media,
    :reboot_vm,
    :pause_vm,
    :resume_vm,
    :open_console,
    :change_interface,
    :change_disk,
    :change_filesystem,
    :set_autostart,
    :change_vm_settings,
    :undefine_vm,
    :create_snapshot,
    :revert_snapshot,
    :delete_snapshot
  ]
  @agent_actions [
    :ping,
    :full_refresh,
    :define_vm,
    :list_volumes,
    :delete_volume,
    :create_network,
    :network_action,
    :create_pool,
    :pool_action,
    :change_volume
  ]

  @doc "Actions that target an existing VM."
  @spec vm_actions() :: [atom()]
  def vm_actions, do: @vm_actions

  @doc """
  Returns the agent id to run `action` on. `pin` is the agent the caller asked for,
  or `nil`. `vms` is `Svmm.Inventory.list_vms/0`.
  """
  @spec target(atom(), map(), String.t() | nil, [map()]) ::
          {:ok, String.t()}
          | {:error,
             :vm_not_found
             | :ambiguous_vm
             | :host_offline
             | :agent_required
             | :console_unsupported}
          | {:error, :unknown_action | :invalid_params}
  def target(action, params, pin, vms) when action in @vm_actions do
    case Map.get(params, :vm_uuid) do
      uuid when is_binary(uuid) and uuid != "" ->
        owner(vms, uuid, pin, action, Map.get(params, :kind, :vnc))

      _ ->
        {:error, :invalid_params}
    end
  end

  def target(action, _params, pin, _vms) when action in @agent_actions do
    if is_binary(pin) and pin != "", do: {:ok, pin}, else: {:error, :agent_required}
  end

  def target(_action, _params, _pin, _vms), do: {:error, :unknown_action}

  @doc """
  Chooses the host and the agent connection that will create a VM needing
  `memory_bytes` (0 when unknown, as for raw XML). `hosts` is
  `Svmm.Inventory.list_hosts/0` and `vms` is `Svmm.Inventory.list_vms/0`.

  Options:

    * `:host_uuid` - the operator picked this host. It must be known and alive; its memory
      is not checked, since the operator may overcommit on purpose.
    * `:cluster_id` - only consider the hosts of this cluster.
    * `:needs_vhostmd` - the VM has the vhostmd channel: hosts that report vhostmd as not ready
      (not installed, not running, no virtio transport, a wrong channel path) are skipped, and a
      named one is refused (`{:vhostmd_unavailable, reason_text}`). A host whose agent does not
      report vhostmd (`Svmm.Vhostmd.status/1` is `:unknown`) is given the benefit of the doubt.
    * `:needs_system` - the VM pins or reserves host resources (`Svmm.Agents.VmTuning.needs_system?/1`),
      which only a system libvirt connection can do: only system connections are used, and a host
      with a session connection alone is refused (`:system_connection_required`).

  The hosts of the Default cluster are never chosen automatically: name the host.

  Without `:host_uuid` the scheduler considers the live hosts whose libvirt works and
  that can run x86_64 or aarch64 guests (the architectures the agent builds, always for the host's own), and keeps those
  with room: host memory minus the memory of **all** VMs defined on it, running or
  not, since a stopped VM will want its memory again. It prefers hosts with hardware
  virtualization, then the one with the most free memory.

  The connection used is the live one with libvirt working, a system connection
  first.
  """
  @spec choose_host(non_neg_integer(), [map()], [map()], keyword()) ::
          {:ok, %{host_uuid: String.t(), agent_id: String.t()}}
          | {:error,
             :host_not_found
             | :host_offline
             | :no_host_available
             | :insufficient_memory
             | :system_connection_required
             | {:vhostmd_unavailable, String.t()}}
  def choose_host(memory_bytes, hosts, vms, opts \\ []) do
    system? = Keyword.get(opts, :needs_system, false)
    result = choose(memory_bytes, system_only(hosts, system?), vms, opts)

    # Say why, when the hosts are there but only with a session connection.
    if system? and result in [{:error, :host_offline}, {:error, :no_host_available}] and
         match?({:ok, _}, choose(memory_bytes, hosts, vms, opts)),
       do: {:error, :system_connection_required},
       else: result
  end

  defp system_only(hosts, true) do
    for h <- hosts,
        do: %{h | connections: Enum.filter(h.connections, &(&1.connection_type == :system))}
  end

  defp system_only(hosts, _), do: hosts

  defp choose(memory_bytes, hosts, vms, opts) do
    case Keyword.get(opts, :host_uuid) do
      uuid when is_binary(uuid) and uuid != "" ->
        explicit_host(
          uuid,
          hosts,
          Keyword.get(opts, :agent_id),
          Keyword.get(opts, :needs_vhostmd, false)
        )

      _ ->
        automatic_host(
          memory_bytes,
          hosts,
          vms,
          Keyword.get(opts, :cluster_id),
          Keyword.get(opts, :needs_vhostmd, false)
        )
    end
  end

  defp explicit_host(uuid, hosts, agent_id, vhostmd?) do
    with %{} = host <- Enum.find(hosts, &(&1.uuid == uuid)) || {:error, :host_not_found},
         :ok <- vhostmd_ok(host, vhostmd?),
         %{agent_id: agent_id} <- usable_connection(host, agent_id) || {:error, :host_offline} do
      {:ok, %{host_uuid: uuid, agent_id: agent_id}}
    end
  end

  defp automatic_host(memory_bytes, hosts, vms, cluster_id, vhostmd?) do
    used =
      Enum.reduce(
        vms,
        %{},
        &Map.update(&2, &1.host_uuid, &1.memory_bytes, fn n -> n + &1.memory_bytes end)
      )

    capable = capable_hosts(hosts, used, cluster_id)
    candidates = Enum.filter(capable, &(not vhostmd? or Svmm.Vhostmd.usable?(&1.host)))
    fitting = Enum.filter(candidates, &(memory_bytes == 0 or &1.free >= memory_bytes))

    choose(candidates, fitting, vhostmd? and capable != [])
  end

  defp capable_hosts(hosts, used, cluster_id) do
    for host <- hosts,
        host.cluster_id != default_cluster(),
        cluster_id == nil or host.cluster_id == cluster_id,
        conn = usable_connection(host),
        conn != nil,
        buildable?(host) do
      %{host: host, conn: conn, free: free_memory(host, used)}
    end
  end

  # `vhostmd_only?`: there are capable hosts, but none has a working vhostmd.
  defp choose([], _fitting, true),
    do: {:error, {:vhostmd_unavailable, "No host has a working vhostmd."}}

  defp choose([], _fitting, false), do: {:error, :no_host_available}
  defp choose(_candidates, [], _vhostmd_only?), do: {:error, :insufficient_memory}

  defp choose(_candidates, fitting, _vhostmd_only?) do
    best = Enum.max_by(fitting, &{kvm?(&1.host), &1.free, &1.host.uuid})
    {:ok, %{host_uuid: best.host.uuid, agent_id: best.conn.agent_id}}
  end

  defp vhostmd_ok(_host, false), do: :ok

  defp vhostmd_ok(host, true) do
    case Svmm.Vhostmd.problem(host) do
      nil -> :ok
      text -> {:error, {:vhostmd_unavailable, text}}
    end
  end

  # The Default cluster is where hosts wait to be sorted: it does no cluster scheduling, so a VM
  # goes there only when the operator names the host.
  defp default_cluster, do: Svmm.Topology.default_cluster_id()

  # The connection the caller named, when it is usable; otherwise the best one.
  defp usable_connection(host, nil), do: usable_connection(host)

  defp usable_connection(host, agent_id),
    do:
      Enum.find(
        host.connections,
        &(&1.agent_id == agent_id and &1.alive? and &1.libvirt_status == :ok)
      )

  defp usable_connection(host) do
    host.connections
    |> Enum.filter(&(&1.alive? and &1.libvirt_status == :ok))
    |> Enum.sort_by(&{&1.connection_type != :system, &1.agent_id})
    |> List.first()
  end

  defp free_memory(%{memory_bytes: total, uuid: uuid}, used),
    do: max(total - Map.get(used, uuid, 0), 0)

  # An agent that has not reported its capabilities (older) is given the benefit of the doubt.
  defp buildable?(%{capabilities: %{guest_architectures: [_ | _] = archs}}),
    do: Enum.any?(archs, &(&1 in ["x86_64", "aarch64"]))

  defp buildable?(_host), do: true

  defp kvm?(%{capabilities: %{hardware_virtualization: true}}), do: true
  defp kvm?(_host), do: false

  defp owner(vms, uuid, pin, action, kind) do
    candidates =
      Enum.filter(vms, fn vm -> vm.uuid == uuid and (pin == nil or vm.agent_id == pin) end)

    case candidates do
      [] -> {:error, :vm_not_found}
      [%{alive?: true} = vm] -> reachable(vm, action, kind)
      [_offline] -> {:error, :host_offline}
      _several -> {:error, :ambiguous_vm}
    end
  end

  # A console of a session connection is not offered, except the serial one.
  defp reachable(%{connection_type: type}, :open_console, kind)
       when type != :system and kind != :serial,
       do: {:error, :console_unsupported}

  defp reachable(%{agent_id: agent_id}, _action, _kind), do: {:ok, agent_id}
end
