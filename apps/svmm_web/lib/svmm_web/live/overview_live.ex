defmodule SvmmWeb.OverviewLive do
  @moduledoc """
  The home page: how many clusters, hosts and VMs there are, and what needs attention
  (offline hosts, agents without libvirt, hosts seen through a session connection only).
  The state of the SVMM server itself lives under Infrastructure.
  """
  use SvmmWeb, :live_view

  alias SvmmWeb.{Format, Scope}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, "Overview") |> load()}
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  defp load(socket) do
    now = DateTime.utc_now()
    principal = socket.assigns.principal
    %{hosts: hosts, connections: connections, counts: counts} = Scope.snapshot(principal, now)

    socket
    |> assign(:now, now)
    |> assign(:counts, counts)
    |> assign(
      :attention,
      attention(hosts, connections)
    )
  end

  # {id, link, text} per thing that needs a look, most serious first.
  defp attention(hosts, connections) do
    offline =
      for h <- hosts,
          not h.alive?,
          do: {"offline-#{h.uuid}", host_path(h), "#{Format.host_name(h)} is offline"}

    no_libvirt =
      for c <- connections,
          c.libvirt_status == :unavailable,
          do:
            {"libvirt-#{c.agent_id}", host_path(c), "agent #{c.agent_id}: libvirt does not work"}

    limited =
      for h <- hosts,
          h.alive?,
          h.limited_visibility?,
          do:
            {"limited-#{h.uuid}", host_path(h),
             "#{Format.host_name(h)} is only seen through a session connection"}

    offline ++ no_libvirt ++ limited
  end

  defp host_path(%{uuid: uuid}) when is_binary(uuid), do: "/hosts/#{uuid}"
  defp host_path(%{host_uuid: uuid}) when is_binary(uuid), do: "/hosts/#{uuid}"
  defp host_path(_), do: "/hosts"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:overview}>
      <.page_header title="Overview" subtitle="What SVMM manages, and what needs attention." />

      <section class="grid grid-cols-2 gap-4 lg:grid-cols-4" aria-label="Summary">
        <.stat id="stat-clusters" label="Clusters" value={@counts.clusters} />
        <.stat
          id="stat-hosts"
          label="Hosts"
          value={@counts.hosts}
          hint={"#{@counts.alive_hosts} alive"}
        />
        <.stat
          id="stat-connections"
          label="Agent connections"
          value={@counts.connections}
          hint={"#{@counts.alive_connections} alive"}
        />
        <.stat
          id="stat-vms"
          label="VMs"
          value={@counts.vms}
          hint={"#{Map.get(@counts.vms_by_state, :running, 0)} running"}
        />
      </section>

      <section class="mt-8" aria-labelledby="attention-title">
        <h2
          id="attention-title"
          class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
        >
          Needs attention
        </h2>
        <p
          :if={@attention == []}
          id="attention-none"
          class="rounded-xl border border-base-300 px-4 py-3 text-sm text-base-content/65"
        >
          Everything reported is fine.
        </p>
        <ul
          :if={@attention != []}
          id="attention"
          class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm"
        >
          <li :for={{id, path, text} <- @attention} id={"attention-#{id}"} class="px-4 py-2">
            <.link navigate={path} class="hover:underline">{text}</.link>
          </li>
        </ul>
      </section>
    </Layouts.app>
    """
  end
end
