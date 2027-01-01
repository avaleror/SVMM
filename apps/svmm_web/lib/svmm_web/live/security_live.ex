defmodule SvmmWeb.SecurityLive do
  @moduledoc """
  The security log, for administrators: what was refused and who did what (the audit trail,
  `Svmm.Audit`), and the agents that were refused a host.

  An agent's certificate belongs to the host UUID it first registered. The same certificate
  on a host with another UUID, or a certificate claiming the UUID of a host that belongs to
  another agent (also as another kind of connection than it had), is not believed: nothing is
  taken from it and it is listed here, with a button for an administrator to say that it really
  is the same host (a reinstall, a second agent).
  """
  use SvmmWeb, :live_view

  alias Svmm.{Audit, Topology}

  @limit 200

  @filters %{
    "security" => [action: "agent."],
    "denied" => [outcome: :denied],
    "all" => []
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, "Security log") |> assign(:filter, "security") |> load()}
  end

  @impl true
  def handle_event("filter", %{"filter" => filter}, socket) when is_map_key(@filters, filter),
    do: {:noreply, socket |> assign(:filter, filter) |> load()}

  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  # An administrator says the refused agent is the host it claims to be.
  def handle_event("allow", %{"agent" => agent, "host" => host}, socket) do
    refused =
      Enum.find(socket.assigns.refused, &(&1.agent_id == agent and &1.refused_uuid == host))

    with %{} <- refused,
         :ok <- Topology.bind(agent, host) do
      Audit.record(%{
        actor: socket.assigns.current_user.username,
        via: :session,
        action: "agent.host_allowed",
        target: host,
        outcome: :ok,
        detail: %{agent_id: agent}
      })

      {:noreply,
       socket
       |> put_flash(:info, "#{agent} may now be the host #{host}: it registers again on its own.")
       |> load()}
    else
      _ -> {:noreply, put_flash(socket, :error, "That agent is not waiting for a decision.")}
    end
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  def handle_info(_other, socket), do: {:noreply, socket}

  defp load(socket) do
    opts = Map.fetch!(@filters, socket.assigns.filter)
    connections = Topology.list_connections()

    socket
    |> assign(:entries, Audit.list([limit: @limit] ++ opts))
    |> assign(:refused, Enum.filter(connections, &is_binary(&1[:refused_uuid])))
    |> assign(:others, for(c <- connections, r <- others(c), do: {c, r}))
  end

  # What was refused with the id of an agent, except what waits for a decision (listed above it).
  defp others(c),
    do: Map.get(c, :refusals, []) -- [%{host: c[:refused_uuid], kind: c[:refused_as]}]

  defp limit, do: @limit

  defp at(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")
  defp at(_), do: ""

  defp detail(map) when map_size(map) == 0, do: ""
  defp detail(map), do: Enum.map_join(map, ", ", fn {k, v} -> "#{k}: #{inspect_value(v)}" end)

  defp inspect_value(v) when is_binary(v), do: v
  defp inspect_value(v), do: inspect(v)

  # Why the agent is waiting: its certificate was seen with another host, it claims the host of
  # another agent, or it connects to its own host as another agent also does.
  defp reason(%{host_uuid: nil, refused_uuid: uuid}),
    do: "duplicate host UUID: claims the host #{uuid}, which belongs to another agent"

  defp reason(%{host_uuid: uuid, refused_uuid: uuid} = c),
    do: "connects to its host #{uuid} as #{kind(c[:refused_as])}, and so does another agent"

  defp reason(%{host_uuid: bound, refused_uuid: uuid}),
    do:
      "duplicate agent id or certificate: it belongs to the host #{bound}, " <>
        "but was used by the host #{uuid}"

  # What was refused to a stream while the agent was connected on another one.
  defp other_reason(%{host_uuid: nil}, %{host: host}),
    do: "claimed the host #{host} before, which belongs to another agent. It was refused"

  defp other_reason(%{host_uuid: host}, %{host: host, kind: kind}),
    do:
      "tried to connect to its host #{host} as #{kind(kind)} too, as another agent does. " <>
        "That connection was refused, and the agent is not affected"

  defp other_reason(%{host_uuid: bound}, %{host: host}),
    do:
      "belongs to the host #{bound}, which is not affected. The host #{host} used the same agent " <>
        "id or certificate and was refused"

  defp kind({:session, user}), do: "the session agent of #{user}"
  defp kind(_system), do: "the system agent"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:security}>
      <.page_header
        title="Security log"
        subtitle="What was refused, who did what, and the agents that wait for an administrator."
      >
        <:actions>
          <button
            type="button"
            id="refresh-log"
            phx-click="refresh"
            class="rounded-md border border-base-300 px-3 py-1.5 text-sm hover:bg-base-200"
          >
            Refresh
          </button>
        </:actions>
      </.page_header>

      <section class="mb-8" aria-labelledby="refused-title" id="refused-agents">
        <h2
          id="refused-title"
          class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
        >
          Agents waiting for a decision
        </h2>
        <p :if={@refused == []} class="text-sm text-base-content/65" id="refused-empty">
          None: every agent is the host it first said it was.
        </p>
        <div :if={@refused != []} class="overflow-x-auto rounded-xl border border-warning/50">
          <table class="w-full text-sm">
            <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
              <tr>
                <th class="px-4 py-2">Agent (certificate)</th>
                <th class="px-4 py-2">What happened</th>
                <th class="px-4 py-2"></th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-300">
              <tr :for={c <- @refused} id={"refused-#{c.agent_id}"}>
                <td class="px-4 py-2 font-mono text-xs">{c.agent_id}</td>
                <td class="px-4 py-2">{reason(c)}</td>
                <td class="px-4 py-2 text-right">
                  <button
                    type="button"
                    id={"allow-#{c.agent_id}"}
                    phx-click="allow"
                    phx-value-agent={c.agent_id}
                    phx-value-host={c.refused_uuid}
                    data-confirm={"Is #{c.agent_id} really the host #{c.refused_uuid}? Only say yes if you know why it changed."}
                    class="rounded-md border border-base-300 px-3 py-1 hover:bg-base-200"
                  >
                    Allow
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section
        :if={@others != []}
        id="copied-agents"
        class="mb-8 rounded-xl border border-error/50 p-4 text-sm"
        aria-labelledby="copies-title"
      >
        <h2 id="copies-title" class="mb-2 font-semibold">Refused with the id of a known agent</h2>
        <ul class="list-disc pl-5">
          <li :for={{c, r} <- @others} data-agent={c.agent_id} data-host={r.host}>
            <span class="font-mono text-xs">{c.agent_id}</span>
            {other_reason(c, r)}.
          </li>
        </ul>
        <p class="mt-2 text-base-content/65">
          If another host has the certificate and you did not copy it, replace the certificate. If the agent moved to the other host, stop it on the
          first one: the other then appears above, to be allowed.
        </p>
      </section>

      <nav class="mb-3 flex gap-2 text-sm" aria-label="Filter">
        <button
          :for={
            {key, label} <- [{"security", "Agents"}, {"denied", "Refused"}, {"all", "Everything"}]
          }
          type="button"
          id={"filter-#{key}"}
          phx-click="filter"
          phx-value-filter={key}
          aria-pressed={to_string(@filter == key)}
          class={[
            "rounded-md border px-3 py-1",
            (@filter == key && "border-primary bg-primary/10") || "border-base-300 hover:bg-base-200"
          ]}
        >
          {label}
        </button>
      </nav>

      <div class="overflow-x-auto rounded-xl border border-base-300">
        <table class="w-full text-sm" id="audit-log">
          <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
            <tr>
              <th class="px-4 py-2">Time (UTC)</th>
              <th class="px-4 py-2">Who</th>
              <th class="px-4 py-2">Action</th>
              <th class="px-4 py-2">Target</th>
              <th class="px-4 py-2">Outcome</th>
              <th class="px-4 py-2">Details</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-base-300">
            <tr :if={@entries == []}>
              <td colspan="6" class="px-4 py-6 text-center text-base-content/65" id="audit-empty">
                Nothing recorded for this filter.
              </td>
            </tr>
            <tr :for={{e, i} <- Enum.with_index(@entries)} id={"audit-#{i}"}>
              <td class="whitespace-nowrap px-4 py-2 font-mono text-xs">{at(e.at)}</td>
              <td class="px-4 py-2">{e.actor || "-"}</td>
              <td class="px-4 py-2 font-mono text-xs">{e.action}</td>
              <td class="px-4 py-2 font-mono text-xs">{e.target || "-"}</td>
              <td class={[
                "px-4 py-2",
                e.outcome == :denied && "font-medium text-error",
                e.outcome == :error && "text-warning"
              ]}>
                {e.outcome}
              </td>
              <td class="px-4 py-2 text-xs text-base-content/70">{detail(e.detail)}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <p class="mt-2 text-xs text-base-content/65">
        The newest {limit()} entries. The log is kept for {Application.get_env(
          :svmm,
          :audit_retention_days,
          180
        )} days.
      </p>
    </Layouts.app>
    """
  end
end
