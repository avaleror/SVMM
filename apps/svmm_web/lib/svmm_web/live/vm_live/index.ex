defmodule SvmmWeb.VmLive.Index do
  @moduledoc "All VMs, filterable and sortable, with totals per state."
  use SvmmWeb, :live_view

  on_mount {SvmmWeb.ListFilters, :vms}

  alias Svmm.Inventory
  alias Svmm.Inventory.Query
  alias SvmmWeb.Format

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "VMs")
     |> assign(:filters, Query.vm_filters(%{}))
     |> assign(:sort, Query.vm_sort(%{}))
     |> assign(:clusters, [])
     |> assign(:hosts, [])
     |> assign(:states, [])
     |> assign(:total, 0)
     |> assign(:shown, 0)
     |> assign(:state_counts, %{})
     |> stream_configure(:vms, dom_id: &"vm-#{&1.agent_id}-#{&1.uuid}")
     |> stream(:vms, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(filters: Query.vm_filters(params), sort: Query.vm_sort(params))
     |> load()}
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("filter", %{"filters" => filters}, socket) do
    {:noreply, push_patch(socket, to: vms_path(filters, socket.assigns.sort))}
  end

  def handle_event("sort", %{"col" => col}, socket) do
    if col in Query.vm_sorts(), do: sort_by(col, socket), else: {:noreply, socket}
  end

  defp sort_by(col, socket) do
    {current, dir} = socket.assigns.sort
    dir = if current == col and dir == :asc, do: :desc, else: :asc
    {:noreply, push_patch(socket, to: vms_path(socket.assigns.filters, {col, dir}))}
  end

  defp vms_path(filters, {col, dir}),
    do: SvmmWeb.ListFilters.vms_path(filters, %{"sort" => col, "dir" => Atom.to_string(dir)})

  defp load(socket) do
    scope = socket.assigns.current_scope
    all = Inventory.list_vms() |> SvmmWeb.Scope.vms(scope)
    vms = Query.vms(all, socket.assigns.filters, socket.assigns.sort)

    socket
    |> assign(:clusters, Inventory.list_clusters() |> SvmmWeb.Scope.clusters(scope))
    |> assign(
      :hosts,
      Inventory.list_hosts()
      |> SvmmWeb.Scope.hosts(scope)
      |> Enum.sort_by(&String.downcase(Format.host_name(&1)))
    )
    |> assign(:states, all |> Enum.map(& &1.effective_state) |> Enum.uniq() |> Enum.sort())
    |> assign(:total, length(all))
    |> assign(:shown, length(vms))
    |> assign(:state_counts, Enum.frequencies_by(all, & &1.effective_state))
    |> SvmmWeb.StreamSync.sync(:vms, vms, &"vm-#{&1.agent_id}-#{&1.uuid}")
  end

  attr :col, :string, required: true
  attr :label, :string, required: true
  attr :sort, :any, required: true
  attr :class, :string, default: nil

  defp sort_header(assigns) do
    ~H"""
    <th class={["px-4 py-2", @class]} aria-sort={aria_sort(@sort, @col)}>
      <button
        type="button"
        phx-click="sort"
        phx-value-col={@col}
        class="inline-flex items-center gap-1 uppercase"
      >
        {@label}
        <span :if={elem(@sort, 0) == @col} aria-hidden="true">
          {if elem(@sort, 1) == :asc, do: "▲", else: "▼"}
        </span>
      </button>
    </th>
    """
  end

  defp aria_sort({col, :asc}, col), do: "ascending"
  defp aria_sort({col, :desc}, col), do: "descending"
  defp aria_sort(_, _), do: "none"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:vms}>
      <.page_header
        title="VMs"
        subtitle={"#{@shown} of #{@total} VMs. State is unknown while the host is offline."}
      >
        <:actions>
          <.link
            :if={Svmm.Auth.Policy.allowed?(@principal, :manage)}
            navigate={~p"/vms/new"}
            id="create-vm-link"
            class="rounded-md border border-primary px-3 py-1.5 text-sm text-primary hover:bg-primary/10"
          >
            Create VM
          </.link>
        </:actions>
      </.page_header>

      <div id="vm-state-counts" class="mb-4 flex flex-wrap gap-2">
        <span
          :for={{state, count} <- Enum.sort(@state_counts)}
          class="inline-flex items-center gap-1.5 rounded-lg border border-base-300 px-2.5 py-1 text-sm"
        >
          <.state_badge state={state} /> <span class="tabular-nums">{count}</span>
        </span>
      </div>

      <SvmmWeb.ListFilters.scope_chips chips={@scope_chips} />

      <form id="vm-filters" phx-change="filter" class="mb-4 flex flex-wrap items-end gap-3">
        <div>
          <label for="f_q" class="block text-xs font-medium text-base-content/65">Search</label>
          <input
            type="search"
            id="f_q"
            name="filters[q]"
            value={@filters["q"]}
            placeholder="Name, UUID, IP or MAC"
            phx-debounce="300"
            class="mt-1 rounded-lg border border-base-300 bg-base-100 px-3 py-1.5 text-sm"
          />
        </div>
        <div>
          <label for="f_cluster" class="block text-xs font-medium text-base-content/65">Cluster</label>
          <select
            id="f_cluster"
            name="filters[cluster]"
            class="mt-1 rounded-lg border border-base-300 bg-base-100 px-3 py-1.5 text-sm"
          >
            <option value="" selected={@filters["cluster"] == ""}>All</option>
            <option value="unassigned" selected={@filters["cluster"] == "unassigned"}>
              Unassigned
            </option>
            <option :for={c <- @clusters} value={c.id} selected={@filters["cluster"] == c.id}>
              {c.name}
            </option>
          </select>
        </div>
        <div>
          <label for="f_host" class="block text-xs font-medium text-base-content/65">Host</label>
          <select
            id="f_host"
            name="filters[host]"
            class="mt-1 rounded-lg border border-base-300 bg-base-100 px-3 py-1.5 text-sm"
          >
            <option value="" selected={@filters["host"] == ""}>All</option>
            <option :for={h <- @hosts} value={h.uuid} selected={@filters["host"] == h.uuid}>
              {Format.host_name(h)}
            </option>
          </select>
        </div>
        <div>
          <label for="f_state" class="block text-xs font-medium text-base-content/65">State</label>
          <select
            id="f_state"
            name="filters[state]"
            class="mt-1 rounded-lg border border-base-300 bg-base-100 px-3 py-1.5 text-sm"
          >
            <option value="" selected={@filters["state"] == ""}>All</option>
            <option :for={s <- @states} value={s} selected={@filters["state"] == Atom.to_string(s)}>
              {Format.state_label(s)}
            </option>
          </select>
          <div>
            <label for="f_origin" class="block text-xs font-medium text-base-content/65">Origin</label>
            <select
              id="f_origin"
              name="filters[origin]"
              class="mt-1 rounded-lg border border-base-300 bg-base-100 px-3 py-1.5 text-sm"
            >
              <option value="" selected={@filters["origin"] == ""}>All</option>
              <option value="managed" selected={@filters["origin"] == "managed"}>Managed</option>
              <option value="external" selected={@filters["origin"] == "external"}>
                External (not made by SVMM)
              </option>
            </select>
          </div>
        </div>
      </form>

      <.empty_state
        :if={@total == 0}
        id="vms-empty"
        message="No VMs yet. VMs appear when an agent reports its libvirt domains."
      />
      <.empty_state
        :if={@total > 0 and @shown == 0}
        id="vms-no-match"
        message="No VM matches these filters."
      />

      <div :if={@shown > 0} class="overflow-x-auto rounded-xl border border-base-300">
        <table class="w-full text-sm" id="vms-table">
          <thead class="bg-base-200/60 text-left text-xs text-base-content/65">
            <tr>
              <.sort_header col="name" label="Name" sort={@sort} />
              <th class="px-4 py-2 uppercase">UUID</th>
              <.sort_header col="state" label="State" sort={@sort} />
              <.sort_header col="host" label="Host" sort={@sort} />
              <.sort_header col="cluster" label="Cluster" sort={@sort} />
              <.sort_header col="vcpus" label="vCPU" sort={@sort} class="text-right" />
              <.sort_header col="memory" label="Memory" sort={@sort} class="text-right" />
              <th class="px-4 py-2 text-right uppercase">CPU</th>
            </tr>
          </thead>
          <tbody id="vms" phx-update="stream" class="divide-y divide-base-300">
            <tr
              :for={{dom_id, vm} <- @streams.vms}
              id={dom_id}
              class={["hover:bg-base-200/40", !vm.alive? && "opacity-60"]}
            >
              <td class="px-4 py-2">
                <.link
                  navigate={~p"/vms/#{vm.agent_id}/#{vm.uuid}"}
                  class="font-medium hover:underline"
                >
                  {vm.name}
                </.link>
                <span
                  :if={vm.origin == :external}
                  id={"origin-#{vm.uuid}"}
                  class="ml-2 rounded-full border border-warning/50 px-2 py-0.5 text-xs text-warning"
                  title="Found on the host, not made by SVMM"
                >
                  external
                </span>
              </td>
              <td class="px-4 py-2 font-mono text-xs text-base-content/65">{vm.uuid}</td>
              <td class="px-4 py-2"><.state_badge state={vm.effective_state} /></td>
              <td class="px-4 py-2">
                <.link
                  :if={vm.host_uuid}
                  navigate={~p"/hosts/#{vm.host_uuid}"}
                  class="hover:underline"
                >
                  {vm.host_name}
                </.link>
                <span :if={!vm.host_uuid} class="text-base-content/65">unknown</span>
              </td>
              <td class="px-4 py-2">{vm.cluster_name}</td>
              <td class="px-4 py-2 text-right tabular-nums">{vm.vcpus}</td>
              <td class="px-4 py-2 text-right tabular-nums">{Format.bytes(vm.memory_bytes)}</td>
              <td class="px-4 py-2 text-right tabular-nums" data-role="cpu">
                {Format.percent(vm.usage && vm.usage.cpu_percent)}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </Layouts.app>
    """
  end
end
