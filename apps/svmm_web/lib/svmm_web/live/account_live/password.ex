defmodule SvmmWeb.AccountLive.Password do
  @moduledoc """
  The logged-in user changes their own password. The current password is asked for, so a
  borrowed session cannot lock the owner out.
  """
  use SvmmWeb, :live_view

  alias Svmm.Auth.Throttle

  @min_length 8

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: "Password", error: nil) |> assign(form: blank_form())}
  end

  defp blank_form,
    do: to_form(%{"current" => "", "new" => "", "confirm" => ""}, as: :password)

  @impl true
  def handle_event("save", %{"password" => params}, socket) do
    username = socket.assigns.current_user.username

    with :ok <- check_new(params),
         :ok <- Throttle.attempt({:session, username}, username) |> wait(),
         {:ok, _user} <-
           Svmm.Auth.authenticate(%{
             "username" => username,
             "password" => params["current"] || ""
           })
           |> wrong_current(username),
         {:ok, _user} <- Svmm.Auth.update_user(username, %{password: params["new"]}) do
      Svmm.Audit.record(%{
        actor: username,
        via: :session,
        action: "user.password",
        target: username
      })

      SvmmWeb.UserAuth.disconnect(username, socket.transport_pid)

      {:noreply,
       socket
       |> put_flash(:info, "Password changed. Log in again with the new one.")
       |> redirect(to: ~p"/login")}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, error: message, form: blank_form())}

      {:error, _} ->
        {:noreply, assign(socket, error: "The password could not be changed.")}
    end
  end

  defp check_new(%{"new" => new, "confirm" => confirm}) do
    cond do
      String.length(new) < @min_length ->
        {:error, "The new password needs at least #{@min_length} characters."}

      new != confirm ->
        {:error, "The new password and its confirmation differ."}

      true ->
        :ok
    end
  end

  defp check_new(_params), do: {:error, "Fill in every field."}

  # Somebody with a borrowed session may not guess it here either.
  defp wait(:ok), do: :ok
  defp wait({:wait, s}), do: {:error, "Too many wrong passwords. Try again in #{s} s."}

  defp wrong_current({:ok, _} = ok, username) do
    Throttle.succeeded({:session, username}, username)
    ok
  end

  defp wrong_current({:error, _}, username) do
    Svmm.Audit.record(%{
      actor: username,
      via: :session,
      action: "user.password",
      target: username,
      outcome: :denied
    })

    {:error, "The current password is wrong."}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user}>
      <.page_header
        title="Password"
        subtitle="Change the password you log in to the web UI with. It ends all your web sessions, also this one. Your API tokens stay."
      />

      <p
        :if={@error}
        id="password-error"
        class="mb-4 rounded-lg border border-error/40 bg-error/10 px-4 py-2 text-sm"
      >
        {@error}
      </p>

      <.form for={@form} id="password-form" phx-submit="save" class="max-w-sm">
        <.input
          field={@form[:current]}
          type="password"
          label="Current password"
          autocomplete="current-password"
          required
        />
        <.input
          field={@form[:new]}
          type="password"
          label="New password"
          autocomplete="new-password"
          required
        />
        <.input
          field={@form[:confirm]}
          type="password"
          label="Repeat the new password"
          autocomplete="new-password"
          required
        />
        <button type="submit" id="save-password" class="btn btn-primary">Change password</button>
      </.form>
    </Layouts.app>
    """
  end
end
