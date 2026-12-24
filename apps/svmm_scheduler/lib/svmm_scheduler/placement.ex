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

  Creating a VM has no owner yet: `choose_host/4` picks the host among the live ones, with
  hard filters and a score (`evaluate/4`).
  Anything else is refused by `target/4`.
  """

  alias Svmm.{HostClaims, Passthrough}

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

  @typedoc "Why `evaluate/4` left a host out, in the order the filters run."
  @type rejection ::
          :default_cluster
          | :other_cluster
          | :host_offline
          | :system_connection_required
          | :architecture
          | :vhostmd_unavailable
          | :hugepages_unavailable
          | :devices_unavailable
          | :resources_taken
          | :insufficient_memory

  @typedoc """
  One host, judged for a new VM. `score` is set only when `result` is `:ok`; the bigger wins.
  `detail` says why in a sentence, for the rejections that have one (`:devices_unavailable`,
  `:resources_taken`). `host_devices` are the PCI addresses the VM would get there (`[]` when it
  asks for none), and `claim` what it would hold (`Svmm.HostClaims`).
  """
  @type verdict :: %{
          host_uuid: String.t(),
          agent_id: String.t() | nil,
          result: :ok | {:rejected, rejection()},
          score: term() | nil,
          detail: String.t() | nil,
          host_devices: [String.t()],
          claim: Svmm.HostClaims.claim()
        }

  @doc """
  Judges every host for a VM needing `memory_bytes`: one verdict per host, in the order given.

  The hard filters run in this order and the first that fails is the reason: not in the
  Default cluster, in the `:cluster_id` asked for, online (a live connection with libvirt
  working), a system connection when `:needs_system`, an architecture the agent builds, a
  working vhostmd when `:needs_vhostmd` (unknown counts as working), huge pages reserved for
  the whole memory when `:hugepage_kib` is set (unknown counts as enough, `Svmm.HugePages`), the
  PCI devices asked for (`:host_devices`, `:device_requests`, `Svmm.Passthrough`), what the VM
  would hold exclusively not held by another VM of the host or a create in flight (pinned CPUs,
  huge pages, devices: `:tuning`, `:pending_claims`, `Svmm.HostClaims`), and room for the memory.
  A host that passes them all gets a score, `{kvm?, free_bytes, uuid}`: hardware
  virtualization first, then the most free memory.

  Free memory is host memory minus the memory of every VM defined on it, running or not, and
  minus `:reserved` (`%{host_uuid => bytes}`, the creates still in flight). Takes the same
  options as `choose_host/4`, except `:host_uuid` and `:agent_id`.
  """
  @spec evaluate(non_neg_integer(), [map()], [map()], keyword()) :: [verdict()]
  def evaluate(memory_bytes, hosts, vms, opts \\ []) do
    used = used_memory(vms, Keyword.get(opts, :reserved, %{}))

    ctx = %{
      memory_bytes: memory_bytes,
      cluster_id: Keyword.get(opts, :cluster_id),
      needs_system: Keyword.get(opts, :needs_system, false),
      needs_vhostmd: Keyword.get(opts, :needs_vhostmd, false),
      hugepage_kib: Keyword.get(opts, :hugepage_kib, 0),
      default_cluster: default_cluster()
    }

    ctx = Map.merge(ctx, claim_context(memory_bytes, vms, opts))
    for host <- hosts, do: verdict(host_context(host, used, ctx))
  end

  # What the VM would hold, and what the others hold, host by host. Nothing is parsed for a VM
  # that holds nothing (most of them).
  defp claim_context(memory_bytes, vms, opts) do
    addresses = Keyword.get(opts, :host_devices, [])
    requests = Keyword.get(opts, :device_requests, [])

    claim =
      Keyword.get(opts, :claim) ||
        HostClaims.from_request(Keyword.get(opts, :tuning), memory_bytes, addresses)

    wants_devices = Passthrough.wanted?(addresses, requests)

    holders =
      if HostClaims.empty?(claim) and not wants_devices,
        do: %{},
        else: HostClaims.by_host(vms, Keyword.get(opts, :pending_claims, []))

    %{
      claim: claim,
      addresses: addresses,
      requests: requests,
      wants_devices: wants_devices,
      holders: holders
    }
  end

  defp host_context(host, used, ctx) do
    usable = usable_connections(host)
    system = Enum.filter(usable, &(&1.connection_type == :system))
    conn = if ctx.needs_system, do: List.first(system), else: List.first(usable)
    holders = Map.get(ctx.holders, host.uuid, [])
    devices = host_devices(host, conn, holders, ctx)

    claim = with_devices(ctx, devices)

    Map.merge(ctx, %{
      host: host,
      usable: usable,
      conn: conn,
      free: free_memory(host, used),
      host_holders: holders,
      host_devices: devices,
      host_claim: claim
    })
  end

  # The claim with the devices this host gives. A VM that asks for none keeps the devices of its
  # claim (a raw XML's `<hostdev>`).
  defp with_devices(%{wants_devices: true, claim: claim}, {:ok, addresses}),
    do: %{claim | devices: MapSet.new(addresses)}

  defp with_devices(%{claim: claim}, _devices), do: claim

  defp host_devices(_host, _conn, _holders, %{wants_devices: false}), do: {:ok, []}

  defp host_devices(host, conn, holders, ctx) do
    if conn == nil or Passthrough.agent_supports?(conn) do
      Passthrough.resolve(host, ctx.addresses, ctx.requests, HostClaims.union(holders).devices)
    else
      {:error,
       "The agent of this host (#{conn.agent_version || "an unknown version"}) cannot give PCI " <>
         "devices to a VM: it needs svmm-agent 0.6.0 or later."}
    end
  end

  defp verdict(c) do
    {result, detail} =
      Enum.find_value(filters(), {:ok, nil}, fn filter ->
        case filter.(c) do
          :ok -> nil
          {:rejected, reason} -> {{:rejected, reason}, nil}
          {:rejected, reason, text} -> {{:rejected, reason}, text}
        end
      end)

    %{
      host_uuid: c.host.uuid,
      agent_id: c.conn && c.conn.agent_id,
      result: result,
      score: if(result == :ok, do: score(c)),
      detail: detail,
      host_devices:
        case c.host_devices do
          {:ok, addresses} -> addresses
          _ -> []
        end,
      claim: c.host_claim
    }
  end

  # The hard filters, in the order they are checked. Each takes the host context and says
  # `:ok` or why not.
  defp filters do
    [
      &not_default_cluster/1,
      &in_cluster/1,
      &online/1,
      &system_connection/1,
      &architecture/1,
      &vhostmd/1,
      &hugepages/1,
      &devices/1,
      &claims/1,
      &memory/1
    ]
  end

  defp not_default_cluster(%{host: h, default_cluster: d}),
    do: check(h.cluster_id != d, :default_cluster)

  defp in_cluster(%{cluster_id: nil}), do: :ok
  defp in_cluster(%{host: h, cluster_id: id}), do: check(h.cluster_id == id, :other_cluster)

  defp online(%{usable: usable}), do: check(usable != [], :host_offline)

  defp system_connection(%{conn: conn}), do: check(conn != nil, :system_connection_required)

  defp architecture(%{host: h}), do: check(buildable?(h), :architecture)

  defp vhostmd(%{needs_vhostmd: false}), do: :ok
  defp vhostmd(%{host: h}), do: check(Svmm.Vhostmd.usable?(h), :vhostmd_unavailable)

  defp hugepages(%{hugepage_kib: 0}), do: :ok

  defp hugepages(%{host: h, hugepage_kib: kib, memory_bytes: m}),
    do: check(Svmm.HugePages.usable?(h, kib, m), :hugepages_unavailable)

  defp devices(%{host_devices: {:ok, _}}), do: :ok
  defp devices(%{host_devices: {:error, text}}), do: {:rejected, :devices_unavailable, text}

  defp claims(%{host_claim: claim, host_holders: holders, host: host}) do
    case HostClaims.conflicts(host, holders, claim) do
      [] -> :ok
      [{_kind, text} | _] -> {:rejected, :resources_taken, text}
    end
  end

  defp memory(%{memory_bytes: 0}), do: :ok
  defp memory(%{memory_bytes: m, free: free}), do: check(free >= m, :insufficient_memory)

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:rejected, reason}

  defp score(c), do: {kvm?(c.host), c.free, c.host.uuid}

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
    * `:hugepage_kib` - the VM's memory is backed by huge pages of this size (2048 or 1048576, 0
      for none): hosts that report fewer reserved pages than the memory needs are left out, and a
      named one is refused (`{:hugepages_unavailable, reason_text}`). Unknown counts as enough.
    * `:needs_system` - the VM pins or reserves host resources (`Svmm.Agents.VmTuning.needs_system?/1`),
      which only a system libvirt connection can do: only system connections are used, and a host
      with a session connection alone is refused (`:system_connection_required`).
    * `:reserved` - `%{host_uuid => bytes}` held by creates still in flight
      (`SvmmScheduler.Reservations`), counted as used memory.
    * `:tuning` - the VM's normalized tuning: the host CPUs its vCPUs, emulator and I/O threads
      are pinned to and its huge pages must not be held by another VM of the host
      (`Svmm.HostClaims`); a host where they are is left out, and a named one is refused
      (`{:resources_taken, text}`).
    * `:host_devices`, `:device_requests` - the PCI devices asked for, by address and by kind
      (`Svmm.Passthrough`): a host that does not have them free and assignable, or whose agent is
      too old, is left out, and a named one is refused (`{:devices_unavailable, text}`). The
      addresses the VM gets there, its IOMMU groups completed, are in the result's `host_devices`.
    * `:pending_claims` - `[%{host_uuid, name, claim}]`, what the creates in flight will hold.
    * `:claim` - what the VM holds, when it is known whole already (a raw XML,
      `Svmm.HostClaims.from_xml/1`); it replaces what `:tuning` and `:host_devices` would give.

  The hosts of the Default cluster are never chosen automatically: name the host.

  Without `:host_uuid` the scheduler runs `evaluate/4` and takes the passing host with the
  best score. When none passes it says why: `:insufficient_memory` when some host only lacks
  room, `{:vhostmd_unavailable, text}` when some only lacks vhostmd,
  `{:hugepages_unavailable, text}` when some only lacks reserved huge pages, `{:devices_unavailable,
  text}` and `{:resources_taken, text}` (the reason of the first such host), `:system_connection_required`
  when a session connection would have done, and `:no_host_available` otherwise.

  The result has `host_uuid`, `agent_id`, `host_devices` (the PCI addresses to give the VM) and
  `claim` (what the VM will hold, for `SvmmScheduler.Reservations`).

  The connection used is the live one with libvirt working, a system connection
  first.
  """
  @spec choose_host(non_neg_integer(), [map()], [map()], keyword()) ::
          {:ok,
           %{
             host_uuid: String.t(),
             agent_id: String.t(),
             host_devices: [String.t()],
             claim: Svmm.HostClaims.claim()
           }}
          | {:error,
             :host_not_found
             | :host_offline
             | :no_host_available
             | :insufficient_memory
             | :system_connection_required
             | {:vhostmd_unavailable, String.t()}
             | {:hugepages_unavailable, String.t()}
             | {:devices_unavailable, String.t()}
             | {:resources_taken, String.t()}}
  def choose_host(memory_bytes, hosts, vms, opts \\ []) do
    case Keyword.get(opts, :host_uuid) do
      uuid when is_binary(uuid) and uuid != "" -> named_host(uuid, memory_bytes, hosts, vms, opts)
      _ -> automatic_host(memory_bytes, hosts, vms, opts)
    end
  end

  defp automatic_host(memory_bytes, hosts, vms, opts) do
    verdicts = evaluate(memory_bytes, hosts, vms, opts)

    case Enum.filter(verdicts, &(&1.result == :ok)) do
      [] ->
        no_host(verdicts, memory_bytes, hosts, vms, opts)

      ok ->
        best = Enum.max_by(ok, & &1.score)

        {:ok,
         %{
           host_uuid: best.host_uuid,
           agent_id: best.agent_id,
           host_devices: best.host_devices,
           claim: best.claim
         }}
    end
  end

  defp no_host(verdicts, memory_bytes, hosts, vms, opts) do
    reasons = MapSet.new(verdicts, fn %{result: {:rejected, r}} -> r end)

    cond do
      :insufficient_memory in reasons ->
        {:error, :insufficient_memory}

      :vhostmd_unavailable in reasons ->
        {:error, {:vhostmd_unavailable, "No host has a working vhostmd."}}

      :hugepages_unavailable in reasons ->
        {:error, {:hugepages_unavailable, "No host has enough huge pages reserved."}}

      :resources_taken in reasons ->
        {:error, {:resources_taken, first_detail(verdicts, :resources_taken)}}

      :devices_unavailable in reasons ->
        {:error, {:devices_unavailable, first_detail(verdicts, :devices_unavailable)}}

      # Say why, when a host would do but only with its session connection.
      :system_connection_required in reasons and
          match?(
            {:ok, _},
            automatic_host(memory_bytes, hosts, vms, Keyword.put(opts, :needs_system, false))
          ) ->
        {:error, :system_connection_required}

      true ->
        {:error, :no_host_available}
    end
  end

  defp first_detail(verdicts, reason) do
    Enum.find_value(verdicts, fn
      %{result: {:rejected, ^reason}, detail: text} when is_binary(text) -> text
      _ -> nil
    end)
  end

  defp named_host(uuid, memory_bytes, hosts, vms, opts) do
    system? = Keyword.get(opts, :needs_system, false)
    result = explicit_host(uuid, memory_bytes, system_only(hosts, system?), vms, opts)

    # Say why, when the host is there but only with a session connection.
    if system? and result == {:error, :host_offline} and
         match?({:ok, _}, explicit_host(uuid, memory_bytes, hosts, vms, opts)),
       do: {:error, :system_connection_required},
       else: result
  end

  defp system_only(hosts, true) do
    for h <- hosts,
        do: %{h | connections: Enum.filter(h.connections, &(&1.connection_type == :system))}
  end

  defp system_only(hosts, _), do: hosts

  # The operator's host: its memory is not checked (they may overcommit on purpose), but what a VM
  # holds exclusively is, since two VMs cannot both have it.
  defp explicit_host(uuid, memory_bytes, hosts, vms, opts) do
    with %{} = host <- Enum.find(hosts, &(&1.uuid == uuid)) || {:error, :host_not_found},
         :ok <- vhostmd_ok(host, Keyword.get(opts, :needs_vhostmd, false)),
         :ok <- hugepages_ok(host, Keyword.get(opts, :hugepage_kib, 0), memory_bytes),
         %{agent_id: agent_id} = conn <-
           usable_connection(host, Keyword.get(opts, :agent_id)) || {:error, :host_offline},
         {:ok, devices, claim} <- exclusive_ok(host, conn, memory_bytes, vms, opts) do
      {:ok, %{host_uuid: uuid, agent_id: agent_id, host_devices: devices, claim: claim}}
    end
  end

  defp exclusive_ok(host, conn, memory_bytes, vms, opts) do
    ctx = claim_context(memory_bytes, vms, opts)
    holders = Map.get(ctx.holders, host.uuid, [])

    with {:ok, devices} <- named_devices(host_devices(host, conn, holders, ctx)),
         claim = with_devices(ctx, {:ok, devices}),
         [] <- HostClaims.conflicts(host, holders, claim) do
      {:ok, devices, claim}
    else
      [{_kind, text} | _] -> {:error, {:resources_taken, text}}
      {:error, _} = error -> error
    end
  end

  defp named_devices({:ok, _} = ok), do: ok
  defp named_devices({:error, text}), do: {:error, {:devices_unavailable, text}}

  defp hugepages_ok(_host, 0, _memory_bytes), do: :ok

  defp hugepages_ok(host, kib, memory_bytes) do
    case Svmm.HugePages.problem(host, kib, memory_bytes) do
      nil -> :ok
      text -> {:error, {:hugepages_unavailable, text}}
    end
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
  defp usable_connection(host, nil), do: List.first(usable_connections(host))

  defp usable_connection(host, agent_id),
    do:
      Enum.find(
        host.connections,
        &(&1.agent_id == agent_id and &1.alive? and &1.libvirt_status == :ok)
      )

  # The live connections with libvirt working, the system ones first. A refused connection (it
  # claimed a host that is another agent's, or came with another host's identity) is never one.
  defp usable_connections(host) do
    host.connections
    |> Enum.reject(&refused?/1)
    |> Enum.filter(&(&1.alive? and &1.libvirt_status == :ok))
    |> Enum.sort_by(&{&1.connection_type != :system, &1.agent_id})
  end

  defp refused?(conn), do: is_binary(Map.get(conn, :refused_uuid))

  defp used_memory(vms, reserved) do
    Enum.reduce(vms, reserved, fn vm, acc ->
      Map.update(acc, vm.host_uuid, vm.memory_bytes, &(&1 + vm.memory_bytes))
    end)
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
