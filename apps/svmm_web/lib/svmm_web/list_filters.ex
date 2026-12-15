defmodule SvmmWeb.ListFilters do
  @moduledoc """
  The one place that knows how the hosts and VMs lists are filtered. The URL is the truth: a
  filter is a `filters[...]` query parameter, so a link, the back button and a bookmark always
  give the same view.

    * `vms_path/1` and `hosts_path/1` build every link to a list (the cluster page uses them).
    * `on_mount/4` (`:vms` or `:hosts`) reads the filters of the URL after each `handle_params`
      and assigns `:scope_chips`, one per cluster or host the list is narrowed to.
    * `scope_chips/1` draws them, each with a link that removes just that filter.
  """
  use Phoenix.Component
  use SvmmWeb, :verified_routes

  alias Svmm.Inventory
  alias Svmm.Inventory.Query

  @type filters :: %{optional(String.t()) => String.t()}

  @doc "Path of the VM list narrowed by `filters` (blank values dropped); `extra` are top-level params such as sort."
  @spec vms_path(map(), map()) :: String.t()
  def vms_path(filters \\ %{}, extra \\ %{}), do: ~p"/vms?#{Map.merge(extra, clean(filters))}"

  @doc "Path of the host list narrowed by `filters` (blank values dropped)."
  @spec hosts_path(map() | keyword()) :: String.t()
  def hosts_path(filters \\ %{}), do: ~p"/hosts?#{clean(filters)}"

  defp clean(filters),
    do: for({k, v} <- filters, v not in [nil, ""], into: %{}, do: {to_string(k), v})

  @doc false
  def on_mount(page, _params, _session, socket) when page in [:vms, :hosts] do
    {:cont,
     socket
     |> assign(:scope_chips, [])
     |> Phoenix.LiveView.attach_hook(:scope_chips, :handle_params, fn params, _uri, socket ->
       {:cont, assign(socket, :scope_chips, chips(page, params))}
     end)}
  end

  defp chips(page, params) do
    filters = if page == :vms, do: Query.vm_filters(params), else: Query.host_filters(params)

    for {key, label} <- scope_labels(filters), do: chip(page, filters, key, label)
  end

  defp chip(page, filters, key, label) do
    rest = Map.delete(filters, key)
    path = if page == :vms, do: vms_path(rest), else: hosts_path(rest)
    %{key: key, label: label, clear: path}
  end

  defp scope_labels(filters) do
    [
      {"cluster", &cluster_label/1, "Cluster"},
      {"host", &host_label/1, "Host"}
    ]
    |> Enum.flat_map(fn {key, fun, title} ->
      case filters[key] do
        v when v in [nil, "", "unassigned"] -> []
        v -> [{key, "#{title}: #{fun.(v)}"}]
      end
    end)
  end

  defp cluster_label(id), do: (Inventory.get_cluster(id) || %{name: id}).name

  defp host_label(uuid) do
    case Inventory.get_host(uuid) do
      %{hostname: name} when name not in [nil, ""] -> name
      _ -> uuid
    end
  end

  attr :chips, :list, required: true

  @doc "The chips of `:scope_chips`: what the list is narrowed to, each removable."
  def scope_chips(assigns) do
    ~H"""
    <div :if={@chips != []} id="scope-chips" class="mb-3 flex flex-wrap gap-2">
      <span
        :for={chip <- @chips}
        id={"scope-#{chip.key}"}
        class="inline-flex items-center gap-1.5 rounded-full border border-primary/40 bg-primary/10 px-3 py-1 text-sm"
      >
        {chip.label}
        <.link patch={chip.clear} id={"scope-#{chip.key}-clear"} aria-label="Remove this filter">
          &times;
        </.link>
      </span>
    </div>
    """
  end
end
