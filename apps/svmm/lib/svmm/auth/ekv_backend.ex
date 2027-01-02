defmodule Svmm.Auth.EKVBackend do
  @moduledoc """
  Local users stored in EKV at `auth/users/<username>` as
  `%{password_hash, roles, created_at}` (and `session_key` once the hash was made again).

  Passwords are hashed with PBKDF2-HMAC-SHA256 (OTP `:crypto`, no extra
  dependency) and a random salt, stored as
  `pbkdf2-sha256$<iterations>$<salt>$<hash>` (base64). The iteration count comes
  from `config :svmm, :password_iterations` (default 600000, as OWASP recommends). A
  password with fewer is hashed again at the next login.

  `bootstrap/0` makes the `admin` user's password follow `SVMM_ADMIN_PASSWORD`
  on the primary: it creates the user, or resets the password when it differs.
  Without the variable an existing user is left alone.
  """
  @behaviour Svmm.Auth

  require Logger

  @ekv :svmm_cluster
  @prefix "auth/users/"
  @default_iterations 600_000
  @key_length 32

  @impl true
  @spec authenticate(map()) :: {:ok, Svmm.Auth.user()} | {:error, :invalid_credentials}
  def authenticate(%{"username" => username, "password" => password})
      when is_binary(username) and is_binary(password) do
    case EKV.get(@ekv, @prefix <> username) do
      %{password_hash: hash} = user ->
        if verify(password, hash) do
          hash_again(username, password, hash, rounds(hash) < iterations())
          {:ok, public(username, user)}
        else
          # As slow as for a user that does not exist, which has all the rounds.
          missing_rounds(hash)
          invalid()
        end

      nil ->
        # Same work as a real check, so timing does not reveal which users exist.
        hash(password)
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
  # A hash made again at login (`hash_again/4`) keeps the key: the password is the same.
  @impl true
  @spec session_key(String.t()) :: String.t() | nil
  def session_key(username) when is_binary(username) do
    with %{} = user <- EKV.get(@ekv, @prefix <> username), do: key_of(user)
  end

  def session_key(_), do: nil

  defp key_of(%{session_key: key}), do: key
  defp key_of(%{password_hash: hash}), do: b64(:crypto.hash(:sha256, hash))

  # The user is read again: somebody may have changed or deleted them while the hash was made.
  defp hash_again(_username, _password, _old, false), do: :ok

  defp hash_again(username, password, old, true) do
    new = hash(password)

    alone(username, fn ->
      with %{password_hash: ^old} = user <- EKV.get(@ekv, @prefix <> username) do
        user = Map.merge(user, %{password_hash: new, session_key: key_of(user)})
        EKV.put(@ekv, @prefix <> username, user)
      end
    end)
  end

  # One change of a user at a time, from its read to its write. Only the primary changes users. (A
  # conditional write of EKV is no help: after one, the key refuses the plain writes.)
  defp alone(username, fun), do: :global.trans({{__MODULE__, username}, self()}, fun, [node()])

  @doc """
  Creates or replaces a user. The clusters the user may see (`opts[:clusters]`, ids) are kept
  from the existing user when not given; admins see every cluster whatever the list says.
  """
  @spec put_user(String.t(), String.t(), [String.t()], keyword()) :: :ok | {:error, :invalid}
  def put_user(username, password, roles \\ ["admin"], opts \\ [])

  def put_user(username, password, roles, opts)
      when is_binary(username) and is_binary(password) and password != "" and username != "" do
    alone(username, fn ->
      existing = EKV.get(@ekv, @prefix <> username)

      user = %{
        password_hash: hash(password),
        roles: roles,
        clusters: Keyword.get(opts, :clusters, (existing && existing[:clusters]) || []),
        created_at: (existing && existing.created_at) || DateTime.utc_now()
      }

      EKV.put(@ekv, @prefix <> username, user)
    end)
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
  def update_user(username, attrs) when is_binary(username) and is_map(attrs),
    do: alone(username, fn -> change_user(username, attrs) end)

  defp change_user(username, attrs) do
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
  def delete_user(username) when is_binary(username),
    do: alone(username, fn -> EKV.delete(@ekv, @prefix <> username) end)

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
    do: {:ok, user |> Map.put(:password_hash, hash(pw)) |> Map.delete(:session_key)}

  defp apply_attr(_user, _key, _value), do: {:error, :invalid}

  @doc """
  Applies `SVMM_ADMIN_PASSWORD` to the `admin` user.

    * variable set, no `admin`: creates it
    * variable set, `admin` exists with another password: replaces the password
    * variable set, password already matches: does nothing
    * variable unset, `admin` exists: keeps the stored password

  Without the variable and without a user it fails loudly when
  `config :svmm, require_admin_password: true` (set it in production) and
  otherwise only logs a warning.

  TODO: the variable overriding the stored password is a stopgap until there is a
  proper password management flow; drop it then, or a changed password would be
  reset on every start.
  """
  @spec bootstrap() :: :ok
  def bootstrap do
    existing = EKV.get(@ekv, @prefix <> "admin")

    case {admin_password(), existing} do
      {nil, nil} ->
        if Application.get_env(:svmm, :require_admin_password, false) do
          raise "SVMM_ADMIN_PASSWORD must be set to create the admin user"
        else
          Logger.warning("No admin user and SVMM_ADMIN_PASSWORD is not set: nobody can log in")
        end

      {nil, _user} ->
        :ok

      {password, nil} ->
        :ok = put_user("admin", password, ["admin"])
        Logger.info("Created the admin user")

      {password, %{password_hash: hash}} ->
        unless verify(password, hash) do
          :ok = put_user("admin", password, ["admin"])
          Logger.info("Reset the admin password from SVMM_ADMIN_PASSWORD")
        end
    end

    :ok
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

  defp rounds(stored) do
    with [_, n | _] <- String.split(stored, "$"), {n, ""} <- Integer.parse(n) do
      n
    else
      _ -> 0
    end
  end

  defp missing_rounds(stored) do
    case iterations() - rounds(stored) do
      n when n > 0 -> derive("", "salt", n)
      _ -> :ok
    end
  end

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
end
