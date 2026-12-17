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
    {:storage, "Storage", "/storage", :read},
    {:users, "Users", "/admin/users", :admin}
  ]

  @doc """
  The layout of every signed-in page: the topology tree (clusters, hosts and VMs the user may
  see) on the left, the page next to it. `LiveRefresh` keeps `@tree` and `@tree_selection` current.
  Without a tree (a page outside `LiveRefresh`) the page is shown alone.
  """
  def shell(assigns) do
    assigns = assign_new(assigns, :tree, fn -> nil end)
    assigns = assign_new(assigns, :tree_selection, fn -> nil end)

    ~H"""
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
    <header class="border-b border-base-300 bg-base-100">
      <div class="mx-auto flex max-w-7xl items-center gap-6 px-4 py-3 sm:px-6 lg:px-8">
        <.link navigate={~p"/"} class="text-base font-semibold tracking-tight">SVMM</.link>
        <nav class="flex flex-1 items-center gap-1" aria-label="Main">
          <.link
            :for={{key, label, path} <- @nav}
            navigate={path}
            id={"nav-#{key}"}
            aria-current={if @active == key, do: "page"}
            class={[
              "rounded-md px-3 py-1.5 text-sm font-medium transition",
              @active == key && "bg-base-200 text-base-content",
              @active != key && "text-base-content/60 hover:bg-base-200 hover:text-base-content"
            ]}
          >
            {label}
          </.link>
        </nav>
        <div :if={@current_user} class="flex items-center gap-3 text-sm">
          <span class="text-base-content/60" id="current-user">{@current_user.username}</span>
          <.link
            :if={@admin?}
            navigate={~p"/server"}
            id="nav-server"
            aria-current={if @active == :server, do: "page"}
            title="State of the SVMM control plane"
            class={[
              "rounded-md px-2 py-1 hover:bg-base-200",
              (@active == :server && "bg-base-200 text-base-content") || "text-base-content/60"
            ]}
          >
            Control Plane
          </.link>
          <.link
            navigate={~p"/account/password"}
            id="nav-password"
            title="Change your password"
            class="rounded-md px-2 py-1 text-base-content/60 hover:bg-base-200"
          >
            Password
          </.link>
          <.link
            navigate={~p"/account/tokens"}
            id="nav-tokens"
            title="Tokens for the REST API"
            class="rounded-md px-2 py-1 text-base-content/60 hover:bg-base-200"
          >
            API tokens
          </.link>
          <.link
            href={~p"/logout"}
            method="delete"
            id="logout"
            class="rounded-md px-2 py-1 text-base-content/60 hover:bg-base-200"
          >
            Log out
          </.link>
        </div>
        <.theme_toggle />
      </div>
    </header>

    <main class="mx-auto max-w-7xl px-4 py-8 sm:px-6 lg:px-8">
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
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end
