defmodule SvmmWeb.API.VmController do
  use SvmmWeb.API.Controller

  alias Svmm.{Inventory, VmActions, VmDevices}
  alias Svmm.Agents.VmSpec

  @mib 1024 * 1024
  @gib 1024 * @mib

  def index(conn, params) do
    with :ok <- authorize(conn, :view) do
      vms =
        Inventory.list_vms()
        |> visible(conn, & &1.cluster_id)
        |> search(params["q"])
        |> filter(:cluster_id, params["cluster_id"])
        |> filter(:host_uuid, params["host_uuid"])
        |> filter(:effective_state, params["state"] && String.to_existing_atom(params["state"]))
        |> origin_filter(params["origin"])

      json(conn, %{vms: Enum.map(vms, &Serializer.vm/1)})
    end
  rescue
    ArgumentError -> {:error, {:invalid, %{state: "unknown state"}}}
  end

  def show(conn, %{"agent_id" => agent_id, "uuid" => uuid}) do
    with :ok <- authorize(conn, :view),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid) do
      json(conn, %{
        vm: Serializer.vm(vm, detail: true),
        deletable_disks: VmActions.delete_disks(vm)
      })
    end
  end

  @doc """
  Creates a VM: `{"vm": {name, memory_mib, vcpus, disk_kind, disk_size_gib, ...}}` or
  `{"xml": "<domain>..."}`, with optional `host_uuid` (and `agent_id`, to use that host's session connection), `cluster_id` (with `host_uuid`, the host must be in that cluster, else 422) and `start`. Answers 202
  with the command; its result has the new VM's uuid.
  """
  def create(conn, params) do
    conn =
      audit(conn, "vm.create", params["vm"] && params["vm"]["name"], %{
        host_uuid: params["host_uuid"]
      })

    with :ok <- authorize(conn, if(is_binary(params["xml"]), do: :admin, else: :manage)),
         {:ok, source} <- source(params),
         {:ok, place} <- placement(conn, params),
         opts = [start: params["start"] == true] ++ place,
         {:ok, %{id: id, agent_id: agent_id, host_uuid: host_uuid}} <-
           SvmmScheduler.create_vm(source, opts) do
      conn
      |> audit("vm.create", params["vm"] && params["vm"]["name"], %{host_uuid: host_uuid})
      |> put_status(202)
      |> json(%{
        command: %{id: id, agent_id: agent_id, url: "/api/v1/commands/#{id}"},
        host_uuid: host_uuid
      })
    end
  end

  def delete(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    conn = audit(conn, "vm.delete", uuid)

    with :ok <- authorize(conn, :manage),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid) do
      disks = VmActions.delete_disks(vm)
      paths = chosen_paths(disks, params)
      conn = audit(conn, "vm.delete", uuid, %{name: vm.name, remove_paths: paths})

      with {:ok, sent} <-
             SvmmScheduler.submit(:delete_vm, %{
               agent_id: agent_id,
               vm_uuid: uuid,
               remove_storage: false,
               remove_paths: paths,
               remove_snapshot_files: snapshot_files?(vm, params)
             }) do
        accepted(conn, sent)
      end
    end
  end

  @doc """
  Changes settings of the VM's saved definition: any of `name`, `memory_mib`, `vcpus`,
  `firmware` (`"bios"` or `"uefi"`), `secure_boot` and `boot_order` (a list of `"hd"`, `"cdrom"`,
  `"network"`, `"fd"`), `device_boot_order` (single devices, first to last: `"disk:vda"`, `"cdrom:sda"`,
  `"interface:<mac>"`; replaces any other order, not together with `boot_order`) and `tuning` (an object like the `tuning` of a new VM: `sockets`, `cores`,
  `threads`, `vcpu_pins`, `emulator_cpus`, `iothreads`, `iothread_pins`, `numa_cells`,
  `hugepage_kib`, `locked_memory`, `no_balloon`, `cpu_cache_passthrough`, `vhostmd`; it replaces
  all of the VM's tuning, and `{}` removes it). Only what is sent changes. A running VM keeps what it runs until its next
  start; a new name or a firmware needs a shut-off VM. Answers 202 with the command.
  """
  def settings(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    conn = audit(conn, "vm.settings", uuid, Map.take(params, ~w(name memory_mib vcpus firmware)))

    with :ok <- authorize(conn, :manage),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, changes} <- settings_params(vm, params),
         :ok <- VmActions.check_settings(vm, changes),
         {:ok, sent} <-
           SvmmScheduler.submit(
             :change_vm_settings,
             Map.merge(changes, %{agent_id: agent_id, vm_uuid: uuid})
           ) do
      accepted(conn, sent)
    end
  end

  @settings_fields ~w(name memory_mib vcpus firmware secure_boot boot_order device_boot_order tuning)

  defp settings_params(vm, params) do
    given = Map.take(params, @settings_fields)

    if given == %{} do
      {:error,
       {:invalid, %{settings: "send at least one of #{Enum.join(@settings_fields, ", ")}"}}}
    else
      with {:ok, changes} <-
             Enum.reduce_while(Map.delete(given, "tuning"), {:ok, %{}}, &put_setting/2) do
        put_tuning(vm, changes, given["tuning"])
      end
    end
  end

  # The tuning is checked against the memory and vCPUs the VM will have.
  defp put_tuning(_vm, changes, nil), do: {:ok, changes}

  defp put_tuning(vm, changes, raw) do
    vcpus = Map.get(changes, :vcpus) || settings_vcpus(vm)
    memory = Map.get(changes, :memory_bytes) || settings_memory(vm)

    case Svmm.Agents.VmTuning.normalize(raw, vcpus, memory) do
      {:ok, tuning} ->
        {:ok, Map.put(changes, :tuning, tuning || Svmm.Agents.VmTuning.empty())}

      {:error, errors} ->
        {:error, {:invalid, Map.new(errors, fn {k, v} -> {to_string(k), v} end)}}
    end
  end

  defp settings_vcpus(vm) do
    case Svmm.VmSettings.parse(vm.xml) do
      {:ok, s} -> s.vcpus.count
      _ -> 0
    end
  end

  defp settings_memory(vm) do
    case Svmm.VmSettings.parse(vm.xml) do
      {:ok, s} -> s.memory.max_kib * 1024
      _ -> 0
    end
  end

  defp put_setting({field, value}, {:ok, acc}) do
    case setting(field, value) do
      {:ok, key, converted} -> {:cont, {:ok, Map.put(acc, key, converted)}}
      {:error, message} -> {:halt, {:error, {:invalid, %{field => message}}}}
    end
  end

  defp setting("name", v) when is_binary(v), do: {:ok, :name, v}
  defp setting("memory_mib", v) when is_integer(v) and v > 0, do: {:ok, :memory_bytes, v * @mib}
  defp setting("vcpus", v) when is_integer(v) and v > 0, do: {:ok, :vcpus, v}
  defp setting("firmware", "bios"), do: {:ok, :firmware, :bios}
  defp setting("firmware", "uefi"), do: {:ok, :firmware, :uefi}
  defp setting("secure_boot", v) when is_boolean(v), do: {:ok, :secure_boot, v}
  defp setting("boot_order", v) when is_list(v), do: {:ok, :boot_order, v}
  defp setting("device_boot_order", v) when is_list(v), do: {:ok, :device_boot_order, v}
  defp setting("name", _), do: {:error, "must be a string"}
  defp setting("memory_mib", _), do: {:error, "must be a whole number of MiB"}
  defp setting("vcpus", _), do: {:error, "must be a whole number, at least 1"}
  defp setting("firmware", _), do: {:error, "must be bios or uefi"}
  defp setting("secure_boot", _), do: {:error, "must be true or false"}
  defp setting("boot_order", _), do: {:error, "must be a list of hd, cdrom, network, fd"}

  defp setting("device_boot_order", _),
    do: {:error, "must be a list like disk:vda, cdrom:sda, interface:52:54:00:12:34:56"}

  @doc """
  Clones a shut-off VM on its own host: `{"name": "copy", "pool": "fast"}` (`pool` optional: where
  the new disks go). A full copy with a new UUID and MAC addresses; the clone stays shut off.
  Answers 202 with the command and the `uuid` the clone will have.
  """
  def clone(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    name = to_string(params["name"])
    conn = audit(conn, "vm.clone", uuid, %{name: name})

    with :ok <- authorize(conn, :manage),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         :ok <- VmActions.check_clone(vm, name),
         new_uuid = VmActions.new_uuid(),
         {:ok, sent} <-
           SvmmScheduler.submit(:clone_vm, %{
             agent_id: agent_id,
             vm_uuid: uuid,
             name: name,
             uuid: new_uuid,
             pool: to_string(params["pool"] || "")
           }) do
      conn
      |> audit("vm.clone", uuid, %{name: name, clone_uuid: new_uuid})
      |> put_status(202)
      |> json(%{
        command: %{id: sent.id, agent_id: sent.agent_id, url: "/api/v1/commands/#{sent.id}"},
        uuid: new_uuid
      })
    end
  end

  def update_xml(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    conn = audit(conn, "vm.edit_xml", uuid, %{bytes: byte_size(to_string(params["xml"]))})

    with :ok <- authorize(conn, :admin),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, xml} <- fetch_xml(params),
         :ok <- VmActions.check_edit(xml, vm) |> invalid(),
         {:ok, sent} <-
           SvmmScheduler.submit(:define_vm, %{agent_id: agent_id, xml: xml, start: false}) do
      accepted(conn, sent)
    end
  end

  @doc """
  Adopts a VM that was not made by SVMM, so that SVMM manages it. The VM's host must be in a
  cluster (the policies are per cluster).
  """
  def adopt(conn, %{"agent_id" => agent_id, "uuid" => uuid}) do
    conn = audit(conn, "vm.adopt", uuid)

    with :ok <- authorize(conn, :manage),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         :ok <- adopt_result(Inventory.adopt_vm(agent_id, uuid, principal(conn).username)) do
      json(conn, %{vm: Serializer.vm(Inventory.get_vm(vm.agent_id, vm.uuid))})
    end
  end

  @doc "Stops managing an adopted VM; one SVMM created cannot be un-adopted."
  def unadopt(conn, %{"agent_id" => agent_id, "uuid" => uuid}) do
    conn = audit(conn, "vm.unadopt", uuid)

    with :ok <- authorize(conn, :manage),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         :ok <- unadopt_result(Inventory.unadopt_vm(agent_id, uuid)) do
      json(conn, %{vm: Serializer.vm(Inventory.get_vm(vm.agent_id, vm.uuid))})
    end
  end

  defp unadopt_result({:error, :not_adopted}), do: {:error, :conflict}
  defp unadopt_result(other), do: other

  defp adopt_result({:error, :no_cluster}),
    do: {:error, {:invalid, "The host is in no cluster: put it in one first."}}

  defp adopt_result({:error, :already_managed}), do: {:error, :conflict}
  defp adopt_result(other), do: other

  def power(conn, %{"agent_id" => agent_id, "uuid" => uuid, "action" => name}) do
    conn = audit(conn, "vm.#{name}", uuid)

    with :ok <- authorize(conn, :operate),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, {command, extra}} <- power_command(name),
         :ok <- allowed(vm, name),
         {:ok, sent} <-
           SvmmScheduler.submit(command, Map.merge(extra, %{vm_uuid: uuid, agent_id: agent_id})) do
      accepted(conn, sent)
    end
  end

  @doc "Inserts an image in a CD-ROM drive (`path`), or ejects it (`path` empty or null)."
  def media(conn, %{"agent_id" => agent_id, "uuid" => uuid, "target" => target} = params) do
    path = params["path"] || ""

    conn =
      audit(conn, if(path == "", do: "vm.eject", else: "vm.insert_media"), uuid, %{
        target: target,
        path: path
      })

    with :ok <- authorize(conn, :operate),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         true <- drive?(vm, target) || {:error, :not_found},
         {:ok, sent} <-
           SvmmScheduler.submit(:change_media, %{
             agent_id: agent_id,
             vm_uuid: uuid,
             target: target,
             path: path
           }) do
      accepted(conn, sent)
    end
  end

  # --- helpers ---

  defp origin_filter(vms, origin) when origin in ["managed", "external"],
    do: Enum.filter(vms, &(Atom.to_string(&1.origin) == origin))

  defp origin_filter(vms, _origin), do: vms

  # `q`: part of the name, UUID, an IP address or a MAC.
  defp search(vms, q) when is_binary(q) and q != "",
    do: Svmm.Inventory.Query.vms(vms, %{"q" => q})

  defp search(vms, _q), do: vms

  defp filter(vms, _field, nil), do: vms
  defp filter(vms, field, value), do: Enum.filter(vms, &(Map.get(&1, field) == value))

  defp power_command(name) do
    case VmActions.power(name) do
      {:ok, found} ->
        {:ok, found}

      :error ->
        {:error, {:invalid, %{action: "one of " <> Enum.join(VmActions.power_names(), ", ")}}}
    end
  end

  defp allowed(vm, name) do
    if vm.alive? and name in VmActions.allowed(vm.effective_state),
      do: :ok,
      else: {:error, :invalid_state}
  end

  defp drive?(vm, target) do
    case VmDevices.parse(vm.xml) do
      {:ok, %{disks: disks}} -> Enum.any?(disks, &(&1.device == "cdrom" and &1.target == target))
      _ -> false
    end
  end

  defp fetch_xml(%{"xml" => xml}) when is_binary(xml) and xml != "", do: {:ok, xml}
  defp fetch_xml(_), do: {:error, {:invalid, %{xml: "is required"}}}

  defp invalid(:ok), do: :ok
  defp invalid({:error, message}), do: {:error, {:invalid, %{xml: message}}}

  # `remove_storage: true` takes what the dialog of the UI would check; otherwise only the
  # `remove_paths` asked for, and never an image another VM uses.
  # The snapshots go with the VM; their files too unless the caller says `false`.
  defp snapshot_files?(vm, params) do
    case Map.get(params, "remove_snapshot_files") do
      value when is_boolean(value) -> value
      _ -> Map.get(vm, :snapshot_count, 0) > 0
    end
  end

  defp chosen_paths(disks, %{"remove_storage" => true}),
    do: for(d <- disks, d.checked?, do: d.path)

  defp chosen_paths(disks, params) do
    offered = for d <- disks, not d.taken?, do: d.path
    params |> Map.get("remove_paths") |> List.wrap() |> Enum.filter(&(&1 in offered))
  end

  # Where the VM may go: what the caller names must be theirs, and a caller limited to some
  # clusters never lets the scheduler pick outside them.
  # `agent_id` picks the connection of the host (the system one is used otherwise).
  defp agent_pin(%{"agent_id" => agent_id}) when is_binary(agent_id) and agent_id != "",
    do: [agent_id: agent_id]

  defp agent_pin(_params), do: []

  defp placement(conn, params) do
    host = params["host_uuid"]
    cluster = params["cluster_id"]

    cond do
      present?(host) -> host_placement(conn, host, cluster, params)
      present?(cluster) -> cluster_placement(principal(conn), cluster)
      true -> default_placement(principal(conn))
    end
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp host_placement(conn, host, cluster, params) do
    case fetch_host(conn, host) do
      {:ok, h} ->
        # Both given: they must agree, so a mistake in either is not silently ignored.
        if cluster in [nil, ""] or h.cluster_id == cluster,
          do: {:ok, [host_uuid: host] ++ agent_pin(params)},
          else: {:error, {:invalid, %{cluster_id: "the host is not in this cluster"}}}

      _ ->
        {:error, {:invalid, %{host_uuid: "unknown host"}}}
    end
  end

  defp cluster_placement(principal, cluster) do
    if Svmm.Auth.Policy.sees_cluster?(principal, cluster),
      do: {:ok, [cluster_id: cluster]},
      else: {:error, {:invalid, %{cluster_id: "unknown cluster"}}}
  end

  defp default_placement(%{clusters: :all}), do: {:ok, []}
  defp default_placement(%{clusters: [only]}), do: {:ok, [cluster_id: only]}

  defp default_placement(_principal),
    do: {:error, {:invalid, %{cluster_id: "or host_uuid is required: you have several clusters"}}}

  defp raw_xml_error(xml) do
    case Svmm.Xml.check_raw(xml) do
      :ok -> nil
      {:error, message} -> message
    end
  end

  defp source(%{"xml" => xml}) when is_binary(xml) do
    cond do
      String.trim(xml) == "" ->
        {:error, {:invalid, %{xml: "is required"}}}

      message = raw_xml_error(xml) ->
        {:error, {:invalid, %{xml: message}}}

      address = VmDevices.vnc_exposed(xml) ->
        {:error, {:invalid, %{xml: "VNC listens on #{address}: use 127.0.0.1"}}}

      true ->
        {:ok, {:xml, xml}}
    end
  end

  defp source(%{"vm" => vm}) when is_map(vm) do
    attrs = %{
      name: vm["name"],
      memory_bytes: scaled(vm["memory_mib"], @mib),
      vcpus: vm["vcpus"],
      os_variant: vm["os_variant"],
      firmware: vm["firmware"],
      disk_kind: vm["disk_kind"],
      disk_size_bytes: scaled(vm["disk_size_gib"], @gib),
      pool: vm["pool"],
      disk_path: vm["disk_path"],
      source_kind: vm["source_kind"],
      source_path: vm["source_path"],
      network: vm["network"],
      vnc: vm["vnc"],
      serial: vm["serial"],
      tuning: vm["tuning"],
      uuid: vm["uuid"],
      host_devices: vm["host_devices"],
      device_requests: vm["device_requests"]
    }

    case VmSpec.normalize(attrs) do
      {:ok, spec} -> {:ok, {:spec, spec}}
      {:error, errors} -> {:error, {:invalid, rename(errors)}}
    end
  end

  defp source(_), do: {:error, {:invalid, %{vm: "or xml is required"}}}

  defp scaled(n, unit) when is_integer(n) and n > 0, do: n * unit

  defp scaled(n, unit) when is_binary(n) do
    case Integer.parse(String.trim(n)) do
      {n, ""} when n > 0 -> n * unit
      _ -> 0
    end
  end

  defp scaled(_, _), do: 0

  defp rename(errors) do
    Map.new(errors, fn
      {:memory_bytes, m} -> {:memory_mib, m}
      {:disk_size, m} -> {:disk_size_gib, m}
      other -> other
    end)
  end
end
