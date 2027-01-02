defmodule Svmm.Auth.EKVBackend do
  @moduledoc """
  Local users stored in EKV at `auth/users/<username>` as
  `%{password_hash, roles, created_at}`.

  Passwords are hashed with PBKDF2-HMAC-SHA256 (OTP `:crypto`, no extra
  dependency) and a random salt, stored as
  `pbkdf2-sha256$<iterations>$<salt>$<hash>` (base64). The iteration count comes
  from `config :svmm, :password_iterations` (default 210000).

  `bootstrap/0` creates the `admin` user from `SVMM_ADMIN_PASSWORD` on the primary
  and never changes an existing one. `reset_admin_password/0` gives it a new
  password when the old one is lost.
  """
  @behaviour Svmm.Auth

  require Logger

  @ekv :svmm_cluster
  @prefix "auth/users/"
  @default_iterations 210_000
  @key_length 32

  @impl true
  @spec authenticate(map()) :: {:ok, Svmm.Auth.user()} | {:error, :invalid_credentials}
  def authenticate(%{"username" => username, "password" => password})
      when is_binary(username) and is_binary(password) do
    case EKV.get(@ekv, @prefix <> username) do
      %{password_hash: hash} = user ->
        if verify(password, hash), do: {:ok, public(username, user)}, else: invalid()

      nil ->
        # Same work as a real check, so timing does not reveal which users exist.
        verify(password, dummy_hash())
        invalid()
    end
  end

  def authenticate(_), do: invalid()

  @impl true
  @spec get_user(String.t()) :: Svmm.Auth.user() | nil
  def get_user(username) when is_binary(username) do
    case EKV.get(@ekv, @prefix <> username) do
      nil -> nil
      user -> public(username, user)
    end
  end

  def get_user(_), do: nil

  # The stored hash has a random salt, so the same password set again makes another key too.
  @impl true
  @spec session_key(String.t()) :: String.t() | nil
  def session_key(username) when is_binary(username) do
    with %{password_hash: hash} <- EKV.get(@ekv, @prefix <> username),
         do: b64(:crypto.hash(:sha256, hash))
  end

  def session_key(_), do: nil

  @doc """
  Creates or replaces a user. The clusters the user may see (`opts[:clusters]`, ids) are kept
  from the existing user when not given; admins see every cluster whatever the list says.
  """
  @spec put_user(String.t(), String.t(), [String.t()], keyword()) :: :ok | {:error, :invalid}
  def put_user(username, password, roles \\ ["admin"], opts \\ [])

  def put_user(username, password, roles, opts)
      when is_binary(username) and is_binary(password) and password != "" and username != "" do
    existing = EKV.get(@ekv, @prefix <> username)

    user = %{
      password_hash: hash(password),
      roles: roles,
      clusters: Keyword.get(opts, :clusters, (existing && existing[:clusters]) || []),
      created_at: (existing && existing.created_at) || DateTime.utc_now()
    }

    EKV.put(@ekv, @prefix <> username, user)
  end

  def put_user(_username, _password, _roles, _opts), do: {:error, :invalid}

  @doc "Every user."
  @spec list_users() :: [Svmm.Auth.user()]
  def list_users do
    @ekv
    |> EKV.scan(@prefix)
    |> Enum.map(fn {key, user, _vsn} -> public(String.replace_prefix(key, @prefix, ""), user) end)
    |> Enum.sort_by(& &1.username)
  end

  @doc "Changes a user's `roles`, `clusters` and/or `password`; `nil` or absent leaves it."
  @spec update_user(String.t(), map()) ::
          {:ok, Svmm.Auth.user()} | {:error, :not_found | :invalid}
  def update_user(username, attrs) when is_binary(username) and is_map(attrs) do
    case EKV.get(@ekv, @prefix <> username) do
      nil ->
        {:error, :not_found}

      user ->
        with {:ok, user} <- apply_attr(user, :roles, attrs[:roles]),
             {:ok, user} <- apply_attr(user, :clusters, attrs[:clusters]),
             {:ok, user} <- apply_attr(user, :password, attrs[:password]) do
          :ok = EKV.put(@ekv, @prefix <> username, user)
          {:ok, public(username, user)}
        end
    end
  end

  @doc "Deletes a user."
  @spec delete_user(String.t()) :: :ok
  def delete_user(username) when is_binary(username), do: EKV.delete(@ekv, @prefix <> username)

  @roles ["viewer", "power_user", "admin"]

  defp apply_attr(user, _key, nil), do: {:ok, user}

  defp apply_attr(user, :roles, roles) when is_list(roles) and roles != [] do
    if Enum.all?(roles, &(&1 in @roles)),
      do: {:ok, %{user | roles: roles}},
      else: {:error, :invalid}
  end

  defp apply_attr(user, :clusters, ids) when is_list(ids) do
    if Enum.all?(ids, &(is_binary(&1) and &1 != "")),
      do: {:ok, Map.put(user, :clusters, Enum.uniq(ids))},
      else: {:error, :invalid}
  end

  defp apply_attr(user, :password, pw) when is_binary(pw) and pw != "",
    do: {:ok, %{user | password_hash: hash(pw)}}

  defp apply_attr(_user, _key, _value), do: {:error, :invalid}

  @doc """
  Creates the `admin` user from `SVMM_ADMIN_PASSWORD`.

    * another user has the admin role: does not bring back a deleted `admin`
    * variable set, no administrator: creates it
    * variable set, `admin` exists with another password: ignores it and logs a warning
    * variable set, password already matches: does nothing
    * variable unset, `admin` exists: keeps the stored password

  Without the variable and without an administrator it fails loudly when
  `config :svmm, require_admin_password: true` (set it in production) and
  otherwise only logs a warning.
  """
  @spec bootstrap() :: :ok
  def bootstrap do
    existing = EKV.get(@ekv, @prefix <> "admin")

    case {admin_password(), existing} do
      {password, nil} ->
        unless Enum.any?(list_users(), &("admin" in &1.roles)), do: create_first_admin(password)

      {nil, _user} ->
        :ok

      {password, %{password_hash: hash}} ->
        unless verify(password, hash) do
          Logger.warning(
            "SVMM_ADMIN_PASSWORD is ignored: the admin user exists with another password. " <>
              "To get a new one: sudo svmm-reset-password"
          )
        end
    end

    :ok
  end

  defp create_first_admin(nil) do
    if Application.get_env(:svmm, :require_admin_password, false) do
      raise "SVMM_ADMIN_PASSWORD must be set to create the admin user"
    else
      Logger.warning("No admin user and SVMM_ADMIN_PASSWORD is not set: nobody can log in")
    end
  end

  defp create_first_admin(password) do
    :ok = put_user("admin", password, ["admin"])
    Logger.info("Created the admin user")
  end

  @doc """
  Gives `admin` a new random password and the admin role, and prints the password. Creates the
  user when it is missing. Its API tokens stay. `svmm-reset-password` runs it on the primary.

  Raises, without printing a password, when it cannot be stored.
  """
  @spec reset_admin_password() :: :ok
  def reset_admin_password do
    # A replica accepts the write locally, even when it never reaches the primary.
    if Svmm.Config.node_role(Svmm.Config.load()) == :replica,
      do: raise("The admin password was not changed: this is a replica, run it on the primary")

    password = Base.url_encode64(:crypto.strong_rand_bytes(18))

    case put_user("admin", password, ["admin"]) do
      :ok -> IO.puts("New password of the admin user: #{password}")
      {:error, reason} -> raise "The admin password was not changed: #{inspect(reason)}"
    end

    Svmm.Audit.record(%{actor: "server", action: "user.password", target: "admin"})
  end

  defp admin_password do
    case Svmm.Config.load()["SVMM_ADMIN_PASSWORD"] do
      pw when is_binary(pw) and pw != "" -> pw
      _ -> nil
    end
  end

  defp public(username, user),
    do: %{username: username, roles: user.roles, clusters: Map.get(user, :clusters, [])}

  defp invalid, do: {:error, :invalid_credentials}

  defp iterations, do: Application.get_env(:svmm, :password_iterations, @default_iterations)

  defp hash(password) do
    salt = :crypto.strong_rand_bytes(16)
    n = iterations()

    ["pbkdf2-sha256", Integer.to_string(n), b64(salt), b64(derive(password, salt, n))]
    |> Enum.join("$")
  end

  defp verify(password, stored) do
    with ["pbkdf2-sha256", n, salt, expected] <- String.split(stored, "$"),
         {n, ""} <- Integer.parse(n),
         {:ok, salt} <- Base.decode64(salt, padding: false),
         {:ok, expected} <- Base.decode64(expected, padding: false) do
      :crypto.hash_equals(derive(password, salt, n), expected)
    else
      _ -> false
    end
  end

  defp derive(password, salt, n), do: :crypto.pbkdf2_hmac(:sha256, password, salt, n, @key_length)
  defp b64(bin), do: Base.encode64(bin, padding: false)

  defp dummy_hash do
    case :persistent_term.get({__MODULE__, :dummy}, nil) do
      nil ->
        h = hash("dummy-password")
        :persistent_term.put({__MODULE__, :dummy}, h)
        h

      h ->
        h
    end
  end
end
