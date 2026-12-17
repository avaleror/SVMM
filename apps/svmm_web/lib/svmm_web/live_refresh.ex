defmodule SvmmWeb.LiveRefresh do
  @moduledoc """
  `on_mount` hook that keeps inventory LiveViews current.

  Once connected, the LiveView subscribes to the `"agents"` and topology
  PubSub topics (agent events and topology changes) and starts a 15 s tick (a silent agent sends no event, so
  liveness must be re-evaluated on a timer). Every such message is coalesced
  into one `:reload` message, 250 ms later, that the LiveView handles with
  `handle_info(:reload, socket)`.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias SvmmWeb.TreeData

  @tick_ms 15_000
  @debounce_ms 250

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
      |> assign(:reload_pending?, false)
      |> assign(:tree_selection, nil)
      |> load_tree()
      |> attach_hook(:live_refresh, :handle_info, &handle_info/2)
      |> attach_hook(:tree_selection, :handle_params, &select/3)

    {:cont, socket}
  end

  defp handle_info(:reload, socket),
    do: {:cont, socket |> assign(:reload_pending?, false) |> load_tree()}

  defp handle_info(msg, socket)
       when msg == :tick or msg == :topology_changed or is_struct(msg, Svmm.Agents.Event) do
    if socket.assigns.reload_pending? do
      {:halt, socket}
    else
      Process.send_after(self(), :reload, @debounce_ms)
      {:halt, assign(socket, :reload_pending?, true)}
    end
  end

  defp handle_info(_msg, socket), do: {:cont, socket}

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
        ["vms", _agent, uuid] -> %{type: :vm, id: uuid}
        _ -> nil
      end

    {:cont, assign(socket, :tree_selection, selection)}
  end
end
