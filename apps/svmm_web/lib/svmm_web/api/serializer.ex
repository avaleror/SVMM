defmodule SvmmWeb.API.Serializer do
  @moduledoc "The JSON shape of the REST API: explicit fields, so internals do not leak."

  @doc "A cluster, with the counts of `Svmm.Inventory.cluster_summaries/0` when given."
  def cluster(cluster, summary \\ nil) do
    base = %{
      id: cluster.id,
      name: cluster.name,
      created_at: cluster.created_at,
      require_vhostmd: Svmm.Topology.require_vhostmd?(cluster)
    }

    if summary,
      do: Map.merge(base, Map.take(summary, [:hosts, :alive_hosts, :vms])),
      else: base
  end

  def host(h) do
    %{
      uuid: h.uuid,
      hostname: h.hostname,
      cluster_id: h.cluster_id,
      cluster_name: h.cluster_name,
      alive: h.alive?,
      last_seen: h.last_seen,
      goodbye: Map.get(h, :goodbye),
      cpu_model: h.cpu_model,
      cpu_generation: Map.get(h, :cpu_generation, ""),
      cpu_vendor: Map.get(h, :cpu_vendor, ""),
      os: Map.get(h, :os, %{}),
      tuned_profile: get_in(h, [:capabilities, :tuned_profile]),
      vhostmd: vhostmd(h),
      capabilities: Map.get(h, :capabilities, %{}),
      cpu_count: h.cpu_count,
      memory_bytes: Map.get(h, :memory_bytes),
      usage: Map.get(h, :usage),
      vm_count: h.vm_count,
      limited_visibility: h.limited_visibility?,
      connections: Enum.map(h.connections, &connection/1)
    }
  end

  # `status` is ready, not_ready or unknown (the agent does not report it); `problem` says why not.
  defp vhostmd(h) do
    case Svmm.Vhostmd.status(h) do
      :ready -> %{status: "ready", problem: nil}
      :unknown -> %{status: "unknown", problem: nil}
      {:not_ready, _reason, text} -> %{status: "not_ready", problem: text}
    end
  end

  def connection(c) do
    %{
      agent_id: c.agent_id,
      connection_type: c.connection_type,
      alive: c.alive?,
      last_seen: c.last_seen,
      agent_version: Map.get(c, :agent_version),
      # supported, older, newer or unknown: see Svmm.Version.
      version_support: c |> Map.get(:agent_version) |> Svmm.Version.support(),
      # The host this agent claimed and was refused (it belongs to another agent), or nil.
      refused_host_uuid: Map.get(c, :refused_uuid),
      libvirt_status: c.libvirt_status,
      libvirt_error: c.libvirt_error,
      goodbye: Map.get(c, :goodbye),
      resources: c.resources
    }
  end

  @doc "A VM; `detail: true` adds the raw XML and the parsed devices."
  def vm(v, opts \\ []) do
    base = %{
      agent_id: v.agent_id,
      uuid: v.uuid,
      name: v.name,
      state: v.effective_state,
      power_state: v.state,
      vcpus: v.vcpus,
      memory_bytes: v.memory_bytes,
      host_uuid: v.host_uuid,
      host_name: v.host_name,
      cluster_id: v.cluster_id,
      cluster_name: v.cluster_name,
      connection_type: v.connection_type,
      host_alive: v.alive?,
      origin: v.origin,
      origin_source: v.origin_source,
      usage: v.usage,
      # What the agent says about the domain; nil means it did not say.
      autostart: Map.get(v, :autostart),
      persistent: Map.get(v, :persistent),
      max_memory_bytes: zero_nil(Map.get(v, :max_memory_bytes)),
      current_memory_bytes: zero_nil(Map.get(v, :current_memory_bytes)),
      online_vcpus: zero_nil(Map.get(v, :online_vcpus)),
      max_vcpus: zero_nil(Map.get(v, :max_vcpus)),
      snapshot_count: Map.get(v, :snapshot_count, 0),
      # IP addresses found by the guest agent, DHCP lease or ARP; [] when none are known.
      addresses: Svmm.Agents.VmAddresses.get(v.agent_id, v.uuid),
      updated_at: v.updated_at
    }

    if opts[:detail] do
      devices =
        case Svmm.VmDevices.parse(v.xml) do
          {:ok, devices} -> devices
          _ -> nil
        end

      Map.merge(base, %{
        xml: v.xml,
        devices: devices,
        settings: settings(live_xml(v)),
        inactive_xml: Map.get(v, :inactive_xml, ""),
        pending_changes: Svmm.VmSettings.pending(live_xml(v), Map.get(v, :inactive_xml)),
        # Pinned to its host or cluster-managed, why, and what it holds there (CPUs, huge pages,
        # PCI devices): Svmm.PlacementMode.
        placement: Svmm.PlacementMode.of(v.xml),
        snapshots: Svmm.Agents.VmSnapshots.get(v.agent_id, v.uuid)
      })
    else
      base
    end
  end

  defp live_xml(v), do: Map.get(v, :live_xml) || v.xml

  defp settings(xml) do
    case Svmm.VmSettings.parse(xml) do
      {:ok, settings} -> settings
      _ -> nil
    end
  end

  defp zero_nil(0), do: nil
  defp zero_nil(n), do: n

  @doc "Disks, shared directories or interfaces read from the XML, with `readonly?` written as `readonly`."
  def devices(list) when is_list(list) do
    for device <- list do
      Map.new(device, fn {key, value} ->
        {key |> to_string() |> String.trim_trailing("?"), value}
      end)
    end
  end

  def volumes(pool, report) do
    %{
      pool: pool,
      reported_at: report.reported_at,
      truncated: report.truncated,
      volumes: report.volumes
    }
  end

  def command(c) do
    %{
      id: c.id,
      agent_id: c.agent_id,
      action: c.action,
      status: c.status,
      result: c.result,
      progress: c.progress,
      sent_at: c.sent_at,
      completed_at: c.completed_at
    }
  end

  def user(u), do: %{username: u.username, roles: u.roles, clusters: u.clusters}

  def token(t) do
    Map.take(t, [:id, :username, :name, :role, :created_at, :expires_at, :last_used_at])
  end

  def audit(e), do: e
end
