defmodule SvmmWeb.AuthTest do
  use SvmmWeb.ConnCase, async: false

  require Phoenix.LiveViewTest

  alias Svmm.Auth.EKVBackend
  alias SvmmWeb.UserAuth

  setup do
    :ets.delete_all_objects(Svmm.Auth.Throttle)
    :ets.delete_all_objects(Svmm.Audit)
    name = "login-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    :ok = EKVBackend.put_user(name, "password123")
    on_exit(fn -> EKV.delete(:svmm_cluster, "auth/users/" <> name) end)
    %{name: name}
  end

  for path <- ["/", "/clusters", "/hosts", "/hosts/x", "/vms", "/vms/a/b"] do
    test "GET #{path} redirects to login when anonymous", %{conn: conn} do
      conn = get(conn, unquote(path))
      assert redirected_to(conn) == "/login"
    end
  end

  test "login page renders", %{conn: conn} do
    html = conn |> get(~p"/login") |> html_response(200)
    assert html =~ "Log in"
    assert html =~ ~s(id="login-form")
  end

  test "valid credentials log in and redirect home", %{conn: conn, name: name} do
    conn = post(conn, ~p"/login", %{"user" => %{"username" => name, "password" => "password123"}})
    assert redirected_to(conn) == "/"
    assert get_session(conn, "username") == name

    assert conn |> recycle() |> get(~p"/") |> html_response(200) =~ "Overview"
  end

  test "invalid credentials re-render the form with an error", %{conn: conn, name: name} do
    conn = post(conn, ~p"/login", %{"user" => %{"username" => name, "password" => "wrong"}})
    assert html_response(conn, 200) =~ "Invalid username or password"
    assert get_session(conn, "username") == nil
  end

  test "malformed login params do not crash", %{conn: conn} do
    assert conn |> post(~p"/login", %{}) |> html_response(200) =~ "Invalid username or password"
  end

  test "logout clears the session", %{conn: conn, name: name} do
    conn = conn |> Plug.Test.init_test_session(UserAuth.new_session(name)) |> delete(~p"/logout")
    assert redirected_to(conn) == "/login"
    assert get_session(conn, "username") == nil
  end

  test "a logged-in user is redirected away from the login page", %{conn: conn, name: name} do
    conn = conn |> Plug.Test.init_test_session(UserAuth.new_session(name)) |> get(~p"/login")
    assert redirected_to(conn) == "/"
  end

  test "a session for a deleted user is rejected", %{conn: conn} do
    conn = conn |> Plug.Test.init_test_session(UserAuth.new_session("ghost")) |> get(~p"/hosts")
    assert redirected_to(conn) == "/login"
  end

  defmodule ChangedMeanwhile do
    @moduledoc false
    # The password changes while the old one is being checked.
    defdelegate get_user(name), to: EKVBackend
    defdelegate session_key(name), to: EKVBackend

    def authenticate(credentials) do
      answer = EKVBackend.authenticate(credentials)
      {:ok, _} = EKVBackend.update_user(credentials["username"], %{password: "another-pass-1"})
      answer
    end
  end

  describe "failed logins" do
    defp try_login(conn, name, password),
      do: post(conn, ~p"/login", %{"user" => %{"username" => name, "password" => password}})

    test "have to wait, also with the right password, and are audited", ctx do
      %{conn: conn, name: name} = ctx
      for _ <- 1..5, do: assert(try_login(conn, name, "s3cret-typo").status == 200)

      conn2 = try_login(conn, name, "password123")
      assert html_response(conn2, 429) =~ "Try again in 1 s."
      assert get_resp_header(conn2, "retry-after") == ["1"]
      assert get_session(conn2, "username") == nil

      for _ <- 1..4, do: try_login(conn, name, "s3cret-typo")
      try_login(conn, "my-s3cret-by-mistake", "x")

      entries = Svmm.Audit.list(action: "user.login", limit: 1000)

      # The first and the tenth.
      assert [%{outcome: :denied, detail: %{times: 10}}, %{detail: first}] =
               for(e <- entries, e.target == name, do: e)

      assert first == %{}
      assert Enum.any?(entries, &(&1.target == "(unknown user)"))
      refute inspect(entries) =~ "s3cret"
    end

    test "of somebody else at another address do not keep a user out", ctx do
      %{conn: conn, name: name} = ctx
      for _ <- 1..6, do: try_login(%{conn | remote_ip: {10, 9, 9, 9}}, name, "wrong")
      assert redirected_to(try_login(conn, name, "password123")) == "/"
    end
  end

  describe "a session" do
    test "of a login during a password change is not valid", %{conn: conn, name: name} do
      Application.put_env(:svmm, :auth_backend, ChangedMeanwhile)
      on_exit(fn -> Application.delete_env(:svmm, :auth_backend) end)

      login = %{"user" => %{"username" => name, "password" => "password123"}}
      conn = post(conn, ~p"/login", login)
      assert conn |> recycle() |> get(~p"/vms") |> redirected_to() == "/login"
    end

    test "of a login without a key is not valid", %{conn: conn, name: name} do
      user = Svmm.Auth.get_user(name)

      session = fn key ->
        conn
        |> Plug.Test.init_test_session(%{})
        |> UserAuth.log_in_user(user, key)
        |> get_session()
      end

      assert UserAuth.session_user(session.(Svmm.Auth.session_key(name))) == user
      # The user was created after the key was read, and has one now.
      assert UserAuth.session_user(session.(nil)) == nil
    end

    defp status(conn, session),
      do: conn |> Plug.Test.init_test_session(session) |> get(~p"/vms") |> Map.fetch!(:status)

    test "ends when the password changes, not when the role does", %{conn: conn, name: name} do
      session = UserAuth.new_session(name)
      assert status(conn, session) == 200

      {:ok, _} = Svmm.Auth.update_user(name, %{roles: ["viewer"]})
      assert status(conn, session) == 200

      # Also when it is the same password, and when the user is made again.
      for change <- [
            fn -> Svmm.Auth.update_user(name, %{password: "password123"}) end,
            fn ->
              Svmm.Auth.delete_user(name)
              EKVBackend.put_user(name, "password123")
            end
          ] do
        session = UserAuth.new_session(name)
        change.()
        assert status(conn, session) == 302
        assert status(conn, UserAuth.new_session(name)) == 200
      end
    end

    test "ends after 24 hours, and one of an older release is not valid", ctx do
      %{conn: conn, name: name} = ctx
      session = UserAuth.new_session(name)
      age = fn hours -> Map.update!(session, "logged_in_at", &(&1 - hours * 3600)) end
      assert status(conn, age.(23)) == 200
      assert status(conn, age.(24)) == 302
      assert status(conn, %{"username" => name}) == 302
    end

    test "an open page does not come back after a password change", %{conn: conn, name: name} do
      conn = conn |> Plug.Test.init_test_session(UserAuth.new_session(name)) |> get(~p"/vms")
      {:ok, _} = Svmm.Auth.update_user(name, %{password: "another-pass-1"})

      assert {:error, {:redirect, %{to: "/login"}}} = Phoenix.LiveViewTest.live(conn)
    end
  end
end
