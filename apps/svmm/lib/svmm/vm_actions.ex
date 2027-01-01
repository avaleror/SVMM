defmodule Svmm.VmActions do
  @moduledoc """
  What an operator may ask of one VM, shared by the UI and the REST API: the power actions
  with the power states that allow them, and the checks an edited definition must pass.
  """

  # name => {command action, params}
  @power %{
    "start" => {:start_vm, %{}},
    "resume" => {:resume_vm, %{}},
    "pause" => {:pause_vm, %{}},
    "reboot" => {:reboot_vm, %{}},
    "stop" => {:stop_vm, %{force: false}},
    "force_stop" => {:stop_vm, %{force: true}}
  }

  # Which actions a power state allows.
  @allowed %{
    running: ~w(pause reboot stop force_stop),
    blocked: ~w(pause reboot stop force_stop),
    paused: ~w(resume force_stop),
    shutdown: ~w(force_stop),
    crashed: ~w(force_stop),
    shutoff: ~w(start)
  }

  @doc "The power action names."
  @spec power_names() :: [String.t()]
  def power_names, do: @power |> Map.keys() |> Enum.sort()

  @doc "The command `{action, params}` of a power action name."
  @spec power(String.t()) :: {:ok, {atom(), map()}} | :error
  def power(name), do: Map.fetch(@power, name)

  @doc "The action names a power state allows."
  @spec allowed(atom()) :: [String.t()]
  def allowed(state), do: Map.get(@allowed, state, [])

  @doc """
  Checks an edited definition of `vm`: it must parse, keep the name and the UUID, and not
  leave VNC open to the network.
  """
  @spec check_edit(String.t(), %{
          :name => String.t(),
          :uuid => String.t(),
          optional(atom()) => term()
        }) ::
          :ok | {:error, String.t()}
  def check_edit(xml, vm) do
    with :ok <- Svmm.Xml.check_raw(xml) do
      check_identity(xml, vm)
    end
  end

  defp check_identity(xml, vm) do
    case Svmm.VmDevices.identity(xml) do
      :error ->
        {:error, "That is not valid XML."}

      {:ok, %{name: name}} when name != vm.name ->
        {:error, "The name must stay #{vm.name}: renaming a VM is not supported here."}

      {:ok, %{uuid: uuid}} when uuid not in ["", vm.uuid] ->
        {:error, "The UUID must stay #{vm.uuid}."}

      {:ok, _} ->
        vnc_check(xml)
    end
  end

  @doc """
  Whether the VNC display of a hand-written definition is safe to accept: `:ok`, or
  `{:error, message}` when it listens on a non-local address, or when the XML cannot be read (an
  unreadable definition is not a safe one).
  """
  @spec vnc_check(term()) :: :ok | {:error, String.t()}
  def vnc_check(xml) do
    case vnc_error(xml) do
      nil -> :ok
      message -> {:error, message}
    end
  end

  @doc "The message `vnc_check/1` gives, or `nil` when the VNC display is safe."
  @spec vnc_error(term()) :: String.t() | nil
  def vnc_error(xml) do
    case Svmm.VmDevices.vnc_check(xml) do
      :ok ->
        nil

      {:exposed, address} ->
        "The VNC display listens on #{address}: its console could not be opened. " <>
          "Set listen to 127.0.0.1 (or use a unix socket)."

      :unreadable ->
        "The VNC display could not be checked: that XML could not be read."
    end
  end

  @doc """
  The file disks of `vm` as the delete dialog and the API offer them. What only this VM uses
  is `checked?`; a CD-ROM or ISO, a read-only or shareable image are not; an image another VM
  uses, on the same host or on another one (shared storage), is `taken?` and can never be removed
  with this VM.
  """
  @spec delete_disks(map()) :: [map()]
  def delete_disks(vm) do
    others =
      Enum.reject(
        Svmm.Inventory.list_vms(),
        &(&1.agent_id == vm.agent_id and &1.uuid == vm.uuid)
      )

    connections = Svmm.Inventory.list_connections()

    for {d, users} <-
          Svmm.Storage.image_users(vm.agent_id, file_disks(vm), connections, others) do
      %{
        path: d.source,
        target: d.target,
        checked?: users == [] and d.device == "disk" and not d.readonly? and not d.shareable?,
        taken?: users != [],
        note: delete_note(d, Svmm.Storage.describe(users, vm.agent_id))
      }
    end
  end

  @doc "The disks of a VM's definition that are image files (none when it cannot be read)."
  @spec file_disks(map()) :: [Svmm.VmDevices.disk()]
  def file_disks(vm) do
    case Svmm.VmDevices.parse(vm.xml) do
      {:ok, %{disks: disks}} -> Enum.filter(disks, &(&1.type == "file" and &1.source != ""))
      _ -> []
    end
  end

  defp delete_note(_disk, users) when users != "", do: "used by #{users}: it stays"
  defp delete_note(%{device: device}, _) when device != "disk", do: "CD-ROM or floppy"
  defp delete_note(%{readonly?: true}, _), do: "read-only"
  defp delete_note(%{shareable?: true}, _), do: "shareable"
  defp delete_note(_disk, _users), do: "only this VM uses it"
  # --- snapshots, autostart, undefine ---

  @running ~w(running blocked)a

  @doc """
  Checks a new snapshot of `vm`. `params` has `kind` (`:internal` or `:external`) and `memory`.
  Answers `:ok` or `{:error, {:conflict, message}}` (the VM or its host cannot now) or
  `{:error, {:invalid, message}}` (the request itself is wrong), so a caller fails early with a
  sentence instead of an agent error.
  """
  @spec check_snapshot_create(map(), map()) :: :ok | {:error, {:conflict | :invalid, String.t()}}
  def check_snapshot_create(vm, params) do
    kind = Map.get(params, :kind, :internal)

    with :ok <- online(vm),
         :ok <- snapshot_gate(vm, kind),
         :ok <- memory_only_running(vm, Map.get(params, :memory, false)),
         :ok <- internal_running_needs_memory(vm, kind, Map.get(params, :memory, false)) do
      internal_disks(vm, kind)
    end
  end

  @doc """
  Checks reverting to or deleting the snapshot `name` (`op` is `:revert` or `:delete`): it must
  be one the agent listed. An external snapshot needs a shut-off VM (the agent merges or
  discards overlay files), except deleting only its metadata (`opts.metadata_only`).
  """
  @spec check_snapshot_existing(map(), String.t(), :revert | :delete, map()) ::
          :ok | {:error, {:conflict | :invalid, String.t()}}
  def check_snapshot_existing(vm, name, op \\ :revert, opts \\ %{}) do
    with :ok <- online(vm),
         :ok <- snapshot_gate(vm, :internal) do
      case Enum.find(Svmm.Agents.VmSnapshots.get(vm.agent_id, vm.uuid), &(&1.name == name)) do
        nil ->
          {:error, {:invalid, "There is no snapshot named #{name}."}}

        %{kind: "external"} ->
          external_needs_shutoff(vm, name, op, opts)

        _ ->
          :ok
      end
    end
  end

  defp external_needs_shutoff(vm, name, op, opts) do
    cond do
      op == :delete and Map.get(opts, :metadata_only, false) -> :ok
      vm.effective_state == :shutoff -> :ok
      true -> {:error, {:conflict, "#{name} is an external snapshot: shut the VM off first."}}
    end
  end

  @doc "Why a snapshot cannot be taken of this kind on this VM's host, or `nil`."
  @spec snapshot_blocker(map(), :internal | :external) :: String.t() | nil
  def snapshot_blocker(vm, kind) do
    case snapshot_gate(vm, kind) do
      :ok -> nil
      {:error, {_, message}} -> message
    end
  end

  @doc "Whether the VM runs (a memory snapshot needs it)."
  @spec running?(map()) :: boolean()
  def running?(vm), do: vm.alive? and vm.effective_state in @running

  @doc "Checks the autostart flag change: a transient VM has no flag to set."
  @spec check_autostart(map()) :: :ok | {:error, {:conflict, String.t()}}
  def check_autostart(vm) do
    cond do
      not vm.alive? ->
        online(vm)

      Map.get(vm, :persistent) == false ->
        {:error, {:conflict, "A transient VM has no autostart."}}

      true ->
        :ok
    end
  end

  @doc """
  Checks a settings change (`params` as for `:change_vm_settings`): the host must be online and the
  VM persistent; a new name or a firmware needs a shut-off VM, and the name must be free on the
  host. The agent checks the rest against the definition (topology, pinning, NUMA).
  """
  @spec check_settings(map(), map()) :: :ok | {:error, {:conflict | :invalid, String.t()}}
  def check_settings(vm, params) do
    with :ok <- online(vm),
         :ok <- settings_persistent(vm),
         :ok <- settings_shutoff(vm, params) do
      settings_name_free(vm, Map.get(params, :name))
    end
  end

  defp settings_persistent(vm) do
    if Map.get(vm, :persistent) == false,
      do: {:error, {:conflict, "A transient VM has no saved definition to change."}},
      else: :ok
  end

  defp settings_shutoff(vm, params) do
    needs_off? = Map.get(params, :name, vm.name) != vm.name or Map.has_key?(params, :firmware)

    if needs_off? and vm.effective_state != :shutoff,
      do: {:error, {:conflict, "Stop the VM first: a new name or firmware needs a shut-off VM."}},
      else: :ok
  end

  defp settings_name_free(_vm, nil), do: :ok

  defp settings_name_free(vm, name) do
    taken? =
      name != vm.name and
        Enum.any?(Svmm.Inventory.list_vms(), &(&1.agent_id == vm.agent_id and &1.name == name))

    if taken?,
      do: {:error, {:conflict, "A VM named #{name} already exists on this host."}},
      else: :ok
  end

  @doc "Checks undefining the VM: with `require_shutoff` it must be off."
  @spec check_undefine(map(), map()) :: :ok | {:error, {:conflict, String.t()}}
  def check_undefine(vm, params) do
    with :ok <- online(vm) do
      if Map.get(params, :require_shutoff, true) and vm.effective_state != :shutoff,
        do: {:error, {:conflict, "The VM must be shut off to remove its definition."}},
        else: :ok
    end
  end

  @vm_name ~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/

  @doc """
  Checks that `vm` can be cloned as `name`: the name is a valid VM name no VM of the same host
  has, the host is online and the VM is shut off. The agent checks the rest (disks that cannot
  be copied, host devices) before it copies anything.
  """
  @spec check_clone(map(), String.t()) ::
          :ok | {:error, {:conflict | :invalid, String.t()}}
  def check_clone(vm, name) when is_binary(name) do
    cond do
      not Regex.match?(@vm_name, name) ->
        {:error,
         {:invalid,
          "The name must be 1-64 letters, digits, '.', '_' or '-' and start with a letter or digit."}}

      not vm.alive? ->
        {:error, {:conflict, away(vm) <> "."}}

      vm.effective_state != :shutoff ->
        {:error, {:conflict, "Stop the VM first: only a shut-off VM can be cloned."}}

      snapshots(vm) > 0 ->
        {:error,
         {:conflict, "The VM has #{snapshots(vm)} snapshot(s): delete them first, then clone it."}}

      Enum.any?(Svmm.Inventory.list_vms(), &(&1.agent_id == vm.agent_id and &1.name == name)) ->
        {:error, {:conflict, "A VM named #{name} already exists on this host."}}

      true ->
        :ok
    end
  end

  defp snapshots(vm) do
    case Map.get(vm, :snapshot_count, 0) do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  @doc "A new random (version 4) UUID, for a VM whose identity the server chooses."
  @spec new_uuid() :: String.t()
  def new_uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = :crypto.strong_rand_bytes(16)

    [<<a::32>>, <<b::16>>, <<4::4, c::12>>, <<2::2, d::14>>, <<e::48>>]
    |> Enum.map_join("-", &Base.encode16(&1, case: :lower))
  end

  defp online(%{alive?: true}), do: :ok
  defp online(vm), do: {:error, {:conflict, away(vm) <> "."}}

  @doc "Why nothing can be asked of a VM that is not `alive?`, as the start of a sentence."
  @spec away(map()) :: String.t()
  def away(%{closed_session?: true} = vm),
    do: "The session of #{vm.connection_user} is closed, because its host has a system agent"

  def away(_vm), do: "The host is offline"

  defp snapshot_gate(vm, kind) do
    caps = Svmm.Inventory.capabilities_of_agent(vm.agent_id)
    type = Map.get(vm, :connection_type) || :system
    features = if kind == :external, do: [:snapshots, :external_snapshots], else: [:snapshots]

    case Enum.find(features, &(Svmm.Capabilities.gate(caps, &1, type) == :no)) do
      nil -> :ok
      feature -> {:error, {:conflict, Svmm.Capabilities.reason(feature)}}
    end
  end

  defp memory_only_running(vm, true) do
    if vm.effective_state in @running,
      do: :ok,
      else: {:error, {:conflict, "A snapshot with memory needs a running VM."}}
  end

  defp memory_only_running(_vm, _), do: :ok

  # libvirt cannot take an internal snapshot of a running VM without its memory (real libvirt: "an
  # internal snapshot of a running VM includes its memory"): say so before asking the agent.
  defp internal_running_needs_memory(vm, :internal, false) do
    if vm.effective_state in @running,
      do:
        {:error,
         {:conflict,
          "An internal snapshot of a running VM includes its memory: ask for memory, or shut the VM down first, or take an external snapshot."}},
      else: :ok
  end

  defp internal_running_needs_memory(_vm, _kind, _memory), do: :ok

  # An internal snapshot is stored in the qcow2 image itself: a raw disk cannot hold it.
  defp internal_disks(vm, :external),
    do:
      (
        _ = vm
        :ok
      )

  defp internal_disks(vm, _kind) do
    case Svmm.VmDevices.parse(vm.xml) do
      {:ok, %{disks: disks}} ->
        bad = for d <- disks, d.device == "disk", d.format not in ["qcow2"], do: d.target

        if bad == [],
          do: :ok,
          else:
            {:error,
             {:conflict,
              "An internal snapshot needs qcow2 disks; #{Enum.join(bad, ", ")} is not. " <>
                "Use an external snapshot."}}

      _ ->
        :ok
    end
  end
end
