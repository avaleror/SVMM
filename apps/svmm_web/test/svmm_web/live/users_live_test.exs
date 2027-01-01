defmodule SvmmWeb.UsersLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Auth.{EKVBackend, Tokens}
  alias Svmm.Inventory

  setup [:register_and_log_in]

  setup %{user: admin} do
    clean_inventory_on_exit()
    {:ok, cluster} = Inventory.create_cluster("c-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "auth/users/ui-user-")) do
        Tokens.revoke_all(String.replace_prefix(key, "auth/users/", ""))
        EKV.delete(:svmm_cluster, key)
      end

      Tokens.revoke_all(admin)

      for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "audit/")),
          do: EKV.delete(:svmm_cluster, key)
    end)

    {:ok, cluster: cluster}
  end

  defp new_name(_ctx), do: "ui-user-" <> Base.encode16(:crypto.strong_rand_bytes(3), case: :lower)

  defp row(name), do: "#user-#{String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")}"

  defp audit do
    for {_k, e, _v} <- EKV.scan(:svmm_cluster, "audit/"), do: e
  end

  test "an admin creates a user with a role and clusters", %{conn: conn, cluster: c} = ctx do
    name = new_name(ctx)
    {:ok, view, _} = live(conn, ~p"/admin/users")

    view
    |> form("#user-create-form", %{
      "user" => %{
        "username" => name,
        "password" => "longenough1",
        "role" => "power_user",
        "clusters" => [c.id]
      }
    })
    |> render_submit()

    assert has_element?(view, row(name), "power_user")
    assert has_element?(view, row(name), c.name)
    assert %{roles: ["power_user"], clusters: [id]} = Svmm.Auth.get_user(name)
    assert id == c.id
    assert {:ok, _} = Svmm.Auth.authenticate(%{"username" => name, "password" => "longenough1"})

    entry = Enum.find(audit(), &(&1.action == "user.create" and &1.target == name))
    assert entry.actor == ctx.user
    refute inspect(entry) =~ "longenough1"
  end

  test "bad input is refused with a message", %{conn: conn} = ctx do
    name = new_name(ctx)
    {:ok, view, _} = live(conn, ~p"/admin/users")

    submit = fn user ->
      view |> form("#user-create-form", %{"user" => user}) |> render_submit()
    end

    submit.(%{"username" => name, "password" => "short", "role" => "viewer"})
    assert has_element?(view, "#user-error", "at least 8")
    submit.(%{"username" => "a b", "password" => "longenough1", "role" => "viewer"})
    assert has_element?(view, "#user-error", "user name")
    refute Svmm.Auth.get_user(name)

    :ok = EKVBackend.put_user(name, "password123", ["viewer"])
    submit.(%{"username" => name, "password" => "longenough1", "role" => "admin"})
    assert has_element?(view, "#user-error", "already exists")
    assert Svmm.Auth.get_user(name).roles == ["viewer"]
  end

  test "an admin changes role, clusters and password", %{conn: conn, cluster: c} = ctx do
    name = new_name(ctx)
    :ok = EKVBackend.put_user(name, "password123", ["viewer"])
    SvmmWeb.Endpoint.subscribe(SvmmWeb.UserAuth.topic(name))
    {:ok, view, _} = live(conn, ~p"/admin/users")

    view |> element("#{row(name)}-edit") |> render_click()

    view
    |> form("#{row(name)}-form", %{
      "user" => %{"role" => "power_user", "clusters" => [c.id], "password" => "another-pass-1"}
    })
    |> render_submit()

    user = Svmm.Auth.get_user(name)
    assert user.roles == ["power_user"] and user.clusters == [c.id]
    assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}

    assert {:ok, _} =
             Svmm.Auth.authenticate(%{"username" => name, "password" => "another-pass-1"})

    entry = Enum.find(audit(), &(&1.action == "user.update" and &1.target == name))
    assert entry.detail.password == "changed"

    # An empty password leaves it alone.
    view |> element("#{row(name)}-edit") |> render_click()
    view |> form("#{row(name)}-form", %{"user" => %{"role" => "viewer"}}) |> render_submit()

    assert {:ok, _} =
             Svmm.Auth.authenticate(%{"username" => name, "password" => "another-pass-1"})

    assert Svmm.Auth.get_user(name).roles == ["viewer"]
  end

  test "an admin cannot demote or delete themself", %{conn: conn, user: me} do
    {:ok, view, _} = live(conn, ~p"/admin/users")

    view |> element("#{row(me)}-edit") |> render_click()
    view |> form("#{row(me)}-form", %{"user" => %{"role" => "viewer"}}) |> render_submit()
    assert has_element?(view, "#user-edit-error", "own admin role")
    assert Svmm.Auth.get_user(me).roles == ["admin"]

    refute has_element?(view, "#{row(me)}-delete")
    render_hook(view, "delete", %{"username" => me})
    assert has_element?(view, "#flash-error", "cannot delete yourself")
    assert Svmm.Auth.get_user(me)
  end

  test "revoking tokens and deleting a user", %{conn: conn} = ctx do
    name = new_name(ctx)
    :ok = EKVBackend.put_user(name, "password123", ["viewer"])
    {:ok, _secret, _} = Tokens.create(name, %{name: "t", role: "viewer"})
    {:ok, view, _} = live(conn, ~p"/admin/users")

    view |> element("#{row(name)}-revoke") |> render_click()
    assert Tokens.list(name) == []
    refute has_element?(view, "#{row(name)}-revoke")

    SvmmWeb.Endpoint.subscribe(SvmmWeb.UserAuth.topic(name))
    view |> element("#{row(name)}-delete") |> render_click()
    assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    refute has_element?(view, row(name))
    refute Svmm.Auth.get_user(name)

    actions = Enum.map(audit(), & &1.action)
    assert "user.revoke_tokens" in actions and "user.delete" in actions
  end

  test "a user changes their own password", %{conn: conn, user: me} do
    {:ok, view, _} = live(conn, ~p"/account/password")

    change = fn current, new, confirm ->
      view
      |> form("#password-form", %{
        "password" => %{"current" => current, "new" => new, "confirm" => confirm}
      })
      |> render_submit()
    end

    change.("wrong", "brand-new-pass", "brand-new-pass")
    assert has_element?(view, "#password-error", "current password is wrong")
    assert Enum.any?(audit(), &(&1.action == "user.password" and &1.outcome == :denied))
    change.("password123", "short", "short")
    assert has_element?(view, "#password-error", "at least 8")
    change.("password123", "brand-new-pass", "different")
    assert has_element?(view, "#password-error", "differ")
    assert {:ok, _} = Svmm.Auth.authenticate(%{"username" => me, "password" => "password123"})

    SvmmWeb.Endpoint.subscribe(SvmmWeb.UserAuth.topic(me))
    change.("password123", "brand-new-pass", "brand-new-pass")
    assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    assert %{"info" => "Password changed" <> _} = assert_redirect(view, ~p"/login")
    assert {:ok, _} = Svmm.Auth.authenticate(%{"username" => me, "password" => "brand-new-pass"})
    refute inspect(audit()) =~ "brand-new-pass"
  end

  test "the current password cannot be guessed without a limit", %{conn: conn, user: me} do
    {:ok, view, _} = live(conn, ~p"/account/password")
    fields = %{"new" => "brand-new-pass", "confirm" => "brand-new-pass"}

    save =
      &(view
        |> form("#password-form", password: Map.put(fields, "current", &1))
        |> render_submit())

    for _ <- 1..5, do: save.("wrong")
    save.("password123")
    assert has_element?(view, "#password-error", "Too many wrong passwords")
    assert {:ok, _} = Svmm.Auth.authenticate(%{"username" => me, "password" => "password123"})
  end
end
