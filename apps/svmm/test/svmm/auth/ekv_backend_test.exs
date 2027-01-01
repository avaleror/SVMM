defmodule Svmm.Auth.EKVBackendTest do
  use ExUnit.Case, async: false

  alias Svmm.Auth
  alias Svmm.Auth.EKVBackend

  setup do
    name = "user-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    on_exit(fn -> EKV.delete(:svmm_cluster, "auth/users/" <> name) end)
    %{name: name}
  end

  test "put_user then authenticate", %{name: name} do
    :ok = EKVBackend.put_user(name, "s3cret", ["viewer"])

    assert {:ok, %{username: ^name, roles: ["viewer"]}} =
             Auth.authenticate(%{"username" => name, "password" => "s3cret"})

    assert %{username: ^name} = Auth.get_user(name)
  end

  test "wrong password, unknown user and malformed input are rejected", %{name: name} do
    :ok = EKVBackend.put_user(name, "s3cret")

    assert {:error, :invalid_credentials} =
             Auth.authenticate(%{"username" => name, "password" => "nope"})

    assert {:error, :invalid_credentials} =
             Auth.authenticate(%{"username" => "ghost", "password" => "x"})

    assert {:error, :invalid_credentials} = Auth.authenticate(%{"username" => name})
    assert Auth.get_user("ghost") == nil
    assert Auth.get_user(nil) == nil
  end

  test "a hash with fewer rounds is made again at login, and the sessions stay", %{name: name} do
    :ok = EKVBackend.put_user(name, "s3cret")
    key = EKVBackend.session_key(name)
    Application.put_env(:svmm, :password_iterations, 2_000)
    on_exit(fn -> Application.put_env(:svmm, :password_iterations, 1_000) end)
    hash = fn -> EKV.get(:svmm_cluster, "auth/users/" <> name).password_hash end

    login = &Auth.authenticate(%{"username" => name, "password" => &1})
    assert {:error, _} = login.("wrong")
    assert "pbkdf2-sha256$1000$" <> _ = hash.()

    assert {:ok, _} = login.("s3cret")
    assert "pbkdf2-sha256$2000$" <> _ = again = hash.()
    assert EKVBackend.session_key(name) == key
    assert {:ok, _} = login.("s3cret")
    assert hash.() == again

    {:ok, _} = Auth.update_user(name, %{password: "s3cret"})
    refute EKVBackend.session_key(name) == key
  end

  test "passwords are not stored in clear and salts differ", %{name: name} do
    :ok = EKVBackend.put_user(name, "s3cret")
    stored = EKV.get(:svmm_cluster, "auth/users/" <> name)
    refute stored.password_hash =~ "s3cret"
    assert "pbkdf2-sha256$1000$" <> _ = stored.password_hash

    :ok = EKVBackend.put_user(name, "s3cret")

    refute EKV.get(:svmm_cluster, "auth/users/" <> name).password_hash ==
             stored.password_hash
  end

  test "a corrupt stored hash never authenticates", %{name: name} do
    EKV.put(:svmm_cluster, "auth/users/" <> name, %{
      password_hash: "garbage",
      roles: [],
      created_at: nil
    })

    assert {:error, :invalid_credentials} =
             Auth.authenticate(%{"username" => name, "password" => "garbage"})
  end

  test "put_user rejects blank input" do
    assert {:error, :invalid} = EKVBackend.put_user("", "x")
    assert {:error, :invalid} = EKVBackend.put_user("a", "")
  end

  describe "bootstrap/0" do
    setup do
      prev = EKV.get(:svmm_cluster, "auth/users/admin")
      EKV.delete(:svmm_cluster, "auth/users/admin")

      on_exit(fn ->
        Application.delete_env(:svmm, :admin_password)
        Application.delete_env(:svmm, :require_admin_password)

        if prev,
          do: EKV.put(:svmm_cluster, "auth/users/admin", prev),
          else: EKV.delete(:svmm_cluster, "auth/users/admin")
      end)
    end

    test "creates admin from the configured password" do
      Application.put_env(:svmm, :admin_password, "first")
      assert :ok = EKVBackend.bootstrap()
      assert {:ok, _} = Auth.authenticate(%{"username" => "admin", "password" => "first"})
    end

    test "resets the password when the configured one differs" do
      Application.put_env(:svmm, :admin_password, "first")
      assert :ok = EKVBackend.bootstrap()

      Application.put_env(:svmm, :admin_password, "second")
      assert :ok = EKVBackend.bootstrap()
      assert {:ok, _} = Auth.authenticate(%{"username" => "admin", "password" => "second"})

      assert {:error, :invalid_credentials} =
               Auth.authenticate(%{"username" => "admin", "password" => "first"})
    end

    test "leaves an unchanged password untouched" do
      Application.put_env(:svmm, :admin_password, "same")
      assert :ok = EKVBackend.bootstrap()
      before = EKV.get(:svmm_cluster, "auth/users/admin")
      assert :ok = EKVBackend.bootstrap()
      assert EKV.get(:svmm_cluster, "auth/users/admin") == before
    end

    test "keeps the stored password when no password is configured" do
      Application.put_env(:svmm, :admin_password, "kept")
      assert :ok = EKVBackend.bootstrap()

      Application.delete_env(:svmm, :admin_password)
      System.delete_env("SVMM_ADMIN_PASSWORD")
      assert :ok = EKVBackend.bootstrap()
      assert {:ok, _} = Auth.authenticate(%{"username" => "admin", "password" => "kept"})
    end

    test "fails loudly when a password is required but missing" do
      Application.put_env(:svmm, :require_admin_password, true)
      System.delete_env("SVMM_ADMIN_PASSWORD")
      assert_raise RuntimeError, ~r/SVMM_ADMIN_PASSWORD/, fn -> EKVBackend.bootstrap() end
    end

    test "only warns outside production" do
      System.delete_env("SVMM_ADMIN_PASSWORD")
      assert :ok = EKVBackend.bootstrap()
      assert Auth.get_user("admin") == nil
    end
  end
end
