defmodule SvmmWeb.SessionController do
  use SvmmWeb, :controller

  alias Svmm.Auth.Throttle
  alias SvmmWeb.{ClientAddress, UserAuth}

  def new(conn, _params), do: render(conn, :new, error: nil)

  def create(conn, %{"user" => %{"username" => username} = credentials})
      when is_binary(username) do
    address = ClientAddress.network(conn)

    with :ok <- Throttle.attempt(address, username),
         # Read before the password is checked: when it changes meanwhile, this session is not
         # valid.
         key = Svmm.Auth.session_key(username),
         {:ok, user} <- Svmm.Auth.authenticate(credentials) do
      Throttle.succeeded(address, username)
      UserAuth.log_in_user(conn, user, key)
    else
      {:wait, seconds} ->
        audit_failed(conn, address, username)

        conn
        |> put_status(429)
        |> put_resp_header("retry-after", "#{seconds}")
        |> render(:new, error: "Too many failed logins. Try again in #{seconds} s.")

      {:error, :invalid_credentials} ->
        audit_failed(conn, address, username)
        render(conn, :new, error: "Invalid username or password")
    end
  end

  def create(conn, _params), do: render(conn, :new, error: "Invalid username or password")

  def delete(conn, _params), do: UserAuth.log_out_user(conn)

  # A name that is not a user is not kept: people type their password there by mistake.
  defp audit_failed(conn, address, username) do
    user = if Svmm.Auth.get_user(username), do: username

    Svmm.Audit.record_anonymous({:login, {address, user}}, %{
      action: "user.login",
      target: user || "(unknown user)",
      outcome: :denied,
      remote_ip: ClientAddress.text(conn)
    })
  end
end
