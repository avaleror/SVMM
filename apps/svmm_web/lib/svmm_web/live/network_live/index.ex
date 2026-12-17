defmodule SvmmWeb.NetworkLive.Index do
  @moduledoc """
  Overview of all networks across hosts and clusters:
  - Network and IP Visibility Matrix
  - Inter-VM Reachability Graph (SVG)
  - Communication zone analysis and IP reachability highlights
  """
  use SvmmWeb, :live_view

  alias Svmm.NetworkVisibility

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Networks")
     |> assign(:view_mode, :matrix)
     |> assign(:selected_vm_uuid, nil)
     |> load()}
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("toggle_view", %{"mode" => mode}, socket) do
    view_mode = if mode == "graph", do: :graph, else: :matrix
    {:noreply, assign(socket, :view_mode, view_mode)}
  end

  def handle_event("select_vm", %{"uuid" => uuid}, socket) do
    selected = if socket.assigns.selected_vm_uuid == uuid, do: nil, else: uuid
    {:noreply, assign(socket, :selected_vm_uuid, selected)}
  end

  defp load(socket) do
    principal = socket.assigns.principal
    fabrics = NetworkVisibility.summary(principal, DateTime.utc_now())

    socket
    |> assign(:fabrics, fabrics)
  end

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
              @view_mode != :matrix && "text-base-content/60 hover:text-base-content"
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
              @view_mode != :graph && "text-base-content/60 hover:text-base-content"
            ]}
          >
            <.icon name="hero-share" class="size-4" /> Reachability Graph
          </button>
        </div>
      </div>

      <div :if={@fabrics == []} id="networks-empty" class="mt-8">
        <.empty_state message="No virtual networks reported by compute hosts." />
      </div>

      <div :if={@fabrics != [] and @view_mode == :matrix} id="network-matrix" class="mt-6 space-y-8">
        <div
          :for={fabric <- @fabrics}
          id={"fabric-#{fabric.name}"}
          class="rounded-xl border border-base-300 bg-base-100 overflow-hidden shadow-xs"
        >
          <div class="border-b border-base-300 bg-base-200/60 px-4 py-3 flex flex-wrap items-center justify-between gap-2">
            <div class="flex items-center gap-3">
              <span class="font-semibold text-base">{fabric.name}</span>
              <span class="rounded bg-base-300/60 px-2 py-0.5 font-mono text-xs text-base-content/70">
                {fabric.bridge || "unbridged"}
              </span>
              <span
                :if={fabric.forward_mode}
                class="text-xs uppercase tracking-wider text-base-content/60 font-medium"
              >
                {fabric.forward_mode}
              </span>
              <span :if={fabric.subnet} class="text-xs font-mono text-primary font-medium">
                {fabric.subnet}
              </span>
            </div>
            <div class="text-xs text-base-content/60">
              {length(fabric.hosts)} host(s) &middot; {length(fabric.vms)} VM(s)
            </div>
          </div>

          <!-- Hosts spanning this network -->
          <div class="px-4 py-2 bg-base-100 border-b border-base-300 text-xs flex flex-wrap gap-2 items-center">
            <span class="text-base-content/50 uppercase font-semibold">Hosts:</span>
            <span
              :for={h <- fabric.hosts}
              id={"host-badge-#{fabric.name}-#{h.host_uuid}"}
              class={[
                "inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-xs font-medium",
                h.active? && "bg-success/10 text-success border border-success/30",
                !h.active? && "bg-warning/10 text-warning border border-warning/30"
              ]}
            >
              <.link navigate={~p"/hosts/#{h.host_uuid}"} class="hover:underline">
                {h.hostname}
              </.link>
              <span :if={!h.active?} class="text-[10px]">(inactive)</span>
            </span>
          </div>

          <!-- Attached VMs & IP visibility -->
          <div class="overflow-x-auto">
            <table class="w-full text-sm">
              <thead class="bg-base-200/30 text-left text-xs uppercase text-base-content/60 border-b border-base-300">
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
                  <td colspan="5" class="px-4 py-4 text-center text-xs text-base-content/50">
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
                    <span :if={vm.ips == []} class="text-base-content/40">No IP reported</span>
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
        <div :for={fabric <- @fabrics} class="rounded-xl border border-base-300 bg-base-100 p-4">
          <h3 class="font-semibold text-sm mb-2 flex items-center gap-2">
            <.icon name="hero-share" class="size-4 text-primary" />
            <span>Fabric: {fabric.name} ({fabric.bridge})</span>
            <span :if={fabric.subnet} class="text-xs font-mono text-base-content/60">[{fabric.subnet}]</span>
          </h3>

          <div class="overflow-x-auto">
            <svg
              class="w-full min-w-[600px] h-64 border border-base-300 rounded-lg bg-base-200/20"
              viewBox="0 0 800 240"
            >
              <!-- Central Bridge Box -->
              <rect
                x="340"
                y="90"
                width="120"
                height="60"
                rx="8"
                class="fill-base-100 stroke-primary stroke-2"
              />
              <text x="400" y="118" text-anchor="middle" class="fill-base-content font-bold text-xs">
                {fabric.bridge}
              </text>
              <text x="400" y="134" text-anchor="middle" class="fill-base-content/60 text-[10px]">
                {fabric.forward_mode || "local"}
              </text>

              <!-- Left Side: Member Hosts -->
              <g :for={{host, idx} <- Enum.with_index(fabric.hosts)}>
                <line
                  x1="180"
                  y1={40 + idx * 60}
                  x2="340"
                  y2="120"
                  stroke-dasharray="3,3"
                  class="stroke-base-content/30 stroke-1"
                />
                <rect
                  x="50"
                  y={20 + idx * 60}
                  width="130"
                  height="40"
                  rx="6"
                  class={[
                    "fill-base-100 stroke-1",
                    host.active? && "stroke-success",
                    !host.active? && "stroke-warning"
                  ]}
                />
                <text x="60" y={42 + idx * 60} class="fill-base-content font-medium text-xs">
                  {host.hostname}
                </text>
              </g>

              <!-- Right Side: Attached VMs -->
              <g :for={{vm, idx} <- Enum.with_index(fabric.vms)}>
                <line
                  x1="460"
                  y1="120"
                  x2="600"
                  y2={35 + idx * 45}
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
                  x="600"
                  y={15 + idx * 45}
                  width="170"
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
                <text x="610" y={32 + idx * 45} class="fill-base-content font-medium text-xs">
                  {vm.name}
                </text>
                <text x="610" y={45 + idx * 45} class="fill-base-content/60 font-mono text-[10px]">
                  {List.first(vm.ips) || "No IP"}
                </text>
              </g>
            </svg>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp reachable?(nil, _target_vm, _fabric), do: false

  defp reachable?(selected_uuid, target_vm, fabric) do
    # VMs in the same fabric on active host bridges share network visibility
    selected_vm = Enum.find(fabric.vms, &(&1.uuid == selected_uuid))
    selected_vm != nil and target_vm.uuid != selected_uuid
  end
end
