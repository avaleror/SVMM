defmodule SvmmWeb.UserAuth do
  @moduledoc """
  Session-based login for the web UI.

  The session cookie (signed by Phoenix) holds the username. Every request and
  every LiveView mount re-reads the user through `Svmm.Auth`, so a deleted user
  loses access immediately.

  The `:authorize` hook enforces the roles (see `SvmmWeb.Permissions`): it assigns the
  `:principal` and `:current_scope` (the principal and the cluster picked in the header), refuses a page the role may not open, refuses an event the role may not send,
  and records the changing events in the audit trail.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2, put_flash: 3]

  @session_key "username"
  @cluster_key "cluster"

  @doc "The session key that holds the cluster the user picked in the header."
  @spec cluster_key() :: String.t()
  def cluster_key, do: @cluster_key

  @doc "Plug: assigns `:current_user` (or nil) from the session."
  @spec fetch_current_user(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def fetch_current_user(conn, _opts) do
    assign(conn, :current_user, user_from_session(get_session(conn, @session_key)))
  end

  @doc "Plug: redirects to the login page unless a user is logged in."
  @spec require_authenticated_user(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def require_authenticated_user(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
    else
      conn
      |> put_flash(:error, "You must log in to access this page.")
      |> redirect(to: "/login")
      |> halt()
    end
  end

  @doc "Plug: sends an already logged-in user to the home page."
  @spec redirect_if_authenticated(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def redirect_if_authenticated(conn, _opts) do
    if conn.assigns[:current_user] do
      conn |> redirect(to: "/") |> halt()
    else
      conn
    end
  end

  @doc "Stores the user in a fresh session."
  @spec log_in_user(Plug.Conn.t(), Svmm.Auth.user()) :: Plug.Conn.t()
  def log_in_user(conn, user) do
    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> put_session(@session_key, user.username)
    |> put_session(:live_socket_id, "users_sessions:#{user.username}")
    |> redirect(to: "/")
  end

  @doc "Drops the session and disconnects the user's LiveViews."
  @spec log_out_user(Plug.Conn.t()) :: Plug.Conn.t()
  def log_out_user(conn) do
    if live_socket_id = get_session(conn, :live_socket_id) do
      SvmmWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> redirect(to: "/login")
  end

  @doc "LiveView `on_mount` hook that requires a logged-in user."
  @spec on_mount(:require_authenticated, map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()} | {:halt, Phoenix.LiveView.Socket.t()}
  def on_mount(:require_authenticated, _params, session, socket) do
    case user_from_session(session[@session_key]) do
      nil ->
        {:halt,
         socket
         |> Phoenix.LiveView.put_flash(:error, "You must log in.")
         |> Phoenix.LiveView.redirect(to: "/login")}

      user ->
        {:cont, Phoenix.Component.assign(socket, :current_user, user)}
    end
  end

  # The `:authorize` hook: assigns `:principal`, sends a user to `/vms` when their role may not
  # open the page, and checks (and audits) every event the page receives.
  def on_mount(:authorize, _params, session, socket) do
    scope = SvmmWeb.Scope.new(socket.assigns.current_user, session[@cluster_key])
    principal = scope.principal
    view = socket.view

    if SvmmWeb.Permissions.page_allowed?(principal, view) do
      {:cont,
       socket
       |> Phoenix.Component.assign(:principal, principal)
       |> Phoenix.Component.assign(:current_scope, scope)
       |> Phoenix.LiveView.attach_hook(:authorize, :handle_event, &authorize_event/3)}
    else
      # The overview is the landing page: a viewer just goes on to the VMs.
      socket =
        if view == SvmmWeb.OverviewLive,
          do: socket,
          else: Phoenix.LiveView.put_flash(socket, :error, "You do not have access to that page.")

      {:halt, Phoenix.LiveView.redirect(socket, to: "/vms")}
    end
  end

  defp authorize_event(event, params, socket) do
    %{principal: principal} = socket.assigns
    view = socket.view

    if SvmmWeb.Permissions.event_allowed?(principal, view, event, params) do
      if SvmmWeb.Permissions.audited?(view, event),
        do: audit_event(socket, event, params, :ok)

      {:cont, socket}
    else
      audit_event(socket, event, params, :denied)

      {:halt, Phoenix.LiveView.put_flash(socket, :error, "Your role does not allow that action.")}
    end
  end

  # Without a name in the event, or with a blank one, the target is what the page is about:
  # the host or the VM.
  defp audit_event(socket, event, params, outcome) do
    detail = SvmmWeb.Permissions.safe_detail(event, params)

    Svmm.Audit.record(%{
      actor: socket.assigns.principal.username,
      via: :session,
      action: SvmmWeb.Permissions.action(socket.view, event),
      target:
        Enum.find(
          [
            detail["uuid"],
            detail["name"],
            detail["pool"],
            socket.assigns[:uuid],
            detail["username"]
          ],
          &(is_binary(&1) and String.trim(&1) != "")
        ),
      outcome: outcome,
      detail: detail
    })
  end

  defp user_from_session(username) when is_binary(username), do: Svmm.Auth.get_user(username)
  defp user_from_session(_), do: nil
end
