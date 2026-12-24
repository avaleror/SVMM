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
      phx-hook=".TreeState"
      class="flex flex-col border-r border-base-300 bg-base-100/50 text-sm transition-all"
    >
      <div class="flex items-center justify-between border-b border-base-300 px-3 py-2 text-xs font-semibold uppercase tracking-wider text-base-content/65">
        <span>Topology Tree</span>
        <button
          type="button"
          id="tree-toggle"
          data-tree-toggle
          aria-controls="tree-body"
          aria-expanded="true"
          title="Hide or show the tree"
          class="rounded px-1.5 py-0.5 normal-case tracking-normal hover:bg-base-200"
        >
          Hide
        </button>
      </div>

      <div id="tree-body" class="flex-1 overflow-y-auto p-2 space-y-1">
        <%= if @clusters == [] and @unassigned_hosts == [] do %>
          <div class="p-4 text-center text-xs text-base-content/65">
            No clusters or hosts yet.
          </div>
        <% else %>
          <details
            :for={cluster <- @clusters}
            id={"tree-cluster-#{cluster.id}"}
            data-tree-id={"cluster-#{cluster.id}"}
            open
            class="group/cluster space-y-0.5"
          >
            <summary
              data-selected={selected?(@current_selection, :cluster, cluster.id) && "true"}
              class={[
                "flex cursor-pointer list-none items-center gap-1 rounded-md px-2 py-1.5 transition-colors [&::-webkit-details-marker]:hidden",
                selected?(@current_selection, :cluster, cluster.id) &&
                  "bg-primary/10 text-primary font-medium",
                !selected?(@current_selection, :cluster, cluster.id) &&
                  "hover:bg-base-200 text-base-content/80"
              ]}
            >
              <.icon
                name="hero-chevron-right"
                class="size-3 shrink-0 text-base-content/65 transition-transform group-open/cluster:rotate-90"
              />
              <.link
                navigate={~p"/clusters/#{cluster.id}"}
                class="flex items-center gap-1.5 min-w-0 flex-1"
              >
                <.icon name="hero-rectangle-group" class="size-4 shrink-0 text-primary/70" />
                <span class="truncate">{cluster.name}</span>
              </.link>
              <span class="text-xs text-base-content/65 tabular-nums">
                {length(Map.get(cluster, :hosts, []))}
              </span>
            </summary>

            <!-- Hosts under cluster -->
            <div class="ml-3 pl-2 border-l border-base-300/60 space-y-0.5">
              <details
                :for={host <- Map.get(cluster, :hosts, [])}
                id={"tree-host-#{host.uuid}"}
                data-tree-id={"host-#{host.uuid}"}
                open
                class="group/host space-y-0.5"
              >
                <summary
                  data-selected={selected?(@current_selection, :host, host.uuid) && "true"}
                  class={[
                    "flex cursor-pointer list-none items-center gap-1 rounded-md px-2 py-1 transition-colors text-xs [&::-webkit-details-marker]:hidden",
                    selected?(@current_selection, :host, host.uuid) &&
                      "bg-primary/10 text-primary font-medium",
                    !selected?(@current_selection, :host, host.uuid) &&
                      "hover:bg-base-200 text-base-content/80"
                  ]}
                >
                  <.icon
                    name="hero-chevron-right"
                    class="size-3 shrink-0 text-base-content/65 transition-transform group-open/host:rotate-90"
                  />
                  <.link
                    navigate={~p"/hosts/#{host.uuid}"}
                    class="flex items-center gap-1.5 min-w-0 flex-1"
                  >
                    <span class={[
                      "size-1.5 rounded-full shrink-0",
                      host.alive? && "bg-success",
                      !host.alive? && "bg-base-content/30"
                    ]} />
                    <.icon name="hero-server" class="size-3.5 shrink-0 text-base-content/65" />
                    <span class="truncate">{host.hostname || host.uuid}</span>
                  </.link>
                </summary>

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
                      <.icon name="hero-cpu-chip" class="size-3 shrink-0 text-base-content/65" />
                      <span class="truncate">{vm.name}</span>
                    </.link>
                  </div>
                </div>
              </details>
            </div>
          </details>

          <!-- Unassigned Hosts Branch -->
          <div
            :if={@unassigned_hosts != []}
            id="tree-unassigned"
            class="mt-2 pt-2 border-t border-base-300 space-y-0.5"
          >
            <div class="px-2 py-1 text-xs font-semibold text-base-content/65 uppercase">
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
                    <.icon name="hero-server" class="size-3.5 shrink-0 text-base-content/65" />
                    <span class="truncate">{host.hostname || host.uuid}</span>
                  </.link>
                </div>
              </div>
            </div>
          </div>
        <% end %>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TreeState">
        // Which branches are closed, and whether the whole tree is hidden, is kept in this browser.
        const KEY = "svmm:tree"
        const read = () => { try { return JSON.parse(localStorage.getItem(KEY)) || {} } catch (_) { return {} } }
        const write = (state) => localStorage.setItem(KEY, JSON.stringify(state))

        export default {
          mounted() {
            this.onToggle = (event) => {
              const el = event.target
              if (!(el instanceof HTMLDetailsElement) || !el.dataset.treeId) return
              const state = read()
              state.closed = (state.closed || []).filter((id) => id !== el.dataset.treeId)
              if (!el.open) state.closed.push(el.dataset.treeId)
              write(state)
            }
            // `toggle` does not bubble: listen while it travels down.
            this.el.addEventListener("toggle", this.onToggle, true)
            this.button = this.el.querySelector("[data-tree-toggle]")
            this.onClick = () => {
              const state = read()
              state.hidden = !state.hidden
              write(state)
              this.apply()
            }
            this.button.addEventListener("click", this.onClick)
            this.apply()
          },
          updated() { this.apply() },
          destroyed() {
            this.el.removeEventListener("toggle", this.onToggle, true)
            this.button && this.button.removeEventListener("click", this.onClick)
          },
          apply() {
            const state = read()
            const closed = new Set(state.closed || [])
            this.el.querySelectorAll("details[data-tree-id]").forEach((el) => {
              const open = !closed.has(el.dataset.treeId)
              if (el.open !== open) el.open = open
            })
            const body = this.el.querySelector("#tree-body")
            body.hidden = !!state.hidden
            this.button.textContent = state.hidden ? "Show" : "Hide"
            this.button.setAttribute("aria-expanded", state.hidden ? "false" : "true")
          }
        }
      </script>
    </aside>
    """
  end

  defp selected?(%{type: type, id: id}, target_type, target_id) do
    type == target_type and to_string(id) == to_string(target_id)
  end

  defp selected?(_, _, _), do: false
end
