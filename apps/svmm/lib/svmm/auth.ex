defmodule Svmm.Auth do
  @moduledoc """
  User authentication, with a swappable backend (see `docs/Authentication.md`).

  The default backend is `Svmm.Auth.EKVBackend` (local users stored in EKV, so
  they replicate to replicas). Configure another with
  `config :svmm, :auth_backend, MyBackend`.

  Roles (`viewer`, `power_user`, `admin`) and the clusters a non-admin may see are stored with the
  user. `Svmm.Auth.Policy` enforces them in the REST API; the web UI does not enforce them yet.
  """

  @type user :: %{username: String.t(), roles: [String.t()], clusters: [String.t()]}

  @callback authenticate(credentials :: map()) :: {:ok, user()} | {:error, :invalid_credentials}
  @callback get_user(username :: String.t()) :: user() | nil
  @callback session_key(username :: String.t()) :: String.t() | nil

  @spec authenticate(map()) :: {:ok, user()} | {:error, :invalid_credentials}
  def authenticate(credentials), do: backend().authenticate(credentials)

  @spec get_user(String.t()) :: user() | nil
  def get_user(username), do: backend().get_user(username)

  @doc """
  A text that is another one after each change of the user's password, or `nil` without the user.
  A web session keeps it, so a session from before the change is no longer valid.
  """
  @spec session_key(String.t()) :: String.t() | nil
  def session_key(username), do: backend().session_key(username)

  @doc "Every user (the local backend only)."
  @spec list_users() :: [user()]
  def list_users, do: backend().list_users()

  @doc "Changes roles, clusters or password of a user (the local backend only)."
  @spec update_user(String.t(), map()) :: {:ok, user()} | {:error, :not_found | :invalid}
  def update_user(username, attrs), do: backend().update_user(username, attrs)

  @doc "Deletes a user and revokes their tokens (the local backend only)."
  @spec delete_user(String.t()) :: :ok
  def delete_user(username) do
    :ok = backend().delete_user(username)
    Svmm.Auth.Tokens.revoke_all(username)
  end

  defp backend, do: Application.get_env(:svmm, :auth_backend, Svmm.Auth.EKVBackend)
end
