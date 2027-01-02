defmodule SvmmWeb.UserAuth do
  @moduledoc """
  Session-based login for the web UI.

  The session cookie (signed by Phoenix) holds the username, when they logged in and
  `Svmm.Auth.session_key/1`. Every request and every LiveView mount re-reads the user
  (`session_user/1`), so a session ends when the user is deleted, when the password changes,
  and after 24 hours.

  Whoever changes a user calls `disconnect/1` after it: the open pages of that user connect
  again, and get the new role and clusters or the login page.

  The `:authorize` hook enforces the roles (see `SvmmWeb.Permissions`): it assigns the
  `:principal` and `:current_scope` (the principal and the cluster picked in the header), refuses a page the role may not open, refuses an event the role may not send,
  and records the changing events in the audit trail.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2, put_flash: 3]

  @session_key "username"
  @cluster_key "cluster"
  @max_age 24 * 60 * 60

  @doc "The session key that holds the cluster the user picked in the header."
  @spec cluster_key() :: String.t()
  def cluster_key, do: @cluster_key

  @doc "Plug: assigns `:current_user` (or nil) from the session."
  @spec fetch_current_user(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def fetch_current_user(conn, _opts) do
    assign(conn, :current_user, session_user(get_session(conn)))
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
  @spec log_in_user(Plug.Conn.t(), Svmm.Auth.user(), String.t() | nil) :: Plug.Conn.t()
  def log_in_user(conn, user, session_key) do
    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> then(fn conn ->
      Enum.reduce(new_session(user.username, session_key), conn, fn {k, v}, conn ->
        put_session(conn, k, v)
      end)
    end)
    |> redirect(to: "/")
  end

  @doc "What the session of a user who logs in now holds."
  @spec new_session(String.t()) :: %{String.t() => term()}
  def new_session(username), do: new_session(username, Svmm.Auth.session_key(username))

  # Without a key (the user did not exist when it was read) the session is not valid.
  defp new_session(username, session_key) do
    %{
      @session_key => username,
      "session_key" => session_key,
      "logged_in_at" => System.system_time(:second),
      "live_socket_id" => topic(username)
    }
  end

  @doc "The user of a session, or `nil` when it is not valid (any more)."
  @spec session_user(map()) :: Svmm.Auth.user() | nil
  def session_user(%{@session_key => username, "session_key" => key, "logged_in_at" => at})
      when is_binary(username) and is_binary(key) and is_integer(at) do
    # The user is read before the key: an account that is replaced in between has another key.
    user = Svmm.Auth.get_user(username)

    if System.system_time(:second) - at < @max_age and key == Svmm.Auth.session_key(username),
      do: user
  end

  def session_user(_session), do: nil

  @doc """
  Disconnects the open pages and consoles of a user. The pages connect again by themselves.
  `except` is the `transport_pid` of a page that still has an answer to show.
  """
  @spec disconnect(String.t(), pid() | nil) :: :ok
  def disconnect(username, except \\ nil) do
    if except,
      do: SvmmWeb.Endpoint.broadcast_from(except, topic(username), "disconnect", %{}),
      else: SvmmWeb.Endpoint.broadcast(topic(username), "disconnect", %{})

    :ok
  end

  @doc "The topic that gets the `disconnect` of a user."
  @spec topic(String.t()) :: String.t()
  def topic(username), do: "users_sessions:#{username}"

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
    case session_user(session) do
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
end
