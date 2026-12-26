defmodule SvmmWeb.LiveRefresh do
  @moduledoc """
  `on_mount` hook that keeps inventory LiveViews current.

  Once connected, the LiveView subscribes to the `"agents"` and topology
  PubSub topics (agent events and topology changes) and starts a 15 s tick (a silent agent sends no event, so
  liveness must be re-evaluated on a timer). Every such message is coalesced
  into one `:reload` message, 250 ms later, that the LiveView handles with
  `handle_info(:reload, socket)`.

  Heartbeats, VM usage, VM addresses and host resources are routine: every agent sends them all
  the time and they change nothing in the tree. They reload only the page of the host or VM they are about,
  and not its tree. The other pages show them at the next tick.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias SvmmWeb.TreeData

  @tick_ms 15_000
  @debounce_ms 250
  @routine [:heartbeat, :vm_usage, :vm_addresses, :host_resources]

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
      |> load_tree()
      |> attach_hook(:live_refresh, :handle_info, &handle_info/2)
      |> attach_hook(:tree_selection, :handle_params, &select/3)

    {:cont, socket}
  end

  defp handle_info(:reload, socket) do
    socket = if socket.assigns.reload_pending == :page, do: socket, else: load_tree(socket)
    {:cont, assign(socket, :reload_pending, nil)}
  end

  defp handle_info(%Svmm.Agents.Event{kind: kind, agent_id: agent_id}, socket)
       when kind in @routine do
    if about?(socket.assigns.tree_selection, agent_id),
      do: {:halt, schedule(socket, :page)},
      else: {:halt, socket}
  end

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

  # Whether the page is the one of a host or VM of this agent.
  defp about?(%{type: :vm, agent_id: agent_id}, agent_id), do: true

  defp about?(%{type: :host, id: uuid}, agent_id),
    do: match?(%{host_uuid: ^uuid}, Svmm.Topology.get_connection(agent_id))

  defp about?(_selection, _agent_id), do: false

  # The topology tree of the layout, for what the signed-in user may see.
  # The console window is a page of its own: it has no tree.
  defp load_tree(%{view: SvmmWeb.VmLive.Console} = socket), do: assign(socket, :tree, nil)

  defp load_tree(socket) do
    case socket.assigns[:current_user] do
      nil ->
        assign(socket, :tree, nil)

      user ->
        assign(socket, :tree, TreeData.build_tree(Svmm.Auth.Policy.principal(user)))
    end
  end

  # What the page is about, for the tree to mark.
  defp select(_params, uri, socket) do
    selection =
      case uri |> URI.parse() |> Map.get(:path, "") |> String.split("/", trim: true) do
        ["clusters", id] -> %{type: :cluster, id: id}
        ["hosts", uuid] -> %{type: :host, id: uuid}
        ["vms", agent, uuid] -> %{type: :vm, id: uuid, agent_id: URI.decode(agent)}
        _ -> nil
      end

    {:cont, assign(socket, :tree_selection, selection)}
  end
end
