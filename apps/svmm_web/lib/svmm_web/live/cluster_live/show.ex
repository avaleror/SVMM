defmodule SvmmWeb.ClusterLive.Show do
  @moduledoc """
  One cluster: do its hosts agree on networks and storage? Shows the findings of
  `Svmm.ClusterCheck`, worst first, so a VM that cannot start or move somewhere is seen here
  rather than when it fails.
  """
  use SvmmWeb, :live_view

  alias Svmm.{ClusterCheck, Inventory}
  alias Svmm.Auth.Policy
  alias SvmmWeb.Format
  alias SvmmWeb.ListFilters

  alias Svmm.Agents.Commands

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case Inventory.get_cluster(id) do
      %{} = cluster ->
        if Policy.sees_cluster?(socket.assigns.principal, id) do
          {:ok,
           socket
           |> subscribe_to_commands()
           |> assign(cluster: cluster, page_title: cluster.name)
           |> assign(:operate?, Policy.allowed?(socket.assigns.principal, :operate))
           |> assign(:admin?, Policy.allowed?(socket.assigns.principal, :admin))
           |> load()}
        else
          {:ok, not_found(socket)}
        end

      _ ->
        {:ok, not_found(socket)}
    end
  end

  defp subscribe_to_commands(socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Svmm.PubSub, Commands.topic())
    socket
  end

  defp not_found(socket) do
    socket
    |> put_flash(:error, "That cluster does not exist.")
    |> push_navigate(to: ~p"/clusters")
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  # What the agent answered to a volume command sent from this page (the download).
  def handle_info(
        {:command_updated, %{action: :change_volume, status: status} = record},
        socket
      )
      when status != :pending do
    if Enum.any?(socket.assigns.members, fn m ->
         Enum.any?(m.host.connections, &(&1.agent_id == record.agent_id))
       end) do
      {:noreply, download_flash(socket, record)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def handle_event("move_to_default", %{"uuid" => uuid}, socket) do
    cluster = socket.assigns.cluster

    cond do
      not socket.assigns.admin? ->
        {:noreply, put_flash(socket, :error, "Only an administrator can move a host.")}

      cluster.id == Svmm.Topology.default_cluster_id() ->
        {:noreply, socket}

      not Enum.any?(socket.assigns.members, &(&1.host.uuid == uuid)) ->
        {:noreply, put_flash(socket, :error, "That host is not in this cluster.")}

      true ->
        # Without a Default cluster (switched off) the host becomes unassigned.
        :ok = Inventory.assign_host(uuid, Svmm.Topology.ensure_default_cluster())
        {:noreply, socket |> put_flash(:info, "Host moved to the Default cluster.") |> load()}
    end
  end

  # Admin only: the agent fetches from the network. The target (a shared pool, or a pool of one
  # host) is looked up again here, and the host that does the work is the one the server chooses.
  def handle_event("image_download", %{"image" => i}, socket) do
    target = Enum.find(download_targets(socket), &(&1.id == i["target"]))

    if socket.assigns.admin? and target != nil do
      {:noreply, start_download(socket, target, i)}
    else
      {:noreply, put_flash(socket, :error, "That storage pool cannot take a download.")}
    end
  end

  # Not "value": the browser sends the button's own (empty) value under that key instead.
  def handle_event("set_vhostmd", %{"require" => value}, socket)
      when value in ["true", "false"] do
    id = socket.assigns.cluster.id

    case Inventory.set_cluster_vhostmd(id, value == "true") do
      {:ok, _cluster} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           if(value == "true",
             do: "Every host of this cluster must now have vhostmd working.",
             else: "This cluster no longer requires vhostmd."
           )
         )
         |> load()}

      {:error, {:requirement, findings}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Cannot require vhostmd yet: " <> Enum.map_join(findings, " ", & &1.message)
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "The cluster no longer exists.")}
    end
  end

  def handle_event("adopt_all", _params, socket) do
    {:ok, n} =
      Inventory.adopt_cluster(socket.assigns.cluster.id, socket.assigns.current_user.username)

    {:noreply, socket |> put_flash(:info, "#{n} VMs adopted.") |> load()}
  end

  defp load(socket) do
    if Inventory.get_cluster(socket.assigns.cluster.id),
      do: load_cluster(socket),
      else: not_found(socket)
  end

  defp load_cluster(socket) do
    id = socket.assigns.cluster.id
    findings = ClusterCheck.for_cluster(id)
    hosts = Map.new(Inventory.list_hosts(), &{&1.uuid, &1})

    externals =
      Enum.count(Inventory.list_vms(), &(&1.cluster_id == id and &1.origin == :external))

    members = for h <- Map.values(hosts), h.cluster_id == id, do: h
    vms = Enum.filter(Inventory.list_vms(), &(&1.cluster_id == id))

    assign(socket,
      require_vhostmd: Svmm.Topology.require_vhostmd?(Inventory.get_cluster(id)),
      findings: findings,
      externals: externals,
      members:
        members
        |> Enum.sort_by(&String.downcase(&1.hostname || &1.uuid))
        |> Enum.map(&member(&1, vms)),
      vm_total: length(vms),
      resources: Svmm.ClusterResources.for_cluster(id),
      download_targets: Svmm.ClusterResources.download_targets(id),
      host_names: host_names(hosts)
    )
  end

  defp start_download(socket, target, image) do
    case SvmmScheduler.submit(:change_volume, download_params(target, image)) do
      {:ok, _} ->
        put_flash(socket, :info, "Download sent to #{target.host} (pool #{target.pool}).")

      {:error, reason} ->
        put_flash(socket, :error, submit_error(reason, target))
    end
  end

  defp download_params(target, image) do
    text = fn key -> image |> Map.get(key, "") |> String.trim() end

    %{
      agent_id: target.agent_id,
      op: :download,
      pool: target.pool,
      name: text.("name"),
      format: text.("format"),
      url: text.("url"),
      sha256: text.("sha256"),
      max_bytes: 0
    }
  end

  defp submit_error({:conflict, message}, _target), do: message

  defp submit_error(:invalid_params, _target),
    do: "The request is not valid: check the name, the address and the SHA-256."

  defp submit_error(reason, target) when reason in [:not_connected, :no_transport],
    do: "The agent of #{target.host} is not connected."

  defp submit_error(reason, _target), do: "The request was not sent (#{inspect(reason)})."

  defp download_targets(socket),
    do: Svmm.ClusterResources.download_targets(socket.assigns.cluster.id)

  defp download_flash(socket, %{status: :ok}), do: put_flash(socket, :info, "Volume updated.")

  defp download_flash(socket, %{status: :timeout}),
    do: put_flash(socket, :error, "Volumes: the agent did not answer in time.")

  defp download_flash(socket, %{result: result}) do
    code = result |> Map.get(:error_code) |> to_string() |> String.replace("_", " ")
    message = Map.get(result, :message)

    text =
      cond do
        message in [nil, ""] -> code
        code == "" -> message
        true -> "#{code}: #{message}"
      end

    put_flash(socket, :error, "Volumes: " <> text)
  end

  defp download_flash(socket, _record),
    do: put_flash(socket, :error, "Volumes: the command failed.")

  defp target_label(t) do
    # The agent id too: it is what the download is sent to, and a host name is only what it says.
    where =
      if t.shared?,
        do: "shared by #{Enum.join(t.hosts, ", ")}; downloads on #{t.host} (#{t.agent_id})",
        else: "local to #{t.host} (#{t.agent_id})"

    "#{t.pool} (#{t.type}, #{where}, #{Format.bytes(t.free_bytes)} free)"
  end

  # A host of the cluster with the VMs on it: how many, and how many SVMM manages.
  defp member(host, vms) do
    own = Enum.filter(vms, &(&1.host_uuid == host.uuid))

    %{
      host: host,
      name: host.hostname |> blank_to(host.uuid),
      vms: length(own),
      managed: Enum.count(own, &(&1.origin == :managed)),
      vhostmd: Svmm.Vhostmd.status(host)
    }
  end

  # The versions of the agents of a host, without repeats; one line per version.
  defp agent_versions(host) do
    case host.connections |> Enum.map(& &1.agent_version) |> Enum.uniq() do
      [] -> [nil]
      versions -> versions
    end
  end

  defp vhostmd_text(:ready), do: "ready"
  defp vhostmd_text({:not_ready, _reason, text}), do: text
  defp vhostmd_text(:unknown), do: "unknown"

  defp move_confirm(m) do
    "Move #{m.name} to the Default cluster? It has #{m.managed} managed VM(s) (#{m.vms} in all). " <>
      "The VMs stay on the host and stay visible, but the cluster features stop applying to it: " <>
      "no checks and no automatic placement."
  end

  defp host_names(hosts),
    do: Map.new(hosts, fn {uuid, h} -> {uuid, h.hostname |> blank_to(uuid)} end)

  defp blank_to(value, default) when value in [nil, ""], do: default
  defp blank_to(value, _default), do: value

  defp dom_id(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")

  defp pool_space(%{capacity_bytes: cap, available_bytes: avail})
       when is_number(cap) and cap > 0 and is_number(avail),
       do: "#{Format.bytes(avail)} free of #{Format.bytes(cap)}"

  defp pool_space(_pool), do: ""

  defp count(findings, severity), do: Enum.count(findings, &(&1.severity == severity))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:clusters}>
      <.link navigate={~p"/clusters"} class="text-sm text-base-content/65 hover:underline">
        &larr; Clusters
      </.link>
      <.page_header
        title={@cluster.name}
        subtitle="Do the hosts of this cluster agree on their networks and storage? A VM can only start or move where what it uses exists."
      />

      <p
        :if={@cluster.id == Svmm.Topology.default_cluster_id()}
        id="default-cluster-note"
        class="mb-4 rounded-lg border border-base-300 bg-base-200/60 px-4 py-2 text-sm"
      >
        This is where hosts wait until they are sorted into a cluster. It has no cluster features:
        no checks, no automatic placement and no migration. Create a VM here by choosing its host.
      </p>

      <section
        :if={@cluster.id != Svmm.Topology.default_cluster_id()}
        id="cluster-vhostmd"
        class="mb-4 flex flex-wrap items-center justify-between gap-2 rounded-lg border border-base-300 bg-base-200/40 px-4 py-2 text-sm"
      >
        <p id="cluster-vhostmd-state">
          <span class="font-medium">vhostmd (SAP host metrics):</span>
          {if @require_vhostmd,
            do: "required on every host of this cluster.",
            else: "not required: hosts without it can join this cluster."}
        </p>
        <button
          :if={@admin?}
          type="button"
          id="cluster-vhostmd-toggle"
          phx-click="set_vhostmd"
          phx-value-require={to_string(!@require_vhostmd)}
          data-confirm={
            @require_vhostmd &&
              "Stop requiring vhostmd in this cluster?\n\n" <>
                "- Hosts that have vhostmd keep working as they do.\n" <>
                "- Hosts without vhostmd will be able to join the cluster.\n" <>
                "- This can conflict with workloads that need vhostmd (SAP VMs with the vhostmd channel can only run on a host that has it)."
          }
          class="rounded-md border border-base-300 px-3 py-1 hover:bg-base-200"
        >
          {if @require_vhostmd, do: "Stop requiring vhostmd", else: "Require vhostmd"}
        </button>
      </section>

      <section id="cluster-hosts" class="mt-2 mb-6" aria-labelledby="cluster-hosts-title">
        <div class="mb-2 flex flex-wrap items-baseline justify-between gap-2">
          <h2
            id="cluster-hosts-title"
            class="text-sm font-semibold uppercase tracking-wide text-base-content/65"
          >
            Hosts
          </h2>
          <.link
            id="cluster-vms-link"
            navigate={ListFilters.vms_path(%{"cluster" => @cluster.id})}
            class="text-sm text-primary hover:underline"
          >
            {@vm_total} VM(s) in this cluster &rarr;
          </.link>
        </div>
        <.empty_state
          :if={@members == []}
          id="cluster-hosts-empty"
          message="No host in this cluster."
        />
        <div :if={@members != []} class="overflow-x-auto rounded-xl border border-base-300">
          <table class="w-full text-sm" id="cluster-hosts-table">
            <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
              <tr>
                <th class="px-4 py-2">Host</th>
                <th class="px-4 py-2">State</th>
                <th class="px-4 py-2">Agent</th>
                <th class="px-4 py-2 text-right">VMs</th>
                <th class="px-4 py-2 text-right">CPUs</th>
                <th class="px-4 py-2 text-right">Memory</th>
                <th class="px-4 py-2">vhostmd</th>
                <th
                  :if={@admin? and @cluster.id != Svmm.Topology.default_cluster_id()}
                  class="px-4 py-2"
                >
                </th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-300">
              <tr :for={m <- @members} id={"cluster-host-#{m.host.uuid}"}>
                <td class="px-4 py-2 font-medium">
                  <.link navigate={~p"/hosts/#{m.host.uuid}"} class="hover:underline">{m.name}</.link>
                </td>
                <td class="px-4 py-2">
                  <.alive_badge alive={m.host.alive?} goodbye={m.host.goodbye} />
                </td>
                <td class="px-4 py-2 text-xs" id={"cluster-host-agent-#{m.host.uuid}"}>
                  <div :for={v <- agent_versions(m.host)}>{Format.agent_version_note(v)}</div>
                </td>
                <td class="px-4 py-2 text-right tabular-nums">
                  <.link
                    id={"cluster-host-vms-#{m.host.uuid}"}
                    navigate={ListFilters.vms_path(%{"host" => m.host.uuid})}
                    class="hover:underline"
                  >
                    {m.vms}
                  </.link>
                </td>
                <td class="px-4 py-2 text-right tabular-nums">{m.host.cpu_count}</td>
                <td class="px-4 py-2 text-right tabular-nums">{Format.bytes(m.host.memory_bytes)}</td>
                <td class="px-4 py-2 text-base-content/70">{vhostmd_text(m.vhostmd)}</td>
                <td
                  :if={@admin? and @cluster.id != Svmm.Topology.default_cluster_id()}
                  class="px-4 py-2 text-right"
                >
                  <button
                    type="button"
                    id={"move-#{m.host.uuid}"}
                    phx-click="move_to_default"
                    phx-value-uuid={m.host.uuid}
                    data-confirm={move_confirm(m)}
                    class="rounded-md border border-base-300 px-3 py-1 hover:bg-base-200"
                  >
                    Move to Default
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <div
        :if={@externals > 0}
        id="externals"
        class="mb-4 flex flex-wrap items-center gap-3 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
      >
        <span>
          {@externals} VM(s) of this cluster were not made by SVMM.
          <.link
            navigate={ListFilters.vms_path(%{"cluster" => @cluster.id, "origin" => "external"})}
            class="underline"
          >
            Show them
          </.link>
        </span>
        <button
          :if={@operate?}
          type="button"
          id="adopt-all"
          phx-click="adopt_all"
          data-confirm="Adopt every external VM of this cluster? SVMM will manage them."
          class="rounded-md border border-primary/40 px-3 py-1 text-primary hover:bg-primary/10"
        >
          Adopt all
        </button>
      </div>

      <p id="checks-summary" class="mb-4 text-sm">
        <span class="font-medium text-error">{count(@findings, :error)} errors</span>
        &middot; <span class="font-medium text-warning">{count(@findings, :warning)} warnings</span>
        &middot; <span class="text-base-content/65">{count(@findings, :info)} notes</span>
      </p>

      <.empty_state
        :if={@findings == []}
        id="checks-ok"
        message="No problems found: the hosts that reported agree on their networks and storage."
      />

      <ul
        :if={@findings != []}
        id="checks"
        class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm"
      >
        <li
          :for={{f, i} <- Enum.with_index(@findings)}
          id={"check-#{i}"}
          data-severity={f.severity}
          class="flex items-start gap-3 px-4 py-3"
        >
          <span class={[
            "mt-0.5 w-16 shrink-0 text-xs font-semibold uppercase",
            f.severity == :error && "text-error",
            f.severity == :warning && "text-warning",
            f.severity == :info && "text-base-content/65"
          ]}>
            {f.severity}
          </span>
          <div class="min-w-0">
            <p>{f.message}</p>
            <p :if={f.hosts != []} class="mt-1 text-xs text-base-content/65">
              <.link
                :for={uuid <- f.hosts}
                navigate={~p"/hosts/#{uuid}"}
                class="mr-3 hover:underline"
              >
                {@host_names[uuid] || uuid}
              </.link>
            </p>
          </div>
        </li>
      </ul>

      <section id="cluster-networks" class="mt-8" aria-labelledby="cluster-networks-title">
        <h2
          id="cluster-networks-title"
          class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
        >
          Networks
        </h2>
        <.empty_state
          :if={@resources.networks == []}
          id="cluster-networks-empty"
          message="No virtual networks reported."
        />
        <div
          :if={@resources.networks != []}
          class="overflow-x-auto rounded-xl border border-base-300"
        >
          <table class="w-full text-sm" id="cluster-networks-table">
            <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
              <tr>
                <th class="px-4 py-2">Network</th>
                <th :for={h <- @resources.hosts} class="px-4 py-2">
                  <.link navigate={~p"/hosts/#{h.uuid}"} class="hover:underline">{h.name}</.link>
                </th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-300">
              <tr :for={n <- @resources.networks} id={"cluster-network-#{dom_id(n.name)}"}>
                <td class="px-4 py-2 font-medium">{n.name}</td>
                <td
                  :for={h <- @resources.hosts}
                  id={"cluster-network-#{dom_id(n.name)}-#{h.uuid}"}
                  class="px-4 py-2"
                >
                  <%= cond do %>
                    <% !h.reported? -> %>
                      <span class="text-base-content/65">not reported</span>
                    <% net = n.hosts[h.uuid] -> %>
                      <span class={[!net.active && "text-warning"]}>
                        {if net.active, do: "active", else: "inactive"}
                      </span>
                      <span class="block text-xs text-base-content/65">
                        {Enum.join(
                          Enum.reject([net.forward_mode, net.address], &(&1 in [nil, ""])),
                          " "
                        )}
                      </span>
                    <% true -> %>
                      <span class="text-error">missing</span>
                  <% end %>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section id="cluster-pools" class="mt-8" aria-labelledby="cluster-pools-title">
        <h2
          id="cluster-pools-title"
          class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
        >
          Storage pools
        </h2>
        <.empty_state
          :if={@resources.pools == []}
          id="cluster-pools-empty"
          message="No storage pools reported."
        />
        <div :if={@resources.pools != []} class="overflow-x-auto rounded-xl border border-base-300">
          <table class="w-full text-sm" id="cluster-pools-table">
            <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
              <tr>
                <th class="px-4 py-2">Pool</th>
                <th :for={h <- @resources.hosts} class="px-4 py-2">
                  <.link navigate={~p"/hosts/#{h.uuid}"} class="hover:underline">{h.name}</.link>
                </th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-300">
              <tr :for={p <- @resources.pools} id={"cluster-pool-#{dom_id(p.name)}"}>
                <td class="px-4 py-2 font-medium">
                  {p.name}
                  <span :if={p.shared} class="ml-1 text-xs font-normal text-base-content/65">
                    shared
                  </span>
                </td>
                <td
                  :for={h <- @resources.hosts}
                  id={"cluster-pool-#{dom_id(p.name)}-#{h.uuid}"}
                  class="px-4 py-2"
                >
                  <%= cond do %>
                    <% !h.reported? -> %>
                      <span class="text-base-content/65">not reported</span>
                    <% pool = p.hosts[h.uuid] -> %>
                      <span class={[!pool.active && "text-warning"]}>
                        {if pool.active, do: pool.type, else: "#{pool.type}, inactive"}
                      </span>
                      <span class="block text-xs text-base-content/65">
                        {pool_space(pool)}
                      </span>
                    <% true -> %>
                      <span class="text-base-content/65">&ndash;</span>
                  <% end %>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <details
          :if={@admin? and @download_targets != []}
          id="cluster-image-download"
          class="mt-3 rounded-xl border border-base-300 p-3"
        >
          <summary class="cursor-pointer text-sm font-medium">Download an ISO or an image</summary>
          <p class="mt-2 text-xs text-base-content/65">
            A shared pool (NFS) is listed once: every host that mounts it sees the file, so one connected
            host fetches it. A local pool is listed under its host. The host fetches the file itself
            (https only, never from a private address), checks its SHA-256 and that it really is the
            format you say, and refuses a qcow2 that points to other files.
          </p>
          <form
            id="cluster-image-download-form"
            phx-submit="image_download"
            class="mt-3 grid gap-x-4 gap-y-2 sm:grid-cols-2"
          >
            <label class="text-sm sm:col-span-2">
              Store it in
              <select
                name="image[target]"
                id="cluster-image-download-target"
                class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1"
              >
                <option :for={t <- @download_targets} value={t.id}>{target_label(t)}</option>
              </select>
            </label>
            <label class="text-sm">
              Kind of file
              <select
                name="image[format]"
                id="cluster-image-download-format"
                class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1"
              >
                <option value="iso">ISO (CD/DVD image)</option>
                <option value="qcow2">qcow2 disk image</option>
                <option value="raw">raw disk image</option>
              </select>
            </label>
            <label class="text-sm">
              Name of the volume
              <input
                type="text"
                name="image[name]"
                id="cluster-image-download-name"
                required
                autocomplete="off"
                placeholder="debian-13.iso"
                class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1"
              />
            </label>
            <label class="text-sm sm:col-span-2">
              Address (https)
              <input
                type="url"
                name="image[url]"
                id="cluster-image-download-url"
                required
                placeholder="https://mirror.example.org/debian-13.iso"
                class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1"
              />
            </label>
            <label class="text-sm sm:col-span-2">
              SHA-256 (required)
              <input
                type="text"
                name="image[sha256]"
                id="cluster-image-download-sha256"
                required
                autocomplete="off"
                pattern="[0-9a-fA-F]{64}"
                class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono text-xs"
              />
            </label>
            <div class="sm:col-span-2">
              <button
                type="submit"
                id="cluster-image-download-submit"
                class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
              >
                Download
              </button>
            </div>
          </form>
        </details>
      </section>
    </Layouts.app>
    """
  end
end
