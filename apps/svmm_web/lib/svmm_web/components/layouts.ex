defmodule SvmmWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use SvmmWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  # {key, label, path, the permission that shows it}
  @nav [
    {:overview, "Overview", "/", :read},
    {:clusters, "Clusters", "/clusters", :read},
    {:hosts, "Hosts", "/hosts", :read},
    {:vms, "VMs", "/vms", :view},
    {:networks, "Networks", "/networks", :read},
    {:storage, "Storage", "/storage", :read}
  ]

  @doc """
  The layout of every signed-in page: the topology tree (clusters, hosts and VMs the user may
  see) on the left, the page next to it. `LiveRefresh` keeps `@tree` and `@tree_selection` current.
  Without a tree (a page outside `LiveRefresh`) the page is shown alone.
  """
  def shell(assigns) do
    assigns = assign_new(assigns, :tree, fn -> nil end)
    assigns = assign_new(assigns, :tree_selection, fn -> nil end)
    assigns = assign_new(assigns, :current_scope, fn -> nil end)
    assigns = assign_new(assigns, :scope_clusters, fn -> [] end)
    assigns = assign_new(assigns, :current_path, fn -> "/" end)

    ~H"""
    <.scope_bar
      :if={@current_scope && @tree}
      scope={@current_scope}
      clusters={@scope_clusters}
      return_to={@current_path}
    />
    <div :if={@tree} class="lg:grid lg:grid-cols-[16rem_minmax(0,1fr)]">
      <div class="hidden lg:block">
        <div class="sticky top-0 max-h-screen overflow-y-auto">
          <SvmmWeb.TreeComponents.hierarchy_tree
            clusters={@tree.clusters}
            unassigned_hosts={@tree.unassigned_hosts}
            current_selection={@tree_selection}
          />
        </div>
      </div>
      <div class="min-w-0">{@inner_content}</div>
    </div>
    <%= if !@tree do %>
      {@inner_content}
    <% end %>
    """
  end

  attr :scope, :map, required: true, doc: "the `SvmmWeb.Scope` of the page"
  attr :clusters, :list, required: true, doc: "the clusters the user may pick"
  attr :return_to, :string, required: true, doc: "the page to come back to after a pick"

  @doc """
  The cluster the lists are narrowed to, always at the top of the page. With a cluster picked it
  is a coloured banner that says so and how to leave it; without one it is a quiet bar with the
  picker. A user who sees one cluster at most has nothing to pick: no bar.
  """
  def scope_bar(assigns) do
    assigns =
      assign(assigns, :picked, Enum.find(assigns.clusters, &(&1.id == assigns.scope.cluster_id)))

    ~H"""
    <div
      :if={@picked || length(@clusters) > 1}
      id="scope-bar"
      data-scope={(@picked && "cluster") || "all"}
      class={[
        "border-b text-sm",
        @picked && "border-primary bg-primary text-primary-content",
        !@picked && "border-base-300 bg-base-200/60 text-base-content/75"
      ]}
    >
      <div class="mx-auto flex max-w-7xl flex-wrap items-center gap-x-4 gap-y-1 px-4 py-1.5 sm:px-6 lg:px-8">
        <span :if={@picked} id="scope-active" class="font-semibold">
          <.icon name="hero-funnel" class="size-4 align-text-bottom" /> Cluster {@picked.name}
        </span>
        <span :if={@picked} class="opacity-90">
          Hosts, VMs, networks and storage of this cluster only.
        </span>
        <span :if={!@picked}>All clusters</span>

        <details id="scope-menu" class="relative ml-auto">
          <summary class={[
            "cursor-pointer list-none rounded px-2 py-0.5",
            @picked && "bg-primary-content/15 hover:bg-primary-content/25",
            !@picked && "hover:bg-base-300/60"
          ]}>
            {if @picked, do: "Change cluster", else: "Pick a cluster"}
            <span aria-hidden="true">▾</span>
          </summary>
          <div class="absolute right-0 z-30 mt-1 flex max-h-72 w-56 flex-col overflow-y-auto rounded-md border border-base-300 bg-base-100 p-1 text-base-content shadow-lg">
            <.link
              href={~p"/scope/cluster?#{[return_to: @return_to]}"}
              method="delete"
              id="scope-all"
              aria-current={is_nil(@picked) && "true"}
              class="rounded px-3 py-1.5 hover:bg-base-200"
            >
              All clusters
            </.link>
            <.link
              :for={c <- @clusters}
              href={~p"/scope/cluster?#{[cluster: c.id, return_to: @return_to]}"}
              method="put"
              id={"scope-pick-#{c.id}"}
              aria-current={@picked && @picked.id == c.id && "true"}
              class={[
                "rounded px-3 py-1.5 hover:bg-base-200",
                @picked && @picked.id == c.id && "font-semibold"
              ]}
            >
              {c.name}
            </.link>
          </div>
        </details>
        <.link
          :if={@picked}
          href={~p"/scope/cluster?#{[return_to: @return_to]}"}
          method="delete"
          id="scope-clear"
          class="rounded border border-primary-content/60 px-2 py-0.5 hover:bg-primary-content/15"
        >
          Show all clusters
        </.link>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :path, :string, required: true
  attr :label, :string, required: true
  attr :current, :boolean, default: false

  defp menu_link(assigns) do
    ~H"""
    <.link
      navigate={@path}
      id={@id}
      aria-current={@current && "page"}
      class="rounded px-3 py-1.5 text-base-content/70 hover:bg-base-200"
    >
      {@label}
    </.link>
    """
  end

  @doc """
  Renders the app layout: top navigation, the logged-in user and the page content.

  ## Examples

      <Layouts.app flash={@flash} current_user={@current_user} active={:hosts}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :current_user, :map, default: nil, doc: "the logged-in user (`%{username: ...}`)"
  attr :active, :atom, default: nil, doc: "the active navigation entry"

  slot :inner_block, required: true

  def app(assigns) do
    principal = assigns.current_user && Svmm.Auth.Policy.principal(assigns.current_user)

    nav =
      for {key, label, path, permission} <- @nav,
          principal && Svmm.Auth.Policy.allowed?(principal, permission),
          do: {key, label, path}

    assigns =
      assigns |> assign(:nav, nav) |> assign(:admin?, principal && principal.role == "admin")

    ~H"""
    <a href="#main" class="skip-link">Skip to content</a>
    <header class="border-b border-base-300 bg-base-100">
      <div class="mx-auto flex max-w-7xl items-center gap-6 px-4 py-3 sm:px-6 lg:px-8">
        <.link
          navigate={~p"/"}
          id="logo"
          class="flex items-center gap-2 text-base font-semibold tracking-tight"
        >
          <img src={~p"/images/svmm-mini.svg"} alt="" class="size-7" width="28" height="28" /> SVMM
        </.link>
        <span id="server-version" class="-ml-4 text-xs text-base-content/65" title="Server version">
          v{Svmm.Version.server()}
        </span>
        <nav class="flex flex-1 items-center gap-1" aria-label="Main">
          <.link
            :for={{key, label, path} <- @nav}
            navigate={path}
            id={"nav-#{key}"}
            aria-current={if @active == key, do: "page"}
            class={[
              "rounded-md px-3 py-1.5 text-sm font-medium transition",
              @active == key && "bg-base-200 text-base-content",
              @active != key && "text-base-content/65 hover:bg-base-200 hover:text-base-content"
            ]}
          >
            {label}
          </.link>
        </nav>
        <details :if={@current_user} id="account-menu" class="relative text-sm">
          <summary
            id="current-user"
            class="cursor-pointer list-none rounded-md px-3 py-1.5 text-base-content/70 hover:bg-base-200"
            title="Your account and the settings"
          >
            {@current_user.username} <span aria-hidden="true">▾</span>
          </summary>
          <div class="absolute right-0 z-30 mt-1 flex w-52 flex-col rounded-md border border-base-300 bg-base-100 p-1 shadow-lg">
            <.menu_link id="nav-password" path={~p"/account/password"} label="Password" />
            <.menu_link id="nav-tokens" path={~p"/account/tokens"} label="API tokens" />
            <.menu_link :if={@admin?} id="nav-users" path={~p"/admin/users"} label="Users" />
            <.menu_link
              :if={@admin?}
              id="nav-server"
              current={@active == :server}
              path={~p"/server"}
              label="Control Plane"
            />
            <.menu_link
              :if={@admin?}
              id="nav-security"
              current={@active == :security}
              path={~p"/admin/security"}
              label="Security log"
            />
            <.menu_link id="nav-about" current={@active == :about} path={~p"/about"} label="About" />
            <.link
              href={~p"/logout"}
              method="delete"
              id="logout"
              class="rounded px-3 py-1.5 text-base-content/70 hover:bg-base-200"
            >
              Log out
            </.link>
          </div>
        </details>
        <.theme_toggle />
      </div>
    </header>

    <main id="main" class="mx-auto max-w-7xl px-4 py-8 sm:px-6 lg:px-8">
      {render_slot(@inner_block)}
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 [[data-theme-source=system]_&]:!left-0 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        aria-label="System theme"
        title="System theme"
        type="button"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        aria-label="Light theme"
        title="Light theme"
        type="button"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        aria-label="Dark theme"
        title="Dark theme"
        type="button"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end
