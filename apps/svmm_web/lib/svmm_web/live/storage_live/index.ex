defmodule SvmmWeb.StorageLive.Index do
  @moduledoc """
  Overview of all storage pools:
  - Shared pools (NFS, iSCSI spanning cluster hosts)
  - Local host pools (directory, filesystem)
  - VM disk allocations and capacity utilization
  """
  use SvmmWeb, :live_view

  alias Svmm.StorageVisibility
  alias SvmmWeb.Format

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Storage")
     |> assign(:active_tab, :shared)
     |> load()}
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    active_tab = if tab == "local", do: :local, else: :shared
    {:noreply, assign(socket, :active_tab, active_tab)}
  end

  defp load(socket) do
    principal = SvmmWeb.Scope.view_principal(socket.assigns.current_scope)

    %{shared_pools: shared, local_pools: local} =
      StorageVisibility.summary(principal, DateTime.utc_now())

    socket
    |> assign(:shared_pools, shared)
    |> assign(:local_pools, local)
  end

  defp capacity_pct(%{capacity_bytes: cap, available_bytes: avail})
       when is_number(cap) and cap > 0 and is_number(avail) do
    used = cap - avail
    round(used * 100 / cap)
  end

  defp capacity_pct(_), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:storage}>
      <div class="flex flex-wrap items-center justify-between gap-4">
        <.page_header
          title="Storage Pools"
          subtitle="Shared NFS/iSCSI volumes and local host directory pools across compute clusters."
        />

        <div class="flex items-center gap-1 rounded-lg border border-base-300 bg-base-200/50 p-1 text-xs">
          <button
            type="button"
            id="tab-shared"
            phx-click="switch_tab"
            phx-value-tab="shared"
            class={[
              "flex items-center gap-1.5 rounded-md px-3 py-1.5 font-medium transition",
              @active_tab == :shared && "bg-base-100 text-base-content shadow-xs",
              @active_tab != :shared && "text-base-content/65 hover:text-base-content"
            ]}
          >
            <.icon name="hero-circle-stack" class="size-4" /> Shared Pools ({length(@shared_pools)})
          </button>
          <button
            type="button"
            id="tab-local"
            phx-click="switch_tab"
            phx-value-tab="local"
            class={[
              "flex items-center gap-1.5 rounded-md px-3 py-1.5 font-medium transition",
              @active_tab == :local && "bg-base-100 text-base-content shadow-xs",
              @active_tab != :local && "text-base-content/65 hover:text-base-content"
            ]}
          >
            <.icon name="hero-folder" class="size-4" /> Local Pools ({length(@local_pools)})
          </button>
        </div>
      </div>

      <div :if={@shared_pools == [] and @local_pools == []} id="storage-empty" class="mt-8">
        <.empty_state message="No storage pools reported by compute hosts." />
      </div>

      <!-- Shared Pools Tab -->
      <div
        :if={(@shared_pools != [] or @local_pools != []) and @active_tab == :shared}
        id="shared-pools"
        class="mt-6 space-y-6"
      >
        <div
          :if={@shared_pools == []}
          class="p-6 rounded-xl border border-base-300 text-center text-sm text-base-content/65"
        >
          No shared network storage pools configured (e.g. NFS / iSCSI).
        </div>

        <div
          :for={pool <- @shared_pools}
          id={"pool-#{pool.name}"}
          class="rounded-xl border border-base-300 bg-base-100 overflow-hidden shadow-xs"
        >
          <div class="border-b border-base-300 bg-base-200/60 px-4 py-3 flex flex-wrap items-center justify-between gap-2">
            <div class="flex items-center gap-3">
              <span class="font-semibold text-base">{pool.name}</span>
              <span class="rounded bg-primary/10 px-2 py-0.5 font-mono text-xs text-primary font-medium">
                {pool.type}
              </span>
              <span class="font-mono text-xs text-base-content/65">{pool.path}</span>
            </div>
            <div :if={pool.capacity_bytes} class="flex items-center gap-3 text-xs">
              <span class="text-base-content/65">
                {Format.bytes(pool.capacity_bytes - (pool.available_bytes || 0))} used of {Format.bytes(
                  pool.capacity_bytes
                )}
              </span>
              <div
                :if={pct = capacity_pct(pool)}
                class="w-24 bg-base-300 rounded-full h-2 overflow-hidden"
              >
                <div
                  class={["h-full", pct > 85 && "bg-error", pct <= 85 && "bg-primary"]}
                  style={"width: #{pct}%"}
                />
              </div>
            </div>
          </div>

          <!-- Mounted Hosts -->
          <div class="px-4 py-2 bg-base-100 border-b border-base-300 text-xs flex flex-wrap gap-2 items-center">
            <span class="text-base-content/65 uppercase font-semibold">Member Hosts:</span>
            <span
              :for={h <- pool.hosts}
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

          <!-- VMs using this pool -->
          <div class="overflow-x-auto">
            <table class="w-full text-sm">
              <thead class="bg-base-200/30 text-left text-xs uppercase text-base-content/65 border-b border-base-300">
                <tr>
                  <th class="px-4 py-2.5">Virtual Machine</th>
                  <th class="px-4 py-2.5">Disk Image Path</th>
                  <th class="px-4 py-2.5">State</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-base-300">
                <tr :if={pool.vms == []}>
                  <td colspan="3" class="px-4 py-4 text-center text-xs text-base-content/65">
                    No virtual machine disks are currently stored in this pool.
                  </td>
                </tr>
                <tr :for={vm <- pool.vms} id={"vm-disk-#{vm.uuid}"}>
                  <td class="px-4 py-2.5 font-medium">
                    <.link navigate={~p"/vms/#{vm.agent_id}/#{vm.uuid}"} class="hover:underline">
                      {vm.name}
                    </.link>
                  </td>
                  <td class="px-4 py-2.5 font-mono text-xs text-base-content/70">
                    {vm.disk_source}
                  </td>
                  <td class="px-4 py-2.5">
                    <.state_badge state={vm.state} />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </div>

      <!-- Local Pools Tab -->
      <div
        :if={(@shared_pools != [] or @local_pools != []) and @active_tab == :local}
        id="local-pools"
        class="mt-6 space-y-6"
      >
        <div
          :if={@local_pools == []}
          class="p-6 rounded-xl border border-base-300 text-center text-sm text-base-content/65"
        >
          No host-local directory pools reported.
        </div>

        <div
          :for={pool <- @local_pools}
          id={"local-pool-#{pool.host_uuid}-#{pool.name}"}
          class="rounded-xl border border-base-300 bg-base-100 overflow-hidden shadow-xs"
        >
          <div class="border-b border-base-300 bg-base-200/60 px-4 py-3 flex flex-wrap items-center justify-between gap-2">
            <div class="flex items-center gap-3">
              <span class="font-semibold text-base">{pool.name}</span>
              <span class="rounded bg-base-300/60 px-2 py-0.5 font-mono text-xs text-base-content/70">
                {pool.type}
              </span>
              <span class="font-mono text-xs text-base-content/65">{pool.path}</span>
              <span class="text-xs text-base-content/65">on
              <.link navigate={~p"/hosts/#{pool.host_uuid}"} class="underline font-medium">{pool.hostname}</.link></span>
            </div>
            <div :if={pool.capacity_bytes} class="flex items-center gap-3 text-xs">
              <span class="text-base-content/65">
                {Format.bytes(pool.capacity_bytes - (pool.available_bytes || 0))} used of {Format.bytes(
                  pool.capacity_bytes
                )}
              </span>
              <div
                :if={pct = capacity_pct(pool)}
                class="w-24 bg-base-300 rounded-full h-2 overflow-hidden"
              >
                <div
                  class={["h-full", pct > 85 && "bg-error", pct <= 85 && "bg-primary"]}
                  style={"width: #{pct}%"}
                />
              </div>
            </div>
          </div>

          <div class="overflow-x-auto">
            <table class="w-full text-sm">
              <thead class="bg-base-200/30 text-left text-xs uppercase text-base-content/65 border-b border-base-300">
                <tr>
                  <th class="px-4 py-2.5">Virtual Machine</th>
                  <th class="px-4 py-2.5">Disk Image Path</th>
                  <th class="px-4 py-2.5">State</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-base-300">
                <tr :if={pool.vms == []}>
                  <td colspan="3" class="px-4 py-4 text-center text-xs text-base-content/65">
                    No virtual machine disks are currently stored in this pool.
                  </td>
                </tr>
                <tr :for={vm <- pool.vms} id={"local-vm-disk-#{vm.uuid}"}>
                  <td class="px-4 py-2.5 font-medium">
                    <.link navigate={~p"/vms/#{vm.agent_id}/#{vm.uuid}"} class="hover:underline">
                      {vm.name}
                    </.link>
                  </td>
                  <td class="px-4 py-2.5 font-mono text-xs text-base-content/70">
                    {vm.disk_source}
                  </td>
                  <td class="px-4 py-2.5">
                    <.state_badge state={vm.state} />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
