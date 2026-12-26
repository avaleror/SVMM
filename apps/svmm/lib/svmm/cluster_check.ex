defmodule Svmm.ClusterCheck do
  @moduledoc """
  Does the cluster's networking and storage add up?

  A VM can only start, or move, on a host that has the network and the storage it uses. With
  SVMM that is checked once for the whole cluster instead of host by host: the virtual
  networks, bridges and storage pools every host reported are compared with each other and
  with what the VMs use.

  `check/2` is a pure function over the hosts and VMs of `Svmm.Inventory`; `for_cluster/2`
  reads them. The result is a list of findings, worst first:

      %{severity: :error | :warning | :info, kind: atom(), subject: String.t(),
        message: String.t(), hosts: [host_uuid]}

  `:error` means something that will fail (a VM that cannot start where it should), `:warning`
  something that is probably wrong or about to be, `:info` something worth knowing.

  Only what each host's *system* connection reports counts: a session connection sees the
  networks and pools of one user, not of the machine. A host that has not reported yet is a
  finding of its own, not an assumption that it has nothing.
  """

  alias Svmm.Inventory
  alias Svmm.VmDevices

  @type finding :: %{
          severity: :error | :warning | :info,
          kind: atom(),
          subject: String.t(),
          message: String.t(),
          hosts: [String.t()]
        }

  # A pool with less free space than this share of its capacity is a warning, half of it an error.
  @low_free 0.10
  @default_cluster Svmm.Topology.default_cluster_id()

  @doc "The findings of a cluster, computed from the current inventory."
  @spec for_cluster(String.t(), DateTime.t()) :: [finding()]
  def for_cluster(cluster_id, now \\ DateTime.utc_now())

  # The Default cluster is a waiting room, not a cluster: its hosts need not agree on anything.
  def for_cluster(cluster_id, _now) when cluster_id == @default_cluster, do: []

  def for_cluster(cluster_id, now) do
    hosts = Enum.filter(Inventory.list_hosts(now), &(&1.cluster_id == cluster_id))

    require_vhostmd =
      case Inventory.get_cluster(cluster_id) do
        nil -> true
        cluster -> Svmm.Topology.require_vhostmd?(cluster)
      end

    run(hosts, now, require_vhostmd: require_vhostmd)
  end

  @storage_kinds [:pool_space, :pool_overcommit, :pool_inactive]

  @doc """
  The storage findings of one host (pools that are nearly full, over-committed or inactive), for
  the host's own page. `[]` for an unknown host.
  """
  @spec for_host(String.t(), DateTime.t()) :: [finding()]
  def for_host(host_uuid, now \\ DateTime.utc_now()) do
    case Inventory.get_host(host_uuid, now) do
      nil -> []
      host -> host |> List.wrap() |> run(now) |> Enum.filter(&(&1.kind in @storage_kinds))
    end
  end

  defp run(hosts, now, opts \\ []) do
    uuids = MapSet.new(hosts, & &1.uuid)
    vms = Enum.filter(Inventory.list_vms(now), &MapSet.member?(uuids, &1.host_uuid))
    check(hosts, vms, runtime(hosts, vms, now) ++ opts)
  end

  defp runtime(hosts, vms, now) do
    ips =
      Map.new(
        vms,
        &{{&1.agent_id, &1.uuid}, Svmm.Agents.VmAddresses.ips(&1.agent_id, &1.uuid, now)}
      )

    volumes =
      for h <- Enum.map(hosts, &host_view/1),
          h.reported?,
          p <- h.pools,
          %{volumes: vols} <- [Svmm.Agents.PoolVolumes.get(h.agent_id, p.name)],
          into: %{},
          do: {{h.agent_id, p.name}, vols}

    [ips: ips, volumes: volumes]
  end

  @doc "The findings for these host and VM views (see `Svmm.Inventory`)."
  @typedoc """
  What only the runtime knows: `ips` (`{agent_id, vm_uuid}` => the addresses the guest reported) and
  `volumes` (`{agent_id, pool}` => the volumes listed so far, see `Svmm.Agents.PoolVolumes`).
  `require_vhostmd` (default `true`) is the setting of the cluster: whether a host without vhostmd
  is an error.
  """
  @type runtime :: [ips: map(), volumes: map(), require_vhostmd: boolean()]

  @spec check([map()], [map()], runtime()) :: [finding()]
  def check(hosts, vms, runtime \\ []) do
    ips = Keyword.get(runtime, :ips, %{})
    volumes = Keyword.get(runtime, :volumes, %{})
    views = Enum.map(hosts, &host_view/1)
    reported = Enum.filter(views, & &1.reported?)
    uses = vm_uses(vms)

    (not_reported(views) ++
       Svmm.ClusterCompat.check(hosts,
         require_vhostmd: Keyword.get(runtime, :require_vhostmd, true)
       ) ++
       network_findings(reported, uses) ++
       bridge_findings(reported, uses) ++
       pool_findings(reported) ++
       overcommit_findings(reported, volumes) ++
       local_storage_findings(reported, uses) ++
       duplicate_mac_findings(uses) ++
       duplicate_ip_findings(vms, ips))
    |> Enum.sort_by(&{severity_rank(&1.severity), &1.kind, &1.subject})
  end

  @doc """
  Why a VM could not run on the other hosts of its cluster, from what they reported:
  `:local_storage` (every disk is on storage only its host has) and `:missing_network` (a virtual
  network or bridge it uses is absent from a host that reported). `view` is the VM's host and
  `others` the other hosts of the cluster, both as `host_view/1`; a host that has not reported is
  not counted against the VM. With no other host there is nowhere to move to, so no reason.
  """
  @spec vm_blockers(map(), map(), [map()]) :: [:local_storage | :missing_network]
  def vm_blockers(vm, view, others) do
    others = Enum.filter(others, & &1.reported?)

    if others == [] do
      []
    else
      [use] = vm_uses([vm])

      local? = use.disks != [] and Enum.all?(use.disks, &local_path?(view.pools, &1))

      missing_net? =
        Enum.any?(others, fn o ->
          names = MapSet.new(o.networks, & &1.name)

          bridges =
            o.interfaces |> Enum.filter(&(&1.kind == "bridge")) |> MapSet.new(& &1.name)

          not MapSet.subset?(MapSet.new(use.networks), names) or
            (o.interfaces != [] and not MapSet.subset?(MapSet.new(use.bridges), bridges))
        end)

      Enum.filter([local? && :local_storage, missing_net? && :missing_network], & &1)
    end
  end

  defp severity_rank(:error), do: 0
  defp severity_rank(:warning), do: 1
  defp severity_rank(:info), do: 2

  # --- what each host reports ---

  @doc """
  What a host reported through its system connection: `%{uuid, name, alive?, reported?, agent_id,
  networks, pools, interfaces}`. A host that has not reported has `reported?: false` and no lists.
  """
  @spec host_view(map()) :: map()
  def host_view(host) do
    conn =
      host.connections
      |> Enum.filter(&(&1.connection_type == :system and &1.resources != nil))
      |> Enum.sort_by(&{not &1.alive?, &1.agent_id})
      |> List.first()

    res = (conn && conn.resources) || %{}

    %{
      uuid: host.uuid,
      name: host_name(host),
      agent_id: conn && conn.agent_id,
      alive?: host.alive?,
      reported?: conn != nil,
      networks: Map.get(res, :networks, []),
      pools: Map.get(res, :pools, []),
      interfaces: Map.get(res, :interfaces, [])
    }
  end

  defp host_name(host) do
    case Map.get(host, :hostname) do
      name when name in [nil, ""] -> host.uuid
      name -> name
    end
  end

  defp not_reported(views) do
    for %{reported?: false} = v <- views do
      finding(
        :warning,
        :not_reported,
        v.name,
        "#{v.name} has not reported its networks and storage through a system connection, so it cannot be checked.",
        [v.uuid]
      )
    end
  end

  # --- what the VMs use ---

  # %{vm, macs, networks: [name], bridges: [name], disks: [path]}
  defp vm_uses(vms) do
    Enum.map(vms, fn vm ->
      {nics, disks} =
        case VmDevices.parse(vm.xml) do
          {:ok, d} -> {d.interfaces, d.disks}
          _ -> {[], []}
        end

      %{
        vm: vm,
        macs: for(n <- nics, n.mac not in [nil, ""], do: String.downcase(n.mac)),
        networks: for(n <- nics, n.type == "network", n.source != "", do: n.source),
        bridges: for(n <- nics, n.type == "bridge", n.source != "", do: n.source),
        disks: for(d <- disks, d.source != "", do: d.source)
      }
    end)
  end

  # --- addresses ---

  # Two VMs with one MAC on the same layer 2 network lose packets. Whether they share a network
  # is not known here, so this is a warning to look at, not an error.
  defp duplicate_mac_findings(uses) do
    uses
    |> Enum.flat_map(fn u -> for mac <- u.macs, do: {mac, u.vm} end)
    |> clashes()
    |> Enum.map(fn {mac, vms} ->
      finding(
        :warning,
        :duplicate_mac,
        mac,
        "MAC #{mac} is used by #{vm_names(vms)}.",
        vms |> Enum.map(& &1.host_uuid) |> Enum.uniq()
      )
    end)
  end

  # IPs the guests reported. A session connection's user-mode network is private to its VM, and
  # loopback and link-local addresses repeat everywhere: neither counts.
  defp duplicate_ip_findings(vms, ips) do
    vms
    |> Enum.reject(&(Map.get(&1, :connection_type) == :session))
    |> Enum.flat_map(fn vm ->
      for ip <- Map.get(ips, {vm[:agent_id], vm[:uuid]}, []), routable?(ip), do: {ip, vm}
    end)
    |> clashes()
    |> Enum.map(fn {ip, vms} ->
      finding(
        :warning,
        :duplicate_ip,
        ip,
        "Address #{ip} is reported by #{vm_names(vms)}.",
        vms |> Enum.map(& &1.host_uuid) |> Enum.uniq()
      )
    end)
  end

  # [{key, vm}] -> [{key, [vm, ...]}] for the keys of two or more different VMs.
  defp clashes(pairs) do
    pairs
    |> Enum.uniq_by(fn {key, vm} -> {key, vm[:agent_id], vm[:uuid]} end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_key, vms} -> length(vms) > 1 end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp routable?(ip) do
    not (String.starts_with?(ip, ["127.", "169.254."]) or String.downcase(ip) in ["::1"] or
           String.starts_with?(String.downcase(ip), "fe80:"))
  end

  defp vm_names(vms), do: vms |> Enum.map(& &1.name) |> Enum.sort() |> Enum.join(", ")

  # --- virtual networks ---

  defp network_findings(views, uses) do
    names = views |> Enum.flat_map(& &1.networks) |> Enum.map(& &1.name) |> Enum.uniq()

    # A network a VM uses that no host defines is also missing: it is a host-by-host fact.
    wanted = uses |> Enum.flat_map(& &1.networks) |> Enum.uniq()

    Enum.flat_map(Enum.uniq(names ++ wanted), fn name ->
      having = for v <- views, n <- v.networks, n.name == name, do: {v, n}
      missing = views -- Enum.map(having, &elem(&1, 0))

      missing_findings(name, missing, having, uses) ++
        mismatch_findings(name, having) ++
        inactive_findings(name, having, uses)
    end)
  end

  defp missing_findings(_name, [], _having, _uses), do: []

  defp missing_findings(name, missing, having, uses) do
    stuck = vms_using(uses, :networks, name, missing)

    base =
      finding(
        if(stuck == [], do: :warning, else: :error),
        :network_missing,
        name,
        "Network #{name} is not defined on #{names(missing)}" <>
          if(having == [], do: ".", else: ", but is on #{names(Enum.map(having, &elem(&1, 0)))}.") <>
          stuck_text(stuck),
        Enum.map(missing, & &1.uuid)
      )

    [base]
  end

  defp mismatch_findings(name, having) do
    for {key, label} <- [forward_mode: "mode", address: "address", bridge: "bridge name"],
        values = having |> Enum.map(fn {_v, n} -> Map.get(n, key, "") end) |> Enum.uniq(),
        length(values) > 1 do
      by_value =
        having
        |> Enum.group_by(fn {_v, n} -> Map.get(n, key, "") end, fn {v, _n} -> v.name end)
        |> Enum.map_join("; ", fn {value, hosts} ->
          "#{show(value)} on #{Enum.join(hosts, ", ")}"
        end)

      finding(
        # A different bridge name is harmless for a NAT network; a different address is not.
        if(key == :bridge, do: :info, else: :warning),
        :network_differs,
        name,
        "Network #{name} has a different #{label} per host: #{by_value}.",
        Enum.map(having, fn {v, _n} -> v.uuid end)
      )
    end
  end

  defp inactive_findings(name, having, uses) do
    for {v, n} <- having, not n.active do
      stuck = vms_using(uses, :networks, name, [v])

      finding(
        if(stuck == [], do: :warning, else: :error),
        :network_inactive,
        name,
        "Network #{name} is not active on #{v.name}." <> stuck_text(stuck),
        [v.uuid]
      )
    end
  end

  # --- host bridges ---

  defp bridge_findings(views, uses) do
    wanted = uses |> Enum.flat_map(& &1.bridges) |> Enum.uniq()

    Enum.flat_map(wanted, &bridge_findings(&1, views, uses))
  end

  defp bridge_findings(bridge, views, uses) do
    present =
      for v <- views, i <- v.interfaces, i.name == bridge and i.kind == "bridge", do: {v, i}

    missing = views -- Enum.map(present, &elem(&1, 0))
    stuck = vms_using(uses, :bridges, bridge, missing)

    bridge_missing(bridge, missing, stuck) ++ bridge_state_findings(bridge, present)
  end

  defp bridge_missing(bridge, missing, stuck) do
    if missing == [] or v_without_interfaces?(missing) do
      []
    else
      [
        finding(
          if(stuck == [], do: :warning, else: :error),
          :bridge_missing,
          bridge,
          "Bridge #{bridge} does not exist on #{names(missing)}." <> stuck_text(stuck),
          Enum.map(missing, & &1.uuid)
        )
      ]
    end
  end

  # An agent that does not report host interfaces tells nothing about bridges.
  defp v_without_interfaces?(views), do: Enum.all?(views, &(&1.interfaces == []))

  defp bridge_state_findings(bridge, present) do
    down =
      for {v, i} <- present, not i.link_up do
        finding(:warning, :bridge_down, bridge, "Bridge #{bridge} is down on #{v.name}.", [v.uuid])
      end

    no_uplink =
      for {v, _i} <- present, not uplink?(v, bridge) do
        finding(
          :warning,
          :bridge_no_uplink,
          bridge,
          "Bridge #{bridge} on #{v.name} has no physical port: its VMs cannot reach VMs on other hosts.",
          [v.uuid]
        )
      end

    mtus = present |> Enum.map(fn {_v, i} -> i.mtu end) |> Enum.reject(&(&1 == 0)) |> Enum.uniq()

    mtu =
      if length(mtus) > 1 do
        [
          finding(
            :warning,
            :bridge_mtu,
            bridge,
            "Bridge #{bridge} has a different MTU per host (#{Enum.join(Enum.sort(mtus), ", ")}): large packets between VMs of different hosts can be dropped.",
            Enum.map(present, fn {v, _i} -> v.uuid end)
          )
        ]
      else
        []
      end

    down ++ no_uplink ++ mtu
  end

  # A bridge has an uplink when a physical interface, bond or VLAN is one of its ports.
  defp uplink?(view, bridge) do
    Enum.any?(view.interfaces, &(&1.master == bridge and &1.kind in ["physical", "bond", "vlan"]))
  end

  # --- storage pools ---

  defp pool_findings(views) do
    names = views |> Enum.flat_map(& &1.pools) |> Enum.map(& &1.name) |> Enum.uniq()

    Enum.flat_map(names, &pool_findings(&1, views))
  end

  defp pool_findings(name, views) do
    having = for v <- views, p <- v.pools, p.name == name, do: {v, p}
    missing = views -- Enum.map(having, &elem(&1, 0))
    shared? = Enum.any?(having, fn {_v, p} -> Svmm.Storage.shared?(p) end)

    pool_missing(name, having, missing, shared?) ++
      pool_mismatch(name, having) ++ pool_state(name, having)
  end

  defp pool_missing(name, having, missing, shared?) do
    if missing != [] and (shared? or length(having) > 1) do
      [
        finding(
          if(shared?, do: :warning, else: :info),
          :pool_missing,
          name,
          "Storage pool #{name} is not defined on #{names(missing)}, but is on #{names(Enum.map(having, &elem(&1, 0)))}." <>
            if(shared?, do: " A VM using it cannot start or move there.", else: ""),
          Enum.map(missing, & &1.uuid)
        )
      ]
    else
      []
    end
  end

  defp pool_mismatch(name, having) do
    for {key, label} <- [type: "type", source: "source", path: "target path"],
        values = having |> Enum.map(fn {_v, p} -> Map.get(p, key, "") end) |> Enum.uniq(),
        length(values) > 1,
        # A directory path may legitimately differ per host when the pool is local.
        key != :path or Enum.any?(having, fn {_v, p} -> Svmm.Storage.shared?(p) end) do
      by_value =
        having
        |> Enum.group_by(fn {_v, p} -> Map.get(p, key, "") end, fn {v, _p} -> v.name end)
        |> Enum.map_join("; ", fn {value, hosts} ->
          "#{show(value)} on #{Enum.join(hosts, ", ")}"
        end)

      finding(
        if(key == :path, do: :warning, else: severity_for(key)),
        :pool_differs,
        name,
        "Storage pool #{name} has a different #{label} per host: #{by_value}.",
        Enum.map(having, fn {v, _p} -> v.uuid end)
      )
    end
  end

  defp severity_for(:type), do: :error
  defp severity_for(:source), do: :error

  defp pool_state(name, having) do
    Enum.flat_map(having, fn {v, p} ->
      inactive =
        if p.active,
          do: [],
          else: [
            finding(
              :warning,
              :pool_inactive,
              name,
              "Storage pool #{name} is not active on #{v.name}.",
              [v.uuid]
            )
          ]

      inactive ++ pool_space(name, v, p)
    end)
  end

  defp pool_space(name, v, p) do
    cap = Map.get(p, :capacity_bytes)
    avail = Map.get(p, :available_bytes)

    if p.active and is_number(cap) and cap > 0 and is_number(avail),
      do: pool_free(name, v, avail / cap),
      else: []
  end

  # Thin images (qcow2, sparse raw) can add up to more than the pool holds: the pool is fine
  # until the guests fill their disks. Only volumes already listed count (see
  # `Svmm.Agents.PoolVolumes`), so a pool nobody opened is not judged.
  defp overcommit_findings(views, volumes) do
    for v <- views,
        p <- v.pools,
        cap = Map.get(p, :capacity_bytes),
        is_number(cap) and cap > 0,
        vols = Map.get(volumes, {v.agent_id, p.name}, []),
        promised = vols |> Enum.map(& &1.capacity_bytes) |> Enum.sum(),
        promised > cap do
      finding(
        :warning,
        :pool_overcommit,
        p.name,
        "Storage pool #{p.name} on #{v.name} is over-committed: its volumes add up to #{gib(promised)} GiB for a capacity of #{gib(cap)} GiB (#{round(promised / cap * 100)}%). It fills up if the guests use their disks.",
        [v.uuid]
      )
    end
  end

  defp gib(bytes), do: Float.round(bytes / 1_073_741_824, 1)

  defp pool_free(name, v, free) do
    cond do
      free < @low_free / 2 ->
        [space_finding(:error, name, v, free)]

      free < @low_free ->
        [space_finding(:warning, name, v, free)]

      true ->
        []
    end
  end

  defp space_finding(severity, name, v, free) do
    finding(
      severity,
      :pool_space,
      name,
      "Storage pool #{name} on #{v.name} has only #{Float.round(free * 100, 1)}% free.",
      [v.uuid]
    )
  end

  # VMs whose disks are only on pools that are local to their host cannot move without
  # copying their disks.
  defp local_storage_findings(views, uses) do
    by_host = Map.new(views, &{&1.uuid, &1})

    local =
      for u <- uses,
          view = by_host[u.vm.host_uuid],
          view != nil,
          u.disks != [],
          Enum.all?(u.disks, &local_path?(view.pools, &1)),
          do: u.vm.name

    if local == [] do
      []
    else
      [
        finding(
          :info,
          :local_storage,
          "#{length(local)} VM#{if length(local) == 1, do: "", else: "s"}",
          "#{Enum.join(Enum.take(local, 10), ", ")}#{if length(local) > 10, do: ", ...", else: ""}: " <>
            "all disks are on storage that only one host has, so the VM cannot move without copying them.",
          []
        )
      ]
    end
  end

  # A disk is local unless it is in a shared-type pool of its host.
  defp local_path?(pools, path) do
    case Enum.find(pools, &(&1.path not in [nil, ""] and under?(path, &1.path))) do
      nil -> true
      pool -> not Svmm.Storage.shared?(pool)
    end
  end

  defp under?(path, dir),
    do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  # --- helpers ---

  defp vms_using(uses, key, name, views) do
    uuids = MapSet.new(views, & &1.uuid)

    for u <- uses,
        name in Map.fetch!(u, key),
        MapSet.member?(uuids, u.vm.host_uuid),
        do: u.vm.name
  end

  # The VMs that already sit on a host lacking the network are the problem now; VMs of
  # other hosts only could not move there.
  defp stuck_text([]), do: ""

  defp stuck_text(vms),
    do:
      " VM#{if length(vms) == 1, do: "", else: "s"} #{Enum.join(Enum.take(vms, 5), ", ")} use it there."

  defp names(views), do: views |> Enum.map(& &1.name) |> Enum.sort() |> Enum.join(", ")

  defp show(""), do: "none"
  defp show(value), do: to_string(value)

  defp finding(severity, kind, subject, message, hosts),
    do: %{severity: severity, kind: kind, subject: subject, message: message, hosts: hosts}
end
