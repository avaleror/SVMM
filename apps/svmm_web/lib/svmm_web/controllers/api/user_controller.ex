defmodule SvmmWeb.API.UserController do
  use SvmmWeb.API.Controller

  alias Svmm.Auth.EKVBackend
  alias Svmm.Inventory

  @roles ["viewer", "power_user", "admin"]
  # The same as the pages (`UserLive.Index`, `AccountLive.Password`).
  @min_password 8

  def index(conn, _params) do
    with :ok <- authorize(conn, :admin),
         do: json(conn, %{users: Enum.map(Svmm.Auth.list_users(), &Serializer.user/1)})
  end

  def show(conn, %{"username" => username}) do
    with :ok <- authorize(conn, :admin),
         %{} = user <- Svmm.Auth.get_user(username) || {:error, :not_found} do
      json(conn, %{user: Serializer.user(user)})
    end
  end

  def create(conn, %{"username" => username, "password" => password} = params) do
    conn =
      audit(conn, "user.create", username, %{roles: params["roles"], clusters: params["clusters"]})

    roles = params["roles"] || ["viewer"]
    clusters = params["clusters"] || []

    with :ok <- authorize(conn, :admin),
         :ok <- validate(roles, clusters),
         :ok <- check_password(password),
         nil <- Svmm.Auth.get_user(username) || nil,
         :ok <-
           EKVBackend.put_user(username, password, roles, clusters: Enum.uniq(clusters))
           |> invalid() do
      conn |> put_status(201) |> json(%{user: Serializer.user(Svmm.Auth.get_user(username))})
    else
      %{} -> {:error, :conflict}
      other -> other
    end
  end

  def create(_conn, _params),
    do: {:error, {:invalid, %{username: "and password are required"}}}

  @doc "Changes `roles`, `clusters` and/or `password`. Takes effect on the user's tokens at once."
  def update(conn, %{"username" => username} = params) do
    conn =
      audit(conn, "user.update", username, %{
        roles: params["roles"],
        clusters: params["clusters"],
        password: if(params["password"], do: "changed")
      })

    with :ok <- authorize(conn, :admin),
         :ok <- validate(params["roles"] || ["viewer"], params["clusters"] || []),
         :ok <- check_password(params["password"]),
         {:ok, user} <-
           Svmm.Auth.update_user(username, %{
             roles: params["roles"],
             clusters: params["clusters"],
             password: params["password"]
           })
           |> map_error() do
      SvmmWeb.UserAuth.disconnect(username)
      json(conn, %{user: Serializer.user(user)})
    end
  end

  def delete(conn, %{"username" => username}) do
    conn = audit(conn, "user.delete", username)

    with :ok <- authorize(conn, :admin),
         :ok <- not_self(conn, username),
         %{} <- Svmm.Auth.get_user(username) || {:error, :not_found} do
      Svmm.Auth.delete_user(username)
      SvmmWeb.UserAuth.disconnect(username)
      send_resp(conn, 204, "")
    end
  end

  defp not_self(conn, username) do
    if principal(conn).username == username,
      do: {:error, {:invalid, "You cannot delete yourself."}},
      else: :ok
  end

  defp validate(roles, clusters) do
    known = MapSet.new(Inventory.list_clusters(), & &1.id)

    cond do
      not (is_list(roles) and roles != [] and Enum.all?(roles, &(&1 in @roles))) ->
        {:error, {:invalid, %{roles: "must be a list of #{Enum.join(@roles, ", ")}"}}}

      not is_list(clusters) or not Enum.all?(clusters, &MapSet.member?(known, &1)) ->
        {:error, {:invalid, %{clusters: "must be a list of existing cluster ids"}}}

      true ->
        :ok
    end
  end

  # `nil` leaves the password as it is; an empty one is refused by the backend.
  defp check_password(pw) when is_binary(pw) and pw != "" do
    if String.length(pw) < @min_password,
      do: {:error, {:invalid, %{password: "needs at least #{@min_password} characters"}}},
      else: :ok
  end

  defp check_password(_), do: :ok

  defp invalid(:ok), do: :ok
  defp invalid({:error, _}), do: {:error, {:invalid, %{password: "and username can't be blank"}}}

  defp map_error({:error, :invalid}), do: {:error, :invalid_params}
  defp map_error(other), do: other
end
