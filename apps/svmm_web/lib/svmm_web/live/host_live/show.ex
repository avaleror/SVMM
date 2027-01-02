defmodule SvmmWeb.HostLive.Show do
  @moduledoc """
  One host: hardware, connections, VMs, cluster assignment, and its virtual networks and storage
  pools.

  The networks of a system connection can be managed here: create, start, stop, delete and
  set autostart. Each goes through the scheduler (`SvmmScheduler.submit/2`) to the connection
  it was asked of, and the page reports the agent's answer from `Svmm.Agents.Commands.topic/0`.
  A session connection has no virtual networks to manage, so it gets no controls.
  """
  use SvmmWeb, :live_view

  alias Svmm.Agents.Commands
  alias Svmm.{Inventory, VmDevices}
  alias SvmmWeb.Format

  import SvmmWeb.FencingComponents, only: [fencing_panel: 1]
  import SvmmWeb.CommandComponents, only: [running_commands: 1]

  @network_ops %{
    "start" => :start,
    "stop" => :stop,
    "delete" => :delete,
    "autostart_on" => :autostart_on,
    "autostart_off" => :autostart_off
  }
  @network_modes %{"nat" => :nat, "isolated" => :isolated, "bridge" => :bridge}
  @network_defaults %{
    "name" => "",
    "mode" => "nat",
    "address" => "",
    "bridge" => "",
    "dhcp" => "true",
    "autostart" => "true",
    "start" => "true"
  }
  @network_actions [:create_network, :network_action]
  @pool_actions [:create_pool, :pool_action]
  @pool_ops %{
    "start" => :start,
    "stop" => :stop,
    "delete" => :delete,
    "autostart_on" => :autostart_on,
    "autostart_off" => :autostart_off,
    "refresh" => :refresh
  }
  @pool_types %{"dir" => :dir, "netfs" => :netfs}
  @pool_defaults %{
    "name" => "",
    "type" => "dir",
    "target_path" => "",
    "source_host" => "",
    "source_dir" => "",
    "autostart" => "true",
    "start" => "true"
  }
  @volume_actions [:list_volumes, :delete_volume, :change_volume]
  @vm_actions %{
    "start" => {:start_vm, %{}, "Start"},
    "stop" => {:stop_vm, %{force: false}, "Shut down"}
  }

  @impl true
  def mount(%{"uuid" => uuid}, _session, socket) do
    case SvmmWeb.Scope.one(Inventory.get_host(uuid), socket.assigns.principal) do
      nil ->
        {:ok, socket |> put_flash(:error, "Host not found") |> push_navigate(to: ~p"/hosts")}

      _host ->
        if connected?(socket), do: Phoenix.PubSub.subscribe(Svmm.PubSub, Commands.topic())

        {:ok,
         socket
         |> assign(:uuid, uuid)
         |> assign(:page_title, "Host")
         |> assign(:network_form, to_form(@network_defaults, as: :network))
         |> assign(:operate?, Svmm.Auth.Policy.allowed?(socket.assigns.principal, :operate))
         |> assign(:admin?, Svmm.Auth.Policy.allowed?(socket.assigns.principal, :admin))
         |> assign(:pool_form, to_form(@pool_defaults, as: :pool))
         |> assign(fencing_busy: false, fencing_result: nil)
         |> load()}
    end
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  def handle_info({:command_updated, record}, socket) do
    if own_connection?(socket, record.agent_id) do
      {:noreply, socket |> assign_running() |> command_update(record)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  # What the agent answered to a network command asked from this page.
  defp command_update(socket, %{action: action, status: status} = record)
       when action in @network_actions and status != :pending,
       do: network_flash(socket, record)

  # What the agent answered to a pool command asked from this page.
  defp command_update(socket, %{action: action, status: status} = record)
       when action in @pool_actions and status != :pending do
    if status == :ok,
      do: put_flash(socket, :info, "Storage pool updated."),
      else: put_flash(socket, :error, "Storage pool: " <> failure_text(record))
  end

  # What the agent answered to a volume command: silence for a listing that worked (the volumes
  # arrive as a report), a message otherwise.
  defp command_update(socket, %{action: action, status: status} = record)
       when action in @volume_actions and status != :pending do
    cond do
      status != :ok -> put_flash(socket, :error, "Volumes: " <> failure_text(record))
      action == :delete_volume -> put_flash(socket, :info, "Volume deleted.")
      action == :change_volume -> put_flash(socket, :info, "Volume updated.")
      true -> socket
    end
  end

  defp command_update(socket, _other), do: socket

  # The operations of this host's connections that have not finished, with their progress.
  defp assign_running(socket) do
    running =
      for conn <- socket.assigns.host.connections,
          cmd <- Commands.list(conn.agent_id),
          cmd.status == :pending,
          do: cmd

    assign(socket, :running, running)
  end

  @impl true
  def handle_async(:fencing, {:ok, {what, result}}, socket) do
    {:noreply, assign(socket, fencing_busy: false, fencing_result: fencing_text(what, result))}
  end

  def handle_async(:fencing, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket, fencing_busy: false, fencing_result: {:error, "The request failed."})}
  end

  defp fencing_text(:status, {:ok, state}), do: {:ok, "The host is powered #{state}."}

  defp fencing_text({:power, action}, :ok),
    do: {:ok, "The controller accepted: power #{action}."}

  defp fencing_text({:power, :off}, {:ok, :confirmed}),
    do: {:ok, "The host is off: the controller confirmed it."}

  defp fencing_text({:power, :off}, {:ok, {:unconfirmed, _} = result}),
    do: {:error, "Not confirmed: " <> Svmm.Fencing.describe(result) <> "."}

  defp fencing_text(_what, {:error, reason}), do: {:error, Svmm.Fencing.describe(reason)}

  defp fencing_wait(:off),
    do: {:ok, "Powering off, then checking that the host is off (up to 30 seconds)."}

  defp fencing_wait(_action), do: nil

  defp fencing_form(settings) do
    to_form(
      %{
        "kind" => settings && settings.kind,
        "address" => (settings && settings.address) || "",
        "system" => (settings && settings.system) || "",
        "username" => (settings && settings.username) || "",
        "verify_tls" => if(settings, do: settings.verify_tls, else: true)
      },
      as: :fencing
    )
  end

  defp network_flash(socket, %{status: :ok}), do: put_flash(socket, :info, "Network updated.")

  defp network_flash(socket, record),
    do: put_flash(socket, :error, "Network: " <> failure_text(record))

  defp failure_text(%{status: :timeout}), do: "the agent did not answer in time."

  defp failure_text(%{result: result}) do
    code = result |> Map.get(:error_code) |> to_string() |> String.replace("_", " ")

    case Map.get(result, :message) do
      msg when msg in [nil, ""] -> code
      msg -> if code == "", do: msg, else: "#{code}: #{msg}"
    end
  end

  defp failure_text(_record), do: "the command failed."

  # "Cluster updated", and what happened to the host's VMs.
  defp moved_text(%{adopted: 0, held: []}), do: "Cluster updated"

  defp moved_text(%{adopted: n, held: held}) do
    adopted = if n > 0, do: " #{n} VM(s) adopted.", else: ""

    left =
      Enum.map_join(held, "", fn h ->
        " #{h.name} was left external: #{Enum.map_join(h.reasons, ", ", &Svmm.Adoption.reason_text/1)}."
      end)

    "Cluster updated." <> adopted <> left
  end

  # Why the cluster will not take this host: what differs, one finding per sentence.
  defp incompatible_text(findings) do
    "This host is not like the hosts of that cluster, so a VM could not run on all of them. " <>
      Enum.map_join(findings, " ", & &1.message)
  end

  @impl true
  def handle_event("assign", %{"cluster_id" => cluster_id}, socket) do
    cluster_id = if cluster_id == "", do: nil, else: cluster_id

    opts = [by: socket.assigns.current_user.username]

    case Inventory.import_host(socket.assigns.uuid, cluster_id, opts) do
      {:ok, report} ->
        {:noreply, socket |> put_flash(:info, moved_text(report)) |> load()}

      {:error, {:incompatible, findings}} ->
        {:noreply, put_flash(socket, :error, incompatible_text(findings))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not assign the host")}
    end
  end

  def handle_event("fencing_save", %{"fencing" => params}, socket) do
    case Svmm.Fencing.put(socket.assigns.uuid, params) do
      {:ok, settings} ->
        {:noreply,
         socket
         |> assign(fencing: settings, fencing_form: fencing_form(settings))
         |> assign(fencing_result: {:ok, "Fencing settings saved."})}

      {:error, errors} ->
        form =
          to_form(params, as: :fencing, errors: Enum.map(errors, fn {k, m} -> {k, {m, []}} end))

        {:noreply, assign(socket, fencing_form: form, fencing_result: nil)}
    end
  end

  def handle_event("fencing_remove", _params, socket) do
    :ok = Svmm.Fencing.delete(socket.assigns.uuid)

    {:noreply,
     assign(socket,
       fencing: nil,
       fencing_form: fencing_form(nil),
       fencing_result: {:ok, "Fencing settings removed."}
     )}
  end

  def handle_event("fencing_status", _params, socket) do
    uuid = socket.assigns.uuid

    {:noreply,
     socket
     |> assign(fencing_busy: true, fencing_result: nil)
     |> start_async(:fencing, fn -> {:status, Svmm.Fencing.status(uuid)} end)}
  end

  def handle_event("fencing_power", %{"action" => name}, socket) do
    uuid = socket.assigns.uuid

    case Enum.find(Svmm.Fencing.actions(), &(Atom.to_string(&1) == name)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Unknown power action.")}

      action ->
        {:noreply,
         socket
         |> assign(fencing_busy: true, fencing_result: fencing_wait(action))
         |> start_async(:fencing, fn -> {{:power, action}, Svmm.Fencing.power(uuid, action)} end)}
    end
  end

  def handle_event("network", %{"agent" => agent, "name" => name, "op" => op}, socket) do
    with true <- manageable?(socket, agent),
         {:ok, op} <- Map.fetch(@network_ops, op) do
      submit_network(socket, :network_action, %{agent_id: agent, name: name, op: op})
    else
      _ -> {:noreply, put_flash(socket, :error, "That network action is not available.")}
    end
  end

  def handle_event("pool", %{"agent" => agent, "name" => name, "op" => op} = params, socket) do
    with true <- manageable?(socket, agent),
         true <- pool_known?(socket, agent, name),
         {:ok, op} <- Map.fetch(@pool_ops, op) do
      submit_network(socket, :pool_action, %{
        agent_id: agent,
        name: name,
        op: op,
        delete_volumes: op == :delete and params["volumes"] == "true"
      })
    else
      _ -> {:noreply, put_flash(socket, :error, "That storage pool action is not available.")}
    end
  end

  def handle_event("create_pool", %{"pool" => params}, socket) do
    agent = params["agent"]

    with true <- manageable?(socket, agent),
         {:ok, type} <- Map.fetch(@pool_types, params["type"]) do
      submit_network(
        assign(socket, :pool_form, to_form(Map.delete(params, "agent"), as: :pool)),
        :create_pool,
        %{
          agent_id: agent,
          name: String.trim(params["name"] || ""),
          type: type,
          target_path: String.trim(params["target_path"] || ""),
          source_host: String.trim(params["source_host"] || ""),
          source_dir: String.trim(params["source_dir"] || ""),
          nfs_version: nfs_version(params["nfs_version"]),
          owner: String.trim(params["owner"] || ""),
          group: String.trim(params["group"] || ""),
          mode: String.trim(params["mode"] || ""),
          autostart: params["autostart"] == "true",
          start: params["start"] == "true"
        }
      )
    else
      _ -> {:noreply, put_flash(socket, :error, "That storage pool action is not available.")}
    end
  end

  def handle_event("volumes", %{"agent" => agent, "pool" => pool}, socket) do
    if pool_known?(socket, agent, pool) do
      submit_volume(socket, :list_volumes, %{agent_id: agent, pool: pool})
    else
      {:noreply, put_flash(socket, :error, "That storage pool is not available.")}
    end
  end

  def handle_event("delete_volume", %{"agent" => agent, "pool" => pool, "name" => name}, socket) do
    if pool_known?(socket, agent, pool) do
      submit_volume(socket, :delete_volume, %{agent_id: agent, pool: pool, name: name})
    else
      {:noreply, put_flash(socket, :error, "That storage pool is not available.")}
    end
  end

  def handle_event("volume_create", %{"volume" => v}, socket),
    do:
      change_volume(socket, v, %{
        op: :create,
        format: v["format"],
        capacity_bytes: gib(v["size_gb"])
      })

  # Admin only (see `SvmmWeb.Permissions`): the agent fetches from the network.
  def handle_event("image_download", %{"image" => i}, socket) do
    %{"agent" => agent, "pool" => pool} = i

    with true <- socket.assigns.admin?,
         true <- pool_known?(socket, agent, pool),
         true <- file_pool?(socket, agent, pool) do
      submit_volume(socket, :change_volume, %{
        agent_id: agent,
        op: :download,
        pool: pool,
        name: String.trim(i["name"] || ""),
        format: i["format"] || "",
        url: String.trim(i["url"] || ""),
        sha256: String.trim(i["sha256"] || ""),
        max_bytes: 0
      })
    else
      _ -> {:noreply, put_flash(socket, :error, "That storage pool cannot take a download.")}
    end
  end

  def handle_event("volume_resize", %{"volume" => v}, socket),
    do: change_volume(socket, v, %{op: :resize, capacity_bytes: gib(v["size_gb"])})

  def handle_event("volume_clone", %{"volume" => v}, socket),
    do:
      change_volume(socket, v, %{
        op: :clone,
        new_name: String.trim(v["new_name"] || ""),
        format: v["format"] || ""
      })

  def handle_event("create_network", %{"network" => params}, socket) do
    agent = params["agent"]

    with true <- manageable?(socket, agent),
         {:ok, mode} <- Map.fetch(@network_modes, params["mode"]) do
      submit_network(
        assign(socket, :network_form, to_form(Map.delete(params, "agent"), as: :network)),
        :create_network,
        %{
          agent_id: agent,
          name: String.trim(params["name"] || ""),
          mode: mode,
          bridge: String.trim(params["bridge"] || ""),
          address: String.trim(params["address"] || ""),
          dhcp: params["dhcp"] == "true",
          autostart: params["autostart"] == "true",
          start: params["start"] == "true"
        }
      )
    else
      _ -> {:noreply, put_flash(socket, :error, "That network action is not available.")}
    end
  end

  def handle_event("vm_action", %{"agent" => agent, "uuid" => uuid, "action" => name}, socket) do
    vm = Enum.find(socket.assigns.vms, &(&1.agent_id == agent and &1.uuid == uuid))

    with %{} <- vm,
         {action, params, label} <- Map.get(@vm_actions, name),
         true <- vm.alive? and name in vm_actions_for(vm) do
      case SvmmScheduler.submit(action, Map.merge(params, %{vm_uuid: uuid, agent_id: agent})) do
        {:ok, _id} ->
          {:noreply, put_flash(socket, :info, "#{label} sent to the agent.")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "#{label} was not sent (#{inspect(reason)}).")}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, "That action is not available right now.")}
    end
  end

  defp nfs_version("3"), do: 3
  defp nfs_version("4"), do: 4
  defp nfs_version(_), do: 0

  defp change_volume(socket, v, params) do
    %{"agent" => agent, "pool" => pool} = v

    with true <- pool_known?(socket, agent, pool),
         :ok <- Svmm.Capabilities.check_format(socket.assigns.host.capabilities, v["format"]) do
      submit_volume(
        socket,
        :change_volume,
        Map.merge(%{agent_id: agent, pool: pool, name: String.trim(v["name"] || "")}, params)
      )
    else
      {:error, message} -> {:noreply, put_flash(socket, :error, "Volume: #{message}.")}
      _ -> {:noreply, put_flash(socket, :error, "That storage pool is not available.")}
    end
  end

  defp gib(value) do
    case Integer.parse(to_string(value)) do
      {n, _} when n > 0 -> n * 1_073_741_824
      _ -> 0
    end
  end

  defp submit_volume(socket, action, params) do
    case SvmmScheduler.submit(action, params) do
      {:ok, _} ->
        {:noreply, socket}

      {:error, :invalid_params} ->
        {:noreply, put_flash(socket, :error, "The request is not valid.")}

      {:error, reason} when reason in [:not_connected, :no_transport] ->
        {:noreply, put_flash(socket, :error, "The agent of this connection is not connected.")}

      {:error, {:conflict, message}} ->
        {:noreply, put_flash(socket, :error, message)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "The request was not sent (#{inspect(reason)}).")}
    end
  end

  defp file_pool?(socket, agent_id, pool) do
    case Enum.find(socket.assigns.host.connections, &(&1.agent_id == agent_id)) do
      %{resources: %{pools: pools}} ->
        Enum.any?(SvmmWeb.ResourceComponents.file_pools(pools), &(&1.name == pool))

      _ ->
        false
    end
  end

  # A pool this page showed, on a connection that is up with libvirt working.
  defp pool_known?(socket, agent_id, pool) do
    case Enum.find(socket.assigns.host.connections, &(&1.agent_id == agent_id)) do
      %{alive?: true, libvirt_status: :ok, resources: %{pools: pools}} ->
        Enum.any?(pools, &(&1.name == pool))

      _ ->
        false
    end
  end

  # Pool name => the last report of its volumes, for the pools that have one.
  defp volume_reports(conn) do
    for pool <- conn.resources.pools,
        report = Svmm.Agents.PoolVolumes.get(conn.agent_id, pool.name),
        into: %{},
        do: {pool.name, report}
  end

  # Volume path => the VMs of this connection that have it as a disk.
  defp volume_users(vms, conn) do
    vms
    |> Enum.filter(&(&1.agent_id == conn.agent_id))
    |> Enum.flat_map(fn vm ->
      for d <- devices_of(vm).disks, d.source != "", do: {d.source, vm}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # The disks and interfaces of a VM's definition (none when it cannot be read).
  defp devices_of(vm) do
    case VmDevices.parse(vm.xml) do
      {:ok, devices} -> devices
      _ -> %{disks: [], interfaces: []}
    end
  end

  defp submit_network(socket, action, params) do
    case SvmmScheduler.submit(action, params) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "Sent to the agent.")}

      {:error, :invalid_params} ->
        {:noreply, put_flash(socket, :error, "The request is not valid: check the name.")}

      {:error, reason} when reason in [:not_connected, :no_transport] ->
        {:noreply, put_flash(socket, :error, "The agent of this connection is not connected.")}

      {:error, {:conflict, message}} ->
        {:noreply, put_flash(socket, :error, message)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "The request was not sent (#{inspect(reason)}).")}
    end
  end

  # Networks are managed through a system connection that is up and has libvirt working.
  defp manageable?(socket, agent_id) do
    case Enum.find(socket.assigns.host.connections, &(&1.agent_id == agent_id)) do
      nil -> false
      conn -> manage?(conn)
    end
  end

  defp manage?(conn),
    do: conn.connection_type == :system and conn.alive? and conn.libvirt_status == :ok

  defp own_connection?(socket, agent_id),
    do: Enum.any?(socket.assigns.host.connections, &(&1.agent_id == agent_id))

  # Network name => how many VMs of this connection use it, and how many of those run. A VM
  # uses a network through an interface on it, or on its bridge.
  defp network_users(vms, conn) do
    nets = conn.resources.networks

    vms
    |> Enum.filter(&(&1.agent_id == conn.agent_id))
    |> Enum.flat_map(fn vm ->
      interfaces = devices_of(vm).interfaces
      for net <- nets, Enum.any?(interfaces, &uses?(&1, net)), do: {net.name, vm}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {name, users} ->
      {name, %{total: length(users), running: Enum.count(users, &running?/1), vms: users}}
    end)
  end

  # Pool name => the VMs of this connection with a disk under the pool's path.
  defp pool_users(vms, conn) do
    pools = Enum.filter(conn.resources.pools, &(&1.path not in [nil, ""]))

    vms
    |> Enum.filter(&(&1.agent_id == conn.agent_id))
    |> Enum.flat_map(fn vm ->
      disks = devices_of(vm).disks
      for pool <- pools, Enum.any?(disks, &in_pool?(&1.source, pool)), do: {pool.name, vm}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp in_pool?(source, pool),
    do: String.starts_with?(source, String.trim_trailing(pool.path, "/") <> "/")

  # The actions the list offers for a VM: start when it is off, shut down when it runs.
  defp vm_actions_for(vm) do
    case vm.effective_state do
      state when state in [:running, :blocked] -> ["stop"]
      state when state in [:shutoff, :crashed] -> ["start"]
      _ -> []
    end
  end

  defp console_window?(vm), do: SvmmWeb.VmLive.Show.console_available?(vm, :vnc)

  defp reporting_count(host, key),
    do: host |> reporting() |> Enum.map(&length(Map.fetch!(&1.resources, key))) |> Enum.sum()

  defp uses?(%{type: "network", source: source}, net), do: source == net.name

  defp uses?(%{type: "bridge", source: source}, net),
    do: source != "" and source == net.bridge

  defp uses?(_interface, _net), do: false

  defp running?(vm), do: vm.alive? and vm.effective_state in [:running, :blocked]

  defp load(socket) do
    now = DateTime.utc_now()

    case Inventory.get_host(socket.assigns.uuid, now) do
      nil ->
        socket

      host ->
        vms = Enum.filter(Inventory.list_vms(now), &(&1.host_uuid == host.uuid))

        socket
        |> assign(:now, now)
        |> assign(:host, host)
        |> assign(:vms, vms)
        |> assign(:storage_alerts, Svmm.ClusterCheck.for_host(host.uuid, now))
        |> assign_fencing(host.uuid)
        |> assign_running()
        |> assign(
          :clusters,
          Inventory.list_clusters() |> SvmmWeb.Scope.clusters(socket.assigns.principal)
        )
        |> assign(:page_title, Format.host_name(host))
    end
  end

  # Only an admin sees the fencing settings (they hold a credential): nothing is read otherwise.
  defp assign_fencing(socket, uuid) do
    if socket.assigns.admin? do
      settings = Svmm.Fencing.get(uuid)

      assign(socket,
        fencing: settings,
        fencing_form: socket.assigns[:fencing_form] || fencing_form(settings)
      )
    else
      assign(socket, fencing: nil, fencing_form: nil)
    end
  end

  # The features that depend on what the host can do, with their label.
  @gates [
    uefi: "UEFI firmware",
    tpm: "Virtual TPM",
    spice: "SPICE graphics",
    vnc: "VNC graphics",
    snapshots: "Snapshots",
    external_snapshots: "External snapshots",
    shared_directories: "Shared directories",
    pxe: "Network boot (PXE)",
    add_disk: "Adding disks"
  ]

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :gates, @gates)

    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:hosts}>
      <.link navigate={~p"/hosts"} class="text-sm text-base-content/65 hover:underline">
        &larr; Hosts
      </.link>

      <div class={["mt-2", !@host.alive? && "opacity-80"]}>
        <.page_header title={Format.host_name(@host)} subtitle={@host.uuid}>
          <:actions>
            <.link
              :if={@host.alive? and @operate?}
              navigate={~p"/vms/new?host=#{@host.uuid}"}
              id="create-vm-link"
              class="rounded-md border border-primary px-3 py-1.5 text-sm text-primary hover:bg-primary/10"
            >
              Create VM
            </.link>
            <.alive_badge alive={@host.alive?} goodbye={@host.goodbye} />
          </:actions>
        </.page_header>
      </div>

      <p
        :if={@host.limited_visibility?}
        id="session-only"
        class="mb-4 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
      >
        This host is only reachable through a session (unprivileged) libvirt connection. It sees just
        one user's VMs and offers no graphical console, network boot or system networks. Install the
        agent with a system connection (qemu:///system) for the full picture.
      </p>

      <ul :if={@storage_alerts != []} id="storage-alerts" class="mb-4 space-y-2 text-sm">
        <li
          :for={{f, i} <- Enum.with_index(@storage_alerts)}
          id={"storage-alert-#{i}"}
          data-severity={f.severity}
          class={[
            "rounded-lg border px-4 py-2",
            f.severity == :error && "border-error/40 bg-error/10",
            f.severity != :error && "border-warning/40 bg-warning/10"
          ]}
        >
          {f.message}
        </li>
      </ul>

      <.running_commands commands={@running} />

      <section class="mb-8" aria-labelledby="host-vms-title">
        <h2
          id="host-vms-title"
          class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
        >
          Virtual machines ({length(@vms)})
        </h2>
        <.empty_state :if={@vms == []} id="host-vms-empty" message="No VMs on this host." />
        <div :if={@vms != []} class="overflow-x-auto rounded-xl border border-base-300">
          <table class="w-full text-sm" id="host-vms">
            <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
              <tr>
                <th class="px-4 py-2">Name</th>
                <th class="px-4 py-2">State</th>
                <th class="px-4 py-2">Connection</th>
                <th class="px-4 py-2 text-right">CPU</th>
                <th class="px-4 py-2 text-right">Memory</th>
                <th class="px-4 py-2 text-right">Actions</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-300">
              <tr :for={vm <- @vms} id={"vm-#{vm.agent_id}-#{vm.uuid}"}>
                <td class="px-4 py-2">
                  <.link
                    navigate={~p"/vms/#{vm.agent_id}/#{vm.uuid}"}
                    class="font-medium hover:underline"
                  >
                    {vm.name}
                  </.link>
                </td>
                <td class="px-4 py-2"><.state_badge state={vm.effective_state} /></td>
                <td class="px-4 py-2">
                  <.connection_badge type={vm.connection_type} user={vm.connection_user} />
                  <div :if={vm.closed_session?} class="text-xs text-warning">
                    in the session of {vm.connection_user}, not managed
                  </div>
                </td>
                <td class="px-4 py-2 text-right tabular-nums">
                  {vm.vcpus} vCPU<span :if={vm.usage && is_float(vm.usage.cpu_percent)}>
                    &middot; {Format.percent(vm.usage.cpu_percent)}
                  </span>
                </td>
                <td class="px-4 py-2 text-right tabular-nums">{Format.bytes(vm.memory_bytes)}</td>
                <td class="px-4 py-2 text-right">
                  <div class="flex justify-end gap-1">
                    <button
                      :for={name <- vm_actions_for(vm)}
                      :if={@operate? and vm.alive?}
                      type="button"
                      id={"vm-#{vm.agent_id}-#{vm.uuid}-#{name}"}
                      phx-click="vm_action"
                      phx-value-agent={vm.agent_id}
                      phx-value-uuid={vm.uuid}
                      phx-value-action={name}
                      class="rounded-md border border-base-300 px-2 py-0.5 text-xs transition-colors hover:bg-base-200"
                    >
                      {if name == "start", do: "Start", else: "Shut down"}
                    </button>
                    <.link
                      :if={console_window?(vm)}
                      id={"vm-#{vm.agent_id}-#{vm.uuid}-console"}
                      href={~p"/vms/#{vm.agent_id}/#{vm.uuid}/console"}
                      target="_blank"
                      rel="noopener"
                      class="rounded-md border border-primary/40 px-2 py-0.5 text-xs text-primary hover:bg-primary/10"
                    >
                      Console
                    </.link>
                    <.link
                      navigate={~p"/vms/#{vm.agent_id}/#{vm.uuid}"}
                      id={"vm-#{vm.agent_id}-#{vm.uuid}-open"}
                      class="rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
                    >
                      Open
                    </.link>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section :if={@host.usage} id="host-usage" aria-label="Use of the host">
        <h2 class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65">
          Use of the host
        </h2>
        <div class="grid gap-4 sm:grid-cols-2">
          <.usage_bar
            id="host-usage-memory"
            label="Memory"
            percent={100 * @host.usage.memory_used_bytes / max(@host.usage.memory_total_bytes, 1)}
            detail={"#{Format.bytes(@host.usage.memory_used_bytes)} of #{Format.bytes(@host.usage.memory_total_bytes)}"}
          />
          <.usage_bar
            id="host-usage-cpu"
            label="CPU"
            percent={@host.usage.cpu_percent}
            detail={
              @host.usage.cpu_percent &&
                "#{Format.percent(@host.usage.cpu_percent)} of #{@host.cpu_count} CPUs"
            }
          />
        </div>
        <p class="mt-2 text-xs text-base-content/65">
          All of it: the VMs, those of other users too, and every other program.
        </p>
      </section>

      <section class="grid gap-6 lg:grid-cols-2">
        <div>
          <h2 class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65">
            Hardware
          </h2>
          <dl class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm" id="hardware">
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Operating system</dt>
              <dd>{os_label(@host.os)}</dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">CPU</dt>
              <dd id="hw-cpu">
                <span :if={Map.get(@host, :cpu_vendor, "") != ""} id="hw-cpu-vendor">
                  {@host.cpu_vendor} &middot;
                </span>
                {@host.cpu_model} &middot; {@host.cpu_count} CPUs<span
                  :if={Map.get(@host, :cpu_generation, "") != ""}
                  id="hw-cpu-generation"
                >
                  &middot; {@host.cpu_generation}
                </span>
              </dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Memory</dt>
              <dd>{Format.bytes(@host.memory_bytes)}</dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Last seen</dt>
              <dd>{Format.ago(@host.last_seen, @now)}</dd>
            </div>
            <div class="flex items-center justify-between px-4 py-2">
              <dt class="text-base-content/65">Cluster</dt>
              <dd>
                <span :if={@principal.role != "admin"} id="host-cluster">{@host.cluster_name ||
                  "Unassigned"}</span>
                <form :if={@principal.role == "admin"} id="assign-form" phx-change="assign">
                  <select
                    name="cluster_id"
                    id="assign-cluster"
                    class="rounded-md border border-base-300 bg-base-100 px-2 py-1 text-sm"
                  >
                    <option value="" selected={@host.cluster_id == nil}>Unassigned</option>
                    <option :for={c <- @clusters} value={c.id} selected={@host.cluster_id == c.id}>
                      {c.name}
                    </option>
                  </select>
                </form>
              </dd>
            </div>
          </dl>
        </div>

        <div>
          <h2 class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65">
            Connections
          </h2>
          <div class="overflow-x-auto rounded-xl border border-base-300">
            <table class="w-full text-sm" id="connections">
              <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
                <tr>
                  <th class="px-4 py-2">Agent</th>
                  <th class="px-4 py-2">Type</th>
                  <th class="px-4 py-2">State</th>
                  <th class="px-4 py-2">Last seen</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-base-300">
                <tr :for={conn <- @host.connections} id={"conn-#{conn.agent_id}"}>
                  <td class="px-4 py-2 font-mono text-xs">
                    {conn.agent_id}
                    <div class="text-base-content/65" title="Agent version">
                      agent {Format.agent_version_note(conn.agent_version)}
                    </div>
                  </td>
                  <td class="px-4 py-2">
                    <.connection_badge type={conn.connection_type} user={conn.user} />
                    <div
                      :if={note = Svmm.AgentCompat.message(Svmm.AgentCompat.status(conn))}
                      id={"conn-#{conn.agent_id}-compat"}
                      class="text-xs text-warning"
                    >
                      {note}
                    </div>
                    <div :if={conn.connection_type == :session} class="text-xs text-warning">
                      limited visibility
                    </div>
                    <div :if={conn.closed_session?} class="text-xs text-warning">
                      not connected: this host has a system agent. Its VMs were not touched.
                    </div>
                    <div :if={conn.libvirt_status == :unavailable} class="text-xs text-warning">
                      libvirt unavailable<span :if={conn.libvirt_error != ""}>: {conn.libvirt_error}</span>
                    </div>
                  </td>
                  <td class="px-4 py-2">
                    <.alive_badge alive={conn.alive?} goodbye={conn.goodbye} />
                  </td>
                  <td class="px-4 py-2 text-base-content/70">{Format.ago(conn.last_seen, @now)}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </section>

      <.fencing_panel
        :if={@admin?}
        settings={@fencing}
        form={@fencing_form}
        busy={@fencing_busy}
        result={@fencing_result}
      />

      <details
        phx-mounted={JS.ignore_attributes(["open"])}
        id="technical-details"
        class="mt-8 rounded-xl border border-base-300 p-4"
      >
        <summary class="cursor-pointer text-sm font-semibold">
          Capabilities and what VMs can use here
        </summary>
        <section class="mt-4" aria-labelledby="capabilities-title">
          <h2
            id="capabilities-title"
            class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
          >
            Capabilities
          </h2>
          <.empty_state
            :if={@host.capabilities == %{}}
            id="capabilities-empty"
            message="This host has not reported its capabilities (older agent)."
          />
          <dl
            :if={@host.capabilities != %{}}
            id="capabilities"
            class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm"
          >
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Hypervisor</dt>
              <dd id="cap-hypervisor">
                {present(@host.capabilities[:hypervisor_type])} {@host.capabilities[
                  :hypervisor_version
                ]}
              </dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">libvirt</dt>
              <dd id="cap-libvirt">{present(@host.capabilities[:libvirt_version])}</dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Hardware virtualization</dt>
              <dd id="cap-hardware-virt">
                <span :if={@host.capabilities[:hardware_virtualization]} class="text-success">
                  available (KVM)
                </span>
                <span :if={!@host.capabilities[:hardware_virtualization]} class="text-warning">
                  not available, guests are emulated and slow
                </span>
              </dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Max vCPUs per VM</dt>
              <dd id="cap-max-vcpus">{present(positive(@host.capabilities[:max_vcpus]))}</dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Guest architectures</dt>
              <dd id="cap-archs">{names(@host.capabilities[:guest_architectures])}</dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">TuneD profile</dt>
              <dd id="cap-tuned">{present(@host.capabilities[:tuned_profile])}</dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">vhostmd (SAP host metrics)</dt>
              <dd id="cap-vhostmd">{vhostmd_text(@host)}</dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Tools found</dt>
              <dd id="cap-tools">{names(@host.capabilities[:available_tools])}</dd>
            </div>
            <div class="flex justify-between px-4 py-2">
              <dt class="text-base-content/65">Disk image formats</dt>
              <dd id="cap-image-formats">{names(@host.capabilities[:image_formats])}</dd>
            </div>
          </dl>
        </section>

        <section class="mt-8" aria-labelledby="guest-title">
          <h2
            id="guest-title"
            class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
          >
            What VMs can use here
          </h2>
          <.empty_state
            :if={@host.capabilities[:domain] == nil}
            id="guest-empty"
            message={guest_empty_message(@host.capabilities[:domain_error])}
          />
          <div :if={@host.capabilities[:domain]} class="space-y-3">
            <dl
              id="guest-caps"
              class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm"
            >
              <div class="flex justify-between px-4 py-2">
                <dt class="text-base-content/65">Architecture / machine</dt>
                <dd id="guest-arch">
                  {@host.capabilities.domain.arch} / {present(@host.capabilities.domain.machine)}
                </dd>
              </div>
              <div class="flex justify-between px-4 py-2">
                <dt class="text-base-content/65">Max vCPUs of this machine type</dt>
                <dd id="guest-max-vcpus">
                  {present(positive(@host.capabilities.domain.max_vcpus))}
                </dd>
              </div>
              <div class="flex justify-between px-4 py-2">
                <dt class="text-base-content/65">Disk buses</dt>
                <dd id="guest-buses">{names(@host.capabilities.domain.disk_bus_types)}</dd>
              </div>
              <div class="flex justify-between px-4 py-2">
                <dt class="text-base-content/65">Disk kinds</dt>
                <dd id="guest-disk-devices">
                  {names(@host.capabilities.domain[:disk_devices])}
                </dd>
              </div>
              <div class="flex justify-between px-4 py-2">
                <dt class="text-base-content/65">Disk controller models</dt>
                <dd id="guest-disk-models">{names(@host.capabilities.domain[:disk_models])}</dd>
              </div>
              <div class="flex justify-between px-4 py-2">
                <dt class="text-base-content/65">Shared directories</dt>
                <dd id="guest-shared-dirs">{shared_dirs(@host.capabilities)}</dd>
              </div>
              <div class="flex justify-between px-4 py-2">
                <dt class="text-base-content/65">Host CPU model</dt>
                <dd id="guest-cpu-model">{present(@host.capabilities.domain.cpu_host_model)}</dd>
              </div>
              <div class="flex justify-between px-4 py-2">
                <dt class="text-base-content/65">CPU models</dt>
                <dd id="guest-cpu-models">{length(@host.capabilities.domain.cpu_models)}</dd>
              </div>
            </dl>
          </div>
          <ul id="feature-gates" class="mt-3 grid gap-2 text-sm sm:grid-cols-2">
            <li
              :for={{feature, label} <- @gates}
              id={"gate-#{feature}"}
              data-answer={gate(@host, feature)}
              class="flex items-start justify-between gap-3 rounded-lg border border-base-300 px-3 py-2"
            >
              <span>{label}</span>
              <span
                class={[
                  "text-xs font-medium",
                  gate(@host, feature) == :yes && "text-success",
                  gate(@host, feature) == :no && "text-warning",
                  gate(@host, feature) == :unknown && "text-base-content/65"
                ]}
                title={if gate(@host, feature) == :no, do: Svmm.Capabilities.reason(feature)}
              >
                {gate_text(gate(@host, feature))}
              </span>
            </li>
          </ul>
        </section>
      </details>

      <div class="mt-8 grid gap-4 lg:grid-cols-2">
        <details
          :if={reported_topology(@host)}
          phx-mounted={JS.ignore_attributes(["open"])}
          id="topology-card"
          class="rounded-xl border border-base-300 p-4 lg:col-span-2"
        >
          <summary class="cursor-pointer text-sm font-semibold">
            <span id="topology-summary">
              {length(reported_topology(@host).numa_cells)} NUMA {if length(
                                                                       reported_topology(@host).numa_cells
                                                                     ) == 1,
                                                                     do: "cell",
                                                                     else: "cells"}
            </span>
            <span class="font-normal text-base-content/65">(CPU, memory and huge pages)</span>
          </summary>
          <div class="mt-3">
            <.host_topology id="host-topology" topology={reported_topology(@host)} />
          </div>
        </details>

        <details
          phx-mounted={JS.ignore_attributes(["open"])}
          id="networks-card"
          class="rounded-xl border border-base-300 p-4 lg:col-span-1"
        >
          <summary class="cursor-pointer text-sm font-semibold">
            <span id="networks-count">{reporting_count(@host, :networks)}</span>
            {if reporting_count(@host, :networks) == 1, do: "network", else: "networks"}
          </summary>
          <div :for={conn <- reporting(@host)} id={"resources-#{conn.agent_id}"} class="mt-3">
            <h3
              :if={length(reporting(@host)) > 1}
              class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-wide text-base-content/65"
            >
              <.connection_badge type={conn.connection_type} user={conn.user} />
            </h3>
            <.networks_table
              id={"networks-#{conn.agent_id}"}
              networks={conn.resources.networks}
              agent_id={if @operate? and manage?(conn), do: conn.agent_id}
              users={network_users(@vms, conn)}
            />
            <.network_form
              :if={@operate? and manage?(conn)}
              id={"network-create-#{conn.agent_id}"}
              agent_id={conn.agent_id}
              form={@network_form}
            />
            <p class="mt-1 text-xs text-base-content/65">
              Reported {Format.ago(conn.resources.reported_at, @now)}.
            </p>
          </div>
          <p
            :if={reporting(@host) == []}
            id="resources-empty"
            class="mt-2 text-sm text-base-content/65"
          >
            This host has not reported its virtual networks and storage pools yet.
          </p>
        </details>

        <details
          phx-mounted={JS.ignore_attributes(["open"])}
          id="pools-card"
          class="rounded-xl border border-base-300 p-4 lg:col-span-1"
        >
          <summary class="cursor-pointer text-sm font-semibold">
            <span id="pools-count">{reporting_count(@host, :pools)}</span>
            {if reporting_count(@host, :pools) == 1, do: "storage pool", else: "storage pools"}
          </summary>
          <div :for={conn <- reporting(@host)} id={"pool-resources-#{conn.agent_id}"} class="mt-3">
            <h3
              :if={length(reporting(@host)) > 1}
              class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-wide text-base-content/65"
            >
              <.connection_badge type={conn.connection_type} user={conn.user} />
            </h3>
            <.pools_table
              id={"pools-#{conn.agent_id}"}
              pools={conn.resources.pools}
              users={pool_users(@vms, conn)}
              manage={@operate? and manage?(conn)}
              agent_id={
                if @operate? and conn.alive? and conn.libvirt_status == :ok, do: conn.agent_id
              }
              volumes={volume_reports(conn)}
              formats={Svmm.Capabilities.volume_formats(@host.capabilities)}
              volume_users={volume_users(@vms, conn)}
              now={@now}
            />
            <.image_download_form
              :if={@admin? and conn.alive? and conn.libvirt_status == :ok}
              id={"image-download-#{conn.agent_id}"}
              agent_id={conn.agent_id}
              pools={conn.resources.pools}
            />
            <.pool_form
              :if={@operate? and manage?(conn)}
              id={"pool-create-#{conn.agent_id}"}
              agent_id={conn.agent_id}
              form={@pool_form}
            />
          </div>
        </details>

        <details
          phx-mounted={JS.ignore_attributes(["open"])}
          id="host-interfaces-card"
          class="rounded-xl border border-base-300 p-4 lg:col-span-2"
        >
          <summary class="cursor-pointer text-sm font-semibold">
            <span id="host-interfaces-count">{length(host_report(@host, :interfaces))}</span>
            host network {if length(host_report(@host, :interfaces)) == 1,
              do: "interface",
              else: "interfaces"}
            <span class="font-normal text-base-content/65">(bridges, bonds, VLANs, cards)</span>
          </summary>
          <div class="mt-3">
            <.host_interfaces_table id="host-interfaces" interfaces={host_report(@host, :interfaces)} />
          </div>
        </details>

        <details
          phx-mounted={JS.ignore_attributes(["open"])}
          id="devices-card"
          class="rounded-xl border border-base-300 p-4 lg:col-span-2"
        >
          <summary class="cursor-pointer text-sm font-semibold">
            <span id="devices-count">{length(host_report(@host, :devices))}</span>
            PCI {if length(host_report(@host, :devices)) == 1, do: "device", else: "devices"}
            <span class="font-normal text-base-content/65">(for passthrough)</span>
          </summary>
          <div class="mt-3">
            <.node_devices_table id="host-devices" devices={host_report(@host, :devices)} />
          </div>
        </details>
      </div>

      <section class="mt-8">
        <h2 class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65">
          Network interfaces
        </h2>
        <.empty_state
          :if={@host.nics == []}
          id="nics-empty"
          message="No network interfaces reported."
        />
        <div :if={@host.nics != []} class="overflow-x-auto rounded-xl border border-base-300">
          <table class="w-full text-sm" id="nics">
            <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
              <tr>
                <th class="px-4 py-2">Name</th>
                <th class="px-4 py-2">MAC</th>
                <th class="px-4 py-2">Link</th>
                <th class="px-4 py-2">Addresses</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-300">
              <tr :for={nic <- @host.nics} id={"nic-#{nic.name}"}>
                <td class="px-4 py-2 font-mono">{nic.name}</td>
                <td class="px-4 py-2 font-mono text-xs">{nic.mac}</td>
                <td class="px-4 py-2">{if nic.link_up, do: "up", else: "down"}</td>
                <td class="px-4 py-2 font-mono text-xs">{Enum.join(nic.addresses, ", ")}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>
    </Layouts.app>
    """
  end

  defp os_label(os) when map_size(os) == 0, do: "-"

  defp os_label(os) do
    [Map.get(os, :version), Map.get(os, :kernel)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · kernel ")
    |> case do
      "" -> Map.get(os, :name, "-")
      label -> label
    end
  end

  defp gate(host, feature),
    do: Svmm.Capabilities.gate(host.capabilities, feature, connection_type(host))

  # The most capable connection of the host decides (a system one beats a session one).
  defp connection_type(%{connections: connections}) do
    if Enum.any?(connections, &(&1.connection_type == :system)), do: :system, else: :session
  end

  # An agent that says why it could not describe the guests gives the reason; an older one
  # says nothing.
  defp guest_empty_message(reason) when reason in [nil, ""],
    do:
      "This host has not reported what its guests can use (an older agent, or libvirt could not say). " <>
        "Features are offered and the agent refuses what it cannot do."

  defp guest_empty_message(reason),
    do:
      "The agent could not find out what guests can use on this host: #{reason}. " <>
        "Features are offered and the agent refuses what it cannot do."

  defp gate_text(:yes), do: "available"
  defp gate_text(:no), do: "not available"
  defp gate_text(:unknown), do: "unknown"

  # The connections that reported networks and pools, the system one first: it sees
  # the whole machine, a session one only its user's share.
  defp reporting(host) do
    host.connections
    |> Enum.filter(& &1.resources)
    |> Enum.sort_by(&{&1.connection_type != :system, &1.agent_id})
  end

  # The host's PCI devices and own interfaces belong to the machine, not to a libvirt connection:
  # the system connection's report is used, or the first one that has any.
  # The CPU, NUMA and huge page layout the host reported, or nil.
  defp reported_topology(host) do
    host |> reporting() |> Enum.find_value(&Map.get(&1.resources, :topology))
  end

  defp host_report(host, key) do
    host
    |> reporting()
    |> Enum.map(&Map.get(&1.resources, key, []))
    |> Enum.find([], &(&1 != []))
  end

  # How the host can share a directory with a guest, in a few words.
  defp shared_dirs(caps) do
    case caps[:domain] do
      %{filesystem: true} = d ->
        drivers = names(d[:filesystem_drivers])

        if "virtiofsd" in (caps[:available_tools] || []),
          do: drivers,
          else: drivers <> " (virtiofsd not found)"

      %{filesystem: false} ->
        "not supported"

      _ ->
        "unknown"
    end
  end

  defp vhostmd_text(host) do
    case Svmm.Vhostmd.status(host) do
      :ready -> "ready"
      :unknown -> "unknown"
      {:not_ready, _reason, text} -> text
    end
  end

  defp present(value) when value in [nil, ""], do: "unknown"
  defp present(value), do: value

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil

  defp names(values) when values in [nil, []], do: "none"
  defp names(values), do: Enum.join(values, ", ")
end
