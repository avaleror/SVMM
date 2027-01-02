defmodule SvmmWeb.ConsoleSocket do
  @moduledoc """
  The browser's end of a VNC console: a raw binary WebSocket that noVNC speaks RFB
  over, relayed to the agent's tunnel through `Svmm.Console`.

  Connect to `/console/websocket?session=<id>&_csrf_token=<token>` with the `binary`
  subprotocol. The `_csrf_token` is the page's, exactly as for LiveView: Phoenix only
  hands the login session to a socket when it matches, which stops another site from
  opening a console with the user's cookie. The
  session `id` comes from `SvmmScheduler.open_console/2`; it is single use and only
  works for the user who opened it. The user is taken from the signed login
  session cookie, the same one the rest of the UI uses, so a console cannot be
  reached without logging in, and the origin is checked by the endpoint.

  The socket ends when either side does, and when the user is disconnected
  (`SvmmWeb.UserAuth.disconnect/1`).
  """
  @behaviour Phoenix.Socket.Transport

  alias Svmm.Console

  @impl true
  def child_spec(_opts), do: :ignore

  @impl true
  def connect(%{params: params, connect_info: connect_info}) do
    session = Map.get(connect_info, :session) || %{}

    with %{} = user <- SvmmWeb.UserAuth.session_user(session),
         id when is_binary(id) and id != "" <- params["session"] do
      {:ok, %{user: user, login: session, session_id: id}}
    else
      _ -> {:error, :unauthorized}
    end
  end

  @impl true
  def init(%{user: user, login: login, session_id: id} = state) do
    :ok = SvmmWeb.Endpoint.subscribe(SvmmWeb.UserAuth.topic(user.username))

    # The user is read again, because nobody told this socket of a change before it subscribed.
    with ^user <- SvmmWeb.UserAuth.session_user(login),
         {:ok, _session} <- Console.attach_browser(id, user.username, self()) do
      {:ok, Map.put(state, :attached?, true)}
    else
      # Close right after the upgrade: the socket cannot refuse from init.
      _ ->
        send(self(), :refused)
        {:ok, Map.put(state, :attached?, false)}
    end
  end

  # noVNC sends binary frames; anything else is not RFB.
  @impl true
  def handle_in({data, opcode: :binary}, %{session_id: id} = state) do
    case Console.send_to(id, :browser, data) do
      :ok -> {:ok, state}
      {:error, _} -> {:stop, :normal, state}
    end
  end

  def handle_in(_other, state), do: {:stop, :normal, state}

  @impl true
  def handle_info({:console_data, id, data}, %{session_id: id} = state),
    do: {:push, {:binary, data}, state}

  def handle_info({:console_closed, id}, %{session_id: id} = state),
    do: {:stop, :normal, state}

  def handle_info(:refused, state), do: {:stop, :normal, state}

  # The user logged out, was deleted, or has another password or role.
  def handle_info(%Phoenix.Socket.Broadcast{event: "disconnect"}, state),
    do: {:stop, :normal, state}

  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def terminate(_reason, %{session_id: id, attached?: true}) do
    # Closing the tab ends the whole chain: the agent's tunnel is told too.
    Console.close(id)
    :ok
  end

  # Refused: this socket never owned the session, so it must not end it.
  def terminate(_reason, _state), do: :ok
end
