defmodule SvmmWeb.ConsoleWebSocketTest do
  @moduledoc """
  The console through the real endpoint: a WebSocket client upgrades on
  `/console/websocket` with a login cookie, as noVNC in the browser does, and the
  agent's side of the session is played by this process.
  """
  use SvmmWeb.ConnCase, async: false

  alias Svmm.Console

  setup do
    {:ok, server} =
      Bandit.start_link(plug: SvmmWeb.Endpoint, scheme: :http, ip: :loopback, port: 0)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {:ok, _} = Application.ensure_all_started(:gun)
    %{port: port}
  end

  # Logs in through the real login route, then loads a page like the browser does
  # to get the CSRF token the socket needs. Returns `{cookie, csrf_token}`.
  defp login(conn, user, password) do
    conn = post(conn, ~p"/login", %{"user" => %{"username" => user, "password" => password}})
    cookie = session_cookie(conn, nil)

    page = conn |> recycle() |> get(~p"/vms")
    [_, token] = Regex.run(~r/name="csrf-token" content="([^"]+)"/, html_response(page, 200))
    {session_cookie(page, cookie), token}
  end

  defp session_cookie(conn, previous) do
    case conn.resp_cookies["_svmm_web_key"] do
      %{value: value} -> "_svmm_web_key=" <> value
      nil -> previous
    end
  end

  defp upgrade(port, session, login) do
    {cookie, token} = login || {nil, nil}
    {:ok, gun} = :gun.open(~c"127.0.0.1", port, %{retry: 0})
    {:ok, _} = :gun.await_up(gun)

    headers = if(cookie, do: [{"cookie", cookie}], else: [])

    query = URI.encode_query(%{"session" => session, "_csrf_token" => token})
    # noVNC asks for the "binary" subprotocol; gun needs to be told it may be chosen.
    opts = %{protocols: [{"binary", :gun_ws_h}]}
    stream = :gun.ws_upgrade(gun, "/console/websocket?#{query}", headers, opts)
    {gun, stream}
  end

  setup %{conn: conn} do
    user = "ws-user-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    :ok = Svmm.Auth.EKVBackend.put_user(user, "password123", ["viewer"])
    on_exit(fn -> EKV.delete(:svmm_cluster, "auth/users/" <> user) end)

    {:ok, session} = Console.create(%{agent_id: "a", vm_uuid: "vm-1", owner: user})
    on_exit(fn -> Console.close(session.id) end)

    %{user: user, session: session, cookie: login(conn, user, "password123")}
  end

  test "bytes cross the real WebSocket in both directions", ctx do
    {gun, stream} = upgrade(ctx.port, ctx.session.id, ctx.cookie)
    assert_receive {:gun_upgrade, ^gun, ^stream, ["websocket"], headers}, 5_000
    assert {"sec-websocket-protocol", "binary"} in headers

    # The agent attaches (this process) and speaks first, like a VNC server.
    {:ok, _} = Console.attach_agent(ctx.session.agent_key, self())
    :ok = Console.send_to(ctx.session.id, :agent, "RFB 003.008\n")
    assert_receive {:gun_ws, ^gun, ^stream, {:binary, "RFB 003.008\n"}}, 5_000

    # The browser answers.
    :gun.ws_send(gun, stream, {:binary, "RFB 003.008\n"})
    assert_receive {:console_data, _, "RFB 003.008\n"}, 5_000

    # Closing the tab tears the session down for the agent.
    :gun.close(gun)
    assert_receive {:console_closed, _}, 5_000
  end

  test "bytes the agent sent before the browser connected are not lost", ctx do
    {:ok, _} = Console.attach_agent(ctx.session.agent_key, self())
    :ok = Console.send_to(ctx.session.id, :agent, "RFB 003.008\n")

    {gun, stream} = upgrade(ctx.port, ctx.session.id, ctx.cookie)
    assert_receive {:gun_upgrade, ^gun, ^stream, _, _}, 5_000
    assert_receive {:gun_ws, ^gun, ^stream, {:binary, "RFB 003.008\n"}}, 5_000
    :gun.close(gun)
  end

  test "the agent hanging up closes the browser's socket", ctx do
    {gun, stream} = upgrade(ctx.port, ctx.session.id, ctx.cookie)
    assert_receive {:gun_upgrade, ^gun, ^stream, _, _}, 5_000
    {:ok, _} = Console.attach_agent(ctx.session.agent_key, self())

    Console.close(ctx.session.id)
    assert_receive {:gun_ws, ^gun, ^stream, {:close, _code, _reason}}, 5_000
    :gun.close(gun)
  end

  test "disconnecting the user closes the console", ctx do
    {gun, stream} = upgrade(ctx.port, ctx.session.id, ctx.cookie)
    assert_receive {:gun_upgrade, ^gun, ^stream, _, _}, 5_000

    # A byte from the agent shows that the socket has started.
    {:ok, _} = Console.attach_agent(ctx.session.agent_key, self())
    :ok = Console.send_to(ctx.session.id, :agent, "x")
    assert_receive {:gun_ws, ^gun, ^stream, {:binary, "x"}}, 5_000

    SvmmWeb.UserAuth.disconnect(ctx.user)
    assert_receive {:gun_ws, ^gun, ^stream, {:close, _code, _reason}}, 5_000
    :gun.close(gun)
  end

  test "without a login cookie the upgrade is refused", ctx do
    {gun, stream} = upgrade(ctx.port, ctx.session.id, nil)
    assert_receive {:gun_response, ^gun, ^stream, _, status, _}, 5_000
    assert status in [401, 403]
    refute_received {:gun_upgrade, _, _, _, _}
    :gun.close(gun)
  end

  test "a valid login cookie without the page's CSRF token is refused", ctx do
    {cookie, _token} = ctx.cookie
    {gun, stream} = upgrade(ctx.port, ctx.session.id, {cookie, "forged"})
    assert_receive {:gun_response, ^gun, ^stream, _, 403, _}, 5_000
    :gun.close(gun)
  end

  test "another user's login cannot take the session", ctx do
    other = "ws-other-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    :ok = Svmm.Auth.EKVBackend.put_user(other, "password123", ["viewer"])
    on_exit(fn -> EKV.delete(:svmm_cluster, "auth/users/" <> other) end)
    cookie = login(Phoenix.ConnTest.build_conn(), other, "password123")

    {gun, stream} = upgrade(ctx.port, ctx.session.id, cookie)
    # The upgrade itself succeeds (the user is logged in); the socket closes at once.
    assert_receive {:gun_upgrade, ^gun, ^stream, _, _}, 5_000
    assert_receive {:gun_ws, ^gun, ^stream, {:close, _code, _reason}}, 5_000

    # The owner's session is untouched.
    assert {:ok, _} = Console.attach_browser(ctx.session.id, ctx.user, self())
    :gun.close(gun)
  end
end
