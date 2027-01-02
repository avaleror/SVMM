defmodule SvmmScheduler do
  @moduledoc """
  The one way to ask for something to be done on a VM or a host.

  Callers (the UI, the REST API, the CLI) say **what** they want, for example
  `:reboot_vm` for a VM, and never **which agent** runs it. The scheduler decides
  that with `SvmmScheduler.Placement`, checks that the target can take the work,
  and only then hands the command to the agent layer (`Svmm.Agents.command/3`).

  Actions on an existing VM or agent are placed on the agent that owns it. Creating a
  VM (`create_vm/2`) has no owner yet, so the scheduler chooses a host (capacity, cluster,
  capabilities). For that reason nothing outside this app should call
  `Svmm.Agents.command/3` directly.

  The result is not awaited. Follow it with `Svmm.Agents.command_status/1` or on
  `Svmm.Agents.Commands.topic/0`.
  """

  alias Svmm.Agents
  alias Svmm.Agents.VmTuning
  alias Svmm.Console
  alias Svmm.Inventory
  alias SvmmScheduler.Placement
  alias SvmmScheduler.Reservations

  @type reason ::
          :vm_not_found
          | :ambiguous_vm
          | :host_offline
          | :agent_required
          | :console_unsupported
          | :host_not_found
          | :no_host_available
          | :insufficient_memory
          | :system_connection_required
          | {:vhostmd_unavailable, String.t()}
          | {:hugepages_unavailable, String.t()}
          | {:devices_unavailable, String.t()}
          | {:resources_taken, String.t()}
          | :too_many_sessions
          | :unknown_action
          | :invalid_params
          | :not_connected
          | :no_transport
          | term()

  @doc """
  Schedules `action` and returns the command id and the agent chosen.

  `params` are the command's params (see `Svmm.Agents.Command`). Optional
  `:agent_id` pins the target when the caller knows it, for example the connection
  a VM page was opened for; the scheduler still checks it.
  """
  @spec submit(atom(), map()) ::
          {:ok, %{id: String.t(), agent_id: String.t()}} | {:error, reason()}
  def submit(action, params \\ %{}) when is_map(params) do
    {pin, params} = Map.pop(params, :agent_id)

    vms = Inventory.list_vms()

    with {:ok, agent_id} <- Placement.target(action, params, pin, vms),
         :ok <- check_agent(action, agent_id),
         :ok <- check_shared_storage(action, agent_id, params, vms),
         :ok <- check_claims(action, agent_id, params, vms),
         {:ok, id} <- Agents.command(agent_id, action, params) do
      {:ok, %{id: id, agent_id: agent_id}}
    end
  end

  # An agent that is too old, or does not carry out the action, is not sent it (`Svmm.AgentCompat`).
  defp check_agent(action, agent_id),
    do: Svmm.AgentCompat.check(agent_id, Svmm.Topology.get_connection(agent_id), action)

  # An agent only knows the VMs of its own host. An image on shared storage (NFS) may be a disk
  # of a VM on another host, which the server alone can see: refuse what would corrupt it.
  defp check_shared_storage(:delete_volume, agent_id, %{pool: pool, name: name}, _vms),
    do: Svmm.Storage.check_delete(agent_id, pool, name)

  defp check_shared_storage(
         :change_disk,
         agent_id,
         %{op: :add, pool: pool, volume: volume} = p,
         _vms
       )
       when pool != "" and volume != "",
       do: Svmm.Storage.check_attach(agent_id, pool, volume, p)

  defp check_shared_storage(:change_disk, agent_id, %{op: :remove, delete_image: true} = p, vms) do
    disks = for d <- vm_disks(agent_id, p, vms), d.target == p[:target], do: d
    Svmm.Storage.check_delete_disks(agent_id, disks, vms)
  end

  defp check_shared_storage(:delete_vm, agent_id, p, vms) do
    paths = p[:remove_paths] || []
    # Without paths the agent deletes the disks the VM owns.
    all? = paths == [] and p[:remove_storage] == true
    own? = &(all? and &1.device == "disk" and not &1.readonly? and not &1.shareable?)
    disks = for d <- vm_disks(agent_id, p, vms), d.source in paths or own?.(d), do: d
    Svmm.Storage.check_delete_disks(agent_id, disks, vms)
  end

  defp check_shared_storage(
         :pool_action,
         agent_id,
         %{op: :delete, delete_volumes: true} = p,
         vms
       ),
       do: Svmm.Storage.check_delete_pool(agent_id, p[:name], vms)

  defp check_shared_storage(_action, _agent_id, _params, _vms), do: :ok

  defp vm_disks(agent_id, params, vms) do
    case Enum.find(vms, &(&1.agent_id == agent_id and &1.uuid == params[:vm_uuid])) do
      nil -> []
      vm -> Svmm.VmActions.file_disks(vm)
    end
  end

  # A new tuning must not take what another VM of the host holds: its pinned CPUs, or more huge
  # pages than the host reserves for all of them (`Svmm.HostClaims`). The VM's own devices stay.
  defp check_claims(:change_vm_settings, agent_id, %{tuning: tuning} = params, vms)
       when is_map(tuning) do
    with %{} = vm <- Enum.find(vms, &(&1.agent_id == agent_id and &1.uuid == params.vm_uuid)),
         %{} = host <- Enum.find(Inventory.list_hosts(), &(&1.uuid == vm.host_uuid)) do
      own = Svmm.HostClaims.from_xml(vm.xml)
      memory = Map.get(params, :memory_bytes) || vm.memory_bytes
      claim = %{Svmm.HostClaims.from_request(tuning, memory) | devices: own.devices}

      holders =
        Map.get(Svmm.HostClaims.by_host(vms, [], except: {agent_id, vm.uuid}), host.uuid, [])

      case Svmm.HostClaims.conflicts(host, holders, claim) do
        [] -> :ok
        [{_kind, text} | _] -> {:error, {:resources_taken, text}}
      end
    else
      _ -> :ok
    end
  end

  defp check_claims(_action, _agent_id, _params, _vms), do: :ok

  @doc """
  Creates a VM, choosing the host. `source` is `{:xml, xml}` (define from raw libvirt
  XML) or `{:spec, spec}` (a normalized `Svmm.Agents.VmSpec` the agent builds the XML
  from).

  Options: `:host_uuid` (the operator's choice; otherwise the scheduler picks, see
  `SvmmScheduler.Placement.choose_host/4`), `:cluster_id` (restrict automatic choice)
  and `:start` (start the VM once defined, default `false`).

  The VM's memory, and what it holds exclusively (pinned CPUs, huge pages, PCI devices,
  `Svmm.HostClaims`), are held on the chosen host until the VM shows up in the inventory
  (`SvmmScheduler.Reservations`), and counted as used by the next placements. A spec's
  `host_devices` and `device_requests` become the PCI addresses of the chosen host, each IOMMU
  group whole (`Svmm.Passthrough`), before the spec is sent. A raw XML's pinned CPUs, huge pages and
  `<hostdev>` devices are checked the same way.

  Returns the command to follow and where it went. When the command succeeds its
  result data carries `vm_uuid` and `name`; a failure to *start* still reports them,
  because the VM exists by then.
  """
  @spec create_vm({:xml, String.t()} | {:spec, map()}, keyword()) ::
          {:ok, %{id: String.t(), agent_id: String.t(), host_uuid: String.t()}}
          | {:error, reason()}
  def create_vm(source, opts \\ []) do
    start = Keyword.get(opts, :start, false)

    {action, params, memory, tuning} =
      case source do
        {:xml, xml} ->
          {:define_vm, %{xml: xml, start: start, new: true}, 0, nil}

        {:spec, spec} ->
          {:create_vm, %{spec: spec, start: start}, Map.get(spec, :memory_bytes, 0),
           Map.get(spec, :tuning)}
      end

    {addresses, requests} = device_wishes(source)
    devices? = Svmm.Passthrough.wanted?(addresses, requests)

    opts =
      opts
      |> Keyword.put(:needs_system, VmTuning.needs_system?(tuning) or devices?)
      |> Keyword.put(:needs_vhostmd, !!(tuning && tuning.vhostmd))
      |> Keyword.put(:hugepage_kib, (tuning && tuning.hugepage_kib) || 0)
      |> Keyword.put(:tuning, tuning)
      |> Keyword.put(:host_devices, addresses)
      |> Keyword.put(:device_requests, requests)
      |> put_xml_claim(source)

    # Placing and holding the memory happen in one call, so two quick creates do not both
    # read the same stale inventory. `vms` is the snapshot the holds were pruned with.
    Reservations.reserve(memory, fn reserved, vms, pending ->
      opts = opts |> Keyword.put(:reserved, reserved) |> Keyword.put(:pending_claims, pending)

      with {:ok, %{agent_id: agent_id, host_uuid: host_uuid} = placed} <-
             Placement.choose_host(memory, Inventory.list_hosts(), vms, opts),
           params = with_devices(params, placed),
           {:ok, id} <- Agents.command(agent_id, action, params) do
        {:ok, %{id: id, agent_id: agent_id, host_uuid: host_uuid, claim: placed.claim}}
      end
    end)
    |> drop_claim()
  end

  defp device_wishes({:spec, spec}),
    do: {Map.get(spec, :host_devices, []), Map.get(spec, :device_requests, [])}

  defp device_wishes(_xml), do: {[], []}

  # A raw XML is placed with what its definition holds (it has no tuning map).
  defp put_xml_claim(opts, {:xml, xml}),
    do: Keyword.put(opts, :claim, Svmm.HostClaims.from_xml(xml))

  defp put_xml_claim(opts, _spec), do: opts

  # The spec goes to the agent with the addresses of the host chosen, the groups completed.
  defp with_devices(%{spec: spec} = params, %{host_devices: devices}),
    do: %{params | spec: Map.put(spec, :host_devices, devices)}

  defp with_devices(params, _placed), do: params

  defp drop_claim({:ok, result}), do: {:ok, Map.delete(result, :claim)}
  defp drop_claim(other), do: other

  @doc """
  Opens a VNC console to a VM for `owner` (the user who will watch it).

  Places the work like any other action (the VM's own agent, over a system
  connection), creates the console session and sends the agent its key. Returns
  the session `id` for the browser side to attach to (`Svmm.Console.attach_browser/3`)
  and the command to follow: the agent answers it with an error when the VM is off
  or has no console it may relay.

  Options: `:owner` (required), `:kind` (`:vnc`, the default, or `:serial`) and `:agent_id`
  (pin the connection).
  """
  @spec open_console(String.t(), keyword()) ::
          {:ok, %{session_id: String.t(), command_id: String.t(), agent_id: String.t()}}
          | {:error, reason()}
  def open_console(vm_uuid, opts) when is_binary(vm_uuid) do
    owner = Keyword.fetch!(opts, :owner)
    params = %{vm_uuid: vm_uuid, kind: Keyword.get(opts, :kind, :vnc)}

    with {:ok, agent_id} <-
           Placement.target(:open_console, params, opts[:agent_id], Inventory.list_vms()),
         {:ok, session} <-
           Console.create(%{
             agent_id: agent_id,
             vm_uuid: vm_uuid,
             owner: owner,
             kind: params.kind
           }) do
      case Agents.command(
             agent_id,
             :open_console,
             Map.put(params, :session_key, session.agent_key)
           ) do
        {:ok, command_id} ->
          {:ok, %{session_id: session.id, command_id: command_id, agent_id: agent_id}}

        {:error, _reason} = error ->
          # Nothing reached the agent: do not leave a session waiting for it.
          Console.close(session.id)
          error
      end
    end
  end
end
