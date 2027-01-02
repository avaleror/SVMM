defmodule SvmmWeb.UserLive.Index do
  @moduledoc """
  Users, for admins: create, change the role and the clusters a user sees, set a password,
  revoke their API tokens, delete. Roles and clusters work as in `Svmm.Auth.Policy`: a viewer
  sees VMs and opens consoles, a power user does everything on the clusters picked here, an
  admin sees every cluster and manages everything.

  Every change is written to the audit trail with the same action names as the REST API
  (`user.create`, `user.update`, `user.delete`, `user.revoke_tokens`), never with a password.
  """
  use SvmmWeb, :live_view

  alias Svmm.Auth.{Policy, Tokens}
  alias Svmm.Inventory

  @min_password 8

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Users", editing: nil, error: nil, edit_error: nil)
     |> assign(create_form: create_form())
     |> load()}
  end

  defp create_form,
    do: to_form(%{"username" => "", "password" => "", "role" => "viewer"}, as: :user)

  defp load(socket) do
    tokens = Tokens.list(:all) |> Enum.frequencies_by(& &1.username)

    users =
      for user <- Svmm.Auth.list_users(),
          do: Map.merge(user, %{role: top_role(user), tokens: Map.get(tokens, user.username, 0)})

    assign(socket, users: users, clusters: Inventory.list_clusters())
  end

  defp top_role(%{roles: roles}),
    do: Policy.principal(%{username: "", roles: roles, clusters: []}).role || "viewer"

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}
  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def handle_event("create", %{"user" => params}, socket) do
    username = String.trim(params["username"] || "")
    role = params["role"]
    clusters = List.wrap(params["clusters"])

    with :ok <- check_username(username),
         :ok <- check_password(params["password"]),
         true <- role in Policy.roles() || {:error, "Pick a role."},
         nil <- Svmm.Auth.get_user(username) || nil,
         :ok <-
           Svmm.Auth.EKVBackend.put_user(username, params["password"], [role],
             clusters: known(clusters)
           ) do
      audit(socket, "user.create", username, %{role: role, clusters: known(clusters)})

      {:noreply,
       socket
       |> assign(create_form: create_form(), error: nil)
       |> put_flash(:info, "User #{username} created.")
       |> load()}
    else
      %{} -> {:noreply, assign(socket, error: "That user already exists.")}
      {:error, message} when is_binary(message) -> {:noreply, assign(socket, error: message)}
      _ -> {:noreply, assign(socket, error: "The user could not be created.")}
    end
  end

  def handle_event("edit", %{"username" => username}, socket),
    do: {:noreply, assign(socket, editing: username, edit_error: nil)}

  def handle_event("cancel_edit", _params, socket),
    do: {:noreply, assign(socket, editing: nil, edit_error: nil)}

  def handle_event("save", %{"user" => %{"username" => username} = params}, socket) do
    role = params["role"]
    clusters = known(List.wrap(params["clusters"]))
    password = params["password"] || ""

    with true <- role in Policy.roles() || {:error, "Pick a role."},
         :ok <- not_losing_admin(socket, username, role),
         :ok <- if(password == "", do: :ok, else: check_password(password)),
         {:ok, _user} <-
           Svmm.Auth.update_user(username, %{
             roles: [role],
             clusters: clusters,
             password: if(password == "", do: nil, else: password)
           }) do
      SvmmWeb.UserAuth.disconnect(username)

      audit(socket, "user.update", username, %{
        role: role,
        clusters: clusters,
        password: if(password != "", do: "changed")
      })

      {:noreply,
       socket
       |> assign(editing: nil, edit_error: nil)
       |> put_flash(:info, "User #{username} updated.")
       |> load()}
    else
      {:error, message} when is_binary(message) -> {:noreply, assign(socket, edit_error: message)}
      _ -> {:noreply, assign(socket, edit_error: "The user could not be updated.")}
    end
  end

  def handle_event("revoke_tokens", %{"username" => username}, socket) do
    Tokens.revoke_all(username)
    audit(socket, "user.revoke_tokens", username, %{})

    {:noreply, socket |> put_flash(:info, "Tokens of #{username} revoked.") |> load()}
  end

  def handle_event("delete", %{"username" => username}, socket) do
    cond do
      username == socket.assigns.current_user.username ->
        {:noreply, put_flash(socket, :error, "You cannot delete yourself.")}

      Svmm.Auth.get_user(username) == nil ->
        {:noreply, put_flash(socket, :error, "That user does not exist.")}

      true ->
        Svmm.Auth.delete_user(username)
        SvmmWeb.UserAuth.disconnect(username)
        audit(socket, "user.delete", username, %{})
        {:noreply, socket |> put_flash(:info, "User #{username} deleted.") |> load()}
    end
  end

  defp check_username(name) do
    if Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9._@-]{0,63}$/, name),
      do: :ok,
      else: {:error, "The user name needs 1-64 letters, digits, '.', '_', '-' or '@'."}
  end

  defp check_password(pw) when is_binary(pw) and byte_size(pw) >= @min_password, do: :ok
  defp check_password(_), do: {:error, "The password needs at least #{@min_password} characters."}

  # An admin cannot take their own admin role away: nobody might be left to undo it.
  defp not_losing_admin(socket, username, role) do
    if username == socket.assigns.current_user.username and role != "admin",
      do: {:error, "You cannot take your own admin role away."},
      else: :ok
  end

  defp known(ids) do
    valid = MapSet.new(Inventory.list_clusters(), & &1.id)
    ids |> Enum.filter(&MapSet.member?(valid, &1)) |> Enum.uniq()
  end

  defp audit(socket, action, target, detail) do
    Svmm.Audit.record(%{
      actor: socket.assigns.current_user.username,
      via: :session,
      action: action,
      target: target,
      detail: detail
    })
  end

  defp dom(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")

  attr :id, :string, required: true
  attr :clusters, :list, required: true
  attr :selected, :list, default: []

  defp cluster_boxes(assigns) do
    ~H"""
    <fieldset id={@id} class="min-w-48">
      <legend class="text-xs font-medium">Clusters (viewer and power user)</legend>
      <p :if={@clusters == []} class="text-xs text-base-content/65">No clusters yet.</p>
      <label :for={c <- @clusters} class="flex items-center gap-2 text-sm">
        <input
          type="checkbox"
          name="user[clusters][]"
          value={c.id}
          id={"#{@id}-#{c.id}"}
          checked={c.id in @selected}
          class="checkbox checkbox-sm"
        />
        {c.name}
      </label>
    </fieldset>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:users}>
      <.page_header
        title="Users"
        subtitle="Who may log in, what they may do and which clusters they see."
      />

      <details
        phx-mounted={JS.ignore_attributes(["open"])}
        id="user-help"
        class="mb-6 rounded-xl border border-base-300 p-3 text-sm"
      >
        <summary class="cursor-pointer font-medium">What the roles mean</summary>
        <ul class="mt-2 list-disc pl-5 text-base-content/70">
          <li><strong>viewer</strong>: sees the VMs of their clusters and opens their console.</li>
          <li>
            <strong>power_user</strong>: does everything on their clusters: VMs, networks, storage, power.
          </li>
          <li>
            <strong>admin</strong>: every cluster, plus clusters, host assignment, users and the audit trail.
          </li>
        </ul>
      </details>

      <details
        phx-mounted={JS.ignore_attributes(["open"])}
        id="user-create"
        class="mb-6 rounded-xl border border-base-300 p-3"
        open={@error != nil}
      >
        <summary class="cursor-pointer text-sm font-medium">Create a user</summary>
        <p
          :if={@error}
          id="user-error"
          class="mt-3 rounded-lg border border-error/40 bg-error/10 px-4 py-2 text-sm"
        >
          {@error}
        </p>
        <.form
          for={@create_form}
          id="user-create-form"
          phx-submit="create"
          class="mt-3 flex flex-wrap items-start gap-4"
        >
          <.input field={@create_form[:username]} label="User name" autocomplete="off" required />
          <.input
            field={@create_form[:password]}
            type="password"
            label="Password"
            autocomplete="new-password"
            required
          />
          <.input field={@create_form[:role]} type="select" label="Role" options={Policy.roles()} />
          <.cluster_boxes id="user-create-clusters" clusters={@clusters} />
          <button type="submit" id="user-create-submit" class="btn btn-primary mt-6">
            Create user
          </button>
        </.form>
      </details>

      <div class="overflow-x-auto rounded-xl border border-base-300">
        <table id="users" class="w-full text-sm">
          <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
            <tr>
              <th class="px-4 py-2">User</th>
              <th class="px-4 py-2">Role</th>
              <th class="px-4 py-2">Clusters</th>
              <th class="px-4 py-2">Tokens</th>
              <th class="px-4 py-2"><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody class="divide-y divide-base-300">
            <%= for u <- @users do %>
              <tr id={"user-#{dom(u.username)}"}>
                <td class="px-4 py-2 font-medium">
                  {u.username}
                  <span
                    :if={u.username == @current_user.username}
                    class="text-xs text-base-content/65"
                  >
                    (you)
                  </span>
                </td>
                <td class="px-4 py-2">{u.role}</td>
                <td class="px-4 py-2">
                  <span :if={u.role == "admin"} class="text-base-content/65">all</span>
                  <span :if={u.role != "admin" and u.clusters == []} class="text-base-content/65">none</span>
                  <span :if={u.role != "admin"}>
                    {@clusters
                    |> Enum.filter(&(&1.id in u.clusters))
                    |> Enum.map_join(", ", & &1.name)}
                  </span>
                </td>
                <td class="px-4 py-2 tabular-nums">{u.tokens}</td>
                <td class="px-4 py-2">
                  <div class="flex flex-wrap justify-end gap-2">
                    <button
                      type="button"
                      id={"user-#{dom(u.username)}-edit"}
                      phx-click="edit"
                      phx-value-username={u.username}
                      class="rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
                    >
                      Edit
                    </button>
                    <button
                      :if={u.tokens > 0}
                      type="button"
                      id={"user-#{dom(u.username)}-revoke"}
                      phx-click="revoke_tokens"
                      phx-value-username={u.username}
                      data-confirm={"Revoke every API token of #{u.username}?"}
                      class="rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
                    >
                      Revoke tokens
                    </button>
                    <button
                      :if={u.username != @current_user.username}
                      type="button"
                      id={"user-#{dom(u.username)}-delete"}
                      phx-click="delete"
                      phx-value-username={u.username}
                      data-confirm={"Delete the user #{u.username} and revoke their tokens?"}
                      class="rounded-md border border-error/40 px-2 py-0.5 text-xs text-error hover:bg-error/10"
                    >
                      Delete
                    </button>
                  </div>
                </td>
              </tr>
              <tr
                :if={@editing == u.username}
                id={"user-#{dom(u.username)}-editor"}
                class="bg-base-200/30"
              >
                <td colspan="5" class="px-4 py-3">
                  <p
                    :if={@edit_error}
                    id="user-edit-error"
                    class="mb-3 rounded-lg border border-error/40 bg-error/10 px-4 py-2 text-sm"
                  >
                    {@edit_error}
                  </p>
                  <.form
                    for={
                      to_form(%{"username" => u.username, "role" => u.role, "password" => ""},
                        as: :user
                      )
                    }
                    id={"user-#{dom(u.username)}-form"}
                    phx-submit="save"
                    class="flex flex-wrap items-start gap-4"
                  >
                    <input type="hidden" name="user[username]" value={u.username} />
                    <label class="text-xs font-medium">
                      Role
                      <select
                        name="user[role]"
                        id={"user-#{dom(u.username)}-role"}
                        class="select select-sm mt-1 block"
                      >
                        <option :for={r <- Policy.roles()} value={r} selected={r == u.role}>
                          {r}
                        </option>
                      </select>
                    </label>
                    <.cluster_boxes
                      id={"user-#{dom(u.username)}-clusters"}
                      clusters={@clusters}
                      selected={u.clusters}
                    />
                    <label class="text-xs font-medium">
                      New password (empty: unchanged)
                      <input
                        type="password"
                        name="user[password]"
                        id={"user-#{dom(u.username)}-password"}
                        autocomplete="new-password"
                        class="input input-sm mt-1 block"
                      />
                    </label>
                    <div class="mt-5 flex gap-2">
                      <button
                        type="submit"
                        id={"user-#{dom(u.username)}-save"}
                        class="btn btn-primary btn-sm"
                      >
                        Save
                      </button>
                      <button type="button" phx-click="cancel_edit" class="btn btn-sm">Cancel</button>
                    </div>
                  </.form>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </Layouts.app>
    """
  end
end
