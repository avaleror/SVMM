defmodule SvmmWeb.ClusterLive.Index do
  @moduledoc "Clusters with host and VM counts; create, rename and delete."
  use SvmmWeb, :live_view

  alias Svmm.Inventory

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Clusters")
     |> assign(:editing, nil)
     |> assign(:form, to_form(%{"name" => ""}, as: :cluster))
     |> load()}
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("create", %{"cluster" => %{"name" => name} = params}, socket) do
    case Inventory.create_cluster(name, require_vhostmd: params["require_vhostmd"] != "false") do
      {:ok, cluster} ->
        {:noreply,
         socket
         |> put_flash(:info, "Cluster #{cluster.name} created")
         |> assign(:form, to_form(%{"name" => ""}, as: :cluster))
         |> load()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("edit", %{"id" => id}, socket), do: {:noreply, assign(socket, :editing, id)}
  def handle_event("cancel_edit", _params, socket), do: {:noreply, assign(socket, :editing, nil)}

  def handle_event("rename", %{"cluster_id" => id, "name" => name}, socket) do
    case Inventory.rename_cluster(id, name) do
      {:ok, _cluster} ->
        {:noreply, socket |> assign(:editing, nil) |> load()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    case Inventory.delete_cluster(id) do
      :ok -> {:noreply, socket |> put_flash(:info, "Cluster deleted") |> load()}
      {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  defp load(socket),
    do:
      assign(
        socket,
        :summaries,
        Inventory.cluster_summaries() |> SvmmWeb.Scope.clusters(socket.assigns.current_scope)
      )

  defp error_message(:blank_name), do: "The cluster name cannot be empty"
  defp error_message(:duplicate_name), do: "A cluster with that name already exists"
  defp error_message(:not_empty), do: "Only empty clusters can be deleted: move its hosts first"
  defp error_message(:builtin), do: "The Default cluster is built in and cannot be deleted"
  defp error_message(:not_found), do: "That cluster no longer exists"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:clusters}>
      <.page_header
        title="Clusters"
        subtitle="Groups of hosts. New hosts start as Unassigned until you assign them."
      />

      <.form
        :if={@principal.role == "admin"}
        for={@form}
        id="cluster-form"
        phx-submit="create"
        class="mb-6 flex max-w-xl flex-wrap items-end gap-x-4 gap-y-2"
      >
        <div class="min-w-48 flex-1">
          <label for="cluster_name" class="block text-sm font-medium">New cluster</label>
          <input
            type="text"
            name={@form[:name].name}
            id="cluster_name"
            value={@form[:name].value}
            placeholder="Name"
            class="mt-1 w-full rounded-lg border border-base-300 bg-base-100 px-3 py-2 text-sm"
          />
        </div>
        <label
          for="cluster_require_vhostmd"
          class="flex items-center gap-2 pb-2 text-sm"
          title="SAP reads host metrics through vhostmd. Clear this for hosts that do not run SAP workloads (for example not SLES)."
        >
          <input type="hidden" name="cluster[require_vhostmd]" value="false" />
          <input
            type="checkbox"
            id="cluster_require_vhostmd"
            name="cluster[require_vhostmd]"
            value="true"
            checked
          /> Require vhostmd on every host (SAP)
        </label>
        <button
          type="submit"
          class="rounded-lg bg-primary px-4 py-2 text-sm font-medium text-primary-content"
        >
          Create
        </button>
      </.form>

      <div class="overflow-x-auto rounded-xl border border-base-300">
        <table class="w-full text-sm" id="clusters">
          <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
            <tr>
              <th class="px-4 py-2">Cluster</th>
              <th class="px-4 py-2">Hosts</th>
              <th class="px-4 py-2">Alive</th>
              <th class="px-4 py-2">VMs</th>
              <th class="px-4 py-2 text-right">Actions</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-base-300">
            <tr :for={c <- @summaries} id={"cluster-#{c.id || "unassigned"}"}>
              <td class="px-4 py-2 font-medium">
                <form
                  :if={@editing == c.id and c.id != nil}
                  phx-submit="rename"
                  class="flex items-center gap-2"
                >
                  <input type="hidden" name="cluster_id" value={c.id} />
                  <input
                    type="text"
                    name="name"
                    value={c.name}
                    class="rounded-md border border-base-300 bg-base-100 px-2 py-1 text-sm"
                  />
                  <button type="submit" class="text-sm text-primary">Save</button>
                  <button type="button" phx-click="cancel_edit" class="text-sm text-base-content/65">
                    Cancel
                  </button>
                </form>
                <span
                  :if={(@editing != c.id or c.id == nil) and c.id == nil}
                  class="italic text-base-content/70"
                >
                  {c.name}
                </span>
                <.link
                  :if={@editing != c.id and c.id != nil}
                  navigate={~p"/clusters/#{c.id}"}
                  id={"cluster-link-#{c.id}"}
                  class="hover:underline"
                  title="Networks and storage checks"
                >
                  {c.name}
                </.link>
              </td>
              <td class="px-4 py-2 tabular-nums">
                <.link
                  navigate={~p"/hosts?#{%{cluster: c.id || "unassigned"}}"}
                  class="hover:underline"
                >
                  {c.hosts}
                </.link>
              </td>
              <td class="px-4 py-2 tabular-nums">{c.alive_hosts}</td>
              <td class="px-4 py-2 tabular-nums">
                <.link navigate={~p"/vms?#{%{cluster: c.id || "unassigned"}}"} class="hover:underline">
                  {c.vms}
                </.link>
              </td>
              <td class="px-4 py-2 text-right">
                <span :if={c.id != nil and @principal.role == "admin"} class="inline-flex gap-3">
                  <button phx-click="edit" phx-value-id={c.id} class="text-sm text-primary">
                    Rename
                  </button>
                  <button
                    phx-click="delete"
                    phx-value-id={c.id}
                    data-confirm={"Delete cluster #{c.name}?"}
                    disabled={c.hosts > 0}
                    title={c.hosts > 0 && "Move its hosts first"}
                    class="text-sm text-error disabled:cursor-not-allowed disabled:opacity-40"
                  >
                    Delete
                  </button>
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </Layouts.app>
    """
  end
end
