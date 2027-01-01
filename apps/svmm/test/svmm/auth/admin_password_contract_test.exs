defmodule Svmm.Auth.AdminPasswordContractTest do
  @moduledoc false
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Svmm.Auth
  alias Svmm.Auth.EKVBackend

  @key "auth/users/admin"

  setup do
    previous = EKV.get(:svmm_cluster, @key)
    EKV.delete(:svmm_cluster, @key)

    on_exit(fn ->
      Application.delete_env(:svmm, :admin_password)

      if previous,
        do: EKV.put(:svmm_cluster, @key, previous),
        else: EKV.delete(:svmm_cluster, @key)
    end)
  end

  defp login(password), do: Auth.authenticate(%{"username" => "admin", "password" => password})

  defp start(password) do
    Application.put_env(:svmm, :admin_password, password)
    capture_log(fn -> assert :ok = EKVBackend.bootstrap() end)
  end

  test "the variable creates the first administrator" do
    start("first-pass")
    assert {:ok, %{roles: ["admin"]}} = login("first-pass")
  end

  test "a password changed later stays changed after a restart, and the log says what to do" do
    start("first-pass")
    {:ok, _} = EKVBackend.update_user("admin", %{password: "changed-pass"})
    stored = EKV.get(:svmm_cluster, @key)

    log = start("first-pass")
    assert EKV.get(:svmm_cluster, @key) == stored
    assert {:ok, _} = login("changed-pass")
    assert {:error, :invalid_credentials} = login("first-pass")

    assert log =~ "SVMM_ADMIN_PASSWORD"
    assert log =~ "reset_admin_password"
    refute log =~ "first-pass"
  end

  test "nothing is logged when the variable still has the current password" do
    start("first-pass")
    refute start("first-pass") =~ "SVMM_ADMIN_PASSWORD"
  end

  test "the command prints a new password that works, and the old one stops working" do
    start("first-pass")
    {:ok, _} = EKVBackend.update_user("admin", %{clusters: ["c1"]})
    created = EKV.get(:svmm_cluster, @key).created_at

    log =
      capture_log(fn ->
        out = capture_io(fn -> assert :ok = EKVBackend.reset_admin_password() end)
        send(self(), {:out, out})
      end)

    assert_received {:out, out}
    # The password is the last word of the output, so it can be copied.
    password = out |> String.split() |> List.last()
    assert byte_size(password) >= 16
    refute log =~ password

    assert {:ok, %{roles: ["admin"]}} = login(password)
    assert {:error, :invalid_credentials} = login("first-pass")
    assert EKV.get(:svmm_cluster, @key).created_at == created

    # A restart with the old variable does not undo it.
    start("first-pass")
    assert {:ok, _} = login(password)
  end

  test "every call gives another password, and it also brings back a deleted or lowered admin" do
    first = capture_io(fn -> EKVBackend.reset_admin_password() end)
    :ok = EKVBackend.put_user("admin", "x-password", ["viewer"])
    second = capture_io(fn -> EKVBackend.reset_admin_password() end)
    refute first == second

    assert {:ok, %{roles: ["admin"]}} = second |> String.split() |> List.last() |> login()
  end

  test "the reset is in the audit trail, without the password" do
    before = MapSet.new(EKV.keys(:svmm_cluster, "audit/"), &inspect/1)
    out = capture_io(fn -> EKVBackend.reset_admin_password() end)
    password = out |> String.split() |> List.last()

    new =
      for {key, entry, _} <- EKV.scan(:svmm_cluster, "audit/"),
          not Enum.any?(before, &(&1 =~ key)),
          do: {key, entry}

    assert [{key, %{action: "user.password", target: "admin"} = entry}] = new
    refute inspect(entry) =~ password
    EKV.delete(:svmm_cluster, key)
  end

  test "an admin deleted on purpose stays deleted while there is another administrator" do
    :ok = EKVBackend.put_user("other-admin", "other-pass", ["admin"])

    on_exit(fn ->
      EKV.delete(:svmm_cluster, "auth/users/other-admin")
      Application.delete_env(:svmm, :require_admin_password)
    end)

    start("first-pass")
    assert Auth.get_user("admin") == nil

    # Also without the variable: the server starts.
    Application.put_env(:svmm, :require_admin_password, true)
    start(nil)

    :ok = EKVBackend.put_user("other-admin", "other-pass", ["viewer"])
    start("first-pass")
    assert {:ok, _} = login("first-pass")
  end
end
