defmodule Svmm.Auth.UserManagementTest do
  use ExUnit.Case, async: false

  alias Svmm.Auth
  alias Svmm.Auth.{EKVBackend, Tokens}

  setup do
    name = "mgmt-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    on_exit(fn -> EKV.delete(:svmm_cluster, "auth/users/" <> name) end)
    %{name: name}
  end

  test "clusters are stored with the user and kept when the password is replaced", %{name: name} do
    :ok = EKVBackend.put_user(name, "pw-one", ["power_user"], clusters: ["c1"])
    assert %{clusters: ["c1"]} = Auth.get_user(name)
    :ok = EKVBackend.put_user(name, "pw-two", ["power_user"])
    assert %{clusters: ["c1"]} = Auth.get_user(name)
    assert {:ok, _} = Auth.authenticate(%{"username" => name, "password" => "pw-two"})
  end

  test "update_user changes roles, clusters and password", %{name: name} do
    :ok = EKVBackend.put_user(name, "pw-one", ["viewer"])

    assert {:ok, %{roles: ["power_user"], clusters: ["a", "b"]}} =
             Auth.update_user(name, %{
               roles: ["power_user"],
               clusters: ["a", "b", "a"],
               password: "pw-new"
             })

    assert {:ok, _} = Auth.authenticate(%{"username" => name, "password" => "pw-new"})
    assert {:error, :invalid} = Auth.update_user(name, %{roles: ["root"]})
    assert {:error, :invalid} = Auth.update_user(name, %{clusters: [1]})
    assert {:error, :invalid} = Auth.update_user(name, %{password: ""})
    assert {:error, :not_found} = Auth.update_user("nobody-#{name}", %{roles: ["viewer"]})
  end

  test "changes of one user at the same time do not undo each other", %{name: name} do
    :ok = EKVBackend.put_user(name, "pw-one", ["viewer"])

    for n <- 1..50 do
      role = Enum.at(["viewer", "power_user"], rem(n, 2))

      [%{roles: [role]}, %{clusters: ["c#{n}"]}, %{password: "pw-#{n}"}]
      |> Enum.map(&Task.async(fn -> {:ok, _} = Auth.update_user(name, &1) end))
      |> Task.await_many()

      cluster = "c#{n}"
      assert %{roles: [^role], clusters: [^cluster]} = Auth.get_user(name)
      assert {:ok, _} = Auth.authenticate(%{"username" => name, "password" => "pw-#{n}"})
    end
  end

  test "list_users and delete_user, which also revokes the tokens", %{name: name} do
    :ok = EKVBackend.put_user(name, "pw-one", ["viewer"])
    {:ok, secret, _} = Tokens.create(name, %{name: "t"})
    assert name in Enum.map(Auth.list_users(), & &1.username)

    :ok = Auth.delete_user(name)
    assert Auth.get_user(name) == nil
    assert {:error, :invalid_token} = Tokens.authenticate(secret)
  end
end
