defmodule SvmmWeb.LiveRefresh do
  @moduledoc """
  `on_mount` hook that keeps inventory LiveViews current.

  Once connected, the LiveView subscribes to the `"agents"` and topology
  PubSub topics (agent events and topology changes) and starts a 15 s tick (a silent agent sends no event, so
  liveness must be re-evaluated on a timer). Every such message is coalesced
  into one `:reload` message, 250 ms later, that the LiveView handles with
  `handle_info(:reload, socket)`.

  Heartbeats, VM usage, VM addresses and host resources are routine: every agent sends them all
  the time and they change nothing in the tree. They are not on the `"agents"` topic at all
  (`Svmm.Agents.Ingress.agent_topic/1`): the page of a host or VM subscribes to the topic of
  its own agents, so a page costs nothing for the other agents. Such an event reloads the page
  and not its tree. The other pages show it at the next tick.

  The tree follows the cluster picked in the header (`:current_scope`), and `:current_path` is
  the page the cluster switcher returns to.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias SvmmWeb.TreeData

  @tick_ms 15_000
  @debounce_ms 250
  @routine Svmm.Agents.Ingress.routine_kinds()

  @spec on_mount(:default, map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Svmm.PubSub, "agents")
      Svmm.Topology.subscribe()
      :timer.send_interval(@tick_ms, self(), :tick)
    end

    socket =
      socket
      |> assign(:reload_pending, nil)
      |> assign(:tree_selection, nil)
      |> assign(:current_path, "/")
      |> assign(:routine_agents, [])
      |> assign(:scope_clusters, [])
      |> load_tree()
      |> attach_hook(:live_refresh, :handle_info, &handle_info/2)
      |> attach_hook(:tree_selection, :handle_params, &select/3)

    {:cont, socket}
  end

  defp handle_info(:reload, socket) do
    socket =
      if socket.assigns.reload_pending == :page, do: socket, else: reload_all(socket)

    {:cont, assign(socket, :reload_pending, nil)}
  end

  # Only the agents of this page are subscribed to, so a routine event is always about it.
  defp handle_info(%Svmm.Agents.Event{kind: kind}, socket) when kind in @routine,
    do: {:halt, schedule(socket, :page)}

  defp handle_info(msg, socket)
       when msg == :tick or msg == :topology_changed or is_struct(msg, Svmm.Agents.Event),
       do: {:halt, schedule(socket, :all)}

  defp handle_info(_msg, socket), do: {:cont, socket}

  # `reload_pending` is what the reload on its way covers: `:page`, or `:all` with the tree.
  defp schedule(socket, what) do
    case socket.assigns.reload_pending do
      nil ->
        Process.send_after(self(), :reload, @debounce_ms)
        assign(socket, :reload_pending, what)

      :page ->
        assign(socket, :reload_pending, what)

      :all ->
        socket
    end
  end

  # A full reload (a topology change or the tick) also looks again at what can have changed under
  # the page: the picked cluster (deleted, or no longer visible) and the agents of a host (one
  # registered, was bound or moved away).
  defp reload_all(socket) do
    socket
    |> revalidate_scope()
    |> follow_agents(socket.assigns.tree_selection)
    |> load_tree()
  end

  defp revalidate_scope(
         %{assigns: %{current_scope: %SvmmWeb.Scope{cluster_id: id} = scope}} = socket
       )
       when is_binary(id) do
    fresh = SvmmWeb.Scope.new(scope.user, id)
    if fresh.cluster_id == id, do: socket, else: assign(socket, :current_scope, fresh)
  end

  defp revalidate_scope(socket), do: socket

  # The agents whose routine reports the page shows: the VM's, or those of the host.
  defp agents_of(%{type: :vm, agent_id: agent_id}), do: [agent_id]

  defp agents_of(%{type: :host, id: uuid}) do
    for %{host_uuid: ^uuid, agent_id: agent_id} <- Svmm.Topology.list_connections(),
        do: agent_id
  end

  defp agents_of(_selection), do: []

  # Subscribes to the routine reports of the agents of the page, and to no other.
  defp follow_agents(socket, selection) do
    wanted = if connected?(socket), do: agents_of(selection), else: []
    current = socket.assigns.routine_agents

    for id <- current -- wanted,
        do: Phoenix.PubSub.unsubscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))

    for id <- wanted -- current,
        do: Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic(id))

    assign(socket, :routine_agents, wanted)
  end

  # The topology tree of the layout, for what the signed-in user may see.
  # The console window is a page of its own: it has no tree.
  defp load_tree(%{view: SvmmWeb.VmLive.Console} = socket), do: assign(socket, :tree, nil)

  defp load_tree(socket) do
    case socket.assigns[:current_scope] do
      nil ->
        assign(socket, :tree, nil)

      scope ->
        socket
        |> assign(:tree, TreeData.build_tree(scope))
        |> assign(:scope_clusters, pickable_clusters(scope))
    end
  end

  # What the user may pick in the header: every cluster they see, not only the picked one.
  defp pickable_clusters(scope) do
    Svmm.Inventory.list_clusters()
    |> SvmmWeb.Scope.clusters(%{scope | cluster_id: nil})
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  # What the page is about, for the tree to mark.
  defp select(_params, uri, socket) do
    %URI{path: path, query: query} = URI.parse(uri)

    selection =
      case String.split(path || "", "/", trim: true) do
        ["clusters", id] -> %{type: :cluster, id: id}
        ["hosts", uuid] -> %{type: :host, id: uuid}
        ["vms", agent, uuid] -> %{type: :vm, id: uuid, agent_id: URI.decode(agent)}
        _ -> nil
      end

    current_path = if(query, do: "#{path}?#{query}", else: path || "/")

    socket =
      socket
      |> assign(:tree_selection, selection)
      |> assign(:current_path, current_path)
      |> follow_agents(selection)

    if foreign_cluster?(socket, selection),
      # A live navigation does not pass the plug that drops the pick: ask for the page again.
      do: {:halt, Phoenix.LiveView.redirect(socket, to: current_path)},
      else: {:cont, socket}
  end

  # A host or VM page of a cluster other than the picked one, which the user may see. Only once
  # connected: the first render already went through `SvmmWeb.Plugs.ScopeFromUrl`.
  @doc false
  @spec foreign_cluster?(Phoenix.LiveView.Socket.t(), map() | nil) :: boolean()
  def foreign_cluster?(socket, selection) do
    with true <- connected?(socket),
         %SvmmWeb.Scope{cluster_id: picked, principal: principal} when is_binary(picked) <-
           socket.assigns[:current_scope],
         %{cluster_id: cluster_id} <- target(selection) do
      cluster_id != picked and Svmm.Auth.Policy.sees_cluster?(principal, cluster_id)
    else
      _ -> false
    end
  end

  defp target(%{type: :host, id: uuid}), do: Svmm.Inventory.get_host(uuid)

  defp target(%{type: :vm, agent_id: agent_id, id: uuid}),
    do: Svmm.Inventory.get_vm(agent_id, uuid)

  defp target(_selection), do: nil
end
