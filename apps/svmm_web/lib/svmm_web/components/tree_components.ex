defmodule SvmmWeb.TreeComponents do
  @moduledoc """
  Components for rendering the hierarchical navigation tree:
  Clusters -> Hosts -> VMs.
  """
  use Phoenix.Component
  use SvmmWeb, :verified_routes

  import SvmmWeb.CoreComponents, only: [icon: 1]

  @doc """
  Renders the collapsible hierarchy tree for the sidebar.
  """
  attr :clusters, :list, default: [], doc: "List of clusters with pre-nested hosts and vms"
  attr :unassigned_hosts, :list, default: [], doc: "List of unassigned hosts"

  attr :current_selection, :map,
    default: nil,
    doc: "Current selection %{type: :cluster | :host | :vm, id: string}"

  def hierarchy_tree(assigns) do
    ~H"""
    <aside
      id="tree-sidebar"
      class="flex flex-col border-r border-base-300 bg-base-100/50 text-sm transition-all"
    >
      <div class="flex items-center justify-between border-b border-base-300 px-3 py-2 text-xs font-semibold uppercase tracking-wider text-base-content/60">
        <span>Topology Tree</span>
      </div>

      <div class="flex-1 overflow-y-auto p-2 space-y-1">
        <%= if @clusters == [] and @unassigned_hosts == [] do %>
          <div class="p-4 text-center text-xs text-base-content/50">
            No clusters or hosts yet.
          </div>
        <% else %>
          <div :for={cluster <- @clusters} id={"tree-cluster-#{cluster.id}"} class="space-y-0.5">
            <div
              data-selected={selected?(@current_selection, :cluster, cluster.id) && "true"}
              class={[
                "group flex items-center justify-between rounded-md px-2 py-1.5 transition-colors",
                selected?(@current_selection, :cluster, cluster.id) &&
                  "bg-primary/10 text-primary font-medium",
                !selected?(@current_selection, :cluster, cluster.id) &&
                  "hover:bg-base-200 text-base-content/80"
              ]}
            >
              <.link
                navigate={~p"/clusters/#{cluster.id}"}
                class="flex items-center gap-1.5 min-w-0 flex-1"
              >
                <.icon name="hero-rectangle-group" class="size-4 shrink-0 text-primary/70" />
                <span class="truncate">{cluster.name}</span>
              </.link>
              <span class="text-xs text-base-content/40 tabular-nums">
                {length(Map.get(cluster, :hosts, []))}
              </span>
            </div>

            <!-- Hosts under cluster -->
            <div class="ml-3 pl-2 border-l border-base-300/60 space-y-0.5">
              <div
                :for={host <- Map.get(cluster, :hosts, [])}
                id={"tree-host-#{host.uuid}"}
                class="space-y-0.5"
              >
                <div
                  data-selected={selected?(@current_selection, :host, host.uuid) && "true"}
                  class={[
                    "flex items-center justify-between rounded-md px-2 py-1 transition-colors text-xs",
                    selected?(@current_selection, :host, host.uuid) &&
                      "bg-primary/10 text-primary font-medium",
                    !selected?(@current_selection, :host, host.uuid) &&
                      "hover:bg-base-200 text-base-content/80"
                  ]}
                >
                  <.link
                    navigate={~p"/hosts/#{host.uuid}"}
                    class="flex items-center gap-1.5 min-w-0 flex-1"
                  >
                    <span class={[
                      "size-1.5 rounded-full shrink-0",
                      host.alive? && "bg-success",
                      !host.alive? && "bg-base-content/30"
                    ]} />
                    <.icon name="hero-server" class="size-3.5 shrink-0 text-base-content/50" />
                    <span class="truncate">{host.hostname || host.uuid}</span>
                  </.link>
                </div>

                <!-- VMs under host -->
                <div
                  :if={Map.get(host, :vms, []) != []}
                  class="ml-3 pl-2 border-l border-base-300/40 space-y-0.5"
                >
                  <div
                    :for={vm <- Map.get(host, :vms, [])}
                    id={"tree-vm-#{vm.uuid}"}
                    data-selected={selected?(@current_selection, :vm, vm.uuid) && "true"}
                    class={[
                      "flex items-center gap-1.5 rounded-md px-2 py-0.5 transition-colors text-xs",
                      selected?(@current_selection, :vm, vm.uuid) &&
                        "bg-primary/10 text-primary font-medium",
                      !selected?(@current_selection, :vm, vm.uuid) &&
                        "hover:bg-base-200 text-base-content/70"
                    ]}
                  >
                    <.link
                      navigate={~p"/vms/#{vm.agent_id}/#{vm.uuid}"}
                      class="flex items-center gap-1.5 min-w-0 flex-1"
                    >
                      <span class={[
                        "size-1.5 rounded-full shrink-0",
                        vm.effective_state == :running && "bg-success animate-pulse",
                        vm.effective_state == :paused && "bg-warning",
                        vm.effective_state in [:shutoff, :crashed] && "bg-base-content/30"
                      ]} />
                      <.icon name="hero-cpu-chip" class="size-3 shrink-0 text-base-content/40" />
                      <span class="truncate">{vm.name}</span>
                    </.link>
                  </div>
                </div>
              </div>
            </div>
          </div>

          <!-- Unassigned Hosts Branch -->
          <div
            :if={@unassigned_hosts != []}
            id="tree-unassigned"
            class="mt-2 pt-2 border-t border-base-300 space-y-0.5"
          >
            <div class="px-2 py-1 text-xs font-semibold text-base-content/50 uppercase">
              Unassigned Hosts
            </div>
            <div class="ml-2 pl-2 border-l border-base-300/60 space-y-0.5">
              <div :for={host <- @unassigned_hosts} id={"tree-host-#{host.uuid}"}>
                <div
                  data-selected={selected?(@current_selection, :host, host.uuid) && "true"}
                  class={[
                    "flex items-center justify-between rounded-md px-2 py-1 transition-colors text-xs",
                    selected?(@current_selection, :host, host.uuid) &&
                      "bg-primary/10 text-primary font-medium",
                    !selected?(@current_selection, :host, host.uuid) &&
                      "hover:bg-base-200 text-base-content/80"
                  ]}
                >
                  <.link
                    navigate={~p"/hosts/#{host.uuid}"}
                    class="flex items-center gap-1.5 min-w-0 flex-1"
                  >
                    <span class={[
                      "size-1.5 rounded-full shrink-0",
                      host.alive? && "bg-success",
                      !host.alive? && "bg-base-content/30"
                    ]} />
                    <.icon name="hero-server" class="size-3.5 shrink-0 text-base-content/50" />
                    <span class="truncate">{host.hostname || host.uuid}</span>
                  </.link>
                </div>
              </div>
            </div>
          </div>
        <% end %>
      </div>
    </aside>
    """
  end

  defp selected?(%{type: type, id: id}, target_type, target_id) do
    type == target_type and to_string(id) == to_string(target_id)
  end

  defp selected?(_, _, _), do: false
end
