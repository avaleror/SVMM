defmodule SvmmWeb.AccountLive.Tokens do
  @moduledoc """
  The API tokens of the logged-in user: create one (the secret is shown once), see them,
  revoke them. This is how the first token is obtained; after that the API can do it too.
  """
  use SvmmWeb, :live_view

  alias Svmm.Auth.{Policy, Tokens}

  @roles ["viewer", "power_user", "admin"]

  @impl true
  def mount(_params, _session, socket) do
    user = Svmm.Auth.get_user(socket.assigns.current_user.username)
    principal = Policy.principal(user)

    {:ok,
     socket
     |> assign(page_title: "API tokens", principal: principal, secret: nil, error: nil)
     |> assign(form: to_form(%{"name" => "", "role" => "viewer", "days" => "90"}, as: :token))
     |> load()}
  end

  defp load(socket),
    do: assign(socket, tokens: Tokens.list(socket.assigns.current_user.username))

  @impl true
  def handle_event("create", %{"token" => params}, socket) do
    %{principal: principal, current_user: user} = socket.assigns
    role = params["role"]

    with true <- role in allowed_roles(principal) || {:error, "That role is above your own."},
         {:ok, days} <- days(params["days"]),
         {:ok, secret, record} <-
           Tokens.create(user.username, %{name: params["name"], role: role, expires_in_days: days})
           |> named() do
      Svmm.Audit.record(%{
        actor: user.username,
        via: :session,
        action: "token.create",
        target: user.username,
        detail: %{id: record.id, name: record.name, role: role}
      })

      {:noreply,
       socket |> assign(secret: secret, error: nil, form: to_form(params, as: :token)) |> load()}
    else
      {:error, message} -> {:noreply, assign(socket, error: message, secret: nil)}
    end
  end

  def handle_event("revoke", %{"id" => id}, socket) do
    user = socket.assigns.current_user

    case Tokens.get(id) do
      %{username: name} when name == user.username ->
        Tokens.revoke(id)

        Svmm.Audit.record(%{
          actor: user.username,
          via: :session,
          action: "token.revoke",
          target: id
        })

        {:noreply, load(socket)}

      _ ->
        {:noreply, socket}
    end
  end

  defp allowed_roles(%{role: nil}), do: []

  defp allowed_roles(%{role: mine}),
    do: Enum.take_while(@roles, &(&1 != mine)) ++ [mine]

  defp days(""), do: {:ok, nil}

  defp days(value) do
    case Integer.parse(value || "") do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, "Days must be a positive number, or empty for no expiry."}
    end
  end

  defp named({:error, :invalid}), do: {:error, "Give the token a name."}
  defp named(ok), do: ok

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user}>
      <.page_header
        title="API tokens"
        subtitle="Send a token as Authorization: Bearer <token> to the REST API. A token never has more rights than you."
      />

      <p
        :if={@secret}
        id="new-token"
        class="mb-6 break-all rounded-lg border border-success/40 bg-success/10 px-4 py-3 font-mono text-sm"
      >
        {@secret}
        <span class="mt-1 block font-sans text-xs text-base-content/70">
          Copy it now: it is not shown again.
        </span>
      </p>
      <p
        :if={@error}
        id="token-error"
        class="mb-4 rounded-lg border border-error/40 bg-error/10 px-4 py-2 text-sm"
      >
        {@error}
      </p>

      <.form
        for={@form}
        id="token-form"
        phx-submit="create"
        class="mb-8 flex flex-wrap items-end gap-3"
      >
        <.input field={@form[:name]} type="text" label="Name" placeholder="ci-pipeline" />
        <.input
          field={@form[:role]}
          type="select"
          label="Role"
          options={allowed_roles(@principal)}
        />
        <.input field={@form[:days]} type="text" label="Expires in (days)" />
        <button type="submit" id="create-token" class="btn btn-primary mb-2">Create token</button>
      </.form>

      <div
        :if={@tokens == []}
        id="tokens-empty"
        class="rounded-xl border border-dashed border-base-300 px-6 py-10 text-center text-sm text-base-content/65"
      >
        You have no tokens.
      </div>
      <table :if={@tokens != []} id="tokens" class="w-full text-left text-sm">
        <thead class="text-xs uppercase text-base-content/65">
          <tr>
            <th class="py-2">Name</th>
            <th>Role</th>
            <th>Expires</th>
            <th>Last used</th>
            <th></th>
          </tr>
        </thead>
        <tbody>
          <tr :for={t <- @tokens} id={"token-#{t.id}"} class="border-t border-base-300">
            <td class="py-2">
              {t.name} <span class="font-mono text-xs text-base-content/65">{t.id}</span>
            </td>
            <td>{t.role}</td>
            <td>{if t.expires_at, do: Calendar.strftime(t.expires_at, "%Y-%m-%d"), else: "never"}</td>
            <td>
              {if t.last_used_at,
                do: Calendar.strftime(t.last_used_at, "%Y-%m-%d %H:%M"),
                else: "never"}
            </td>
            <td class="text-right">
              <button
                type="button"
                id={"revoke-#{t.id}"}
                phx-click="revoke"
                phx-value-id={t.id}
                data-confirm="Revoke this token? Whatever uses it stops working."
                class="rounded-md border border-error/40 px-2 py-0.5 text-xs text-error hover:bg-error/10"
              >
                Revoke
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </Layouts.app>
    """
  end
end
