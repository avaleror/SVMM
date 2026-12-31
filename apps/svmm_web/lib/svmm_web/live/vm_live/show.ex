defmodule SvmmWeb.VmLive.Show do
  @moduledoc """
  One VM: summary, power controls with the outcome of the commands sent, and the
  raw libvirt XML.

  The buttons offered follow the VM's power state. A press sends a command to the
  scheduler (`SvmmScheduler.submit/2`), which picks the agent, and the page follows it on
  `Svmm.Agents.Commands.topic/0`: pending, then done, failed or no answer.
  """
  use SvmmWeb, :live_view

  alias Svmm.Agents.Commands
  alias Svmm.Agents.VmTuning
  alias Svmm.Inventory
  alias SvmmWeb.{Format, TuningText, XmlHighlight}
  import SvmmWeb.DeviceComponents
  import SvmmWeb.CommandComponents

  # Button name => {command action, params, label}, in the order they are shown.
  @actions [
    {"start", :start_vm, %{}, "Start"},
    {"resume", :resume_vm, %{}, "Resume"},
    {"pause", :pause_vm, %{}, "Pause"},
    {"reboot", :reboot_vm, %{}, "Reboot"},
    {"stop", :stop_vm, %{force: false}, "Shut down"},
    {"force_stop", :stop_vm, %{force: true}, "Force off"}
  ]

  # How many past commands the page lists.
  @history 5

  # What the NIC buttons send: the operation, and whether the link is up (for plug and unplug).
  @nic_ops %{
    "plug" => {:set_link, true},
    "unplug" => {:set_link, false},
    "remove" => {:remove, false}
  }

  @impl true
  def mount(%{"agent_id" => agent_id, "uuid" => uuid}, _session, socket) do
    case SvmmWeb.Scope.one(Inventory.get_vm(agent_id, uuid), socket.assigns.principal) do
      nil ->
        {:ok, socket |> put_flash(:error, "VM not found") |> push_navigate(to: ~p"/vms")}

      _vm ->
        if connected?(socket), do: Phoenix.PubSub.subscribe(Svmm.PubSub, Commands.topic())

        {:ok,
         socket
         |> assign(agent_id: agent_id, uuid: uuid, page_title: "VM", tab: "summary")
         |> assign(:operate?, Svmm.Auth.Policy.allowed?(socket.assigns.principal, :operate))
         |> assign(:manage?, Svmm.Auth.Policy.allowed?(socket.assigns.principal, :manage))
         |> assign(confirm_clone?: false, clone_form: nil, clone_command: nil, clone_uuid: nil)
         |> assign(
           editing_settings?: false,
           settings_form: nil,
           boot_choices: [],
           device_slots: 0
         )
         |> assign(
           :nic_form,
           to_form(
             %{"type" => "network", "source" => "default", "model" => "virtio", "mac" => ""},
             as: :nic
           )
         )
         |> assign(console_session: nil, console_command: nil, console_kind: :vnc)
         |> assign(editing?: false, edit_form: nil, edit_command: nil, edit_error: nil)
         |> assign(
           confirm_delete?: false,
           delete_form: nil,
           delete_command: nil,
           delete_disks: []
         )
         |> assign(
           :snapshot_form,
           to_form(
             %{
               "name" => "",
               "description" => "",
               "kind" => "internal",
               "memory" => "false",
               "quiesce" => "false"
             },
             as: :snapshot
           )
         )
         |> assign(
           :undefine_form,
           to_form(
             %{"confirm" => "", "remove_nvram" => "false", "remove_snapshot_metadata" => "false"},
             as: :undefine
           )
         )
         |> stream(:commands, [])
         |> load()
         |> load_commands()}
    end
  end

  @tabs ~w(summary hardware options snapshots advanced)

  # The page has one section at a time (`?tab=`); the header and its actions stay. `?edit=settings`
  # opens the settings form (the link of the boot order on the summary).
  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: "summary"
    socket = assign(socket, :tab, tab)

    if tab == "options" and params["edit"] == "settings" and socket.assigns.manage? and
         socket.assigns.vm.alive? and not socket.assigns.removed? and
         not socket.assigns.editing_settings? do
      {:noreply, open_settings(socket)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load(socket)}

  def handle_info({:go_to_clone, tries}, %{assigns: %{clone_uuid: uuid}} = socket)
      when is_binary(uuid),
      do: {:noreply, go_to_clone(socket, tries)}

  def handle_info({:go_to_clone, _tries}, socket), do: {:noreply, socket}

  # The agent's answer to a saved XML edit.
  def handle_info({:command_updated, %{id: id, status: status} = record}, socket)
      when status != :pending do
    cond do
      id == socket.assigns.edit_command -> {:noreply, edit_result(socket, record)}
      id == socket.assigns.delete_command -> {:noreply, delete_result(socket, record)}
      id == socket.assigns.clone_command -> {:noreply, clone_result(socket, record)}
      true -> other_update(record, socket)
    end
  end

  def handle_info({:command_updated, record}, socket), do: other_update(record, socket)

  defp other_update(%{agent_id: agent_id, params: params} = record, socket) do
    if agent_id == socket.assigns.agent_id and Map.get(params, :vm_uuid) == socket.assigns.uuid do
      {:noreply,
       socket
       |> load_commands()
       |> console_result(record)
       |> nic_result(record)
       |> snapshot_result(record)}
    else
      {:noreply, socket}
    end
  end

  @boot_slots 3
  @device_slots 6

  defp settings_of(vm) do
    case Svmm.VmSettings.parse(vm.xml) do
      {:ok, s} -> s
      _ -> nil
    end
  end

  defp open_settings(socket) do
    vm = socket.assigns.vm
    s = settings_of(vm)

    values =
      case s do
        nil ->
          %{"name" => vm.name}

        s ->
          boot = Enum.take(s.boot.order, @boot_slots)
          by_device = Enum.take(s.boot.by_device, @device_slots)

          %{
            "name" => vm.name,
            "memory_mib" => to_string(div(s.memory.max_kib, 1024)),
            "vcpus" => to_string(s.vcpus.count),
            "firmware" => s.firmware.type,
            "secure_boot" => to_string(s.firmware.secure_boot)
          }
          |> Map.merge(tuning_values(vm))
          |> Map.merge(
            Map.new(1..@boot_slots, fn i ->
              {"boot#{i}", if(by_device == [], do: Enum.at(boot, i - 1, ""), else: "")}
            end)
          )
          |> Map.merge(
            Map.new(1..@device_slots, fn i -> {"bootdev#{i}", Enum.at(by_device, i - 1, "")} end)
          )
          |> Map.put("boot_by_device", to_string(by_device != []))
      end

    assign(socket,
      editing_settings?: true,
      settings_form: to_form(values, as: :settings),
      boot_choices: boot_choices(s),
      device_slots: min(@device_slots, length(boot_choices(s)) - 1)
    )
  end

  # The tuning of the VM as the form's fields.
  defp tuning_values(vm) do
    t = current_tuning(vm)

    %{
      "t_sockets" => to_string(t.sockets),
      "t_cores" => to_string(t.cores),
      "t_threads" => to_string(t.threads),
      "t_vcpu_pins" => TuningText.format_pins(t.vcpu_pins, :vcpu),
      "t_emulator_cpus" => t.emulator_cpus,
      "t_iothreads" => to_string(t.iothreads),
      "t_iothread_pins" => TuningText.format_pins(t.iothread_pins, :iothread),
      "t_numa" => TuningText.format_cells(t.numa_cells),
      "t_hugepage_kib" => to_string(t.hugepage_kib),
      "t_locked_memory" => to_string(t.locked_memory),
      "t_no_balloon" => to_string(t.no_balloon),
      "t_cache" => to_string(t.cpu_cache_passthrough),
      "t_vhostmd" => to_string(t.vhostmd)
    }
  end

  defp current_tuning(vm) do
    case Svmm.VmSettings.tuning(vm.xml) do
      {:ok, t} -> t
      _ -> VmTuning.empty()
    end
  end

  # The tuning of the form, when it differs from the VM's: {:ok, nil} means "unchanged".
  defp tuning_change(vm, form, vcpus, memory) when is_integer(vcpus) and is_integer(memory) do
    raw = %{
      "sockets" => form["t_sockets"],
      "cores" => form["t_cores"],
      "threads" => form["t_threads"],
      "vcpu_pins" => TuningText.parse_pins(form["t_vcpu_pins"], "vcpu"),
      "emulator_cpus" => form["t_emulator_cpus"],
      "iothreads" => form["t_iothreads"],
      "iothread_pins" => TuningText.parse_pins(form["t_iothread_pins"], "iothread"),
      "numa_cells" => TuningText.parse_cells(form["t_numa"]),
      "hugepage_kib" => form["t_hugepage_kib"],
      "locked_memory" => form["t_locked_memory"],
      "no_balloon" => form["t_no_balloon"],
      "cpu_cache_passthrough" => form["t_cache"],
      "vhostmd" => form["t_vhostmd"]
    }

    case VmTuning.normalize(raw, vcpus, memory) do
      {:ok, t} ->
        t = t || VmTuning.empty()
        if t == current_tuning(vm), do: {:ok, nil}, else: {:ok, t}

      {:error, errors} ->
        {:error, {:invalid, "Tuning: " <> (errors |> Map.values() |> Enum.join("; ")) <> "."}}
    end
  end

  defp tuning_change(_vm, _form, _vcpus, _memory), do: {:ok, nil}

  # What differs between the form and the saved definition; the command carries only that.
  defp settings_changes(_vm, nil, _form), do: {:error, :invalid_params}

  defp settings_changes(vm, s, form) do
    vm_name = Map.get(form, "name", "")

    boot =
      for i <- 1..@boot_slots, dev = Map.get(form, "boot#{i}", ""), dev != "", do: dev

    changes =
      %{}
      |> put_if(vm_name != "" and vm_name != form["current_name"], :name, vm_name)
      |> put_if(
        form["memory_mib"] != to_string(div(s.memory.max_kib, 1024)),
        :memory_bytes,
        mib(form["memory_mib"])
      )
      |> put_if(form["vcpus"] != to_string(s.vcpus.count), :vcpus, to_int(form["vcpus"]))
      |> put_if(form["firmware"] != s.firmware.type, :firmware, firmware_atom(form["firmware"]))
      |> put_if(
        form["firmware"] == "uefi" and form["secure_boot"] == "true" != s.firmware.secure_boot,
        :secure_boot,
        form["secure_boot"] == "true"
      )
      |> Map.merge(boot_changes(s, form, boot))

    with {:ok, tuning} <-
           tuning_change(vm, form, to_int(form["vcpus"]), mib(form["memory_mib"])) do
      changes = put_if(changes, tuning != nil, :tuning, tuning)
      if changes == %{}, do: {:error, {:conflict, "Nothing was changed."}}, else: {:ok, changes}
    end
  end

  # The boot order of single devices wins over the one by kind of device, which libvirt does not
  # allow next to it.
  defp boot_changes(s, form, boot) do
    devices =
      for i <- 1..@device_slots, dev = Map.get(form, "bootdev#{i}", ""), dev != "", do: dev

    cond do
      devices != [] and devices != s.boot.by_device -> %{device_boot_order: devices}
      s.boot.by_device == [] and boot != [] and boot != s.boot.order -> %{boot_order: boot}
      true -> %{}
    end
  end

  defp boot_choices(nil), do: []

  defp boot_choices(s), do: [{"(none)", ""} | Enum.map(s.boot.devices, &{&1.label, &1.id})]

  defp put_if(map, true, key, value), do: Map.put(map, key, value)
  defp put_if(map, _false, _key, _value), do: map

  defp mib(value), do: with(n when is_integer(n) <- to_int(value), do: n * 1_048_576)

  defp to_int(value) do
    case Integer.parse(to_string(value)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp firmware_atom("uefi"), do: :uefi
  defp firmware_atom(_), do: :bios

  defp open_clone(socket, name),
    do: assign(socket, confirm_clone?: true, clone_form: to_form(%{"name" => name}, as: :clone))

  defp delete_result(socket, %{status: :ok} = record) do
    data = get_in(record, [:result, :data]) || %{}

    socket
    |> put_flash(:info, deleted_text(socket.assigns.vm.name, data))
    |> push_navigate(to: ~p"/vms")
  end

  defp delete_result(socket, record) do
    socket
    |> assign(delete_command: nil)
    |> put_flash(:error, "The VM was not deleted: " <> (failure_text(record) || "no answer."))
  end

  defp clone_result(socket, %{status: :ok} = record) do
    data = get_in(record, [:result, :data]) || %{}
    notes = data |> Map.get("notes", "") |> String.split("\n", trim: true)
    text = Enum.join(["#{data["name"]} was made, shut off." | notes], " ")

    socket
    |> put_flash(:info, text)
    |> go_to_clone(0)
  end

  defp clone_result(socket, record) do
    socket
    |> assign(clone_command: nil, clone_uuid: nil)
    |> put_flash(:error, "The VM was not cloned: " <> (failure_text(record) || "no answer."))
  end

  # The agent answers before it reports the new VM, so the page of the clone may not exist yet:
  # wait for it (up to 10 s) rather than land on "VM not found".
  defp go_to_clone(socket, tries) do
    %{agent_id: agent_id, clone_uuid: uuid} = socket.assigns

    if tries >= 20 or Inventory.get_vm(agent_id, uuid) != nil do
      push_navigate(socket, to: ~p"/vms/#{agent_id}/#{uuid}")
    else
      Process.send_after(self(), {:go_to_clone, tries + 1}, 500)
      socket
    end
  end

  defp deleted_text(name, data) do
    removed = paths(data["removed"])
    kept = paths(data["kept"])

    ["#{name} was deleted."]
    |> then(
      &if(removed == [], do: &1, else: &1 ++ ["Disks removed: #{Enum.join(removed, ", ")}."])
    )
    |> then(&if(kept == [], do: &1, else: &1 ++ ["Disks kept: #{Enum.join(kept, ", ")}."]))
    |> Enum.join(" ")
  end

  defp paths(value) when value in [nil, ""], do: []
  defp paths(value), do: String.split(value, ",", trim: true)

  defp edit_result(socket, %{status: :ok}) do
    note =
      if running?(socket.assigns.vm),
        do: "XML saved. It applies the next time the VM starts.",
        else: "XML saved."

    socket
    |> assign(editing?: false, edit_form: nil, edit_command: nil, edit_error: nil)
    |> put_flash(:info, note)
  end

  defp edit_result(socket, record) do
    assign(socket,
      edit_command: nil,
      edit_error: "The agent did not accept the XML: " <> (failure_text(record) || "no answer.")
    )
  end

  defp nic_params(op, nic) do
    %{
      op: op,
      mac: String.trim(nic["mac"] || ""),
      new_mac: String.trim(nic["new_mac"] || ""),
      type: nic["type"] || "",
      source: String.trim(nic["source"] || ""),
      model: nic["model"] || ""
    }
  end

  defp check_source(sources, %{type: type, source: source}),
    do: Svmm.NicSources.check(sources, type, source)

  defp check_source(_sources, _params), do: :ok

  # `mac` is the NIC the request is about (nil to add one): it must be one of the VM's.
  defp submit_nic(socket, mac, params) do
    %{agent_id: agent_id, uuid: uuid, vm: vm, devices: devices} = socket.assigns

    with true <- vm.alive? and not socket.assigns.removed? and devices != :error,
         true <- mac == nil or Enum.any?(devices.interfaces, &(&1.mac == mac)),
         :ok <- check_source(socket.assigns.nic_sources, params),
         {:ok, _} <-
           SvmmScheduler.submit(
             :change_interface,
             Map.merge(%{agent_id: agent_id, vm_uuid: uuid}, params)
           ) do
      {:noreply, socket}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, put_flash(socket, :error, "The interface is not valid: #{message}.")}

      {:error, :invalid_params} ->
        {:noreply,
         put_flash(socket, :error, "The interface is not valid: check the MAC and the network.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, send_error("Interface change", reason))}

      _ ->
        {:noreply, put_flash(socket, :error, "That interface is not available.")}
    end
  end

  # The disk and share forms send "default" for "leave the libvirt default".
  defp normalize_default(params),
    do: Map.new(params, fn {k, v} -> {k, if(v == "default", do: "", else: v)} end)

  # `existing` is the device the request is about (nil to add one): it must be one of the VM's.
  defp submit_disk_add(socket, %{path: path} = params) do
    if path != "" and not admin?(socket) do
      {:noreply, put_flash(socket, :error, admin_only("Attaching a disk by path"))}
    else
      submit_device(socket, :change_disk, "Disk", normalize_default(params))
    end
  end

  # A disk by path and a shared directory can name any file or directory of the host: the same
  # reach as raw XML, which needs an administrator.
  defp admin?(socket), do: Svmm.Auth.Policy.allowed?(socket.assigns.principal, :admin)

  defp admin_only(what), do: "#{what} is for administrators: it can name any path of the host."

  defp submit_device(socket, action, label, params, existing \\ nil) do
    %{agent_id: agent_id, uuid: uuid, vm: vm, devices: devices} = socket.assigns

    with true <- vm.alive? and not socket.assigns.removed? and devices != :error,
         true <- device_known?(devices, existing),
         {:ok, _} <-
           SvmmScheduler.submit(action, Map.merge(%{agent_id: agent_id, vm_uuid: uuid}, params)) do
      {:noreply, socket}
    else
      {:error, :invalid_params} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "#{label}: the values are not valid. Check them and try again."
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, send_error("#{label} change", reason))}

      _ ->
        {:noreply, put_flash(socket, :error, "That device is not available.")}
    end
  end

  # A snapshot, autostart or undefine request: allowed to this user, valid for this VM now
  # (`check` gets the VM and answers `:ok` or `{:error, {_, message}}`), then sent.
  defp run_checked(socket, action, label, params, check) do
    %{agent_id: agent_id, uuid: uuid, vm: vm} = socket.assigns

    with true <- socket.assigns.operate? and not socket.assigns.removed?,
         :ok <- check.(vm),
         {:ok, _} <-
           SvmmScheduler.submit(action, Map.merge(params, %{agent_id: agent_id, vm_uuid: uuid})) do
      {:noreply, socket}
    else
      false ->
        {:noreply, put_flash(socket, :error, "#{label} is not available now.")}

      {:error, {_kind, message}} ->
        {:noreply, put_flash(socket, :error, message)}

      {:error, :invalid_params} ->
        {:noreply, put_flash(socket, :error, "#{label}: the values are not valid. Check them.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, send_error(label, reason))}
    end
  end

  # The result of these commands is told once, in a flash.
  @snapshot_actions [
    :create_snapshot,
    :revert_snapshot,
    :delete_snapshot,
    :set_autostart,
    :change_vm_settings,
    :undefine_vm
  ]

  defp snapshot_result(socket, %{action: action, status: :ok}) when action in @snapshot_actions,
    do: put_flash(socket, :info, "#{action_label(%{action: action})}: done.")

  # A command still running (progress updates) is not a failure.
  defp snapshot_result(socket, %{action: action, status: status} = record)
       when action in @snapshot_actions and status in [:error, :timeout],
       do:
         put_flash(
           socket,
           :error,
           "#{action_label(%{action: action})} failed: " <> (failure_text(record) || "no answer.")
         )

  defp snapshot_result(socket, _record), do: socket

  defp device_known?(_devices, nil), do: true

  defp device_known?(devices, {:disk, target}),
    do: Enum.any?(devices.disks, &(&1.target == target))

  defp device_known?(devices, {:share, target}),
    do: Enum.any?(devices.filesystems, &(&1.target == target))

  defp nic_result(socket, %{action: action, status: :ok})
       when action in [:change_disk, :change_filesystem],
       do: put_flash(socket, :info, "Saved.")

  defp nic_result(socket, %{action: action} = record)
       when action in [:change_disk, :change_filesystem],
       do: put_flash(socket, :error, "Device change: " <> (failure_text(record) || "no answer."))

  defp nic_result(socket, %{action: :change_interface, status: :ok}),
    do: put_flash(socket, :info, "Interface updated.")

  defp nic_result(socket, %{action: :change_interface} = record),
    do: put_flash(socket, :error, "Interface: " <> (failure_text(record) || "no answer."))

  defp nic_result(socket, _record), do: socket

  # The eject button sends the drive and an empty path; the insert form sends them under "media".
  defp media_params(%{"media" => %{"target" => target, "path" => path}}),
    do: {target, String.trim(path)}

  defp media_params(%{"target" => target, "path" => path}), do: {target, path}
  defp media_params(_), do: {"", ""}

  defp cdroms(%{disks: disks}), do: Enum.filter(disks, &(&1.device == "cdrom"))

  defp media_id(target), do: String.replace(target, ~r/[^A-Za-z0-9_-]/, "_")

  # ISO images of the pools whose volumes the host page has listed, for the insert box.
  defp iso_images(vm) do
    case Inventory.get_host(vm.host_uuid || "") do
      %{connections: connections} ->
        for %{agent_id: agent_id, resources: %{pools: pools}} <- connections,
            agent_id == vm.agent_id,
            pool <- pools,
            %{volumes: volumes} <- [Svmm.Agents.PoolVolumes.get(agent_id, pool.name)],
            vol <- volumes,
            vol.format == "iso" or String.ends_with?(String.downcase(vol.name), ".iso"),
            do: vol.path

      _ ->
        []
    end
  end

  # What the host offers for attaching disks and sharing directories, from its reported capabilities.
  defp device_opts(vm) do
    host = Inventory.get_host(vm.host_uuid || "")
    caps = host && host.capabilities
    connection = host && Enum.find(host.connections, &(&1.agent_id == vm.agent_id))
    type = (connection && connection.connection_type) || :system

    %{
      disk?: Svmm.Capabilities.allowed?(caps, :add_disk, type),
      share?: Svmm.Capabilities.allowed?(caps, :shared_directories, type),
      share_reason: Svmm.Capabilities.reason(:shared_directories),
      buses: disk_buses(caps),
      formats: Svmm.Capabilities.volume_formats(caps),
      pools: for(%{resources: %{pools: pools}} <- [connection], p <- pools, do: p.name)
    }
  end

  defp disk_buses(caps) do
    case ((caps || %{})[:domain] || %{})[:disk_bus_types] do
      buses when buses in [nil, []] -> ~w(virtio sata scsi)
      buses -> buses
    end
  end

  # A running VM only takes disks on buses libvirt can hot-plug.
  defp attachable_buses(buses, true), do: Enum.reject(buses, &(&1 in ~w(ide sata fdc)))
  defp attachable_buses(buses, false), do: buses

  # Pinned to this host (and why, with what it holds), or free to run on any host of its cluster.
  defp placement_text(xml) do
    case Svmm.PlacementMode.of(xml) do
      %{mode: :cluster} ->
        "cluster-managed"

      %{reasons: reasons, held: held} ->
        "pinned to this host: " <>
          Enum.map_join(reasons, "; ", &Svmm.PlacementMode.describe(&1, held))
    end
  end

  defp origin_text(%{origin: :managed, origin_source: :created}), do: "managed (created by SVMM)"
  defp origin_text(%{origin: :managed, origin_source: :adopted}), do: "managed (adopted)"
  defp origin_text(%{origin: :managed}), do: "managed (marked as made by SVMM)"
  defp origin_text(_vm), do: "external (not made by SVMM)"

  defp running?(vm), do: vm.alive? and vm.effective_state in [:running, :blocked, :paused]

  # The agent refused to open the console (VM off, no VNC, ...): close the panel and say why.
  defp console_result(socket, %{id: id, action: :open_console, status: status} = record)
       when status in [:error, :timeout] do
    if id == socket.assigns.console_command do
      socket
      |> assign(console_session: nil, console_command: nil)
      |> put_flash(:error, "Console: " <> (failure_text(record) || "the agent did not answer."))
    else
      socket
    end
  end

  defp console_result(socket, _record), do: socket

  @impl true
  def handle_event("adopt", _params, socket) do
    %{agent_id: agent_id, uuid: uuid} = socket.assigns

    case Inventory.adopt_vm(agent_id, uuid, socket.assigns.current_user.username) do
      :ok -> {:noreply, socket |> put_flash(:info, "VM adopted: SVMM manages it now.") |> load()}
      {:error, :already_managed} -> {:noreply, load(socket)}
      {:error, :no_cluster} -> {:noreply, put_flash(socket, :error, "The host is in no cluster.")}
      {:error, _} -> {:noreply, put_flash(socket, :error, "That VM is not available.")}
    end
  end

  def handle_event("unadopt", _params, socket) do
    %{agent_id: agent_id, uuid: uuid} = socket.assigns

    case Inventory.unadopt_vm(agent_id, uuid) do
      :ok -> {:noreply, socket |> put_flash(:info, "SVMM no longer manages this VM.") |> load()}
      {:error, _} -> {:noreply, load(socket)}
    end
  end

  def handle_event("open_console", params, socket) do
    %{agent_id: agent_id, uuid: uuid, vm: vm} = socket.assigns
    kind = if params["kind"] == "serial", do: :serial, else: :vnc

    with true <- console_available?(vm, kind),
         nil <- socket.assigns.console_session,
         {:ok, %{session_id: sid, command_id: cid}} <-
           SvmmScheduler.open_console(uuid,
             owner: socket.assigns.current_user.username,
             kind: kind,
             agent_id: agent_id
           ) do
      {:noreply, assign(socket, console_session: sid, console_command: cid, console_kind: kind)}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, console_error(reason))}
      _ -> {:noreply, put_flash(socket, :error, "The console is not available right now.")}
    end
  end

  def handle_event("close_console", _params, socket) do
    if sid = socket.assigns.console_session, do: Svmm.Console.close(sid)
    {:noreply, assign(socket, console_session: nil, console_command: nil)}
  end

  # The hook reports that the noVNC connection ended (by either side).
  def handle_event("console_ended", _params, socket),
    do: {:noreply, assign(socket, console_session: nil, console_command: nil)}

  # Plug, unplug and remove a NIC the page shows.
  def handle_event("nic", %{"op" => op, "mac" => mac}, socket) do
    case Map.fetch(@nic_ops, op) do
      {:ok, {nic_op, link_up}} ->
        submit_nic(socket, mac, %{op: nic_op, mac: mac, link_up: link_up})

      :error ->
        {:noreply, put_flash(socket, :error, "That interface action is not available.")}
    end
  end

  def handle_event("disk_add", %{"disk" => d}, socket) do
    size = d["size_gb"] |> to_string() |> Integer.parse()

    params =
      %{
        op: :add,
        pool: d["pool"] || "",
        volume: d["volume"] || "",
        path: String.trim(d["path"] || "")
      }
      |> Map.merge(%{format: d["format"] || "", bus: d["bus"] || "", cache: d["cache"] || ""})
      |> Map.put(
        :size_bytes,
        case size do
          {n, _} when n > 0 -> n * 1_073_741_824
          _ -> 0
        end
      )

    submit_disk_add(socket, params)
  end

  def handle_event("disk_edit", %{"disk" => %{"target" => target} = d}, socket) do
    params =
      normalize_default(%{
        op: :edit,
        target: target,
        cache: d["cache"] || "",
        discard: d["discard"] || "",
        io: d["io"] || ""
      })

    params =
      Map.merge(params, %{readonly: d["readonly"] == "true", shareable: d["shareable"] == "true"})

    submit_device(socket, :change_disk, "Disk", params, {:disk, target})
  end

  def handle_event("disk_remove", %{"target" => target} = p, socket) do
    params = %{op: :remove, target: target, delete_image: p["delete_image"] == "true"}
    submit_device(socket, :change_disk, "Disk", params, {:disk, target})
  end

  def handle_event("share_add", %{"share" => s}, socket) do
    params = %{
      op: :add,
      source_dir: String.trim(s["source_dir"] || ""),
      target: String.trim(s["target"] || ""),
      readonly: s["readonly"] == "true"
    }

    if admin?(socket) do
      submit_device(socket, :change_filesystem, "Shared directory", params)
    else
      {:noreply, put_flash(socket, :error, admin_only("Sharing a host directory"))}
    end
  end

  def handle_event("share_remove", %{"target" => target}, socket) do
    submit_device(
      socket,
      :change_filesystem,
      "Shared directory",
      %{op: :remove, target: target},
      {:share, target}
    )
  end

  def handle_event("nic_add", %{"nic" => nic}, socket) do
    submit_nic(socket, nil, nic_params(:add, nic))
  end

  def handle_event("nic_edit", %{"nic" => %{"mac" => mac} = nic}, socket) do
    submit_nic(socket, mac, nic_params(:edit, nic))
  end

  def handle_event("change_media", params, socket) do
    %{agent_id: agent_id, uuid: uuid, vm: vm, devices: devices} = socket.assigns
    {target, path} = media_params(params)

    with true <- vm.alive? and not socket.assigns.removed?,
         true <- devices != :error and Enum.any?(cdroms(devices), &(&1.target == target)),
         {:ok, _} <-
           SvmmScheduler.submit(:change_media, %{
             agent_id: agent_id,
             vm_uuid: uuid,
             target: target,
             path: path
           }) do
      {:noreply, socket}
    else
      {:error, :invalid_params} ->
        {:noreply,
         put_flash(socket, :error, "The image needs an absolute path, like /isos/a.iso.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, send_error("CD-ROM", reason))}

      _ ->
        {:noreply, put_flash(socket, :error, "That CD-ROM drive is not available.")}
    end
  end

  def handle_event("snapshot_create", %{"snapshot" => p}, socket) do
    params = %{
      kind: if(p["kind"] == "external", do: :external, else: :internal),
      name: String.trim(p["name"] || ""),
      description: String.trim(p["description"] || ""),
      memory: p["memory"] == "true",
      quiesce: p["quiesce"] == "true"
    }

    socket = assign(socket, :snapshot_form, to_form(p, as: :snapshot))

    run_checked(
      socket,
      :create_snapshot,
      "Snapshot",
      params,
      &Svmm.VmActions.check_snapshot_create(&1, params)
    )
  end

  def handle_event("snapshot_revert", %{"revert" => %{"name" => name} = p}, socket) do
    params = %{name: name, start: p["start"] == "true", force: false}

    run_checked(
      socket,
      :revert_snapshot,
      "Revert",
      params,
      &Svmm.VmActions.check_snapshot_existing(&1, name, :revert)
    )
  end

  def handle_event("snapshot_delete", %{"remove" => %{"name" => name} = p}, socket) do
    params = %{name: name, with_children: p["with_children"] == "true"}

    run_checked(
      socket,
      :delete_snapshot,
      "Snapshot delete",
      params,
      &Svmm.VmActions.check_snapshot_existing(&1, name, :delete, %{})
    )
  end

  def handle_event("autostart", %{"autostart" => value}, socket) do
    run_checked(
      socket,
      :set_autostart,
      "Autostart",
      %{autostart: value == "true"},
      &Svmm.VmActions.check_autostart/1
    )
  end

  def handle_event("undefine", %{"undefine" => p}, socket) do
    params = %{
      require_shutoff: true,
      remove_nvram: p["remove_nvram"] == "true",
      remove_snapshot_metadata: p["remove_snapshot_metadata"] == "true"
    }

    if String.trim(p["confirm"] || "") == socket.assigns.vm.name do
      run_checked(
        socket,
        :undefine_vm,
        "Remove definition",
        params,
        &Svmm.VmActions.check_undefine(&1, params)
      )
    else
      {:noreply,
       socket
       |> assign(:undefine_form, to_form(p, as: :undefine))
       |> put_flash(:error, "Type the VM's name to confirm removing its definition.")}
    end
  end

  def handle_event("ask_settings", _params, socket) do
    vm = socket.assigns.vm

    case Svmm.VmActions.check_settings(vm, %{}) do
      :ok when socket.assigns.manage? and not socket.assigns.removed? ->
        {:noreply, open_settings(socket)}

      {:error, {_kind, message}} ->
        {:noreply, put_flash(socket, :error, message)}

      _ ->
        {:noreply, put_flash(socket, :error, "The settings cannot be changed now.")}
    end
  end

  def handle_event("cancel_settings", _params, socket),
    do: {:noreply, assign(socket, editing_settings?: false, settings_form: nil)}

  def handle_event("save_settings", %{"settings" => form}, socket) do
    %{vm: vm, agent_id: agent_id, uuid: uuid} = socket.assigns

    with true <- socket.assigns.manage? and not socket.assigns.removed?,
         {:ok, changes} <- settings_changes(vm, settings_of(vm), form),
         :ok <- Svmm.VmActions.check_settings(vm, changes),
         {:ok, _} <-
           SvmmScheduler.submit(
             :change_vm_settings,
             Map.merge(changes, %{agent_id: agent_id, vm_uuid: uuid})
           ) do
      {:noreply, assign(socket, editing_settings?: false, settings_form: nil)}
    else
      false ->
        {:noreply, put_flash(socket, :error, "The settings cannot be changed now.")}

      {:error, {_kind, message}} ->
        {:noreply, put_flash(socket, :error, message)}

      {:error, :invalid_params} ->
        {:noreply, put_flash(socket, :error, "Settings: the values are not valid. Check them.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, send_error("Settings", reason))}
    end
  end

  def handle_event("ask_clone", _params, socket) do
    vm = socket.assigns.vm

    case Svmm.VmActions.check_clone(vm, vm.name <> "-clone") do
      {:error, {:invalid, _}} ->
        {:noreply, put_flash(socket, :error, "The VM's name is too long to suggest a copy name.")}

      {:error, {:conflict, message}} when not socket.assigns.removed? ->
        # A taken suggestion is fine: the operator types the name. Anything else is not.
        if String.starts_with?(message, "A VM named"),
          do: {:noreply, open_clone(socket, "")},
          else: {:noreply, put_flash(socket, :error, message)}

      :ok ->
        {:noreply, open_clone(socket, vm.name <> "-clone")}

      _ ->
        {:noreply, put_flash(socket, :error, "The VM cannot be cloned now.")}
    end
  end

  def handle_event("cancel_clone", _params, socket),
    do: {:noreply, assign(socket, confirm_clone?: false, clone_form: nil)}

  def handle_event("clone_vm", %{"clone" => %{"name" => name}}, socket) do
    %{agent_id: agent_id, uuid: uuid, vm: vm} = socket.assigns
    name = String.trim(name)
    new_uuid = Svmm.VmActions.new_uuid()
    socket = assign(socket, clone_form: to_form(%{"name" => name}, as: :clone))

    with :ok <- Svmm.VmActions.check_clone(vm, name),
         {:ok, %{id: id}} <-
           SvmmScheduler.submit(:clone_vm, %{
             agent_id: agent_id,
             vm_uuid: uuid,
             name: name,
             uuid: new_uuid,
             pool: ""
           }) do
      {:noreply, assign(socket, clone_command: id, clone_uuid: new_uuid)}
    else
      {:error, {_, message}} when is_binary(message) ->
        {:noreply, put_flash(socket, :error, message)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, send_error("Clone", reason))}
    end
  end

  def handle_event("ask_delete", _params, socket) do
    vm = socket.assigns.vm

    offline? = not (vm.alive? and not socket.assigns.removed?)

    if offline? do
      {:noreply,
       put_flash(socket, :error, Svmm.VmActions.away(vm) <> ": the VM cannot be deleted now.")}
    else
      {:noreply,
       assign(socket,
         confirm_delete?: true,
         delete_disks: Svmm.VmActions.delete_disks(vm),
         delete_form: to_form(%{}, as: :delete)
       )}
    end
  end

  def handle_event("cancel_delete", _params, socket),
    do: {:noreply, assign(socket, confirm_delete?: false, delete_form: nil)}

  def handle_event("delete_vm", params, socket) do
    %{agent_id: agent_id, uuid: uuid, delete_disks: disks} = socket.assigns

    # Only what the dialog offered, and not what it showed as taken by another VM.
    offered = for d <- disks, not d.taken?, do: d.path
    chosen = params |> get_in(["delete", "paths"]) |> List.wrap() |> Enum.filter(&(&1 in offered))

    case SvmmScheduler.submit(:delete_vm, %{
           agent_id: agent_id,
           vm_uuid: uuid,
           remove_storage: false,
           remove_paths: chosen,
           remove_snapshot_files: get_in(params, ["delete", "snapshot_files"]) == "true"
         }) do
      {:ok, %{id: id}} ->
        {:noreply, assign(socket, delete_command: id)}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(confirm_delete?: false)
         |> put_flash(:error, send_error("Delete", reason))}
    end
  end

  def handle_event("edit_xml", _params, socket) do
    if socket.assigns.vm.alive? and not socket.assigns.removed? do
      {:noreply,
       assign(socket,
         editing?: true,
         edit_error: nil,
         edit_form: to_form(%{"xml" => socket.assigns.vm.xml || ""}, as: :xml_edit)
       )}
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         Svmm.VmActions.away(socket.assigns.vm) <> ": the XML cannot be changed now."
       )}
    end
  end

  def handle_event("cancel_edit", _params, socket),
    do: {:noreply, assign(socket, editing?: false, edit_form: nil, edit_error: nil)}

  def handle_event("save_xml", %{"xml_edit" => %{"xml" => xml}}, socket) do
    %{agent_id: agent_id, vm: vm} = socket.assigns
    socket = assign(socket, edit_form: to_form(%{"xml" => xml}, as: :xml_edit))

    with :ok <- Svmm.VmActions.check_edit(xml, vm),
         {:ok, %{id: id}} <-
           SvmmScheduler.submit(:define_vm, %{agent_id: agent_id, xml: xml, start: false}) do
      {:noreply, assign(socket, edit_command: id, edit_error: nil)}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, edit_error: message)}

      {:error, reason} ->
        {:noreply, assign(socket, edit_error: send_error("Saving the XML", reason))}
    end
  end

  def handle_event("vm_action", %{"action" => name}, socket) do
    %{agent_id: agent_id, uuid: uuid, vm: vm} = socket.assigns

    with {_name, action, params, label} <- List.keyfind(@actions, name, 0),
         true <- vm.alive? and name in allowed(vm.effective_state),
         false <- socket.assigns.pending? do
      case SvmmScheduler.submit(action, Map.merge(params, %{vm_uuid: uuid, agent_id: agent_id})) do
        {:ok, _id} -> {:noreply, socket}
        {:error, reason} -> {:noreply, put_flash(socket, :error, send_error(label, reason))}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, "That action is not available right now.")}
    end
  end

  # VNC needs a system connection (see SvmmScheduler.Placement); serial works on any.
  @doc false
  def console_available?(vm, :vnc),
    do: console_available?(vm, :serial) and vm.connection_type == :system

  def console_available?(vm, :serial),
    do: vm.alive? and vm.effective_state in [:running, :blocked]

  defp console_error(:console_unsupported),
    do: "Consoles need a system libvirt connection; this VM is on a user session."

  defp console_error(:too_many_sessions), do: "Too many consoles are open. Close one first."
  defp console_error(reason), do: send_error("The console", reason)

  defp allowed(state), do: Svmm.VmActions.allowed(state)

  defp send_error(label, :host_offline), do: "#{label} was not sent: the host is offline."
  defp send_error(label, :vm_not_found), do: "#{label} was not sent: the VM no longer exists."

  defp send_error(label, reason) when reason in [:not_connected, :no_transport],
    do: "#{label} was not sent: the agent is not connected."

  defp send_error(label, {:conflict, message}), do: "#{label} was not sent: #{message}"

  defp send_error(label, reason), do: "#{label} was not sent (#{inspect(reason)})."

  # The commands sent to this VM, newest first.
  defp load_commands(socket) do
    %{agent_id: agent_id, uuid: uuid} = socket.assigns

    commands =
      agent_id
      |> Commands.list()
      |> Enum.filter(&(Map.get(&1.params, :vm_uuid) == uuid))
      |> Enum.take(@history)

    socket
    |> assign(:pending?, Enum.any?(commands, &(&1.status == :pending)))
    |> stream(:commands, commands, reset: true)
  end

  # A snapshot name may hold spaces and dots: an element id may not.
  defp sid(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")

  defp action_label(%{action: :open_console}), do: "Open console"
  defp action_label(%{action: :stop_vm, params: %{force: true}}), do: "Force off"
  defp action_label(%{action: :stop_vm}), do: "Shut down"

  defp action_label(%{action: :create_snapshot}), do: "Take snapshot"
  defp action_label(%{action: :revert_snapshot}), do: "Revert to snapshot"
  defp action_label(%{action: :delete_snapshot}), do: "Delete snapshot"
  defp action_label(%{action: :set_autostart}), do: "Set autostart"
  defp action_label(%{action: :change_vm_settings}), do: "Change settings"
  defp action_label(%{action: :undefine_vm}), do: "Remove definition"
  defp action_label(%{action: :clone_vm}), do: "Clone"

  defp action_label(%{action: action}) do
    case List.keyfind(@actions, action, 1) do
      {_name, _action, _params, label} -> label
      nil -> action |> Atom.to_string() |> String.replace("_", " ")
    end
  end

  # Memory: the guest tells how much it uses only once its balloon driver reports;
  # until then the bar says "waiting".
  defp memory_percent(%{memory_used_bytes: used, memory_total_bytes: total})
       when is_integer(used) and is_integer(total) and total > 0,
       do: 100 * used / total

  defp memory_percent(_usage), do: nil

  defp memory_detail(%{memory_used_bytes: used, memory_total_bytes: total} = usage)
       when is_integer(used) and is_integer(total) and total > 0,
       do:
         "#{Format.bytes(used)} of #{Format.bytes(total)} (#{Format.percent(memory_percent(usage))})"

  defp memory_detail(_usage), do: nil

  defp cpu_detail(%{cpu_percent: pct}, vcpus) when is_float(pct),
    do: "#{Format.percent(pct)} of #{vcpus} vCPU#{if vcpus == 1, do: "", else: "s"}"

  defp cpu_detail(_usage, _vcpus), do: nil

  defp status_label(:pending), do: "pending"
  defp status_label(:ok), do: "done"
  defp status_label(:error), do: "failed"
  defp status_label(:timeout), do: "no answer"

  defp status_class(:pending), do: "bg-info/15 text-info animate-pulse"
  defp status_class(:ok), do: "bg-success/15 text-success"
  defp status_class(_failed), do: "bg-error/15 text-error"

  defp failure_text(%{status: :error, result: result}) do
    code = result |> Map.get(:error_code) |> to_string() |> String.replace("_", " ")

    case Map.get(result, :message) do
      msg when msg in [nil, ""] -> code
      msg -> if code == "", do: msg, else: "#{code}: #{msg}"
    end
  end

  defp failure_text(%{status: :timeout}), do: "The agent did not answer in time."
  defp failure_text(_record), do: nil

  defp devices(xml) do
    case Svmm.VmDevices.parse(xml) do
      {:ok, devices} -> devices
      {:error, _} -> :error
    end
  end

  defp live_xml(vm), do: Map.get(vm, :live_xml) || vm.xml

  # Settings read from the XML, what a restart will change, and the snapshots of the VM.
  defp assign_settings(socket, vm, agent_id) do
    rows =
      case Svmm.VmSettings.parse(live_xml(vm)) do
        {:ok, settings} -> Svmm.VmSettings.rows(settings)
        _ -> []
      end

    socket
    |> assign(:settings_rows, rows)
    |> assign(:pending_changes, Svmm.VmSettings.pending(live_xml(vm), Map.get(vm, :inactive_xml)))
    |> assign(:snapshots, Svmm.Agents.VmSnapshots.get(agent_id, vm.uuid))
    |> assign(:snapshot_block, Svmm.VmActions.snapshot_blocker(vm, :internal))
    |> assign(:external_block, Svmm.VmActions.snapshot_blocker(vm, :external))
  end

  defp overview_disks(%{disks: disks}), do: Enum.filter(disks, &(&1.device in ["disk", "lun"]))
  defp overview_disks(_), do: []

  defp overview_nics(%{interfaces: interfaces}), do: interfaces
  defp overview_nics(_), do: []

  # What the VM boots from, in order, as the settings say it.
  defp boot_summary(%{settings_rows: rows}) do
    case List.keyfind(rows, :boot_order, 0) do
      {_, _, value} when is_binary(value) and value != "" -> value
      _ -> "the default order of the machine"
    end
  end

  # What an operator should look at first; shown at the top of the summary.
  defp attention(a) do
    [
      {not a.vm.alive?, :host_offline,
       Svmm.VmActions.away(a.vm) <> ": the power state is unknown.", nil, nil},
      {a.removed?, :removed, "This VM no longer exists on its host.", nil, nil},
      {a.pending_changes != [], :pending,
       "#{length(a.pending_changes)} setting(s) change at the next restart.", "options",
       "See the changes"},
      {a.vnc_exposed != nil and a.vm.connection_type == :system, :vnc,
       "The graphical console is refused: its VNC listens on the network.", "advanced",
       "See the XML"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(fn {_, key, text, tab, link} -> %{key: key, text: text, tab: tab, link: link} end)
  end

  # What the agent said about a flag; nil is "the agent did not say".
  defp tri_state(true), do: "starts with the host"
  defp tri_state(false), do: "off"
  defp tri_state(nil), do: "unknown"

  defp persistence_text(true), do: "persistent"
  defp persistence_text(false), do: "transient (gone when it stops)"
  defp persistence_text(nil), do: "unknown"

  defp blank_text(value) when value in [nil, ""], do: "-"
  defp blank_text(value), do: value

  defp load(socket) do
    now = DateTime.utc_now()

    case Inventory.get_vm(socket.assigns.agent_id, socket.assigns.uuid, now) do
      # The VM was removed while the page was open: keep showing what we had.
      nil ->
        assign(socket, :removed?, true)

      vm ->
        socket
        |> assign(:now, now)
        |> assign(:vm, vm)
        |> assign(:removed?, false)
        |> assign(:devices, devices(vm.xml))
        |> assign_settings(vm, socket.assigns.agent_id)
        |> assign(
          :addresses,
          Svmm.Agents.VmAddresses.get(socket.assigns.agent_id, socket.assigns.uuid, now)
        )
        |> assign(:nic_sources, Svmm.NicSources.for_agent(socket.assigns.agent_id))
        |> assign(:vnc_exposed, Svmm.VmDevices.vnc_exposed(vm.xml))
        |> assign(:iso_images, iso_images(vm))
        |> assign(:device_opts, device_opts(vm))
        |> assign(:page_title, vm.name)
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:actions, @actions)
      |> assign(:nav, [
        {"summary", "Summary"},
        {"hardware", "Hardware"},
        {"options", "Options"},
        {"snapshots", "Snapshots"},
        {"advanced", "Advanced"}
      ])
      |> assign(:attention, attention(assigns))
      |> assign(:boot_summary, boot_summary(assigns))

    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:vms}>
      <.link navigate={~p"/vms"} class="text-sm text-base-content/65 hover:underline">&larr; VMs</.link>

      <.page_header title={@vm.name} subtitle={@vm.uuid}>
        <:actions>
          <div id="vm-actions" class="flex flex-wrap items-center gap-2">
            <%= for {name, _action, _params, label} <- @actions, name in allowed(@vm.effective_state), @vm.alive?, @operate? do %>
              <button
                type="button"
                id={"vm-action-#{name}"}
                phx-click="vm_action"
                phx-value-action={name}
                disabled={@pending? or @removed?}
                data-confirm={
                  if name in ~w(force_stop reboot),
                    do: "#{label} #{@vm.name}? Unsaved work in the guest can be lost."
                }
                class={[
                  "rounded-md border px-3 py-1 text-sm transition-colors disabled:cursor-not-allowed disabled:opacity-50",
                  if(name == "force_stop",
                    do: "border-error/40 text-error hover:bg-error/10",
                    else: "border-base-300 hover:bg-base-200"
                  )
                ]}
              >
                {label}
              </button>
            <% end %>
            <button
              :if={console_available?(@vm, :vnc)}
              type="button"
              id="vm-action-console"
              phx-click="open_console"
              phx-value-kind="vnc"
              disabled={@console_session != nil or @removed?}
              class="rounded-md border border-primary/40 px-3 py-1 text-sm text-primary transition-colors hover:bg-primary/10 disabled:cursor-not-allowed disabled:opacity-50"
            >
              Console
            </button>
            <button
              :if={console_available?(@vm, :serial)}
              type="button"
              id="vm-action-serial"
              phx-click="open_console"
              phx-value-kind="serial"
              disabled={@console_session != nil or @removed?}
              class="rounded-md border border-primary/40 px-3 py-1 text-sm text-primary transition-colors hover:bg-primary/10 disabled:cursor-not-allowed disabled:opacity-50"
            >
              Serial
            </button>
            <details
              :if={@vm.alive? and (@manage? or @operate? or console_available?(@vm, :vnc))}
              id="vm-more"
              class="relative"
            >
              <summary class="cursor-pointer list-none rounded-md border border-base-300 px-3 py-1 text-sm hover:bg-base-200">
                More &#9662;
              </summary>
              <div class="absolute right-0 z-20 mt-1 flex w-56 flex-col gap-1 rounded-md border border-base-300 bg-base-100 p-2 shadow-lg">
                <a
                  :if={console_available?(@vm, :vnc)}
                  id="vm-action-console-window"
                  href={~p"/vms/#{@agent_id}/#{@uuid}/console"}
                  target="_blank"
                  rel="noopener"
                  phx-click="close_console"
                  class="rounded-md border border-primary/40 px-3 py-1 text-sm text-primary transition-colors hover:bg-primary/10"
                >
                  Console in a new window
                </a>
                <button
                  :if={@manage?}
                  type="button"
                  id="vm-action-clone"
                  phx-click="ask_clone"
                  disabled={@removed? or @confirm_clone?}
                  class="rounded-md border border-primary/40 px-3 py-1 text-sm text-primary transition-colors hover:bg-primary/10 disabled:cursor-not-allowed disabled:opacity-50"
                >
                  Clone
                </button>
                <button
                  :if={@operate?}
                  type="button"
                  id="vm-action-delete"
                  phx-click="ask_delete"
                  disabled={@removed? or @confirm_delete?}
                  class="rounded-md border border-error/40 px-3 py-1 text-sm text-error transition-colors hover:bg-error/10 disabled:cursor-not-allowed disabled:opacity-50"
                >
                  Delete
                </button>
              </div>
            </details>
          </div>
          <.state_badge state={@vm.effective_state} />
        </:actions>
      </.page_header>
      <.form
        :if={@confirm_clone?}
        for={@clone_form}
        id="clone-vm-form"
        phx-submit="clone_vm"
        class="mb-4 rounded-lg border border-primary/40 bg-primary/10 px-4 py-3 text-sm"
      >
        <p class="font-medium">Clone {@vm.name}</p>
        <p class="mt-1">
          Makes a full copy on this host: every disk image is copied next to the original, the
          copy gets a new UUID and new MAC addresses, and it stays shut off. CD-ROM images are
          shared, shared directories are left out, and the TPM starts empty (a disk encrypted
          against the TPM will not unlock). Pinned CPUs are copied as they are.
        </p>
        <.input field={@clone_form[:name]} id="clone-name" label="Name of the copy" required />
        <div class="mt-2 flex gap-2">
          <button
            type="submit"
            id="confirm-clone-vm"
            disabled={@clone_command != nil}
            class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content disabled:opacity-50"
          >
            {if @clone_command, do: "Cloning...", else: "Clone the VM"}
          </button>
          <button
            type="button"
            id="cancel-clone-vm"
            phx-click="cancel_clone"
            class="rounded-md border border-base-300 px-3 py-1 text-sm hover:bg-base-200"
          >
            Cancel
          </button>
        </div>
      </.form>
      <.form
        :if={@confirm_delete?}
        for={@delete_form}
        id="delete-vm-form"
        phx-submit="delete_vm"
        class="mb-4 rounded-lg border border-error/40 bg-error/10 px-4 py-3 text-sm"
      >
        <p class="font-medium">Delete {@vm.name}?</p>
        <p class="mt-1">
          The VM is stopped if it runs and its definition is removed. This cannot be undone.
        </p>
        <label
          :if={Map.get(@vm, :snapshot_count, 0) > 0}
          id="delete-snapshots"
          class="mt-2 flex items-start gap-2"
        >
          <input type="hidden" name="delete[snapshot_files]" value="false" />
          <input
            type="checkbox"
            id="delete-snapshot-files"
            name="delete[snapshot_files]"
            value="true"
            checked
            class="mt-0.5"
          />
          <span>
            Its {Map.get(@vm, :snapshot_count, 0)} snapshot(s) are deleted with it. Delete the files
            they left too (overlays and memory files nothing else uses).
          </span>
        </label>
        <fieldset id="delete-disks" class="mt-2">
          <legend class="font-medium">Delete these disk images too</legend>
          <p :if={@delete_disks == []} id="delete-no-disks" class="text-base-content/70">
            This VM has no file disks.
          </p>
          <label
            :for={{disk, i} <- Enum.with_index(@delete_disks)}
            class="mt-1 flex items-start gap-2"
          >
            <input
              type="checkbox"
              id={"delete-disk-#{i}"}
              name="delete[paths][]"
              value={disk.path}
              checked={disk.checked?}
              disabled={disk.taken?}
              class="mt-0.5"
            />
            <span>
              <span class="font-mono text-xs">{disk.path}</span>
              <span class="text-base-content/65">({disk.target}, {disk.note})</span>
            </span>
          </label>
        </fieldset>
        <div class="mt-2 flex gap-2">
          <button
            type="submit"
            id="confirm-delete-vm"
            disabled={@delete_command != nil}
            class="rounded-md border border-error bg-error px-3 py-1 text-sm text-error-content disabled:opacity-50"
          >
            {if @delete_command, do: "Deleting...", else: "Delete the VM"}
          </button>
          <button
            type="button"
            id="cancel-delete-vm"
            phx-click="cancel_delete"
            class="rounded-md border border-base-300 px-3 py-1 text-sm hover:bg-base-200"
          >
            Cancel
          </button>
        </div>
      </.form>
      <p
        :if={@vnc_exposed && @vm.connection_type == :system}
        id="vnc-exposed"
        class="mb-4 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
      >
        The graphical console will not open: this VM's VNC listens on {@vnc_exposed}, so anyone on
        the network could reach it without SVMM's login, and the agent refuses to relay it. Set
        <code>listen</code>
        to <code>127.0.0.1</code> (or use a unix socket) in the VM's graphics
        device and restart the VM. The serial console is not affected.
      </p>

      <p
        :if={@removed?}
        id="vm-removed"
        class="mb-4 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
      >
        This VM no longer exists on its host. The last known data is shown.
      </p>

      <div class="mt-6 lg:grid lg:grid-cols-[11rem_minmax(0,1fr)] lg:gap-8">
        <nav
          id="vm-nav"
          aria-label="VM sections"
          class="mb-6 flex gap-1 overflow-x-auto lg:mb-0 lg:flex-col lg:overflow-visible"
        >
          <.link
            :for={{key, label} <- @nav}
            patch={~p"/vms/#{@agent_id}/#{@uuid}?tab=#{key}"}
            id={"vm-tab-#{key}"}
            aria-current={if @tab == key, do: "page"}
            class={[
              "whitespace-nowrap rounded-md px-3 py-1.5 text-sm font-medium transition",
              @tab == key && "bg-base-200 text-base-content",
              @tab != key && "text-base-content/65 hover:bg-base-200 hover:text-base-content"
            ]}
          >
            {label}
          </.link>
        </nav>
        <div class="min-w-0">
          <section :if={@console_session} id="vm-console-panel" class="mt-6">
            <div class="mb-2 flex items-center justify-between">
              <h2
                id="console-title"
                class="text-sm font-semibold uppercase tracking-wide text-base-content/65"
              >
                {if @console_kind == :serial, do: "Serial console", else: "Console"}
              </h2>
              <div class="flex items-center gap-2">
                <%!-- The window opens its own console, so this one is closed. --%>
                <a
                  :if={@console_kind == :vnc}
                  id="pop-out-console"
                  href={~p"/vms/#{@agent_id}/#{@uuid}/console"}
                  target="_blank"
                  rel="noopener"
                  phx-click="close_console"
                  class="rounded-md border border-base-300 px-2 py-1 text-sm hover:bg-base-200"
                >
                  Open in a new window
                </a>
                <button
                  type="button"
                  id="close-console"
                  phx-click="close_console"
                  class="rounded-md border border-base-300 px-2 py-1 text-sm hover:bg-base-200"
                >
                  Close
                </button>
              </div>
            </div>
            <%!-- Two elements, each with a literal phx-hook: LiveView only qualifies the name of a colocated
             hook (".Console") when the attribute is a literal, not an expression. --%>
            <div
              :if={@console_kind == :vnc}
              id={"vm-console-#{@console_session}"}
              phx-hook=".Console"
              phx-update="ignore"
              data-session={@console_session}
              class="overflow-hidden rounded-xl border border-base-300 bg-black"
            >
              <SvmmWeb.VmLive.ConsoleToolbar.console_toolbar />
              <div data-screen class="h-[32rem] w-full"></div>
            </div>
            <div
              :if={@console_kind == :serial}
              id={"vm-console-#{@console_session}"}
              phx-hook=".Serial"
              phx-update="ignore"
              data-session={@console_session}
              class="overflow-hidden rounded-xl border border-base-300 bg-black"
            >
              <div data-screen class="h-[32rem] w-full"></div>
            </div>
            <script :type={Phoenix.LiveView.ColocatedHook} name=".Console">
              import {connect, disconnect} from "@/js/vnc_console.js"

              export default {
                mounted() {
                  this.rfb = connect(this.el, this)
                  this.rfb.focus()
                },
                destroyed() {
                  disconnect(this)
                }
              }
            </script>
            <script :type={Phoenix.LiveView.ColocatedHook} name=".Serial">
              import {Terminal} from "@/vendor/xterm/xterm.mjs"
              import {FitAddon} from "@/vendor/xterm/addon-fit.mjs"

              export default {
                mounted() {
                  const proto = window.location.protocol === "https:" ? "wss" : "ws"
                  const session = encodeURIComponent(this.el.dataset.session)
                  // Same CSRF token as LiveView: the socket only sees the login session with it.
                  const csrf = encodeURIComponent(
                    document.querySelector("meta[name='csrf-token']").getAttribute("content")
                  )
                  const url = `${proto}://${window.location.host}/console/websocket?session=${session}&_csrf_token=${csrf}`

                  this.term = new Terminal({cursorBlink: true, convertEol: false, fontSize: 14})
                  this.fit = new FitAddon()
                  this.term.loadAddon(this.fit)
                  this.term.open(this.el.querySelector("[data-screen]"))
                  this.fit.fit()
                  this.onResize = () => this.fit.fit()
                  window.addEventListener("resize", this.onResize)

                  const encoder = new TextEncoder()
                  this.ws = new WebSocket(url, ["binary"])
                  this.ws.binaryType = "arraybuffer"
                  this.ws.onmessage = event => this.term.write(new Uint8Array(event.data))
                  this.ws.onclose = () => this.pushEvent("console_ended", {})
                  this.term.onData(data => {
                    if (this.ws && this.ws.readyState === WebSocket.OPEN) this.ws.send(encoder.encode(data))
                  })
                  this.term.focus()
                },
                destroyed() {
                  window.removeEventListener("resize", this.onResize)
                  if (this.ws) {
                    this.ws.onclose = null
                    this.ws.close()
                  }
                  if (this.term) this.term.dispose()
                }
              }
            </script>
          </section>

          <section
            :if={@tab == "summary"}
            id="vm-attention"
            aria-label="Needs attention"
            class="mb-4"
          >
            <p :if={@attention == []} id="attention-none" class="text-sm text-base-content/65">
              Nothing needs attention.
            </p>
            <ul :if={@attention != []} class="space-y-2">
              <li
                :for={item <- @attention}
                id={"attention-#{item.key}"}
                class="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
              >
                <span>{item.text}</span>
                <.link
                  :if={item.tab}
                  patch={~p"/vms/#{@agent_id}/#{@uuid}?tab=#{item.tab}"}
                  class="text-xs underline"
                >
                  {item.link}
                </.link>
              </li>
            </ul>
          </section>
          <dl
            :if={@tab == "summary"}
            class="grid gap-px overflow-hidden rounded-xl border border-base-300 bg-base-300 text-sm sm:grid-cols-2 lg:grid-cols-4"
            id="vm-summary"
          >
            <div class="bg-base-100 px-4 py-3">
              <dt class="text-xs text-base-content/65">Host</dt>
              <dd>
                <.link
                  :if={@vm.host_uuid}
                  navigate={~p"/hosts/#{@vm.host_uuid}"}
                  class="hover:underline"
                >
                  {@vm.host_name}
                </.link>
                <span :if={!@vm.host_uuid}>unknown</span>
              </dd>
            </div>
            <div class="bg-base-100 px-4 py-3">
              <dt class="text-xs text-base-content/65">Cluster</dt>
              <dd>{@vm.cluster_name}</dd>
            </div>
            <div id="vm-autostart" class="bg-base-100 px-4 py-3">
              <dt class="text-xs text-base-content/65">Autostart</dt>
              <dd>
                {tri_state(Map.get(@vm, :autostart))}
                <button
                  :if={
                    @operate? and @vm.alive? and not @removed? and Map.get(@vm, :persistent) != false and
                      not @pending?
                  }
                  type="button"
                  id="toggle-autostart"
                  phx-click="autostart"
                  phx-value-autostart={to_string(Map.get(@vm, :autostart) != true)}
                  class="ml-2 rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
                >
                  {if Map.get(@vm, :autostart) == true, do: "Turn off", else: "Turn on"}
                </button>
              </dd>
            </div>
            <div id="vm-persistent" class="bg-base-100 px-4 py-3">
              <dt class="text-xs text-base-content/65">Definition</dt>
              <dd>{persistence_text(Map.get(@vm, :persistent))}</dd>
            </div>
            <div id="vm-placement" class="bg-base-100 px-4 py-3">
              <dt class="text-xs text-base-content/65">Placement</dt>
              <dd>{placement_text(@vm.xml)}</dd>
            </div>
            <div id="vm-origin" class="bg-base-100 px-4 py-3">
              <dt class="text-xs text-base-content/65">Origin</dt>
              <dd>
                {origin_text(@vm)}
                <button
                  :if={
                    @vm.origin == :external and @operate? and @vm.cluster_id != nil and not @removed?
                  }
                  type="button"
                  id="adopt-vm"
                  phx-click="adopt"
                  class="ml-2 rounded-md border border-primary/40 px-2 py-0.5 text-xs text-primary hover:bg-primary/10"
                >
                  Adopt
                </button>
                <button
                  :if={@vm.origin_source == :adopted and @operate? and not @removed?}
                  type="button"
                  id="unadopt-vm"
                  phx-click="unadopt"
                  data-confirm="Stop managing this VM? It becomes external again."
                  class="ml-2 rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
                >
                  Stop managing
                </button>
                <span
                  :if={@vm.origin == :external and @vm.cluster_id == nil}
                  class="ml-2 text-xs text-base-content/65"
                >
                  (the host is in no cluster: put it in one to adopt the VM)
                </span>
              </dd>
            </div>
            <div class="bg-base-100 px-4 py-3">
              <dt class="text-xs text-base-content/65">Connection</dt>
              <dd><.connection_badge type={@vm.connection_type} /></dd>
            </div>
            <div class="bg-base-100 px-4 py-3">
              <dt class="text-xs text-base-content/65">vCPU / memory</dt>
              <dd>{@vm.vcpus} / {Format.bytes(@vm.memory_bytes)}</dd>
            </div>
          </dl>

          <section
            :if={@tab == "summary" and @vm.alive? and @vm.effective_state in [:running, :blocked]}
            id="vm-usage"
            class="mt-4 grid gap-4 sm:grid-cols-2"
            aria-label="Usage"
          >
            <.usage_bar
              id="usage-memory"
              label="Memory"
              percent={memory_percent(@vm.usage)}
              detail={memory_detail(@vm.usage)}
            />
            <.usage_bar
              id="usage-cpu"
              label="CPU"
              percent={@vm.usage && @vm.usage.cpu_percent}
              detail={cpu_detail(@vm.usage, @vm.vcpus)}
            />
          </section>

          <p :if={@tab == "summary" and !@vm.alive?} class="mt-3 text-sm text-base-content/65">
            {Svmm.VmActions.away(@vm)}. Power state is unknown; the XML on the Advanced page is the last one reported.
          </p>

          <section :if={@tab == "summary"} id="vm-overview" class="mt-6 grid gap-4 lg:grid-cols-2">
            <div id="overview-disks">
              <h2 class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65">
                Disks
              </h2>
              <p
                :if={@devices == :error or overview_disks(@devices) == []}
                class="text-sm text-base-content/65"
              >
                No disks.
              </p>
              <ul
                :if={@devices != :error}
                class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm"
              >
                <li :for={d <- overview_disks(@devices)} class="px-4 py-2">
                  <span class="font-mono text-xs">{d.target}</span>
                  <span class="ml-2 font-mono text-xs text-base-content/70">{blank_text(d.source)}</span>
                </li>
              </ul>
            </div>
            <div id="overview-nics">
              <h2 class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65">
                Network
              </h2>
              <p
                :if={@devices == :error or overview_nics(@devices) == []}
                class="text-sm text-base-content/65"
              >
                No network interfaces.
              </p>
              <ul
                :if={@devices != :error}
                class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm"
              >
                <li :for={n <- overview_nics(@devices)} class="px-4 py-2">
                  <span class="font-mono text-xs">{n.mac}</span>
                  <span class="ml-2 text-base-content/70">{n.source} ({n.model})</span>
                </li>
              </ul>
            </div>
            <div id="overview-boot" class="lg:col-span-2 text-sm">
              <span class="text-base-content/65">Boots from</span>
              {@boot_summary}
              <.link
                :if={@manage? and @vm.alive? and not @removed?}
                patch={~p"/vms/#{@agent_id}/#{@uuid}?tab=options&edit=settings"}
                id="change-boot-order"
                class="ml-2 text-xs underline"
              >
                Change the boot order
              </.link>
            </div>
          </section>

          <section :if={@tab == "options"} class="mt-8" aria-labelledby="settings-title">
            <h2
              id="settings-title"
              class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
            >
              Settings
              <button
                :if={@manage? and @vm.alive? and not @removed? and not @editing_settings?}
                type="button"
                id="edit-settings"
                phx-click="ask_settings"
                class="ml-2 rounded-md border border-primary/40 px-2 py-0.5 text-xs font-normal normal-case tracking-normal text-primary hover:bg-primary/10"
              >
                Edit settings and boot order
              </button>
            </h2>
            <.form
              :if={@editing_settings?}
              for={@settings_form}
              id="settings-form"
              phx-submit="save_settings"
              class="mb-4 rounded-lg border border-base-300 bg-base-200/50 px-4 py-3 text-sm"
            >
              <input type="hidden" name="settings[current_name]" value={@vm.name} />
              <div class="grid gap-3 sm:grid-cols-2">
                <.input field={@settings_form[:name]} id="settings-name" label="Name" />
                <.input
                  field={@settings_form[:memory_mib]}
                  id="settings-memory"
                  type="number"
                  label="Memory (MiB)"
                />
                <.input
                  field={@settings_form[:vcpus]}
                  id="settings-vcpus"
                  type="number"
                  label="vCPUs"
                />
                <.input
                  field={@settings_form[:firmware]}
                  id="settings-firmware"
                  type="select"
                  label="Firmware"
                  options={[{"BIOS", "bios"}, {"UEFI", "uefi"}]}
                />
                <.input
                  field={@settings_form[:secure_boot]}
                  id="settings-secure-boot"
                  type="select"
                  label="Secure boot (UEFI)"
                  options={[{"Off", "false"}, {"On", "true"}]}
                />
              </div>
              <fieldset :if={@settings_form[:boot_by_device].value != "true"} class="mt-3">
                <legend class="font-medium">Boot order</legend>
                <div class="grid gap-3 sm:grid-cols-3">
                  <.input
                    :for={i <- 1..3}
                    field={@settings_form[String.to_atom("boot#{i}")]}
                    id={"settings-boot#{i}"}
                    type="select"
                    label={"#{i}."}
                    options={[
                      {"(none)", ""},
                      {"Disk", "hd"},
                      {"CD-ROM", "cdrom"},
                      {"Network", "network"},
                      {"Floppy", "fd"}
                    ]}
                  />
                </div>
              </fieldset>
              <fieldset :if={length(@boot_choices) > 1} class="mt-3">
                <legend class="font-medium">Boot order by device</legend>
                <p class="text-sm text-base-content/65">
                  Boots from these disks and network interfaces in this order. It replaces the order
                  above; leave it empty to keep the order as it is. The devices you do not list are
                  tried after the listed ones, so the VM still starts when a listed device is gone.
                  <span :if={@settings_form[:boot_by_device].value == "true"}>
                    This VM's order is set on its devices.
                  </span>
                </p>
                <div class="grid gap-3 sm:grid-cols-3">
                  <.input
                    :for={i <- 1..@device_slots}
                    field={@settings_form[String.to_atom("bootdev#{i}")]}
                    id={"settings-bootdev#{i}"}
                    type="select"
                    label={"#{i}."}
                    options={@boot_choices}
                  />
                </div>
              </fieldset>
              <details
                id="settings-tuning"
                phx-mounted={JS.ignore_attributes(["open"])}
                class="mt-3 rounded-lg border border-base-300 p-3"
              >
                <summary class="cursor-pointer font-medium">
                  Tuning: pinning, topology, NUMA, huge pages, vhostmd
                </summary>
                <p class="mt-2 text-xs text-base-content/70">
                  What you save here replaces all of the VM's tuning. Pinning, huge pages and locked
                  memory need a system libvirt connection; the agent checks the CPUs, nodes and huge page
                  size against the host. Huge pages and locked memory are taken from the host when the VM
                  starts.
                </p>
                <div class="grid gap-x-4 sm:grid-cols-3">
                  <.input
                    field={@settings_form[:t_sockets]}
                    id="settings-t-sockets"
                    type="number"
                    min="0"
                    label="Sockets"
                  />
                  <.input
                    field={@settings_form[:t_cores]}
                    id="settings-t-cores"
                    type="number"
                    min="0"
                    label="Cores per socket"
                  />
                  <.input
                    field={@settings_form[:t_threads]}
                    id="settings-t-threads"
                    type="number"
                    min="0"
                    label="Threads per core"
                  />
                </div>
                <div class="grid gap-x-4 sm:grid-cols-2">
                  <.input
                    field={@settings_form[:t_vcpu_pins]}
                    id="settings-t-vcpu-pins"
                    label="vCPU pins (vCPU=host CPUs; ...)"
                    placeholder="0=4; 1=5; 2=6-7"
                  />
                  <.input
                    field={@settings_form[:t_emulator_cpus]}
                    id="settings-t-emulator-cpus"
                    label="Emulator threads on host CPUs"
                    placeholder="0-1"
                  />
                  <.input
                    field={@settings_form[:t_iothreads]}
                    id="settings-t-iothreads"
                    type="number"
                    min="0"
                    label="I/O threads"
                  />
                  <.input
                    field={@settings_form[:t_iothread_pins]}
                    id="settings-t-iothread-pins"
                    label="I/O thread pins (thread=host CPUs; ...)"
                    placeholder="1=2; 2=3"
                  />
                  <.input
                    field={@settings_form[:t_numa]}
                    id="settings-t-numa"
                    label="NUMA cells (cell=vCPUs/MiB[/host node]; ...)"
                    placeholder="0=0-3/16384/0; 1=4-7/16384/1"
                  />
                  <.input
                    field={@settings_form[:t_hugepage_kib]}
                    id="settings-t-hugepages"
                    type="select"
                    label="Huge pages"
                    options={[{"None", "0"}, {"2 MiB", "2048"}, {"1 GiB", "1048576"}]}
                  />
                </div>
                <.input
                  field={@settings_form[:t_locked_memory]}
                  id="settings-t-locked"
                  type="checkbox"
                  label="Lock memory in RAM"
                />
                <.input
                  field={@settings_form[:t_no_balloon]}
                  id="settings-t-no-balloon"
                  type="checkbox"
                  label="No memory balloon"
                />
                <.input
                  field={@settings_form[:t_cache]}
                  id="settings-t-cache"
                  type="checkbox"
                  label="Show the guest the host cache topology"
                />
                <.input
                  field={@settings_form[:t_vhostmd]}
                  id="settings-t-vhostmd"
                  type="checkbox"
                  label="vhostmd channel (host metrics for SAP)"
                />
              </details>
              <p class="mt-2 text-xs text-base-content/70">
                Saved in the VM's definition. A running VM keeps what it runs until it is restarted; a new
                name or firmware needs the VM shut off.
              </p>
              <div class="mt-3 flex gap-2">
                <button
                  type="submit"
                  id="save-settings"
                  class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
                >
                  Save
                </button>
                <button
                  type="button"
                  id="cancel-settings"
                  phx-click="cancel_settings"
                  class="rounded-md border border-base-300 px-3 py-1 text-sm hover:bg-base-200"
                >
                  Cancel
                </button>
              </div>
            </.form>
            <div
              :if={@pending_changes != []}
              id="pending-changes"
              class="mb-3 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
            >
              <p class="font-medium">Changes pending until the VM restarts</p>
              <ul class="mt-1 list-disc pl-5 text-xs">
                <li :for={d <- @pending_changes} id={"pending-#{d.key}"}>
                  {d.label}: {blank_text(d.live)} now, {blank_text(d.saved)} after the restart
                </li>
              </ul>
            </div>
            <p :if={@settings_rows == []} id="settings-empty" class="text-sm text-base-content/65">
              The definition of this VM could not be read.
            </p>
            <div
              :if={@settings_rows != []}
              class="overflow-x-auto rounded-xl border border-base-300"
            >
              <table class="w-full text-sm" id="vm-settings">
                <tbody class="divide-y divide-base-300">
                  <tr :for={{key, label, value} <- @settings_rows} id={"setting-#{key}"}>
                    <th class="w-1/3 px-4 py-2 text-left font-normal text-base-content/65">
                      {label}
                    </th>
                    <td class="px-4 py-2">{blank_text(value)}</td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>

          <section :if={@tab == "snapshots"} class="mt-8" aria-labelledby="snapshots-title">
            <h2
              id="snapshots-title"
              class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
            >
              Snapshots (<span id="snapshots-count">{length(@snapshots)}</span>)
            </h2>
            <p
              :if={@snapshot_block}
              id="snapshots-blocked"
              class="mb-3 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
            >
              {@snapshot_block}
            </p>
            <.form
              :if={@operate? and @vm.alive? and not @removed?}
              for={@snapshot_form}
              id="snapshot-form"
              phx-submit="snapshot_create"
              class="mb-4 grid gap-3 rounded-xl border border-base-300 p-4 sm:grid-cols-2"
            >
              <.input field={@snapshot_form[:name]} type="text" label="Name (optional)" />
              <.input field={@snapshot_form[:description]} type="text" label="Description" />
              <.input
                field={@snapshot_form[:kind]}
                type="select"
                label="Kind"
                options={
                  [{"Internal (inside the qcow2 disks)", "internal"}] ++
                    if(@external_block, do: [], else: [{"External (overlay files)", "external"}])
                }
              />
              <div class="flex flex-wrap items-end gap-4">
                <.input
                  :if={Svmm.VmActions.running?(@vm)}
                  field={@snapshot_form[:memory]}
                  type="checkbox"
                  label="Include memory"
                />
                <.input field={@snapshot_form[:quiesce]} type="checkbox" label="Quiesce the guest" />
              </div>
              <p
                :if={@external_block && !@snapshot_block}
                id="external-snapshots-blocked"
                class="text-xs text-base-content/65 sm:col-span-2"
              >
                External snapshots are not offered: {@external_block}
              </p>
              <div class="sm:col-span-2">
                <button
                  type="submit"
                  id="take-snapshot"
                  disabled={@snapshot_block != nil or @pending?}
                  title={@snapshot_block}
                  class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content disabled:opacity-50"
                >
                  Take snapshot
                </button>
              </div>
            </.form>
            <.empty_state :if={@snapshots == []} id="snapshots-empty" message="No snapshots." />
            <div :if={@snapshots != []} class="overflow-x-auto rounded-xl border border-base-300">
              <table class="w-full text-sm" id="vm-snapshots">
                <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
                  <tr>
                    <th class="px-4 py-2">Name</th>
                    <th class="px-4 py-2">Parent</th>
                    <th class="px-4 py-2">State</th>
                    <th class="px-4 py-2">Kind</th>
                    <th class="px-4 py-2">Created</th>
                    <th :if={@operate?} class="px-4 py-2">Actions</th>
                  </tr>
                </thead>
                <tbody class="divide-y divide-base-300">
                  <tr :for={s <- @snapshots} id={"snapshot-#{sid(s.name)}"}>
                    <td class="px-4 py-2 font-medium">
                      {s.name}
                      <span
                        :if={s.current}
                        class="ml-1 rounded-full bg-success/15 px-2 py-0.5 text-xs text-success"
                      >
                        current
                      </span>
                      <span :if={s.description != ""} class="block text-xs text-base-content/65">
                        {s.description}
                      </span>
                    </td>
                    <td class="px-4 py-2">{blank_text(s.parent)}</td>
                    <td class="px-4 py-2">
                      {blank_text(s.state)}{if s.memory, do: " (with memory)"}
                    </td>
                    <td class="px-4 py-2">{blank_text(s.kind)}</td>
                    <td class="px-4 py-2">
                      {if s.created_at, do: Format.ago(s.created_at, @now), else: "-"}
                    </td>
                    <td :if={@operate?} class="px-4 py-2">
                      <span
                        :if={s.kind == "external"}
                        id={"snapshot-#{sid(s.name)}-external"}
                        class="block text-xs text-base-content/65"
                      >
                        external: revert and delete need the VM shut off
                      </span>
                      <div
                        :if={@vm.alive? and not @removed?}
                        class="flex flex-wrap items-center gap-2"
                      >
                        <.form
                          for={to_form(%{"name" => s.name, "start" => "false"}, as: :revert)}
                          id={"revert-#{sid(s.name)}"}
                          phx-submit="snapshot_revert"
                          class="flex items-center gap-2"
                        >
                          <input type="hidden" name="revert[name]" value={s.name} />
                          <input type="hidden" name="revert[start]" value="false" />
                          <label class="flex items-center gap-1 text-xs">
                            <input
                              type="checkbox"
                              name="revert[start]"
                              value="true"
                              id={"revert-#{sid(s.name)}-start"}
                            /> start
                          </label>
                          <button
                            type="submit"
                            id={"revert-#{sid(s.name)}-button"}
                            disabled={@snapshot_block != nil or @pending?}
                            title={@snapshot_block}
                            data-confirm={"Revert to #{s.name}? The VM's current state and any unsaved data are lost."}
                            class="rounded-md border border-warning/50 px-2 py-0.5 text-xs hover:bg-warning/10 disabled:opacity-50"
                          >
                            Revert
                          </button>
                        </.form>
                        <.form
                          for={to_form(%{"name" => s.name, "with_children" => "false"}, as: :remove)}
                          id={"delete-snapshot-#{sid(s.name)}"}
                          phx-submit="snapshot_delete"
                          class="flex items-center gap-2"
                        >
                          <input type="hidden" name="remove[name]" value={s.name} />
                          <input type="hidden" name="remove[with_children]" value="false" />
                          <label
                            :if={Enum.any?(@snapshots, &(&1.parent == s.name))}
                            class="flex items-center gap-1 text-xs"
                          >
                            <input
                              type="checkbox"
                              name="remove[with_children]"
                              value="true"
                              id={"delete-snapshot-#{sid(s.name)}-children"}
                            /> with children
                          </label>
                          <button
                            type="submit"
                            id={"delete-snapshot-#{sid(s.name)}-button"}
                            disabled={@snapshot_block != nil or @pending?}
                            title={@snapshot_block}
                            data-confirm={"Delete the snapshot #{s.name}? It cannot be recovered."}
                            class="rounded-md border border-error/50 px-2 py-0.5 text-xs text-error hover:bg-error/10 disabled:opacity-50"
                          >
                            Delete
                          </button>
                        </.form>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>

          <section :if={@tab == "hardware"} class="mt-8" aria-labelledby="devices-title">
            <h2
              id="devices-title"
              class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
            >
              Disks
            </h2>
            <p :if={@devices == :error} id="devices-error" class="text-sm text-base-content/65">
              The VM's XML could not be read, so its devices are not listed.
            </p>
            <.disks_table :if={@devices != :error} id="vm-disks" disks={@devices.disks} />

            <div :if={@devices != :error and cdroms(@devices) != []} id="vm-cdroms" class="mt-4">
              <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/65">
                CD-ROM
              </h3>
              <div
                :for={drive <- cdroms(@devices)}
                id={"cdrom-#{media_id(drive.target)}"}
                class="mb-2 rounded-lg border border-base-300 px-4 py-2 text-sm"
              >
                <div class="flex flex-wrap items-center justify-between gap-2">
                  <span>
                    <span class="font-mono text-xs">{drive.target}</span>
                    <span :if={drive.source != ""} class="ml-2 font-mono text-xs">{drive.source}</span>
                    <span :if={drive.source == ""} class="ml-2 text-base-content/65">empty</span>
                  </span>
                  <button
                    :if={drive.source != "" and @vm.alive? and @operate?}
                    type="button"
                    id={"cdrom-#{media_id(drive.target)}-eject"}
                    phx-click="change_media"
                    phx-value-target={drive.target}
                    phx-value-path=""
                    class="rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
                  >
                    Eject
                  </button>
                </div>
                <.form
                  :if={@vm.alive? and @operate?}
                  for={to_form(%{"target" => drive.target, "path" => ""}, as: :media)}
                  id={"cdrom-#{media_id(drive.target)}-form"}
                  phx-submit="change_media"
                  class="mt-2 flex flex-wrap items-center gap-2"
                >
                  <input type="hidden" name="media[target]" value={drive.target} />
                  <input
                    type="text"
                    name="media[path]"
                    id={"cdrom-#{media_id(drive.target)}-path"}
                    list="cdrom-images"
                    placeholder="/var/lib/libvirt/images/install.iso"
                    autocomplete="off"
                    class="min-w-64 flex-1 rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono text-xs"
                  />
                  <button
                    type="submit"
                    id={"cdrom-#{media_id(drive.target)}-insert"}
                    class="rounded-md border border-primary/40 px-2 py-1 text-xs text-primary hover:bg-primary/10"
                  >
                    Insert
                  </button>
                </.form>
              </div>
              <datalist id="cdrom-images">
                <option :for={path <- @iso_images} value={path} />
              </datalist>
              <p class="text-xs text-base-content/65">
                Applies to the running VM and to its saved definition. Images listed come from the
                storage pools you opened on the host page.
              </p>
            </div>

            <.disk_rows
              :if={@devices != :error and @operate? and @vm.alive? and @device_opts.disk?}
              id="vm-disk-rows"
              disks={@devices.disks}
              running={running?(@vm)}
            />
            <.disk_add
              :if={@devices != :error and @operate? and @vm.alive? and @device_opts.disk?}
              id="vm-disk-add"
              buses={attachable_buses(@device_opts.buses, running?(@vm))}
              formats={@device_opts.formats}
              pools={@device_opts.pools}
            />

            <h2
              :if={@devices != :error}
              class="mb-2 mt-6 text-sm font-semibold uppercase tracking-wide text-base-content/65"
            >
              Shared directories
            </h2>
            <.filesystems_table
              :if={@devices != :error}
              id="vm-shares"
              filesystems={@devices.filesystems}
              manage={@operate? and @vm.alive? and @device_opts.share?}
              running={running?(@vm)}
            />
            <p
              :if={@devices != :error and not @device_opts.share?}
              id="vm-shares-reason"
              class="mt-2 text-xs text-base-content/65"
            >
              {@device_opts.share_reason}
            </p>

            <h2
              :if={@devices != :error}
              class="mb-2 mt-6 text-sm font-semibold uppercase tracking-wide text-base-content/65"
            >
              Network interfaces
            </h2>
            <.interfaces_table
              :if={@devices != :error}
              id="vm-interfaces"
              interfaces={@devices.interfaces}
              addresses={@addresses}
              manage={@vm.alive? and not @removed? and @operate?}
              add_form={@nic_form}
              sources={@nic_sources}
            />
          </section>

          <section :if={@tab == "summary"} class="mt-8" aria-labelledby="commands-title">
            <h2
              id="commands-title"
              class="mb-2 text-sm font-semibold uppercase tracking-wide text-base-content/65"
            >
              Recent actions
            </h2>
            <ul
              id="vm-commands"
              phx-update="stream"
              class="divide-y divide-base-300 rounded-xl border border-base-300 text-sm"
            >
              <li id="vm-commands-empty" class="hidden px-4 py-3 text-base-content/65 only:block">
                No actions sent to this VM yet.
              </li>
              <li
                :for={{id, cmd} <- @streams.commands}
                id={id}
                data-status={cmd.status}
                class="flex flex-wrap items-center justify-between gap-2 px-4 py-2"
              >
                <div>
                  <span class="font-medium">{action_label(cmd)}</span>
                  <span :if={failure_text(cmd)} class="ml-2 text-base-content/70">
                    {failure_text(cmd)}
                  </span>
                  <.command_progress
                    :if={cmd.status == :pending}
                    id={"#{id}-progress"}
                    progress={cmd.progress}
                  />
                </div>
                <div class="flex items-center gap-3 text-xs text-base-content/65">
                  <span>{Format.ago(cmd.sent_at, @now)}</span>
                  <span class={[
                    "inline-flex rounded-full px-2 py-0.5 font-medium",
                    status_class(cmd.status)
                  ]}>
                    {status_label(cmd.status)}
                  </span>
                </div>
              </li>
            </ul>
          </section>

          <section :if={@tab == "advanced"} class="mt-8" aria-labelledby="xml-title">
            <div class="mb-2 flex items-center justify-between">
              <h2
                id="xml-title"
                class="text-sm font-semibold uppercase tracking-wide text-base-content/65"
              >
                Raw XML
              </h2>
              <div class="flex items-center gap-3 text-xs text-base-content/65">
                <span id="xml-updated">updated {Format.ago(@vm.updated_at, @now)}</span>
                <button
                  :if={@vm.alive? and @operate? and !@editing?}
                  type="button"
                  id="edit-xml"
                  phx-click="edit_xml"
                  class="rounded-md border border-primary/40 px-2 py-1 text-sm text-primary hover:bg-primary/10"
                >
                  Edit
                </button>
                <button
                  type="button"
                  id="copy-xml"
                  phx-click={JS.dispatch("phx:copy", to: "#vm-xml")}
                  class="rounded-md border border-base-300 px-2 py-1 text-sm hover:bg-base-200"
                >
                  Copy
                </button>
              </div>
            </div>
            <.form :if={@editing?} for={@edit_form} id="xml-edit-form" phx-submit="save_xml">
              <p
                :if={@edit_error}
                id="xml-edit-error"
                class="mb-2 rounded-lg border border-error/40 bg-error/10 px-4 py-2 text-sm"
              >
                {@edit_error}
              </p>
              <.input
                field={@edit_form[:xml]}
                type="textarea"
                rows="24"
                class="w-full textarea font-mono text-xs"
                spellcheck="false"
                disabled={@edit_command != nil}
              />
              <p class="text-xs text-base-content/65">
                This is the VM's saved definition. Libvirt applies a change the next time the VM starts.
                Name and UUID must stay as they are.
              </p>
              <div class="mt-2 flex gap-2">
                <button
                  type="submit"
                  id="save-xml"
                  disabled={@edit_command != nil}
                  class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content disabled:opacity-50"
                >
                  {if @edit_command, do: "Saving...", else: "Save"}
                </button>
                <button
                  type="button"
                  id="cancel-edit"
                  phx-click="cancel_edit"
                  class="rounded-md border border-base-300 px-3 py-1 text-sm hover:bg-base-200"
                >
                  Cancel
                </button>
              </div>
            </.form>
            <pre
              :if={!@editing?}
              id="vm-xml"
              class="max-h-[40rem] overflow-auto rounded-xl border border-base-300 bg-base-200/40 p-4 font-mono text-xs leading-relaxed"
            ><code>{XmlHighlight.to_safe_html(@vm.xml)}</code></pre>
            <p :if={@vm.xml in [nil, ""]} class="mt-2 text-sm text-base-content/65">
              The agent did not report any XML for this VM.
            </p>
          </section>

          <details
            :if={@tab == "advanced" and @operate? and @vm.alive? and not @removed?}
            id="vm-advanced"
            phx-mounted={JS.ignore_attributes(["open"])}
            class="mt-8 rounded-xl border border-error/30 p-4"
          >
            <summary class="cursor-pointer text-sm font-semibold">Advanced</summary>
            <div class="mt-3 text-sm">
              <h3 class="font-medium">Remove definition (undefine)</h3>
              <p class="mt-1 text-base-content/70">
                Removes the VM from libvirt only: its disks and files stay on the host, and SVMM
                forgets the VM. It cannot be started again until it is defined anew. To delete the
                VM and its disks use Delete. The VM must be shut off.
              </p>
              <.form
                for={@undefine_form}
                id="undefine-form"
                phx-submit="undefine"
                class="mt-3 grid gap-3 sm:grid-cols-2"
              >
                <.input
                  field={@undefine_form[:confirm]}
                  type="text"
                  label={"Type #{@vm.name} to confirm"}
                  autocomplete="off"
                />
                <div class="flex flex-wrap items-end gap-4">
                  <.input field={@undefine_form[:remove_nvram]} type="checkbox" label="Remove NVRAM" />
                  <.input
                    field={@undefine_form[:remove_snapshot_metadata]}
                    type="checkbox"
                    label="Remove snapshot metadata"
                  />
                </div>
                <div class="sm:col-span-2">
                  <button
                    type="submit"
                    id="undefine-vm"
                    disabled={@pending? or @vm.effective_state != :shutoff}
                    data-confirm={"Remove the definition of #{@vm.name}? The VM disappears from libvirt; its disks stay."}
                    class="rounded-md border border-error/50 px-3 py-1 text-sm text-error hover:bg-error/10 disabled:opacity-50"
                  >
                    Remove definition
                  </button>
                  <span
                    :if={@vm.effective_state != :shutoff}
                    class="ml-2 text-xs text-base-content/65"
                  >
                    Shut the VM off first.
                  </span>
                </div>
              </.form>
            </div>
          </details>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
