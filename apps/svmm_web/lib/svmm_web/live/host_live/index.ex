defmodule SvmmWeb.HostLive.Index do
  @moduledoc "All hosts with liveness, connection types and capacity."
  use SvmmWeb, :live_view

  on_mount {SvmmWeb.ListFilters, :hosts}

  alias Svmm.Inventory
  alias Svmm.Inventory.Query
  alias SvmmWeb.Format

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Hosts")
     |> assign(:filters, Query.host_filters(%{}))
     |> assign(
       :clusters,
       Inventory.list_clusters() |> SvmmWeb.Scope.clusters(socket.assigns.principal)
     )
     |> assign(:now, DateTime.utc_now())
     |> assign(:total, 0)
     |> assign(:hostless, [])
     |> assign(:shown, 0)
     |> stream_configure(:hosts, dom_id: &"host-#{&1.uuid}")
     |> stream(:hosts, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, socket |> assign(:filters, Query.host_filters(params)) |> load()}
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("filter", %{"filters" => filters}, socket) do
    {:noreply, push_patch(socket, to: SvmmWeb.ListFilters.hosts_path(filters))}
  end

  defp load(socket) do
    now = DateTime.utc_now()
    scope = socket.assigns.current_scope
    all = Inventory.list_hosts(now) |> SvmmWeb.Scope.hosts(scope)

    hosts = all |> Query.hosts(socket.assigns.filters) |> Enum.map(&with_ago(&1, now))

    socket
    |> assign(:now, now)
    |> assign(:clusters, Inventory.list_clusters() |> SvmmWeb.Scope.clusters(scope))
    |> assign(:total, length(all))
    |> assign(
      :hostless,
      Inventory.list_connections([host: :none], now) |> SvmmWeb.Scope.connections(scope, all)
    )
    |> assign(:shown, length(hosts))
    |> SvmmWeb.StreamSync.sync(:hosts, hosts, &"host-#{&1.uuid}")
  end

  # A streamed row is drawn once and not again when `@now` changes, so what depends on the time
  # is part of the row: the row is sent again only when its text changes.
  defp with_ago(host, now) do
    host
    |> Map.put(:seen_ago, Format.ago(host.last_seen, now))
    |> Map.update!(:connections, fn conns ->
      Enum.map(conns, &Map.put(&1, :seen_ago, Format.ago(&1.last_seen, now)))
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:hosts}>
      <.page_header
        title="Hosts"
        subtitle={"#{@shown} of #{@total} hosts. A host is alive when an agent has been heard from recently."}
      />

      <SvmmWeb.ListFilters.scope_chips chips={@scope_chips} />

      <form id="host-filters" phx-change="filter" class="mb-4 flex flex-wrap items-end gap-3">
        <div>
          <label for="f_q" class="block text-xs font-medium text-base-content/65">Search</label>
          <input
            type="search"
            id="f_q"
            name="filters[q]"
            value={@filters["q"]}
            placeholder="Name or UUID"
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
          <label for="f_state" class="block text-xs font-medium text-base-content/65">State</label>
          <select
            id="f_state"
            name="filters[state]"
            class="mt-1 rounded-lg border border-base-300 bg-base-100 px-3 py-1.5 text-sm"
          >
            <option value="" selected={@filters["state"] == ""}>All</option>
            <option value="alive" selected={@filters["state"] == "alive"}>Alive</option>
            <option value="offline" selected={@filters["state"] == "offline"}>Offline</option>
          </select>
        </div>
      </form>

      <.empty_state
        :if={@total == 0}
        id="hosts-empty"
        message="No hosts yet. Hosts appear when an agent connects and registers."
      />
      <.empty_state
        :if={@total > 0 and @shown == 0}
        id="hosts-no-match"
        message="No host matches these filters."
      />

      <div :if={@shown > 0} class="overflow-x-auto rounded-xl border border-base-300">
        <table class="w-full text-sm" id="hosts-table">
          <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
            <tr>
              <th class="px-4 py-2">Host</th>
              <th class="px-4 py-2">Cluster</th>
              <th class="px-4 py-2">Connections</th>
              <th class="px-4 py-2">State</th>
              <th class="px-4 py-2">Last seen</th>
              <th class="px-4 py-2 text-right">CPUs</th>
              <th class="px-4 py-2 text-right">Memory</th>
              <th class="px-4 py-2 text-right">VMs</th>
            </tr>
          </thead>
          <tbody id="hosts" phx-update="stream" class="divide-y divide-base-300">
            <tr
              :for={{dom_id, host} <- @streams.hosts}
              id={dom_id}
              class={["hover:bg-base-200/40", !host.alive? && "opacity-60"]}
            >
              <td class="px-4 py-2">
                <.link navigate={~p"/hosts/#{host.uuid}"} class="font-medium hover:underline">
                  {Format.host_name(host)}
                </.link>
                <div class="font-mono text-xs text-base-content/65">{host.uuid}</div>
              </td>
              <td class="px-4 py-2">{host.cluster_name}</td>
              <td class="px-4 py-2">
                <span class="flex flex-wrap gap-1">
                  <.connection_badge
                    :for={conn <- host.connections}
                    type={conn.connection_type}
                    user={conn.user}
                  />
                </span>
                <span :if={host.limited_visibility?} class="text-xs text-warning">
                  limited visibility
                </span>
                <details
                  phx-mounted={JS.ignore_attributes(["open"])}
                  id={"#{dom_id}-connections"}
                  class="mt-1 text-xs"
                >
                  <summary class="cursor-pointer text-base-content/65 hover:underline">
                    {length(host.connections)} {if length(host.connections) == 1,
                      do: "connection",
                      else: "connections"}
                  </summary>
                  <ul class="mt-1 space-y-1">
                    <li :for={conn <- host.connections} id={"#{dom_id}-conn-#{conn.agent_id}"}>
                      <span class="font-mono">{conn.agent_id}</span>
                      <span class="text-base-content/65">
                        {conn.connection_type}{if conn.user not in [nil, ""], do: " (#{conn.user})"} · agent {Format.agent_version_note(
                          conn.agent_version
                        )} · libvirt {conn.libvirt_status} · seen {conn.seen_ago}
                      </span>
                      <.alive_badge alive={conn.alive?} goodbye={conn.goodbye} />
                      <div
                        :if={note = Svmm.AgentCompat.message(Svmm.AgentCompat.status(conn))}
                        id={"#{dom_id}-conn-#{conn.agent_id}-compat"}
                        class="text-xs text-warning"
                      >
                        {note}
                      </div>
                    </li>
                  </ul>
                </details>
              </td>
              <td class="px-4 py-2"><.alive_badge alive={host.alive?} goodbye={host.goodbye} /></td>
              <td class="px-4 py-2 text-base-content/70">{host.seen_ago}</td>
              <td class="px-4 py-2 text-right tabular-nums">{host.cpu_count}</td>
              <td class="px-4 py-2 text-right tabular-nums">{Format.bytes(host.memory_bytes)}</td>
              <td class="px-4 py-2 text-right tabular-nums">{host.vm_count}</td>
            </tr>
          </tbody>
        </table>
      </div>

      <section :if={@hostless != []} class="mt-8" aria-labelledby="hostless-title">
        <h2
          id="hostless-title"
          class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
        >
          Agents without a host
        </h2>
        <div class="overflow-x-auto rounded-xl border border-base-300">
          <table class="w-full text-sm" id="hostless-agents">
            <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
              <tr>
                <th class="px-4 py-2">Agent</th>
                <th class="px-4 py-2">State</th>
                <th class="px-4 py-2">Libvirt</th>
                <th class="px-4 py-2">Last seen</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-300">
              <tr :for={conn <- @hostless} id={"hostless-#{conn.agent_id}"}>
                <td class="px-4 py-2 font-mono text-xs">
                  {conn.agent_id}
                  <div class="text-base-content/65" title="Agent version">
                    agent {Format.agent_version_note(conn.agent_version)}
                  </div>
                </td>
                <td class="px-4 py-2"><.alive_badge alive={conn.alive?} goodbye={conn.goodbye} /></td>
                <td class="px-4 py-2 text-xs text-warning">
                  unavailable
                  <div :if={conn.libvirt_error != ""} class="text-base-content/65">
                    {conn.libvirt_error}
                  </div>
                </td>
                <td class="px-4 py-2 text-base-content/70">{Format.ago(conn.last_seen, @now)}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p class="mt-2 text-xs text-base-content/65">
          These agents are connected but libvirt does not work on their machine, so no host is known yet.
        </p>
      </section>
    </Layouts.app>
    """
  end
end
