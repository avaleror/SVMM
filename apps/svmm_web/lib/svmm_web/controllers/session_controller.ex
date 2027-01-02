defmodule SvmmWeb.SessionController do
  use SvmmWeb, :controller

  alias SvmmWeb.UserAuth

  def new(conn, _params), do: render(conn, :new, error: nil)

  def create(conn, %{"user" => %{"username" => username} = credentials}) do
    # Read before the password is checked: when it changes meanwhile, this session is not valid.
    key = Svmm.Auth.session_key(username)

    case Svmm.Auth.authenticate(credentials) do
      {:ok, user} -> UserAuth.log_in_user(conn, user, key)
      {:error, :invalid_credentials} -> render(conn, :new, error: "Invalid username or password")
    end
  end

  def create(conn, _params), do: render(conn, :new, error: "Invalid username or password")

  def delete(conn, _params), do: UserAuth.log_out_user(conn)
end
