defmodule SvmmWeb.ServerLive do
  @moduledoc "State of the SVMM server: nodes, roles, agents and health."
  use SvmmWeb, :live_view

  alias Svmm.{Inventory, Server}
  alias SvmmWeb.Format

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, "Server") |> load()}
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  defp load(socket) do
    socket
    |> assign(:status, Server.Status.snapshot())
    |> assign(:counts, Inventory.counts())
    |> assign(:topology, Svmm.Topology.report().totals)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:server}>
      <.page_header title="Server" subtitle="State of the SVMM control plane and what it manages." />

      <section class="grid grid-cols-2 gap-4 lg:grid-cols-4" aria-label="Summary">
        <.stat id="stat-primaries" label="Primaries" value={@status.primaries} />
        <.stat id="stat-replicas" label="Replicas" value={@status.replicas} />
        <.stat
          id="stat-agents"
          label="Connected agents"
          value={@status.connected_agents}
          hint={"#{@status.registered_agents} registered"}
        />
        <.stat
          id="stat-uptime"
          label="Uptime"
          value={Format.duration(@status.uptime_seconds)}
          hint={"version #{@status.version}"}
        />
      </section>

      <section class="mt-8" aria-labelledby="nodes-title">
        <h2
          id="nodes-title"
          class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
        >
          SVMM nodes
        </h2>
        <div class="overflow-x-auto rounded-xl border border-base-300">
          <table class="w-full text-sm" id="nodes">
            <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
              <tr>
                <th class="px-4 py-2">Node</th>
                <th class="px-4 py-2">IP address</th>
                <th class="px-4 py-2">Role</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-300">
              <tr :for={node <- @status.nodes} id={"node-#{node.name}"}>
                <td class="px-4 py-2 font-mono">
                  {node.name}
                  <span :if={node.self?} class="ml-1 text-xs text-base-content/65">(this node)</span>
                </td>
                <td class="px-4 py-2 font-mono">{node.ip || "-"}</td>
                <td class="px-4 py-2">{node.role}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p class="mt-2 text-xs text-base-content/65">
          Only nodes currently connected to this one are listed.
        </p>
      </section>

      <section class="mt-8 grid gap-6 lg:grid-cols-2">
        <div aria-labelledby="health-title">
          <h2
            id="health-title"
            class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
          >
            Health
          </h2>
          <ul class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm" id="health">
            <li class="flex items-center justify-between px-4 py-2">
              EKV store <.alive_badge alive={@status.ekv_up?} />
            </li>
            <li class="flex items-center justify-between px-4 py-2">
              gRPC listener <.alive_badge alive={@status.grpc_listening?} />
            </li>
          </ul>
        </div>

        <div aria-labelledby="inventory-title">
          <h2
            id="inventory-title"
            class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
          >
            Topology
          </h2>
          <ul
            class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm"
            id="inventory"
          >
            <li class="flex justify-between px-4 py-2">
              <.link navigate={~p"/clusters"} class="hover:underline">Clusters</.link>
              <span class="tabular-nums">{@topology.clusters}</span>
            </li>
            <li class="flex justify-between px-4 py-2">
              <.link navigate={~p"/hosts"} class="hover:underline">Hosts</.link>
              <span class="tabular-nums">{@counts.alive_hosts} alive / {@topology.hosts}</span>
            </li>
            <li class="flex justify-between px-4 py-2">
              <span>Agent connections</span>
              <span class="tabular-nums">
                {@counts.alive_connections} alive / {@counts.connections}
                <span :if={@counts.libvirt_down > 0} class="text-warning">
                  ({@counts.libvirt_down} without libvirt)
                </span>
              </span>
            </li>
            <li class="flex justify-between px-4 py-2">
              <.link navigate={~p"/vms"} class="hover:underline">VMs</.link>
              <span class="tabular-nums">{@topology.vms}</span>
            </li>
          </ul>
          <p class="mt-2 text-xs text-base-content/65">
            Persisted: survives a restart. Alive/offline is runtime and starts empty after one.
          </p>
        </div>
      </section>
    </Layouts.app>
    """
  end
end
