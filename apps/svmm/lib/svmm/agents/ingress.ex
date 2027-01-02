defmodule Svmm.Agents.Ingress do
  @moduledoc """
  Single entry point for all inbound agent events regardless of wire protocol.

  For each event it updates the two state layers and then broadcasts the event on
  the `"agents"` topic (the routine kinds, see `routine_kinds/0`, only on the topic of their agent, `agent_topic/1`):

    * **runtime** (in memory): `Svmm.Agents.Registry` (`last_seen`, liveness) and
      `Svmm.Agents.VmStates` (VM power state) and `Svmm.Agents.VmUsage` and
      `Svmm.Agents.HostUsage` (CPU and memory use);
    * **topology** (persistent): `Svmm.Topology` (hosts, connections, VM definitions
      with XML). It is written only when something in it actually changed.

  Event kinds and payloads (adapters build these from their wire format):

    * `:heartbeat` - `%{agent_version, sent_at}`
    * `:registration` - `%{connection_type: :system | :session | :unknown, user, agent_version, proto_version, supported_commands,
      libvirt_status: :ok | :unavailable, libvirt_error, host: nil (libvirt down) | %{uuid, hostname, os: %{name, version, kernel, id, version_id}, cpu_model, cpu_generation, cpu_vendor, cpu_count,
      memory_bytes, nics: [%{name, mac, link_up, addresses}],
      capabilities: %{libvirt_version, hypervisor_type, hypervisor_version, hardware_virtualization,
      max_vcpus, guest_architectures, available_tools, tuned_profile, image_formats, vhostmd}}}`
    * `:vm` - `%{change: :added | :modified | :removed, uuid, name, state, vcpus,
      memory_bytes, xml, observed_at, autostart (nil: unknown), persistent (nil: unknown),
      inactive_xml (the saved definition, only when it differs from `xml`), max_memory_bytes,
      current_memory_bytes, online_vcpus, max_vcpus, snapshot_count}`
    * `:goodbye` - `%{reason: :reboot | :poweroff | :maintenance | :agent_restart | :unspecified,
      message, expected_seconds}`; the agent is closing the stream on purpose. Kept on the agent in
      `Svmm.Agents.Registry` until its next heartbeat or registration
    * `:vm_snapshots` - `%{vm_uuid, snapshots: [%{name, parent, description, state, created_at,
      current, kind, memory}]}`, every snapshot of one VM; kept in `Svmm.Agents.VmSnapshots`
    * `:vm_sync_complete` - `%{vm_uuids: [String.t()]}`
    * `:host_resources` - `%{networks: [map()], pools: [map()], devices: [map()], interfaces: [map()], topology: nil | map()}`, the
      connection's virtual networks (with DHCP range, domain, IPv6, static hosts and leases) and storage pools,
      the host's PCI devices (with `assignable`), its own network interfaces and its CPU/NUMA/huge-page `topology`; kept in `Svmm.Agents.HostResources`
    * `:vm_addresses` - `%{vms: [%{vm_uuid, interfaces: [%{name, mac, addresses: [%{ip, prefix, family,
      source: "agent" | "lease" | "arp"}]}]}]}`, the IPs of the running VMs; kept in `Svmm.Agents.VmAddresses`
    * `:vm_usage` - `%{samples: [%{vm_uuid, observed_at, vcpus, cpu_time_ns, memory_total_bytes,
      memory_used_bytes (nil when unknown)}]}`, one per running VM; kept in `Svmm.Agents.VmUsage`
    * `:host_usage` - `%{observed_at, cpu_total_ns, cpu_idle_ns, memory_total_bytes,
      memory_available_bytes}`, the whole host; kept in `Svmm.Agents.HostUsage`
    * `:command_result` - `%{command_id, status: :ok | :error, error_code, message, data}`;
      completes the pending command in `Svmm.Agents.Commands`
    * `:command_progress` - `%{command_id, step, message, percent (nil when unknown), bytes_done,
      bytes_total, step_index, step_count}`; recorded on the pending command in
      `Svmm.Agents.Commands`. Not broadcast on the `"agents"` topic: it can come several times a
      second and pages that follow that topic would reload each time; the command's own topic carries it
  """
  require Logger

  alias Svmm.Agents.{
    Commands,
    Event,
    HostResources,
    HostUsage,
    PoolVolumes,
    Registry,
    VmAddresses,
    VmSnapshots,
    VmStates,
    VmUsage
  }

  alias Svmm.Topology

  @spec handle(Event.t()) :: :ok
  def handle(%Event{kind: :registration} = ev) do
    _ = register(ev, fn -> :ok end)
    :ok
  end

  def handle(%Event{} = ev) do
    now = ev.received_at || DateTime.utc_now()
    Registry.touch_at(ev.agent_id, registry_metadata(ev), now)

    if refused_claim?(ev) do
      Logger.debug("Dropping #{ev.kind} from #{ev.agent_id}: its host claim was refused")
    else
      store(ev, now)
      broadcast(ev)
    end

    :ok
  end

  @doc """
  Takes a registration. `accepted` runs once the topology took it and before anybody is told, so
  that whoever reacts to it can already send the agent a command. One that is refused changes
  nothing of what the runtime layer knows of the agent. The options are those of
  `Svmm.Topology.register/4`.
  """
  @spec register(Event.t(), (-> term()), alive_elsewhere?: boolean()) ::
          :ok | {:error, :invalid_registration | :host_claimed | :identity_changed}
  def register(%Event{kind: :registration, agent_id: id} = ev, accepted, opts \\ []) do
    now = ev.received_at || DateTime.utc_now()
    before = Topology.refusals(id)

    case Topology.register(id, ev.payload, now, opts) do
      :ok ->
        accepted.()
        Registry.touch_at(id, registry_metadata(ev), now)
        Registry.clear_goodbye(id)
        broadcast(ev)

      {:error, reason} = error ->
        # The agent keeps trying: only the first time says something.
        if reason == :invalid_registration or Topology.refusals(id) != before,
          do: report_refused(reason, id, ev.payload)

        error
    end
  end

  # An agent that claimed a host that belongs to another agent says nothing about that host or its
  # VMs (see `Svmm.Topology.register/4`). Its connection is closed too (`Svmm.Grpc.AgentServer`).
  defp refused_claim?(%Event{kind: kind, agent_id: agent_id})
       when kind in [:vm, :vm_sync_complete, :host_resources, :host_usage],
       do: Topology.refused?(agent_id)

  defp refused_claim?(_event), do: false

  # Every agent sends these all the time and they change nothing a list shows, so they are not
  # sent to everybody: a page that is about one agent subscribes to `agent_topic/1`.
  @routine [:heartbeat, :vm_usage, :host_usage, :vm_addresses, :host_resources]

  @doc "The event kinds every agent sends all the time (broadcast on `agent_topic/1` only)."
  @spec routine_kinds() :: [atom()]
  def routine_kinds, do: @routine

  @doc "The PubSub topic of one agent: all its events, routine ones included."
  @spec agent_topic(String.t()) :: String.t()
  def agent_topic(agent_id), do: "agent:" <> agent_id

  defp broadcast(%Event{kind: :command_progress}), do: :ok

  defp broadcast(%Event{kind: kind, agent_id: agent_id} = ev) do
    Phoenix.PubSub.broadcast(Svmm.PubSub, agent_topic(agent_id), ev)
    if kind not in @routine, do: Phoenix.PubSub.broadcast(Svmm.PubSub, "agents", ev)
    :ok
  end

  # Large payloads (XML, hardware) belong in the topology, not in the in-memory registry.
  defp registry_metadata(%Event{kind: kind})
       when kind in [
              :vm,
              :vm_sync_complete,
              :vm_usage,
              :host_usage,
              :host_resources,
              :vm_addresses,
              :pool_volumes,
              :vm_snapshots,
              :goodbye,
              :command_result,
              :command_progress
            ],
       do: %{}

  defp registry_metadata(%Event{kind: :registration, payload: payload}),
    do: Map.take(payload, [:agent_version, :connection_type, :user])

  defp registry_metadata(%Event{payload: payload}), do: payload

  @doc """
  Another machine, the host of the registration `payload`, connected with the id of an agent. It is
  logged and shown to the administrators, once: the machine keeps trying. While the agent is
  connected (`agent: :connected`) nothing of it changes. When it is `:away`, the claim waits for an
  administrator, as after a reinstall. What the runtime layer knows of the agent stays either way.
  """
  @spec copy_refused(String.t(), map(), agent: :connected | :away) :: :ok
  def copy_refused(agent_id, %{host: %{uuid: uuid}} = payload, agent: where) do
    before = Topology.refusals(agent_id)

    if where == :connected,
      do: Topology.note_refusal(agent_id, payload),
      else: Topology.register(agent_id, payload, DateTime.utc_now())

    if Topology.refusals(agent_id) != before, do: report_copy(agent_id, uuid)
    :ok
  end

  @doc "Records that the session agent of `conn` was disconnected because `system` came."
  @spec session_closed(Topology.connection(), String.t()) :: :ok
  def session_closed(%{agent_id: agent_id, host_uuid: host} = conn, system) do
    Svmm.Audit.record(%{
      actor: agent_id,
      via: :none,
      action: "agent.session_closed",
      target: host,
      outcome: :denied,
      detail: %{agent_id: agent_id, user: conn.user, system_agent: system}
    })

    :ok
  end

  defp report_copy(agent_id, host) do
    bound = Topology.bound_host(agent_id)

    Logger.warning(
      "Refused #{agent_id}: duplicate agent id or certificate, it belongs to the host #{bound} " <>
        "and was used by the host #{host}"
    )

    Svmm.Audit.record(%{
      actor: agent_id,
      via: :none,
      action: "agent.identity_changed",
      target: host,
      outcome: :denied,
      detail: %{
        agent_id: agent_id,
        claimed_host: host,
        bound_host: bound,
        duplicate: "agent id or certificate"
      }
    })
  end

  defp report_refused(:identity_changed, agent_id, %{host: %{uuid: uuid}}),
    do: report_copy(agent_id, uuid)

  defp report_refused(:host_claimed, agent_id, %{host: %{uuid: uuid}}) do
    Logger.warning("Refused #{agent_id}: duplicate host UUID, #{uuid} belongs to another agent")

    Svmm.Audit.record(%{
      actor: agent_id,
      via: :none,
      action: "agent.host_claim_refused",
      target: uuid,
      outcome: :denied,
      detail: %{agent_id: agent_id, duplicate: "host UUID"}
    })
  end

  defp report_refused(reason, agent_id, _payload),
    do: Logger.warning("Bad registration from #{agent_id}: #{inspect(reason)}")

  defp store(%Event{kind: :heartbeat} = ev, _now) do
    Registry.clear_goodbye(ev.agent_id)
  end

  defp store(%Event{kind: :goodbye} = ev, now) do
    Registry.put_goodbye(
      ev.agent_id,
      Map.take(ev.payload, [:reason, :message, :expected_seconds]),
      now
    )
  end

  defp store(%Event{kind: :vm_snapshots, payload: payload} = ev, _now),
    do: VmSnapshots.put(ev.agent_id, payload)

  defp store(%Event{kind: :vm, payload: %{change: :removed, uuid: uuid}} = ev, _now)
       when is_binary(uuid) and uuid != "" do
    Topology.delete_vm(ev.agent_id, uuid)
    VmSnapshots.delete(ev.agent_id, uuid)
    Svmm.Workloads.unmark(uuid)
    VmStates.delete(ev.agent_id, uuid)
    VmUsage.delete(ev.agent_id, uuid)
  end

  defp store(%Event{kind: :vm} = ev, now) do
    case Topology.put_vm(ev.agent_id, ev.payload, now) do
      {:ok, _} ->
        VmStates.put(ev.agent_id, ev.payload.uuid, Map.get(ev.payload, :state, :unknown))

      {:error, reason} ->
        Logger.warning("Bad VM event from #{ev.agent_id}: #{inspect(reason)}")
    end
  end

  defp store(%Event{kind: :vm_sync_complete} = ev, _now) do
    uuids = Map.get(ev.payload, :vm_uuids, [])
    Topology.sync_vms(ev.agent_id, uuids)
    VmStates.sync(ev.agent_id, uuids)
    VmSnapshots.sync(ev.agent_id, uuids)
  end

  defp store(%Event{kind: :vm_usage, payload: %{samples: samples}} = ev, now),
    do: VmUsage.put_samples(ev.agent_id, samples, now)

  defp store(%Event{kind: :host_usage, payload: payload} = ev, now),
    do: HostUsage.put(ev.agent_id, payload, now)

  defp store(%Event{kind: :host_resources, payload: payload} = ev, now),
    do: HostResources.put(ev.agent_id, payload, now)

  defp store(%Event{kind: :vm_addresses, payload: payload} = ev, now),
    do: VmAddresses.put(ev.agent_id, payload, now)

  defp store(%Event{kind: :pool_volumes, payload: payload} = ev, now),
    do: PoolVolumes.put(ev.agent_id, payload, now)

  defp store(%Event{kind: :command_progress} = ev, _now) do
    {id, progress} = Map.pop(ev.payload, :command_id)

    case Commands.progress(id, ev.agent_id, progress) do
      :ok -> :ok
      # A late report for a command that is over, or one that is not ours: nothing to keep.
      {:error, reason} -> Logger.debug("Ignoring progress for #{inspect(id)}: #{reason}")
    end
  end

  defp store(%Event{kind: :command_result} = ev, _now) do
    %{command_id: id} = ev.payload

    case Commands.complete(id, ev.agent_id, ev.payload) do
      :ok ->
        mark_created(ev)
        :ok

      {:error, reason} ->
        Logger.warning(
          "Ignoring result for command #{inspect(id)} from #{ev.agent_id}: #{reason}"
        )
    end
  end

  defp store(%Event{}, _now), do: :ok

  # A VM SVMM made is managed from its first minute, whatever else happens to its records.
  defp mark_created(%Event{payload: %{status: :ok, command_id: id} = payload} = ev) do
    with %{action: action, params: params} <- Commands.get(id),
         true <-
           action in [:create_vm, :clone_vm] or (action == :define_vm and params[:new] == true),
         uuid when is_binary(uuid) and uuid != "" <- get_in(payload, [:data, "vm_uuid"]) do
      Svmm.Workloads.mark(uuid, :created, agent_id: ev.agent_id)
    else
      _ -> :ok
    end
  end

  defp mark_created(_ev), do: :ok
end
