defmodule SvmmWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use SvmmWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  alias Svmm.Auth.EKVBackend

  using do
    quote do
      # The default endpoint for testing
      @endpoint SvmmWeb.Endpoint

      use SvmmWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import SvmmWeb.ConnCase
    end
  end

  setup _tags do
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Creates an admin, logs the connection in and returns `%{conn: conn, user: name}`. Tests of the
  roles use `log_in_as/3`.
  """
  def register_and_log_in(%{conn: conn}), do: log_in_as(conn, ["admin"], [])

  @doc "Creates a user with `roles` and `clusters` (ids) and logs the connection in as them."
  def log_in_as(conn, roles, clusters) do
    name = "user-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    :ok = EKVBackend.put_user(name, "password123", roles, clusters: clusters)
    ExUnit.Callbacks.on_exit(fn -> EKV.delete(:svmm_cluster, "auth/users/" <> name) end)

    conn = Plug.Test.init_test_session(conn, SvmmWeb.UserAuth.new_session(name))
    %{conn: conn, user: name}
  end

  @doc "Removes inventory data created by a test. Call from `setup`."
  def clean_inventory_on_exit do
    ExUnit.Callbacks.on_exit(fn ->
      for prefix <- [
            "topology/hosts/",
            "topology/connections/",
            "topology/vms/",
            "topology/clusters/"
          ],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)) do
        EKV.delete(:svmm_cluster, key)
      end
    end)
  end
end
