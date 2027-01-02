defmodule SvmmWeb.VmLive.New do
  @moduledoc """
  Create a VM, either from options (the agent builds the libvirt XML, like Cockpit's
  "Create VM" dialog) or from raw libvirt XML.

  The form goes to the scheduler (`SvmmScheduler.create_vm/2`), which picks the host
  unless one is chosen here. The page then follows the command on
  `Svmm.Agents.Commands.topic/0`: while it is pending the form is locked; on success the
  page waits for the VM to show up in the inventory and opens it; on failure it shows
  the agent's error and lets the operator correct the form.
  """
  use SvmmWeb, :live_view

  alias Svmm.Agents.{Commands, VmSpec}
  alias Svmm.Inventory
  alias SvmmWeb.VmLive.XmlTemplate
  import SvmmWeb.CommandComponents, only: [command_progress: 1]

  @mib 1_048_576
  @gib 1_073_741_824
  # How long to wait for a created VM to appear in the inventory.
  @wait_ms 500
  @wait_tries 20

  @defaults %{
    "tab" => "options",
    "name" => "",
    "memory_mib" => "2048",
    "vcpus" => "2",
    "disk_kind" => "new_qcow2",
    "disk_size_gib" => "20",
    "pool" => "",
    "disk_path" => "",
    "source_kind" => "iso",
    "source_path" => "",
    "firmware" => "bios",
    "network" => "",
    "os_variant" => "",
    "vnc" => "true",
    "serial" => "true",
    "t_sockets" => "",
    "t_cores" => "",
    "t_threads" => "",
    "t_vcpu_pins" => "",
    "t_emulator_cpus" => "",
    "t_iothreads" => "",
    "t_hugepage_kib" => "0",
    "t_locked_memory" => "false",
    "t_no_balloon" => "false",
    "t_cache" => "false",
    "t_vhostmd" => "false",
    "xml" => "",
    "host" => "",
    "start" => "true"
  }

  @impl true
  def mount(params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Svmm.PubSub, Commands.topic())

    {:ok,
     socket
     |> assign(
       page_title: "Create VM",
       command: nil,
       # The commands that timed out: their results may still come, also during a retry.
       late: [],
       created: nil,
       failure: nil,
       error: nil,
       progress: nil
     )
     |> assign(tries: 0, synced: %{options: nil, xml: ""})
     |> assign(form_locked?: false, confirm_unlock?: false)
     |> load_hosts()
     |> prefill_host(params["host"])}
  end

  # `/vms/new?host=UUID` (the Create VM button of a host page) comes with that host chosen.
  defp prefill_host(socket, uuid) do
    known? = Enum.any?(socket.assigns.hosts, &(&1.uuid == uuid))
    assign_form(socket, if(known?, do: %{@defaults | "host" => uuid}, else: @defaults), [])
  end

  @impl true
  def handle_info(:reload, socket), do: {:noreply, load_hosts(socket)}

  def handle_info({:command_updated, %{id: id} = record}, socket) do
    if id == socket.assigns.command or id in socket.assigns.late do
      {:noreply, command_update(socket, record)}
    else
      {:noreply, socket}
    end
  end

  # Polls the inventory for the VM the agent says it defined.
  def handle_info(:await_vm, %{assigns: %{created: %{agent_id: agent, uuid: uuid}}} = socket) do
    cond do
      Inventory.get_vm(agent, uuid) ->
        {:noreply, push_navigate(socket, to: ~p"/vms/#{agent}/#{uuid}")}

      socket.assigns.tries >= @wait_tries ->
        {:noreply,
         socket
         |> put_flash(:info, "The VM was created; it has not been reported yet.")
         |> push_navigate(to: ~p"/vms")}

      true ->
        Process.send_after(self(), :await_vm, @wait_ms)
        {:noreply, update(socket, :tries, &(&1 + 1))}
    end
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  defp command_update(socket, %{status: :ok, agent_id: agent} = record) do
    # A late one takes the page over from the failure it showed and from a retry.
    socket = assign(socket, command: record.id, late: [], failure: nil, error: nil, progress: nil)

    case get_in(record, [:result, :data, "vm_uuid"]) do
      uuid when is_binary(uuid) ->
        send(self(), :await_vm)
        assign(socket, created: %{agent_id: agent, uuid: uuid}, tries: 0)

      _ ->
        # An agent that does not say which VM it made: the list will show it.
        push_navigate(socket, to: ~p"/vms")
    end
  end

  defp command_update(socket, %{status: status, agent_id: agent} = record)
       when status in [:error, :timeout] do
    # A VM that was defined but would not start exists: say so and link to it.
    existing =
      case get_in(record, [:result, :data, "vm_uuid"]) do
        uuid when is_binary(uuid) -> %{agent_id: agent, uuid: uuid}
        _ -> nil
      end

    %{command: command, late: late} = socket.assigns

    assign(socket,
      command: if(command != record.id, do: command),
      late: if(status == :timeout, do: [record.id | late], else: late -- [record.id]),
      failure: %{text: failure_text(record), existing: existing}
    )
  end

  # The agent reports how far a long creation has got (copying the template disk).
  defp command_update(socket, %{status: :pending, progress: progress}),
    do: assign(socket, :progress, progress)

  defp command_update(socket, _pending), do: socket

  @impl true
  def handle_event("validate", %{"vm" => params}, socket) do
    {:noreply, assign_form(socket, Map.merge(socket.assigns.params, params), [])}
  end

  # The Options and the XML are two views of one VM. Switching tabs carries what changed on
  # the side being left over to the other: the options write the XML, the XML fills the
  # options (the fields it states). `synced` remembers what each side looked like at the last
  # switch, to know which side moved.
  def handle_event("tab", %{"tab" => tab}, socket) when tab in ~w(options xml) do
    params = Map.put(socket.assigns.params, "tab", tab)
    {params, synced, notice} = sync(tab, params, socket.assigns.synced)

    socket =
      socket
      |> assign(synced: synced, confirm_unlock?: false)
      |> assign(form_locked?: tab == "options" and customised?(params))
      |> then(&if(notice, do: put_flash(&1, :error, notice), else: &1))

    {:noreply, assign_form(socket, params, [])}
  end

  def handle_event("ask_unlock", _params, socket),
    do: {:noreply, assign(socket, confirm_unlock?: true)}

  def handle_event("cancel_unlock", _params, socket),
    do: {:noreply, assign(socket, confirm_unlock?: false)}

  def handle_event("unlock", _params, socket),
    do: {:noreply, assign(socket, confirm_unlock?: false, form_locked?: false)}

  def handle_event("create", %{"vm" => submitted}, socket) do
    # The browser marks inputs nobody touched with "_unused_<name>", and an input with that
    # mark hides its errors. A submit is the moment to show them all.
    params =
      socket.assigns.params |> Map.merge(submitted) |> Map.reject(&unused?/1)

    create(assign(socket, failure: nil, error: nil), params)
  end

  # A create already under way is not started twice.
  defp create(%{assigns: %{command: command}} = socket, _params) when command != nil,
    do: {:noreply, socket}

  defp create(socket, params) do
    refused = gate_errors(params, socket.assigns.hosts)

    # A locked form is a picture of the XML, so the XML is what gets created.
    case source(if(socket.assigns.form_locked?, do: %{params | "tab" => "xml"}, else: params))
         |> admin_for_xml(socket.assigns.principal) do
      {:ok, source} when refused == [] -> {:noreply, submit(socket, params, source)}
      {:ok, _source} -> {:noreply, assign_form(socket, params, refused)}
      {:error, errors} -> {:noreply, assign_form(socket, params, errors ++ refused)}
    end
  end

  defp raw_xml_error(xml) do
    case Svmm.Xml.check_raw(xml) do
      :ok -> nil
      {:error, message} -> message
    end
  end

  # Hand-written XML can attach host disks and directories to a VM: an administrator's tool.
  defp admin_for_xml({:ok, {:xml, _}} = result, principal) do
    if Svmm.Auth.Policy.allowed?(principal, :admin),
      do: result,
      else: {:error, [xml: "Only an administrator can create a VM from XML."]}
  end

  defp admin_for_xml(result, _principal), do: result

  @option_keys ~w(name memory_mib vcpus disk_kind disk_size_gib disk_path source_kind source_path network vnc serial)

  defp options(params), do: Map.take(params, @option_keys)

  # XML that is not what the form would make: it holds something the form cannot show.
  defp customised?(params) do
    xml = String.trim(params["xml"] || "")
    xml != "" and xml != String.trim(XmlTemplate.build(params))
  end

  defp sync("xml", params, synced) do
    # Options changed (or there is no XML yet): the XML is made from them. XML that was
    # edited and whose options did not change is kept as it is.
    if String.trim(params["xml"] || "") == "" or options(params) != synced.options do
      xml = XmlTemplate.build(params)
      {Map.put(params, "xml", xml), %{options: options(params), xml: xml}, nil}
    else
      {params, synced, nil}
    end
  end

  defp sync("options", params, synced) do
    xml = params["xml"] || ""

    if String.trim(xml) == "" or xml == synced.xml do
      {params, synced, nil}
    else
      case XmlTemplate.to_params(xml, params) do
        {:ok, params} ->
          {params, %{options: options(params), xml: xml}, nil}

        :error ->
          {params, synced, "The XML is not valid, so the options were not updated from it."}
      end
    end
  end

  defp unused?({key, _}), do: String.starts_with?(key, "_unused_")

  defp submit(socket, params, source) do
    with {:ok, place} <- placement(socket, params["host"]),
         {:ok, %{id: id}} <-
           SvmmScheduler.create_vm(source, [start: params["start"] == "true"] ++ place) do
      socket |> assign(command: id) |> assign_form(params, [])
    else
      {:error, reason} ->
        socket |> assign(error: schedule_error(reason)) |> assign_form(params, [])
    end
  end

  # The host the user picked must be one they see; "Automatic" stays inside their clusters, and
  # inside the cluster picked in the header.
  defp placement(socket, host) do
    p = SvmmWeb.Scope.view_principal(socket.assigns.current_scope)

    cond do
      host != "" ->
        if Enum.any?(socket.assigns.hosts, &(&1.uuid == host)),
          do: {:ok, [host_uuid: host]},
          else: {:error, :unknown_host}

      p.clusters == :all ->
        {:ok, []}

      length(p.clusters) == 1 ->
        {:ok, [cluster_id: hd(p.clusters)]}

      true ->
        {:error, :choose_host}
    end
  end

  # The raw XML tab: only checked for being present; libvirt and the agent do the rest.
  defp source(%{"tab" => "xml", "xml" => xml}) do
    cond do
      String.trim(xml) == "" ->
        {:error, [xml: "Paste the domain XML."]}

      message = raw_xml_error(xml) ->
        {:error, [xml: message]}

      message = Svmm.VmActions.vnc_error(xml) ->
        {:error, [xml: message]}

      true ->
        {:ok, {:xml, xml}}
    end
  end

  defp source(params) do
    attrs = %{
      name: params["name"],
      memory_bytes: scaled(params["memory_mib"], @mib),
      vcpus: params["vcpus"],
      os_variant: params["os_variant"],
      firmware: params["firmware"],
      disk_kind: params["disk_kind"],
      disk_size_bytes: scaled(params["disk_size_gib"], @gib),
      pool: params["pool"],
      disk_path: params["disk_path"],
      source_kind: params["source_kind"],
      source_path: params["source_path"],
      network: params["network"],
      vnc: params["vnc"],
      serial: params["serial"],
      tuning: tuning(params)
    }

    case VmSpec.normalize(attrs) do
      {:ok, spec} -> {:ok, {:spec, spec}}
      {:error, errors} -> {:error, form_errors(errors)}
    end
  end

  # The tuning section of the form as a tuning map. "0=4; 1=5-6" pins vCPU 0 to CPU 4 and vCPU 1
  # to CPUs 5 and 6 (";" because a CPU list has commas). NUMA cells are for the REST API.
  defp tuning(params) do
    %{
      sockets: params["t_sockets"],
      cores: params["t_cores"],
      threads: params["t_threads"],
      vcpu_pins: SvmmWeb.TuningText.parse_pins(params["t_vcpu_pins"], "vcpu"),
      emulator_cpus: params["t_emulator_cpus"],
      iothreads: params["t_iothreads"],
      hugepage_kib: params["t_hugepage_kib"],
      locked_memory: params["t_locked_memory"],
      no_balloon: params["t_no_balloon"],
      cpu_cache_passthrough: params["t_cache"],
      vhostmd: params["t_vhostmd"]
    }
  end

  defp scaled(value, unit) do
    case Integer.parse(String.trim(value || "")) do
      {n, ""} when n > 0 -> n * unit
      _ -> 0
    end
  end

  # VmSpec talks bytes, the form talks MiB and GiB.
  defp form_errors(errors) do
    Enum.map(errors, fn
      {:memory_bytes, _} -> {:memory_mib, "At least 64 MiB."}
      {:disk_size, _} -> {:disk_size_gib, "Enter a size in GiB."}
      {:tuning_topology, m} -> {:t_cores, m}
      {:tuning_vcpu_pins, m} -> {:t_vcpu_pins, m}
      {:tuning_emulator_cpus, m} -> {:t_emulator_cpus, m}
      {:tuning_iothreads, m} -> {:t_iothreads, m}
      {:tuning_hugepage_kib, m} -> {:t_hugepage_kib, m}
      {:tuning_locked_memory, m} -> {:t_locked_memory, m}
      other -> other
    end)
  end

  defp assign_form(socket, params, errors) do
    form_errors = for {field, msg} <- errors, field != :base, do: {field, {msg, []}}

    socket
    |> assign(params: params, base_error: errors[:base])
    |> assign(form: to_form(params, as: :vm, errors: form_errors))
  end

  defp load_hosts(socket) do
    assign(socket,
      hosts: Inventory.list_hosts() |> SvmmWeb.Scope.hosts(socket.assigns.current_scope)
    )
  end

  # The hosts to choose from. A VM with the vhostmd channel (the SAP profile) can only go where
  # vhostmd works: the other hosts are listed, greyed out, with the reason.
  defp host_options(hosts, params) do
    needs_vhostmd? = params["t_vhostmd"] in ["true", true]

    options =
      for h <- Enum.sort_by(hosts, &(&1.hostname || &1.uuid)) do
        label = (h.hostname || h.uuid) <> if(h.alive?, do: "", else: " (offline)")

        if needs_vhostmd? and not Svmm.Vhostmd.usable?(h),
          do: [key: label <> " (vhostmd not working)", value: h.uuid, disabled: true],
          else: {label, h.uuid}
      end

    [{"Automatic (the scheduler chooses)", ""} | options]
  end

  # The active storage pools a new disk can go to: those of the chosen host, or of every host
  # the user sees with "Automatic". The empty choice is the pool named `default`.
  defp pool_options(hosts, params) do
    chosen = Enum.filter(hosts, &(&1.uuid == params["host"]))
    from = if chosen == [], do: hosts, else: chosen

    names =
      for h <- from,
          %{resources: %{pools: pools}} <- h.connections,
          %{active: true, name: name} <- pools,
          uniq: true,
          do: name

    current = params["pool"]
    names = if current in ["", nil] or current in names, do: names, else: names ++ [current]
    [{"Default (the pool named default)", ""} | Enum.map(Enum.sort(names), &{&1, &1})]
  end

  # What the chosen host can do. With "Automatic" nothing is known in advance, so
  # the answer is :unknown and the agent that gets the work has the last word.
  defp gate(hosts, params, feature) do
    case Enum.find(hosts, &(&1.uuid == params["host"])) do
      nil ->
        :unknown

      host ->
        type =
          if Enum.any?(host.connections, &(&1.connection_type == :system)),
            do: :system,
            else: :session

        Svmm.Capabilities.gate(host.capabilities, feature, type)
    end
  end

  defp session_only?(hosts, params) do
    case Enum.find(hosts, &(&1.uuid == params["host"])) do
      nil -> false
      host -> host.limited_visibility?
    end
  end

  # Options the chosen host cannot honour, refused before anything is sent.
  defp gate_errors(%{"tab" => "xml"}, _hosts), do: []

  defp gate_errors(params, hosts) do
    for {feature, field, wanted?} <- [
          {:uefi, :firmware, params["firmware"] == "uefi"},
          {:pxe, :source_kind, params["source_kind"] == "pxe"}
        ],
        wanted?,
        gate(hosts, params, feature) == :no do
      {field, Svmm.Capabilities.reason(feature)}
    end
  end

  # An option the chosen host cannot do stays visible but cannot be picked.
  defp uefi_option(:no),
    do: [key: "UEFI (not available on this host)", value: "uefi", disabled: true]

  defp uefi_option(_), do: {"UEFI", "uefi"}

  defp pxe_option(:no),
    do: [key: "Network boot (not available on this host)", value: "pxe", disabled: true]

  defp pxe_option(_), do: {"Network boot (PXE)", "pxe"}

  defp schedule_error(:no_host_available),
    do:
      "No host is available: every host is offline, has libvirt down or cannot run x86_64 or aarch64 guests."

  defp schedule_error(:insufficient_memory),
    do: "No host has enough free memory for this VM. Lower the memory or choose a host."

  defp schedule_error({:vhostmd_unavailable, text}),
    do: "This VM needs the vhostmd channel (host metrics for SAP). #{text}"

  defp schedule_error({:hugepages_unavailable, text}),
    do: "This VM is backed by huge pages, and the host does not have them reserved. #{text}"

  defp schedule_error({:devices_unavailable, text}),
    do: "The PCI devices this VM asks for are not free on the host. #{text}"

  defp schedule_error({:resources_taken, text}),
    do: "Another VM of the host holds what this VM needs exclusively. #{text}"

  defp schedule_error(:system_connection_required),
    do:
      "This VM pins CPUs or reserves memory, which needs a system libvirt connection, and no host offers one."

  defp schedule_error(:unknown_host), do: "That host no longer exists, or is not one you can use."

  defp schedule_error(:choose_host),
    do: "You have several clusters: choose a host, so the VM goes where you mean it to."

  defp schedule_error(:host_not_found), do: "That host no longer exists."
  defp schedule_error(:host_offline), do: "That host is offline."

  defp schedule_error(reason) when reason in [:not_connected, :no_transport],
    do: "The agent of that host is not connected."

  defp schedule_error({:conflict, text}), do: text
  defp schedule_error(:invalid_params), do: "The request was refused as invalid."
  defp schedule_error(reason), do: "The VM was not created (#{inspect(reason)})."

  defp failure_text(%{status: :timeout}), do: "The agent did not answer in time."

  defp failure_text(%{result: result}) do
    code = result |> Map.get(:error_code) |> to_string() |> String.replace("_", " ")

    case Map.get(result, :message) do
      msg when msg in [nil, ""] -> code
      msg -> if code == "", do: msg, else: "#{code}: #{msg}"
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        locked?: assigns.command != nil,
        options?: assigns.params["tab"] != "xml",
        new_disk?: assigns.params["disk_kind"] in ~w(new_qcow2 new_raw),
        existing_disk?: assigns.params["disk_kind"] == "existing",
        session_only?: session_only?(assigns.hosts, assigns.params),
        uefi_gate: gate(assigns.hosts, assigns.params, :uefi),
        pxe_gate: gate(assigns.hosts, assigns.params, :pxe),
        iso?: assigns.params["source_kind"] == "iso",
        pool_options: pool_options(assigns.hosts, assigns.params)
      )

    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:vms}>
      <.link navigate={~p"/vms"} class="text-sm text-base-content/65 hover:underline">&larr; VMs</.link>
      <.page_header
        title="Create VM"
        subtitle="Fill in the options, or paste libvirt XML. The scheduler picks the host unless you do."
      />

      <div role="tablist" class="mb-4 flex gap-2">
        <button
          type="button"
          role="tab"
          id="tab-options"
          phx-click="tab"
          phx-value-tab="options"
          aria-selected={to_string(@options?)}
          class={["rounded-md border px-3 py-1 text-sm", @options? && "border-primary bg-primary/10"]}
        >
          Options
        </button>
        <button
          type="button"
          role="tab"
          id="tab-xml"
          phx-click="tab"
          phx-value-tab="xml"
          aria-selected={to_string(!@options?)}
          class={["rounded-md border px-3 py-1 text-sm", !@options? && "border-primary bg-primary/10"]}
        >
          XML
        </button>
      </div>

      <p
        :if={@error}
        id="create-error"
        class="mb-4 rounded-lg border border-error/40 bg-error/10 px-4 py-2 text-sm"
      >
        {@error}
      </p>
      <p
        :if={@base_error}
        id="create-base-error"
        class="mb-4 rounded-lg border border-error/40 bg-error/10 px-4 py-2 text-sm"
      >
        {@base_error}
      </p>
      <div
        :if={@failure}
        id="create-failure"
        class="mb-4 rounded-lg border border-error/40 bg-error/10 px-4 py-2 text-sm"
      >
        <p>The agent could not create the VM: {@failure.text}</p>
        <p :if={@failure.existing}>
          The VM exists, though.
          <.link
            navigate={~p"/vms/#{@failure.existing.agent_id}/#{@failure.existing.uuid}"}
            class="underline"
          >
            Open it
          </.link>
        </p>
      </div>
      <p
        :if={@session_only?}
        id="session-only"
        class="mb-4 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
      >
        This host only has a session libvirt connection: the VM will belong to that user, and it
        gets no graphical console in SVMM, no network boot and no system networks.
      </p>
      <p
        :if={@locked?}
        id="create-pending"
        class="mb-4 animate-pulse rounded-lg border border-info/40 bg-info/10 px-4 py-2 text-sm"
      >
        Creating the VM&hellip; <.command_progress id="create-progress" progress={@progress} />
      </p>

      <.form
        for={@form}
        id="create-vm-form"
        phx-change="validate"
        phx-submit="create"
        class="max-w-3xl"
      >
        <fieldset disabled={@locked?} class="space-y-2">
          <p
            :if={@options? and @form_locked?}
            id="form-locked"
            class="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-warning/40 bg-warning/10 px-4 py-2 text-sm"
          >
            <span>The XML was edited by hand, so this form is read-only. It shows what the XML says.</span>
            <button
              type="button"
              id="unlock-form"
              phx-click="ask_unlock"
              class="rounded-md border border-warning/60 px-2 py-1 text-xs hover:bg-warning/20"
            >
              Unlock
            </button>
          </p>
          <fieldset
            :if={@options?}
            id="options-panel"
            disabled={@form_locked?}
            class="grid min-w-0 gap-x-4 sm:grid-cols-2"
          >
            <.input field={@form[:name]} label="Name" autocomplete="off" />
            <.input field={@form[:os_variant]} label="OS (optional, e.g. fedora40)" />
            <.input field={@form[:memory_mib]} type="number" min="64" label="Memory (MiB)" />
            <.input field={@form[:vcpus]} type="number" min="1" label="vCPUs" />
            <.input
              field={@form[:disk_kind]}
              type="select"
              label="Disk"
              options={[
                {"New disk (qcow2)", "new_qcow2"},
                {"New disk (raw)", "new_raw"},
                {"Existing image on the host", "existing"},
                {"No disk", "none"}
              ]}
            />
            <.input
              :if={@new_disk?}
              field={@form[:disk_size_gib]}
              type="number"
              min="1"
              label="Disk size (GiB)"
            />
            <.input
              :if={@new_disk?}
              field={@form[:pool]}
              type="select"
              label="Storage pool"
              options={@pool_options}
            />
            <.input
              :if={@existing_disk?}
              field={@form[:disk_path]}
              label="Image path on the host"
              placeholder="/var/lib/libvirt/images/disk.qcow2"
            />
            <.input
              field={@form[:source_kind]}
              type="select"
              label="Installation source"
              options={[
                {"ISO image on the host", "iso"},
                pxe_option(@pxe_gate),
                {"None (boot from disk)", "none"}
              ]}
            />
            <.input
              :if={@iso?}
              field={@form[:source_path]}
              label="ISO path on the host"
              placeholder="/var/lib/libvirt/images/install.iso"
            />
            <.input
              field={@form[:firmware]}
              type="select"
              label="Firmware"
              options={[{"BIOS", "bios"}, uefi_option(@uefi_gate)]}
            />
            <.input field={@form[:network]} label="Network (default: default)" />
            <.input field={@form[:vnc]} type="checkbox" label="Graphical console (VNC)" />
            <.input field={@form[:serial]} type="checkbox" label="Serial console" />
            <details
              id="tuning"
              phx-mounted={JS.ignore_attributes(["open"])}
              class="sm:col-span-2 mt-2 rounded-lg border border-base-300 p-3"
            >
              <summary class="cursor-pointer text-sm font-medium">
                Tuning: pinning, huge pages, vhostmd (SAP and other pinned workloads)
              </summary>
              <p class="mt-2 text-xs text-base-content/65">
                Pinning, huge pages and locked memory need a system libvirt connection; the agent checks
                the CPUs and the huge page size against the host before it creates anything. NUMA
                cells are set through the REST API.
              </p>
              <div class="grid gap-x-4 sm:grid-cols-3">
                <.input field={@form[:t_sockets]} type="number" min="0" label="Sockets" />
                <.input field={@form[:t_cores]} type="number" min="0" label="Cores per socket" />
                <.input field={@form[:t_threads]} type="number" min="0" label="Threads per core" />
              </div>
              <div class="grid gap-x-4 sm:grid-cols-2">
                <.input
                  field={@form[:t_vcpu_pins]}
                  label="vCPU pins (vCPU=host CPUs; ...)"
                  placeholder="0=4; 1=5; 2=6-7"
                />
                <.input
                  field={@form[:t_emulator_cpus]}
                  label="Emulator threads on host CPUs"
                  placeholder="0-1"
                />
                <.input field={@form[:t_iothreads]} type="number" min="0" label="I/O threads" />
                <.input
                  field={@form[:t_hugepage_kib]}
                  type="select"
                  label="Huge pages"
                  options={[{"None", "0"}, {"2 MiB", "2048"}, {"1 GiB", "1048576"}]}
                />
              </div>
              <.input field={@form[:t_locked_memory]} type="checkbox" label="Lock memory in RAM" />
              <.input field={@form[:t_no_balloon]} type="checkbox" label="No memory balloon" />
              <.input
                field={@form[:t_cache]}
                type="checkbox"
                label="Show the guest the host cache topology"
              />
              <.input
                field={@form[:t_vhostmd]}
                type="checkbox"
                label="vhostmd channel (host metrics for SAP)"
              />
            </details>
          </fieldset>

          <div :if={!@options?} id="xml-panel">
            <.input
              field={@form[:xml]}
              type="textarea"
              label="Libvirt domain XML"
              rows="18"
              class="w-full textarea font-mono text-xs"
              spellcheck="false"
            />
            <p class="text-xs text-base-content/65">
              Passed to libvirt as written. Disk images and networks in it must exist on the host.
            </p>
          </div>

          <div class="grid gap-x-4 sm:grid-cols-2">
            <.input
              field={@form[:host]}
              type="select"
              label="Host"
              options={host_options(@hosts, @params)}
            />
            <.input field={@form[:start]} type="checkbox" label="Start the VM after creating it" />
          </div>

          <button
            type="submit"
            id="create-vm"
            class="mt-2 rounded-md border border-primary bg-primary px-4 py-2 text-sm text-primary-content disabled:opacity-50"
          >
            Create VM
          </button>
        </fieldset>
      </.form>
      <div
        :if={@confirm_unlock?}
        id="unlock-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby="unlock-title"
        class="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4"
      >
        <div class="max-w-md rounded-xl border border-base-300 bg-base-100 p-5 shadow-xl">
          <h2 id="unlock-title" class="text-lg font-semibold">Unlock the form?</h2>
          <p class="mt-2 text-sm">
            The XML was edited by hand and the form can only show part of it (name, memory, vCPUs,
            the first disk, the ISO, the network, VNC and the serial console).
          </p>
          <p class="mt-2 text-sm">
            If you change a field, the XML is made again from the form, and everything in the XML
            that the form has no field for is lost: CPU settings, extra devices, hand-written
            options. If you only need to change the XML, stay on the XML tab.
          </p>
          <div class="mt-4 flex justify-end gap-2">
            <button
              type="button"
              id="cancel-unlock"
              phx-click="cancel_unlock"
              class="rounded-md border border-base-300 px-3 py-1 text-sm hover:bg-base-200"
            >
              Keep it read-only
            </button>
            <button
              type="button"
              id="confirm-unlock"
              phx-click="unlock"
              class="rounded-md border border-warning bg-warning px-3 py-1 text-sm text-warning-content"
            >
              Unlock the form
            </button>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
