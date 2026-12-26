defmodule SvmmWeb.NetworkLive.Index do
  @moduledoc """
  Overview of all networks across hosts and clusters:
  - Network and IP Visibility Matrix
  - Inter-VM Reachability Graph (SVG)
  - Communication zone analysis and IP reachability highlights
  - The virtual networks of every host: start, stop, autostart, delete and create them
  """
  use SvmmWeb, :live_view

  alias Svmm.Agents.Commands
  alias Svmm.NetworkVisibility

  import SvmmWeb.ResourceComponents, only: [networks_table: 1, network_form: 1]

  @network_ops %{
    "start" => :start,
    "stop" => :stop,
    "delete" => :delete,
    "autostart_on" => :autostart_on,
    "autostart_off" => :autostart_off
  }
  @network_modes %{"nat" => :nat, "isolated" => :isolated, "bridge" => :bridge}
  @network_defaults %{
    "name" => "",
    "mode" => "nat",
    "address" => "",
    "bridge" => "",
    "dhcp" => "true",
    "autostart" => "true",
    "start" => "true"
  }
  @network_actions [:create_network, :network_action]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Svmm.PubSub, Commands.topic())

    {:ok,
     socket
     |> assign(:page_title, "Networks")
     |> assign(:operate?, Svmm.Auth.Policy.allowed?(socket.assigns.principal, :operate))
     |> assign(:network_form, to_form(@network_defaults, as: :network))
     |> assign(:view_mode, :matrix)
     |> assign(:selected_vm_uuid, nil)
     |> assign(reach_a: "", reach_b: "", reach_result: nil)
     |> load()}
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  # What the agent answered to a network command asked from this page.
  def handle_info({:command_updated, %{action: action, status: status} = record}, socket)
      when action in @network_actions and status != :pending do
    if Enum.any?(socket.assigns.hosts, &own_connection?(&1, record.agent_id)) do
      {:noreply, network_flash(socket, record)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def handle_event("toggle_view", %{"mode" => mode}, socket) do
    view_mode =
      case mode do
        "graph" -> :graph
        "networks" -> :networks
        _ -> :matrix
      end

    {:noreply, assign(socket, :view_mode, view_mode)}
  end

  def handle_event("network", %{"agent" => agent, "name" => name, "op" => op}, socket) do
    with true <- manageable?(socket, agent),
         {:ok, op} <- Map.fetch(@network_ops, op) do
      submit_network(socket, :network_action, %{agent_id: agent, name: name, op: op})
    else
      _ -> {:noreply, put_flash(socket, :error, "That network action is not available.")}
    end
  end

  def handle_event("create_network", %{"network" => params}, socket) do
    agent = params["agent"]

    with true <- manageable?(socket, agent),
         {:ok, mode} <- Map.fetch(@network_modes, params["mode"]) do
      submit_network(
        assign(socket, :network_form, to_form(params, as: :network)),
        :create_network,
        %{
          agent_id: agent,
          name: String.trim(params["name"] || ""),
          mode: mode,
          bridge: String.trim(params["bridge"] || ""),
          address: String.trim(params["address"] || ""),
          dhcp: params["dhcp"] == "true",
          autostart: params["autostart"] == "true",
          start: params["start"] == "true"
        }
      )
    else
      _ -> {:noreply, put_flash(socket, :error, "That network action is not available.")}
    end
  end

  # Two ends picked in the reachability form: say whether they should reach each other.
  def handle_event("reach", %{"reach" => %{"a" => a, "b" => b}}, socket) do
    {:noreply, socket |> assign(reach_a: a, reach_b: b) |> assign_reach()}
  end

  def handle_event("select_vm", %{"uuid" => uuid}, socket) do
    selected = if socket.assigns.selected_vm_uuid == uuid, do: nil, else: uuid
    {:noreply, assign(socket, :selected_vm_uuid, selected)}
  end

  defp assign_reach(%{assigns: %{reach_a: a, reach_b: b}} = socket) do
    with {:ok, from} <- endpoint(a), {:ok, to} <- endpoint(b) do
      data = Map.take(socket.assigns, [:fabrics, :hosts, :vms])
      assign(socket, :reach_result, NetworkVisibility.check(from, to, data))
    else
      _ -> assign(socket, :reach_result, nil)
    end
  end

  defp endpoint("vm:" <> uuid), do: {:ok, {:vm, uuid}}
  defp endpoint("host:" <> uuid), do: {:ok, {:host, uuid}}
  defp endpoint("internet:"), do: {:ok, {:internet, ""}}
  defp endpoint(_), do: :error

  defp reach_options(hosts, vms) do
    [{"", ""}, {"The internet", "internet:"}] ++
      Enum.map(hosts, &{"Host #{&1.hostname}", "host:#{&1.uuid}"}) ++
      Enum.map(Enum.sort_by(vms, &String.downcase(&1.name)), &{"VM #{&1.name}", "vm:#{&1.uuid}"})
  end

  defp verdict_text(:yes), do: "It should work"
  defp verdict_text(:maybe), do: "It may work"
  defp verdict_text(:no), do: "It should not work"

  defp load(socket) do
    principal = SvmmWeb.Scope.view_principal(socket.assigns.current_scope)
    now = DateTime.utc_now()

    socket
    |> assign(:fabrics, NetworkVisibility.summary(principal, now))
    |> assign(:hosts, NetworkVisibility.hosts(principal, now))
    |> assign(
      :vms,
      Svmm.Inventory.list_vms(now) |> SvmmWeb.Scope.vms(socket.assigns.current_scope)
    )
  end

  # Only for a system connection that is up and has libvirt working, and only for an operator.
  defp manageable?(socket, agent_id) do
    socket.assigns.operate? and
      Enum.any?(socket.assigns.hosts, fn h ->
        Enum.any?(h.connections, &(&1.agent_id == agent_id and &1.manage?))
      end)
  end

  defp own_connection?(host, agent_id),
    do: Enum.any?(host.connections, &(&1.agent_id == agent_id))

  defp submit_network(socket, action, params) do
    case SvmmScheduler.submit(action, params) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "Sent to the agent.")}

      {:error, :invalid_params} ->
        {:noreply, put_flash(socket, :error, "The request is not valid: check the name.")}

      {:error, reason} when reason in [:not_connected, :no_transport] ->
        {:noreply, put_flash(socket, :error, "The agent of this connection is not connected.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "The request was not sent (#{inspect(reason)}).")}
    end
  end

  defp network_flash(socket, %{status: :ok}), do: put_flash(socket, :info, "Network updated.")

  defp network_flash(socket, %{status: :timeout}),
    do: put_flash(socket, :error, "Network: the agent did not answer in time.")

  defp network_flash(socket, record),
    do: put_flash(socket, :error, "Network: " <> to_string(failure_message(record)))

  defp failure_message(%{result: %{message: message}}) when is_binary(message) and message != "",
    do: message

  defp failure_message(_record), do: "the agent refused it."

  # Network name => how many VMs of this connection use it (an interface on it, or on its bridge).
  defp network_users(vms, conn) do
    vms
    |> Enum.filter(&(&1.agent_id == conn.agent_id))
    |> Enum.flat_map(fn vm ->
      interfaces = interfaces_of(vm)
      for net <- conn.networks, Enum.any?(interfaces, &uses?(&1, net)), do: {net.name, vm}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {name, users} ->
      {name,
       %{
         total: length(users),
         running: Enum.count(users, &(&1.effective_state == :running)),
         vms: users
       }}
    end)
  end

  defp interfaces_of(vm) do
    case Svmm.VmDevices.parse(vm.xml) do
      {:ok, devices} -> devices.interfaces
      _ -> []
    end
  end

  defp uses?(%{type: "network", source: source}, net), do: source == net.name
  defp uses?(%{type: "bridge", source: source}, net), do: source != "" and source == net.bridge
  defp uses?(_interface, _net), do: false

  defp agent_options(hosts) do
    for h <- hosts, c <- h.connections, c.manage? do
      # The agent id too: a host name can be claimed by another connection.
      {"#{h.hostname} (#{c.agent_id})", c.agent_id}
    end
  end

  defp first_ips(ips), do: ips |> Enum.take(2) |> Enum.join(", ")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:networks}>
      <div class="flex flex-wrap items-center justify-between gap-4">
        <.page_header
          title="Networks & Visibility"
          subtitle="How virtual networks span compute hosts, and which VMs can communicate."
        />

        <div class="flex items-center gap-1 rounded-lg border border-base-300 bg-base-200/50 p-1 text-xs">
          <button
            type="button"
            id="view-toggle-matrix"
            phx-click="toggle_view"
            phx-value-mode="matrix"
            class={[
              "flex items-center gap-1.5 rounded-md px-3 py-1.5 font-medium transition",
              @view_mode == :matrix && "bg-base-100 text-base-content shadow-xs",
              @view_mode != :matrix && "text-base-content/65 hover:text-base-content"
            ]}
          >
            <.icon name="hero-table-cells" class="size-4" /> Matrix View
          </button>
          <button
            type="button"
            id="view-toggle-graph"
            phx-click="toggle_view"
            phx-value-mode="graph"
            class={[
              "flex items-center gap-1.5 rounded-md px-3 py-1.5 font-medium transition",
              @view_mode == :graph && "bg-base-100 text-base-content shadow-xs",
              @view_mode != :graph && "text-base-content/65 hover:text-base-content"
            ]}
          >
            <.icon name="hero-share" class="size-4" /> Reachability Graph
          </button>
          <button
            type="button"
            id="view-toggle-networks"
            phx-click="toggle_view"
            phx-value-mode="networks"
            class={[
              "flex items-center gap-1.5 rounded-md px-3 py-1.5 font-medium transition",
              @view_mode == :networks && "bg-base-100 text-base-content shadow-xs",
              @view_mode != :networks && "text-base-content/65 hover:text-base-content"
            ]}
          >
            <.icon name="hero-server-stack" class="size-4" /> Virtual networks
          </button>
        </div>
      </div>

      <form
        :if={@view_mode != :networks and @fabrics != []}
        id="reach-form"
        phx-change="reach"
        class="mt-6 rounded-xl border border-base-300 bg-base-100 px-4 py-3 text-sm"
      >
        <p class="mb-2 font-medium">Can they reach each other?</p>
        <div class="flex flex-wrap items-end gap-3">
          <label class="flex flex-col gap-1">
            <span class="text-xs text-base-content/65">From</span>
            <select
              id="reach-a"
              name="reach[a]"
              class="rounded-md border border-base-300 bg-base-100 px-2 py-1"
            >
              <option
                :for={{label, value} <- reach_options(@hosts, @vms)}
                value={value}
                selected={value == @reach_a}
              >
                {label}
              </option>
            </select>
          </label>
          <label class="flex flex-col gap-1">
            <span class="text-xs text-base-content/65">To</span>
            <select
              id="reach-b"
              name="reach[b]"
              class="rounded-md border border-base-300 bg-base-100 px-2 py-1"
            >
              <option
                :for={{label, value} <- reach_options(@hosts, @vms)}
                value={value}
                selected={value == @reach_b}
              >
                {label}
              </option>
            </select>
          </label>
        </div>
        <div
          :if={@reach_result}
          id="reach-result"
          data-verdict={@reach_result.verdict}
          class={[
            "mt-3 rounded-lg border px-4 py-2",
            @reach_result.verdict == :yes && "border-success/40 bg-success/10",
            @reach_result.verdict == :maybe && "border-warning/40 bg-warning/10",
            @reach_result.verdict == :no && "border-error/40 bg-error/10"
          ]}
        >
          <p class="font-medium">{verdict_text(@reach_result.verdict)}</p>
          <p :for={reason <- @reach_result.reasons} class="mt-1 text-xs">{reason}</p>
        </div>
      </form>

      <div :if={@fabrics == [] and @view_mode != :networks} id="networks-empty" class="mt-8">
        <.empty_state message="No virtual networks reported by compute hosts." />
      </div>

      <div :if={@fabrics != [] and @view_mode == :matrix} id="network-matrix" class="mt-6 space-y-8">
        <div
          :for={fabric <- @fabrics}
          id={"fabric-#{fabric.id}"}
          class="rounded-xl border border-base-300 bg-base-100 overflow-hidden shadow-xs"
        >
          <div class="border-b border-base-300 bg-base-200/60 px-4 py-3 flex flex-wrap items-center justify-between gap-2">
            <div class="flex items-center gap-3">
              <span class="font-semibold text-base">{fabric.name}</span>
              <span
                :if={fabric.private?}
                class="rounded bg-warning/10 px-2 py-0.5 text-xs text-warning"
              >
                on {hd(fabric.hosts).hostname}
              </span>
              <span class="rounded bg-base-300/60 px-2 py-0.5 font-mono text-xs text-base-content/70">
                {fabric.bridge || "unbridged"}
              </span>
              <span
                :if={fabric.forward_mode}
                class="text-xs uppercase tracking-wider text-base-content/65 font-medium"
              >
                {fabric.forward_mode}
              </span>
              <span :if={fabric.subnet} class="text-xs font-mono text-primary font-medium">
                {fabric.subnet}
              </span>
            </div>
            <div class="text-xs text-base-content/65">
              {length(fabric.hosts)} host(s) &middot; {length(fabric.vms)} VM(s)
            </div>
          </div>

          <!-- Hosts spanning this network -->
          <div class="px-4 py-2 bg-base-100 border-b border-base-300 text-xs flex flex-wrap gap-2 items-center">
            <span class="text-base-content/65 uppercase font-semibold">Hosts:</span>
            <span
              :for={h <- fabric.hosts}
              id={"host-badge-#{fabric.id}-#{h.host_uuid}"}
              class={[
                "inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-xs font-medium",
                h.active? && "bg-success/10 text-success border border-success/30",
                !h.active? && "bg-warning/10 text-warning border border-warning/30"
              ]}
            >
              <.link navigate={~p"/hosts/#{h.host_uuid}"} class="hover:underline">
                {h.hostname}
              </.link>
              <span :if={h.address} class="font-mono text-[10px] opacity-80">{h.address}</span>
              <span :if={!h.active?} class="text-[10px]">(inactive)</span>
            </span>
          </div>
          <div
            id={"outbound-#{fabric.id}"}
            class="flex flex-wrap items-center gap-2 border-b border-base-300 px-4 py-2 text-xs"
          >
            <span class="uppercase font-semibold text-base-content/65">Internet:</span>
            <span
              :for={h <- fabric.hosts}
              id={"outbound-#{fabric.id}-#{h.host_uuid}"}
              data-verdict={h.outbound.verdict}
              class={[
                "inline-flex items-center gap-1 rounded-md border px-2 py-0.5",
                h.outbound.verdict == :yes && "border-success/30 bg-success/10 text-success",
                h.outbound.verdict == :maybe && "border-warning/30 bg-warning/10 text-warning",
                h.outbound.verdict == :no && "border-error/30 bg-error/10 text-error",
                h.outbound.verdict == :unknown && "border-base-300 text-base-content/65"
              ]}
            >
              <span :if={length(fabric.hosts) > 1} class="font-medium">{h.hostname}:</span>
              {h.outbound.text}
            </span>
          </div>
          <div
            :if={fabric.private?}
            id={"local-copies-#{fabric.id}"}
            class="border-b border-base-300 bg-warning/10 px-4 py-2 text-xs text-warning"
          >
            This {fabric.forward_mode || "isolated"} network exists only on {hd(fabric.hosts).hostname}: its VMs
            are not connected through it to the VMs of other hosts, even where another host has a
            network of the same name and address.
          </div>

          <!-- Attached VMs & IP visibility -->
          <div class="overflow-x-auto">
            <table class="w-full text-sm">
              <thead class="bg-base-200/30 text-left text-xs uppercase text-base-content/65 border-b border-base-300">
                <tr>
                  <th class="px-4 py-2.5">Virtual Machine</th>
                  <th class="px-4 py-2.5">MAC Address</th>
                  <th class="px-4 py-2.5">Discovered IP(s)</th>
                  <th class="px-4 py-2.5">Status</th>
                  <th class="px-4 py-2.5 text-right">Visibility Action</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-base-300">
                <tr :if={fabric.vms == []}>
                  <td colspan="5" class="px-4 py-4 text-center text-xs text-base-content/65">
                    No virtual machines connected to this network.
                  </td>
                </tr>
                <tr
                  :for={vm <- fabric.vms}
                  id={"vm-#{vm.uuid}"}
                  data-highlighted={
                    (@selected_vm_uuid == vm.uuid or reachable?(@selected_vm_uuid, vm, fabric)) &&
                      "true"
                  }
                  class={[
                    "transition-colors",
                    @selected_vm_uuid == vm.uuid && "bg-primary/10",
                    (@selected_vm_uuid != nil and reachable?(@selected_vm_uuid, vm, fabric)) &&
                      "bg-success/10",
                    (@selected_vm_uuid != nil and not reachable?(@selected_vm_uuid, vm, fabric)) &&
                      "opacity-40"
                  ]}
                >
                  <td class="px-4 py-2.5 font-medium">
                    <.link navigate={~p"/vms/#{vm.agent_id}/#{vm.uuid}"} class="hover:underline">
                      {vm.name}
                    </.link>
                  </td>
                  <td class="px-4 py-2.5 font-mono text-xs text-base-content/70">
                    {vm.mac}
                  </td>
                  <td class="px-4 py-2.5 font-mono text-xs">
                    <span :if={vm.ips == []} class="text-base-content/65">No IP reported</span>
                    <span
                      :for={ip <- vm.ips}
                      class="mr-2 inline-block rounded bg-base-200 px-1.5 py-0.5"
                    >
                      {ip}
                    </span>
                  </td>
                  <td class="px-4 py-2.5">
                    <.state_badge state={vm.state} />
                  </td>
                  <td class="px-4 py-2.5 text-right">
                    <button
                      type="button"
                      id={"select-vm-#{vm.uuid}"}
                      phx-click="select_vm"
                      phx-value-uuid={vm.uuid}
                      class={[
                        "rounded-md px-2.5 py-1 text-xs font-medium border transition",
                        @selected_vm_uuid == vm.uuid &&
                          "border-primary bg-primary text-primary-content",
                        @selected_vm_uuid != vm.uuid && "border-base-300 hover:bg-base-200"
                      ]}
                    >
                      {if @selected_vm_uuid == vm.uuid, do: "Clear Focus", else: "Trace Reachability"}
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </div>

      <!-- Pure SVG Lightweight Reachability Graph -->
      <div
        :if={@fabrics != [] and @view_mode == :graph}
        id="reachability-graph"
        class="mt-6 space-y-6"
      >
        <div
          :for={fabric <- @fabrics}
          id={"graph-fabric-#{fabric.id}"}
          class="rounded-xl border border-base-300 bg-base-100 p-4"
        >
          <h3 class="font-semibold text-sm mb-2 flex items-center gap-2">
            <.icon name="hero-share" class="size-4 text-primary" />
            <span>Fabric: {fabric.name} ({fabric.bridge})<span :if={fabric.private?}> on {hd(
              fabric.hosts
            ).hostname}</span></span>
            <span :if={fabric.subnet} class="text-xs font-mono text-base-content/65">[{fabric.subnet}]</span>
          </h3>

          <p
            :if={fabric.spans_hosts?}
            id={"spans-#{fabric.id}"}
            class="mb-2 text-xs text-success"
          >
            Attached to a host bridge: the hosts and VMs below are on the same physical network.
          </p>
          <p
            :for={h <- fabric.hosts}
            id={"graph-outbound-#{fabric.id}-#{h.host_uuid}"}
            data-verdict={h.outbound.verdict}
            class={[
              "mb-2 text-xs",
              h.outbound.verdict == :yes && "text-success",
              h.outbound.verdict == :maybe && "text-warning",
              h.outbound.verdict == :no && "text-error",
              h.outbound.verdict == :unknown && "text-base-content/65"
            ]}
          >
            Internet<span :if={length(fabric.hosts) > 1}> from {h.hostname}</span>: {h.outbound.text}
          </p>
          <p
            :if={fabric.private?}
            id={"graph-local-#{fabric.id}"}
            class="mb-2 text-xs text-warning"
          >
            Private to {hd(fabric.hosts).hostname}: a {fabric.forward_mode || "isolated"} network is not connected to
            the same name on other hosts. The hosts reach each other only through their own addresses.
          </p>

          <div class="overflow-x-auto">
            <svg
              class="w-full min-w-[720px] rounded-lg border border-base-300 bg-base-200/20"
              viewBox={"0 0 860 #{graph_height(fabric)}"}
              style={"height: #{graph_height(fabric)}px"}
            >
              <!-- Left: the hosts, with the IPs they are reached on -->
              <g
                :for={{host, idx} <- Enum.with_index(fabric.hosts)}
                id={"graph-host-#{fabric.id}-#{host.host_uuid}"}
              >
                <line
                  x1="230"
                  y1={host_y(idx) + 28}
                  x2="370"
                  y2={bridge_y(fabric) + 30}
                  stroke-dasharray={if fabric.spans_hosts?, do: nil, else: "3,3"}
                  class={[
                    "stroke-1",
                    fabric.spans_hosts? && "stroke-success",
                    !fabric.spans_hosts? && "stroke-base-content/30"
                  ]}
                />
                <rect
                  x="20"
                  y={host_y(idx)}
                  width="210"
                  height="56"
                  rx="6"
                  class={[
                    "fill-base-100 stroke-1",
                    host.active? && "stroke-success",
                    !host.active? && "stroke-warning"
                  ]}
                />
                <text x="30" y={host_y(idx) + 16} class="fill-base-content font-medium text-xs">
                  {host.hostname}
                </text>
                <text x="30" y={host_y(idx) + 31} class="fill-base-content/70 font-mono text-[10px]">
                  host {first_ips(host.uplink_ips) |> blank("no IP reported")}
                </text>
                <text x="30" y={host_y(idx) + 46} class="fill-base-content/70 font-mono text-[10px]">
                  {host.bridge || "no bridge"} {host.address || ""}
                </text>
              </g>

              <!-- Centre: the virtual network -->
              <rect
                x="370"
                y={bridge_y(fabric)}
                width="130"
                height="60"
                rx="8"
                class="fill-base-100 stroke-primary stroke-2"
              />
              <text
                x="435"
                y={bridge_y(fabric) + 18}
                text-anchor="middle"
                class="fill-base-content font-bold text-xs"
              >
                {fabric.name}
              </text>
              <text
                x="435"
                y={bridge_y(fabric) + 33}
                text-anchor="middle"
                class="fill-base-content/60 text-[10px]"
              >
                {fabric.bridge || "unbridged"} · {fabric.forward_mode || "isolated"}
              </text>
              <text
                x="435"
                y={bridge_y(fabric) + 48}
                text-anchor="middle"
                class="fill-base-content/60 font-mono text-[10px]"
              >
                {fabric.subnet || "no address"}
              </text>

              <!-- Right: the VMs attached -->
              <g :for={{vm, idx} <- Enum.with_index(fabric.vms)}>
                <line
                  x1="500"
                  y1={bridge_y(fabric) + 30}
                  x2="640"
                  y2={vm_y(idx) + 18}
                  class={[
                    "stroke-2 transition-all",
                    (@selected_vm_uuid == nil or @selected_vm_uuid == vm.uuid or
                       reachable?(@selected_vm_uuid, vm, fabric)) && "stroke-success",
                    (@selected_vm_uuid != nil and @selected_vm_uuid != vm.uuid and
                       not reachable?(@selected_vm_uuid, vm, fabric)) &&
                      "stroke-base-content/20 stroke-dasharray-2"
                  ]}
                />
                <rect
                  x="640"
                  y={vm_y(idx)}
                  width="200"
                  height="36"
                  rx="6"
                  class={[
                    "fill-base-100 stroke-1 transition-all cursor-pointer",
                    @selected_vm_uuid == vm.uuid && "stroke-primary stroke-2 fill-primary/10",
                    @selected_vm_uuid != vm.uuid && "stroke-base-300 hover:stroke-primary/50"
                  ]}
                  phx-click="select_vm"
                  phx-value-uuid={vm.uuid}
                />
                <text x="650" y={vm_y(idx) + 16} class="fill-base-content font-medium text-xs">
                  {vm.name}
                </text>
                <text x="650" y={vm_y(idx) + 29} class="fill-base-content/60 font-mono text-[10px]">
                  {List.first(vm.ips) || "No IP"}
                </text>
              </g>
            </svg>
          </div>
        </div>
      </div>

      <!-- The virtual networks of every host, with the controls -->
      <div :if={@view_mode == :networks} id="virtual-networks" class="mt-6 space-y-6">
        <div :if={@hosts == []} id="no-hosts" class="mt-8">
          <.empty_state message="No compute hosts yet." />
        </div>

        <div
          :for={host <- @hosts}
          id={"vnet-host-#{host.uuid}"}
          class="rounded-xl border border-base-300 bg-base-100 p-4"
        >
          <div class="mb-3 flex flex-wrap items-center gap-x-3 gap-y-1">
            <.link navigate={~p"/hosts/#{host.uuid}"} class="font-semibold hover:underline">
              {host.hostname}
            </.link>
            <span class="font-mono text-xs text-base-content/65">
              {Enum.join(host.uplink_ips, ", ")}
            </span>
            <span :if={!host.alive?} class="text-xs text-warning">offline</span>
          </div>

          <div :for={conn <- host.connections} class="mb-1">
            <.networks_table
              id={"vnet-#{conn.agent_id}"}
              networks={conn.networks}
              agent_id={if @operate? and conn.manage?, do: conn.agent_id}
              users={network_users(@vms, conn)}
            />
            <p :if={!conn.manage?} class="mt-1 text-xs text-warning">
              This host is not connected or libvirt is not working: its networks cannot be changed.
            </p>
          </div>
        </div>

        <.network_form
          :if={@operate? and agent_options(@hosts) != []}
          id="network-create"
          agents={agent_options(@hosts)}
          form={@network_form}
        />
      </div>
    </Layouts.app>
    """
  end

  # The graph grows with the number of hosts and VMs.
  defp host_y(idx), do: 20 + idx * 70
  defp vm_y(idx), do: 15 + idx * 48

  defp graph_height(fabric),
    do: max(240, max(length(fabric.hosts) * 70 + 20, length(fabric.vms) * 48 + 30))

  defp bridge_y(fabric), do: div(graph_height(fabric), 2) - 30

  defp blank("", default), do: default
  defp blank(value, _default), do: value

  defp reachable?(nil, _target_vm, _fabric), do: false

  defp reachable?(selected_uuid, target_vm, fabric) do
    # VMs of a network that reaches the physical network (bridge, direct) see each other across
    # hosts. A private network (NAT, routed, isolated) is a copy on each host: only the VMs of
    # the same host share it.
    selected_vm = Enum.find(fabric.vms, &(&1.uuid == selected_uuid))

    selected_vm != nil and target_vm.uuid != selected_uuid and
      (fabric.spans_hosts? or selected_vm.host_uuid == target_vm.host_uuid)
  end
end
