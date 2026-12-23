defmodule Svmm.NetworkVisibility do
  @moduledoc """
  Correlates physical host networks, virtual bridges, VM network interfaces,
  and discovered guest IP addresses to calculate visibility and communication zones.
  """

  alias Svmm.{Inventory, VmDevices}
  alias Svmm.Agents.VmAddresses

  @type vm_endpoint :: %{
          agent_id: String.t(),
          uuid: String.t(),
          name: String.t(),
          host_uuid: String.t(),
          mac: String.t(),
          ips: [String.t()],
          state: atom()
        }

  # What a host has of a network: its own copy of the definition, with the addresses that show
  # how it is reached. `address` is the network's address on that host (the bridge address, for
  # example `192.168.122.1/24`), `bridge_ips` the IPv4 addresses the host has on that bridge and
  # `uplink_ips` the IPv4 addresses of its physical interfaces (how the hosts reach each other).
  @type host_presence :: %{
          host_uuid: String.t(),
          hostname: String.t(),
          agent_id: String.t(),
          active?: boolean(),
          bridge: String.t(),
          address: String.t() | nil,
          forward_mode: String.t() | nil,
          bridge_ips: [String.t()],
          uplink_ips: [String.t()],
          outbound: outbound()
        }

  @typedoc "Whether the VMs of a network can get out through a host: the next hop of its default route."
  @type outbound :: %{verdict: :yes | :maybe | :no | :unknown, text: String.t()}

  @type fabric :: %{
          id: String.t(),
          name: String.t(),
          cluster_id: String.t() | nil,
          bridge: String.t(),
          forward_mode: String.t() | nil,
          subnet: String.t() | nil,
          spans_hosts?: boolean(),
          private?: boolean(),
          hosts: [host_presence()],
          vms: [vm_endpoint()]
        }

  @type host_overview :: %{
          uuid: String.t(),
          hostname: String.t(),
          alive?: boolean(),
          uplink_ips: [String.t()],
          default_route: map() | nil,
          connections: [%{agent_id: String.t(), manage?: boolean(), networks: [map()]}]
        }

  # A network of these modes is attached to a host bridge or a physical interface, so its guests
  # sit on the physical network and hosts can reach each other through it. Every other mode (NAT,
  # routed, isolated) is private to the host: the same name and subnet on two hosts are two
  # separate networks, and their guests do not reach each other.
  @spanning_modes ["bridge", "direct"]

  @doc """
  Returns a list of all known network fabrics across all clusters and hosts,
  including which hosts configure them and which VMs are plugged into them with their IPs.
  """
  @spec summary(map() | nil, DateTime.t()) :: [fabric()]
  def summary(principal, now \\ DateTime.utc_now()) do
    hosts = Inventory.list_hosts(now) |> filter_hosts_by_principal(principal)
    vms = Inventory.list_vms(now) |> filter_vms_by_principal(principal)

    # Collect all unique networks reported by system connections
    all_host_nets =
      for host <- hosts,
          conn <- host.connections,
          conn.connection_type == :system and conn.resources != nil,
          net <- conn.resources.networks do
        {host, conn.agent_id, net}
      end

    # A network is a name within a cluster: hosts of two clusters that call a network the same
    # have nothing to do with each other. A bridge or direct network sits on the physical network,
    # so the hosts that have it share one fabric; any other mode (NAT, routed, isolated) is private
    # to its host, and the same name on two hosts is two fabrics.
    grouped_by_net_name =
      Enum.group_by(all_host_nets, fn {host, _agent, net} ->
        {host.cluster_id, net.name,
         if(net.forward_mode in @spanning_modes, do: :span, else: host.uuid)}
      end)

    # For each network name, find attached VMs
    for {{cluster_id, name, _scope}, host_net_pairs} <- grouped_by_net_name do
      first_net = elem(hd(host_net_pairs), 2)
      host_uuids = host_net_pairs |> Enum.map(fn {host, _a, _n} -> host.uuid end) |> MapSet.new()
      modes = for {_host, _agent, net} <- host_net_pairs, do: net.forward_mode

      spans? = Enum.all?(modes, &(&1 in @spanning_modes))

      host_presences =
        Enum.map(host_net_pairs, fn {host, conn_agent, net} ->
          interfaces = host_interfaces(host)

          %{
            host_uuid: host.uuid,
            hostname: host.hostname || host.uuid,
            agent_id: conn_agent,
            active?: net.active,
            bridge: net.bridge,
            address: blank_to_nil(net.address),
            forward_mode: blank_to_nil(net.forward_mode),
            bridge_ips:
              ipv4(interfaces, &(&1.name == net.bridge and net.bridge not in [nil, ""])),
            uplink_ips: ipv4(interfaces, &physical_up?/1),
            outbound: outbound(net.forward_mode, host_route(host))
          }
        end)

      attached_vms =
        for vm <- vms,
            MapSet.member?(host_uuids, vm.host_uuid),
            iface <- devices_interfaces(vm),
            matches_network?(iface, name, first_net.bridge) do
          ips = VmAddresses.ips(vm.agent_id, vm.uuid, now)

          %{
            agent_id: vm.agent_id,
            uuid: vm.uuid,
            name: vm.name,
            host_uuid: vm.host_uuid,
            mac: iface.mac,
            ips: ips,
            state: vm.effective_state
          }
        end
        |> Enum.uniq_by(&{&1.uuid, &1.mac})
        |> Enum.sort_by(&String.downcase(&1.name))

      %{
        id: name,
        name: name,
        cluster_id: cluster_id,
        bridge: first_net.bridge,
        forward_mode: first_net.forward_mode,
        subnet: first_net.address,
        spans_hosts?: spans?,
        private?: not spans?,
        hosts: host_presences,
        vms: attached_vms
      }
    end
    |> unique_ids()
    |> Enum.sort_by(&{String.downcase(&1.name), hd(&1.hosts).hostname})
  end

  # The id of a fabric names the page element; a name used by several fabrics (a NAT network on
  # each host) gets the host's uuid added.
  defp unique_ids(fabrics) do
    names = Enum.frequencies_by(fabrics, & &1.name)

    Enum.map(fabrics, fn f ->
      if names[f.name] > 1, do: %{f | id: "#{f.name}-#{hd(f.hosts).host_uuid}"}, else: f
    end)
  end

  @doc """
  The hosts the principal sees, each with the IPv4 addresses of its physical interfaces and the
  virtual networks of its system connections (a connection with `manage?: true` is up, with
  libvirt working, so networks can be created and changed through it). A host with no network
  yet is listed too, so one can be created on it.
  """
  @spec hosts(map() | nil, DateTime.t()) :: [host_overview()]
  def hosts(principal, now \\ DateTime.utc_now()) do
    Inventory.list_hosts(now)
    |> filter_hosts_by_principal(principal)
    |> Enum.map(fn host ->
      %{
        uuid: host.uuid,
        hostname: host.hostname || host.uuid,
        alive?: host.alive?,
        uplink_ips: ipv4(host_interfaces(host), &physical_up?/1),
        default_route: host_route(host),
        outbound: outbound("host", host_route(host)),
        connections:
          for conn <- host.connections, conn.connection_type == :system do
            %{
              agent_id: conn.agent_id,
              manage?: conn.alive? and conn.libvirt_status == :ok,
              networks: if(conn.resources, do: conn.resources.networks, else: [])
            }
          end
      }
    end)
    |> Enum.sort_by(&String.downcase(&1.hostname))
  end

  @typedoc "An end of a connectivity check: a VM or a host, by uuid."
  @type endpoint :: {:vm | :host | :internet, String.t()}

  @type verdict :: %{verdict: :yes | :maybe | :no, reasons: [String.t()]}

  @doc """
  Whether `a` should reach `b`, from what the agents report (the networks of each host, the
  interfaces of the VMs and the addresses of the hosts). `data` has `:fabrics` (`summary/2`),
  `:hosts` (`hosts/2`) and `:vms` (`Svmm.Inventory.list_vms/1`).

  The answer is `:yes` (they share a network that is up), `:maybe` (it depends on something SVMM
  cannot see, such as a router or a guest firewall) or `:no` (there is no network between them),
  with the reasons in words. A network of NAT, routed or isolated mode is private to its host: the
  same name on another host is another network.
  """
  @spec check(endpoint(), endpoint(), %{
          fabrics: [fabric()],
          hosts: [host_overview()],
          vms: [map()]
        }) ::
          verdict()
  def check(same, same, _data), do: %{verdict: :yes, reasons: ["It is the same machine."]}

  def check({:vm, a}, {:vm, b}, %{fabrics: fabrics, vms: vms}) do
    shared = for f <- fabrics, in_fabric?(f, a), in_fabric?(f, b), do: f

    case shared do
      [] -> vm_vm_apart(fabrics, vms, a, b)
      [f | _] -> vm_vm_shared(f, vms, a, b)
    end
  end

  def check({:host, a}, {:host, b}, %{hosts: hosts}) do
    case {Enum.find(hosts, &(&1.uuid == a)), Enum.find(hosts, &(&1.uuid == b))} do
      {%{uplink_ips: [_ | _] = ia}, %{uplink_ips: [_ | _] = ib}} -> host_host(ia, ib)
      _ -> %{verdict: :no, reasons: ["A host reports no address on a physical interface."]}
    end
  end

  def check({:host, h}, {:internet, _}, %{hosts: hosts}) do
    case Enum.find(hosts, &(&1.uuid == h)) do
      nil -> %{verdict: :no, reasons: ["Unknown host."]}
      host -> from_outbound([host.outbound])
    end
  end

  def check({:vm, v}, {:internet, _}, %{fabrics: fabrics}) do
    case for f <- fabrics, in_fabric?(f, v), h <- f.hosts, do: h.outbound do
      [] -> %{verdict: :no, reasons: ["The VM is on no virtual network."]}
      outbounds -> from_outbound(outbounds)
    end
  end

  def check({:internet, _} = net, other, data), do: check(other, net, data)

  def check({:host, h}, {:vm, v}, data), do: host_vm(h, v, data)
  def check({:vm, v}, {:host, h}, data), do: host_vm(h, v, data)

  # The best of the ways out: one that works is enough.
  defp from_outbound(outbounds) do
    best =
      Enum.min_by(
        outbounds,
        &Enum.find_index([:yes, :maybe, :unknown, :no], fn v -> v == &1.verdict end)
      )

    verdict = if best.verdict == :unknown, do: :maybe, else: best.verdict

    %{
      verdict: verdict,
      reasons: [best.text, "Only the next hop is checked; the internet beyond it is not tested."]
    }
  end

  defp in_fabric?(fabric, uuid), do: Enum.any?(fabric.vms, &(&1.uuid == uuid))

  defp vm_vm_shared(f, vms, a, b) do
    where = if f.private?, do: " on #{hd(f.hosts).hostname}", else: ""
    base = ["Both are on the network #{f.name}#{where}."]

    stopped =
      for uuid <- [a, b],
          vm = Enum.find(vms, &(&1.uuid == uuid)),
          vm.effective_state != :running do
        "#{vm.name} is not running."
      end

    inactive = for h <- f.hosts, not h.active?, do: "The network is not active on #{h.hostname}."
    notes = stopped ++ inactive

    if notes == [],
      do: %{
        verdict: :yes,
        reasons: base ++ ["It should work, unless a firewall in a guest blocks it."]
      },
      else: %{verdict: :maybe, reasons: base ++ notes}
  end

  defp vm_vm_apart(fabrics, vms, a, b) do
    on_a = for f <- fabrics, in_fabric?(f, a), do: f
    on_b = for f <- fabrics, in_fabric?(f, b), do: f
    same_name = for fa <- on_a, fb <- on_b, fa.name == fb.name, do: {fa, fb}

    %{verdict: :no, reasons: [apart_reason(vms, {a, on_a}, {b, on_b}, same_name)]}
  end

  defp apart_reason(vms, {a, []}, _b, _same), do: vm_name(vms, a) <> " is on no virtual network."
  defp apart_reason(vms, _a, {b, []}, _same), do: vm_name(vms, b) <> " is on no virtual network."

  defp apart_reason(_vms, _a, _b, [{fa, fb} | _]) do
    "Each has its own #{fa.name} network, on #{hd(fa.hosts).hostname} and on " <>
      "#{hd(fb.hosts).hostname}. A #{fa.forward_mode || "isolated"} network is private " <>
      "to its host, so they are not connected, even with the same address range."
  end

  defp apart_reason(_vms, _a, _b, []), do: "They share no network."

  defp host_host(a_ips, b_ips) do
    case for(x <- a_ips, y <- b_ips, same_subnet?(x, y), do: subnet(x)) do
      [net | _] ->
        %{verdict: :yes, reasons: ["Both have an address in #{net}, so they share a network."]}

      [] ->
        %{
          verdict: :maybe,
          reasons: [
            "Their addresses are in different networks: it works only through a router."
          ]
        }
    end
  end

  defp host_vm(h, v, %{fabrics: fabrics, vms: vms, hosts: hosts}) do
    vm = Enum.find(vms, &(&1.uuid == v))
    on = for f <- fabrics, in_fabric?(f, v), do: f

    cond do
      vm == nil or on == [] ->
        %{verdict: :no, reasons: ["The VM is on no virtual network."]}

      vm.host_uuid == h ->
        %{
          verdict: :yes,
          reasons: [
            "The VM runs on this host and is on #{hd(on).name}: the host reaches it through the bridge."
          ]
        }

      Enum.any?(on, & &1.spans_hosts?) ->
        reach_over_bridge(hosts, h, vm, on)

      true ->
        %{
          verdict: :no,
          reasons: [
            "The VM's networks are private to its host (#{Enum.map_join(on, ", ", & &1.name)}): " <>
              "another host does not reach it through them."
          ]
        }
    end
  end

  defp reach_over_bridge(hosts, h, vm, on) do
    host = Enum.find(hosts, &(&1.uuid == h))
    vm_host = Enum.find(hosts, &(&1.uuid == vm.host_uuid))
    f = Enum.find(on, & &1.spans_hosts?)

    if host && vm_host &&
         Enum.any?(
           host.uplink_ips,
           &Enum.any?(vm_host.uplink_ips, fn y -> same_subnet?(&1, y) end)
         ),
       do: %{
         verdict: :yes,
         reasons: [
           "The VM is on #{f.name}, a bridge on the physical network that the host shares."
         ]
       },
       else: %{
         verdict: :maybe,
         reasons: [
           "The VM is on the bridge #{f.name}, but the host is in another network: a router is needed."
         ]
       }
  end

  defp vm_name(vms, uuid) do
    case Enum.find(vms, &(&1.uuid == uuid)) do
      nil -> "The VM"
      vm -> vm.name
    end
  end

  defp same_subnet?(a, b), do: subnet(a) != nil and subnet(a) == subnet(b)

  # "10.0.0.5/24" -> "10.0.0.0/24"; nil for anything else.
  defp subnet(cidr) do
    with [ip, prefix] <- String.split(cidr, "/"),
         {:ok, {a, b, c, d}} <- :inet.parse_ipv4_address(String.to_charlist(ip)),
         {len, ""} when len in 0..32 <- Integer.parse(prefix) do
      import Bitwise
      <<n::32>> = <<a, b, c, d>>
      base = n &&& bnot((1 <<< (32 - len)) - 1) &&& 0xFFFFFFFF
      <<w, x, y, z>> = <<base::32>>
      "#{w}.#{x}.#{y}.#{z}/#{len}"
    else
      _ -> nil
    end
  end

  # The default route the host's agent reported (nil: it does not say).
  defp host_route(host) do
    Enum.find_value(host.connections, fn conn ->
      conn.resources && Map.get(conn.resources, :default_route)
    end)
  end

  @doc """
  Whether guests of a network in `mode` can get out through a host whose default route is `route`
  (`nil` when the agent does not report it). The mode decides how: an isolated network has no way
  out; NAT and routed ones leave through the host's next hop; a bridge or direct network puts the
  guests on the physical network, where the next hop is the network's router. "Reaches" means
  that the next hop is known to answer (its neighbour entry is complete): nothing is sent, so the
  internet beyond it is not tested.
  """
  @spec outbound(String.t() | nil, map() | nil) :: outbound()
  def outbound(_mode, nil),
    do: %{verdict: :unknown, text: "The agent does not report the host's route (older agent)."}

  def outbound("host", route), do: way_out("The host", route)

  def outbound(mode, _route) when mode in [nil, "", "isolated"],
    do: %{verdict: :no, text: "Isolated: the network has no way out."}

  def outbound(mode, route) when mode in ["nat", "route", "open"] do
    via = if mode == "nat", do: "NAT through the host", else: "routed through the host"
    way_out(via, route)
  end

  def outbound(mode, route) when mode in ["bridge", "direct"],
    do: way_out("On the physical network, with its router", route)

  def outbound(mode, route), do: way_out("Through the host (#{mode})", route)

  defp way_out(via, %{present: false}),
    do: %{verdict: :no, text: "#{via}: the host has no default route."}

  defp way_out(via, %{gateway: "", interface: dev}),
    do: %{
      verdict: :maybe,
      text: "#{via}: the default route is on-link (#{dev}), with no next hop."
    }

  defp way_out(via, %{gateway: gw, gateway_resolved: true}),
    do: %{verdict: :yes, text: "#{via}; next hop #{gw} answers."}

  defp way_out(via, %{gateway: gw}),
    do: %{verdict: :maybe, text: "#{via}; next hop #{gw} has not answered (no neighbour entry)."}

  defp host_interfaces(host) do
    for conn <- host.connections,
        conn.resources != nil,
        i <- Map.get(conn.resources, :interfaces, []),
        do: i
  end

  defp physical_up?(i),
    do: to_string(Map.get(i, :kind)) == "physical" and Map.get(i, :link_up) == true

  defp ipv4(interfaces, keep?) do
    interfaces
    |> Enum.filter(keep?)
    |> Enum.flat_map(&(Map.get(&1, :addresses) || []))
    |> Enum.reject(&String.contains?(&1, ":"))
    |> Enum.uniq()
  end

  defp blank_to_nil(v) when v in [nil, ""], do: nil
  defp blank_to_nil(v), do: v

  defp matches_network?(%{type: "network", source: source}, name, _bridge), do: source == name

  defp matches_network?(%{type: "bridge", source: source}, _name, bridge)
       when is_binary(bridge) and bridge != "", do: source == bridge

  defp matches_network?(_iface, _name, _bridge), do: false

  defp devices_interfaces(vm) do
    case VmDevices.parse(vm.xml) do
      {:ok, devices} -> devices.interfaces
      _ -> []
    end
  end

  defp filter_hosts_by_principal(hosts, nil), do: hosts
  defp filter_hosts_by_principal(hosts, %{role: "admin"}), do: hosts
  defp filter_hosts_by_principal(hosts, %{clusters: :all}), do: hosts

  defp filter_hosts_by_principal(hosts, %{clusters: allowed}) when is_list(allowed),
    do: Enum.filter(hosts, &(&1.cluster_id in allowed))

  defp filter_hosts_by_principal(hosts, _), do: hosts

  defp filter_vms_by_principal(vms, nil), do: vms
  defp filter_vms_by_principal(vms, %{role: "admin"}), do: vms
  defp filter_vms_by_principal(vms, %{clusters: :all}), do: vms

  defp filter_vms_by_principal(vms, %{clusters: allowed}) when is_list(allowed),
    do: Enum.filter(vms, &(&1.cluster_id in allowed))

  defp filter_vms_by_principal(vms, _), do: vms
end
