defmodule Svmm.VmSettings do
  @moduledoc """
  The settings of a VM, read from its libvirt domain XML: memory, vCPUs and topology, CPU, machine
  and firmware, boot order, TPM, watchdog, vsock, balloon, huge pages, IO threads, CPU pinning,
  NUMA tuning, clock, features and what to do on power off, reboot and crash.

  Everything is in the XML the agent already reports (the live definition, and the saved one
  when it differs), so no extra agent message is needed. Parsing uses OTP's `:xmerl` like
  `Svmm.VmDevices`: documents with a DTD or entities are refused before parsing and a document
  that does not parse gives `{:error, :invalid_xml}`.

  `parse/1` gives a nested map for the API; `rows/1` the same as a flat list of
  `{key, label, text}` for the page and for `pending/2`, which says what a restart will change.
  Values the XML does not state are `""`, `0`, `false`, `[]` or `nil`.
  """

  @type row :: {atom(), String.t(), String.t()}
  @type difference :: %{key: atom(), label: String.t(), live: String.t(), saved: String.t()}

  @doc "The settings of a domain XML, or `{:error, :invalid_xml}`."
  @spec parse(String.t() | nil) :: {:ok, map()} | {:error, :invalid_xml}
  def parse(xml) when is_binary(xml) do
    if String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) do
      {:error, :invalid_xml}
    else
      {doc, _rest} = Svmm.Xml.scan(xml)
      {:ok, settings(doc)}
    end
  catch
    _kind, _reason -> {:error, :invalid_xml}
  end

  def parse(_xml), do: {:error, :invalid_xml}

  @doc """
  What a restart will change: the settings of `live_xml` (what runs) that differ from the saved
  definition `inactive_xml`. `[]` when the saved definition is empty (nothing waits) or either
  document does not parse.
  """
  @spec pending(String.t() | nil, String.t() | nil) :: [difference()]
  def pending(_live, saved) when saved in [nil, ""], do: []

  def pending(live, saved) do
    with {:ok, a} <- parse(live), {:ok, b} <- parse(saved) do
      live_rows = rows(a)
      saved_rows = Map.new(rows(b), fn {k, _l, v} -> {k, v} end)

      for {key, label, value} <- live_rows, Map.get(saved_rows, key, "") != value do
        %{key: key, label: label, live: value, saved: Map.get(saved_rows, key, "")}
      end
    else
      _ -> []
    end
  end

  @doc """
  The tuning of a domain XML as `Svmm.Agents.VmTuning` has it (the keys of `VmTuning.empty/0`):
  what the editor shows, and what a change is compared with. `{:error, :invalid_xml}` when the
  XML does not parse. Huge pages bound to some nodes only, and other things a tuning map cannot
  say, are not carried.
  """
  @spec tuning(String.t() | nil) :: {:ok, map()} | {:error, :invalid_xml}
  def tuning(xml) when is_binary(xml) do
    if String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) do
      {:error, :invalid_xml}
    else
      {doc, _rest} = Svmm.Xml.scan(xml)
      {:ok, tuning_of(doc)}
    end
  catch
    _kind, _reason -> {:error, :invalid_xml}
  end

  def tuning(_xml), do: {:error, :invalid_xml}

  defp tuning_of(doc) do
    %{
      sockets: integer(text(doc, ~c"/domain/cpu/topology/@sockets")),
      cores: integer(text(doc, ~c"/domain/cpu/topology/@cores")),
      threads: integer(text(doc, ~c"/domain/cpu/topology/@threads")),
      vcpu_pins:
        for(
          p <- nodes(doc, ~c"/domain/cputune/vcpupin"),
          do: %{vcpu: integer(text(p, ~c"@vcpu")), host_cpus: text(p, ~c"@cpuset")}
        )
        |> Enum.sort_by(& &1.vcpu),
      emulator_cpus: text(doc, ~c"/domain/cputune/emulatorpin/@cpuset"),
      iothreads: integer(text(doc, ~c"/domain/iothreads")),
      iothread_pins:
        for(
          p <- nodes(doc, ~c"/domain/cputune/iothreadpin"),
          do: %{iothread: integer(text(p, ~c"@iothread")), host_cpus: text(p, ~c"@cpuset")}
        )
        |> Enum.sort_by(& &1.iothread),
      numa_cells: numa_cells(doc),
      hugepage_kib:
        case nodes(doc, ~c"/domain/memoryBacking/hugepages/page") do
          [page | _] -> kib(page, ~c"@size", ~c"@unit")
          [] -> 0
        end,
      locked_memory: nodes(doc, ~c"/domain/memoryBacking/locked") != [],
      no_balloon: text(doc, ~c"/domain/devices/memballoon/@model") == "none",
      cpu_cache_passthrough: text(doc, ~c"/domain/cpu/cache/@mode") == "passthrough",
      vhostmd: nodes(doc, ~c"/domain/devices/channel/target[@name='org.github.vhostmd.1']") != []
    }
  end

  defp numa_cells(doc) do
    bound =
      for m <- nodes(doc, ~c"/domain/numatune/memnode"), into: %{} do
        {integer(text(m, ~c"@cellid")), text(m, ~c"@nodeset")}
      end

    for cell <- nodes(doc, ~c"/domain/cpu/numa/cell") do
      id = integer(text(cell, ~c"@id"))

      %{
        id: id,
        vcpus: text(cell, ~c"@cpus"),
        memory_bytes: kib(cell, ~c"@memory", ~c"@unit") * 1024,
        host_node:
          case Integer.parse(Map.get(bound, id, "")) do
            {n, ""} -> n
            _ -> nil
          end
      }
    end
  end

  @doc "The settings as a flat list of `{key, label, text}`, in the order a page shows them."
  @spec rows(map()) :: [row()]
  def rows(s) do
    [
      {:machine, "Machine type", join([s.arch, s.machine], " / ")},
      {:memory_max, "Memory (maximum)", mem(s.memory.max_kib)},
      {:memory_current, "Memory (now)", mem(s.memory.current_kib)},
      {:hugepages, "Huge pages", join(Enum.map(s.memory.hugepages, &hugepage/1), ", ")},
      {:vcpus, "vCPUs", vcpus(s.vcpus)},
      {:topology, "vCPU topology", topology(s.vcpus)},
      {:cpu_mode, "CPU mode", join([s.cpu.mode, s.cpu.model], " / ")},
      {:cpu_features, "CPU features",
       join(Enum.map(s.cpu.features, &"#{&1.policy} #{&1.name}"), ", ")},
      {:firmware, "Firmware", firmware(s.firmware)},
      {:boot_order, "Boot order", join(s.boot.order, ", ")},
      {:boot_menu, "Boot menu", yes_no(s.boot.menu)},
      {:tpm, "TPM", tpm(s.tpm)},
      {:watchdog, "Watchdog", watchdog(s.watchdog)},
      {:vsock, "vsock", vsock(s.vsock)},
      {:memballoon, "Memory balloon", (s.memballoon && s.memballoon.model) || ""},
      {:iothreads, "IO threads",
       if(s.iothreads > 0, do: Integer.to_string(s.iothreads), else: "")},
      {:cputune, "CPU pinning", cputune(s.cputune)},
      {:numatune, "NUMA tuning", numatune(s.numatune)},
      {:clock, "Clock", clock(s.clock)},
      {:features, "Features", join(s.features, ", ")},
      {:on_poweroff, "On power off", s.events.on_poweroff},
      {:on_reboot, "On reboot", s.events.on_reboot},
      {:on_crash, "On crash", s.events.on_crash}
    ]
  end

  # --- parsing ---

  defp settings(doc) do
    %{
      arch: text(doc, ~c"/domain/os/type/@arch"),
      machine: text(doc, ~c"/domain/os/type/@machine"),
      memory: memory(doc),
      vcpus: vcpus_of(doc),
      cpu: cpu(doc),
      firmware: firmware_of(doc),
      boot: boot(doc),
      tpm: tpm_of(doc),
      watchdog: watchdog_of(doc),
      vsock: vsock_of(doc),
      memballoon: memballoon(doc),
      iothreads: integer(text(doc, ~c"/domain/iothreads")),
      cputune: cputune_of(doc),
      numatune: numatune_of(doc),
      clock: clock_of(doc),
      features: for(el <- nodes(doc, ~c"/domain/features/*"), do: text(el, ~c"name(.)")),
      events: %{
        on_poweroff: text(doc, ~c"/domain/on_poweroff"),
        on_reboot: text(doc, ~c"/domain/on_reboot"),
        on_crash: text(doc, ~c"/domain/on_crash")
      }
    }
  end

  defp memory(doc) do
    max = kib(doc, ~c"/domain/maxMemory")
    configured = kib(doc, ~c"/domain/memory")
    current = kib(doc, ~c"/domain/currentMemory")

    %{
      # With memory hot-plug the ceiling is `maxMemory`, otherwise the configured size.
      max_kib: if(max > 0, do: max, else: configured),
      current_kib: if(current > 0, do: current, else: configured),
      hugepages:
        for page <- nodes(doc, ~c"/domain/memoryBacking/hugepages/page") do
          %{size_kib: kib(page, ~c"@size", ~c"@unit"), nodeset: text(page, ~c"@nodeset")}
        end ++
          if(nodes(doc, ~c"/domain/memoryBacking/hugepages[not(page)]") != [],
            do: [%{size_kib: 0, nodeset: ""}],
            else: []
          ),
      backing_source: text(doc, ~c"/domain/memoryBacking/source/@type"),
      access: text(doc, ~c"/domain/memoryBacking/access/@mode")
    }
  end

  defp vcpus_of(doc) do
    max = integer(text(doc, ~c"/domain/vcpu"))
    current = integer(text(doc, ~c"/domain/vcpu/@current"))

    %{
      max: max,
      count: if(current > 0, do: current, else: max),
      sockets: integer(text(doc, ~c"/domain/cpu/topology/@sockets")),
      cores: integer(text(doc, ~c"/domain/cpu/topology/@cores")),
      threads: integer(text(doc, ~c"/domain/cpu/topology/@threads"))
    }
  end

  defp cpu(doc) do
    %{
      mode: text(doc, ~c"/domain/cpu/@mode"),
      model: text(doc, ~c"/domain/cpu/model"),
      check: text(doc, ~c"/domain/cpu/@check"),
      migratable: text(doc, ~c"/domain/cpu/@migratable"),
      vendor: text(doc, ~c"/domain/cpu/vendor"),
      features:
        for f <- nodes(doc, ~c"/domain/cpu/feature") do
          %{policy: text(f, ~c"@policy", "require"), name: text(f, ~c"@name")}
        end
    }
  end

  defp firmware_of(doc) do
    loader = text(doc, ~c"/domain/os/loader")
    firmware = text(doc, ~c"/domain/os/@firmware")

    %{
      type:
        if(firmware in ["efi"] or loader != "" or nodes(doc, ~c"/domain/os/nvram") != [],
          do: "uefi",
          else: "bios"
        ),
      secure_boot: secure_boot(doc),
      loader: loader,
      nvram: text(doc, ~c"/domain/os/nvram")
    }
  end

  defp secure_boot(doc) do
    text(doc, ~c"/domain/os/loader/@secure") == "yes" or
      text(doc, ~c"/domain/os/firmware/feature[@name='secure-boot']/@enabled") == "yes" or
      nodes(doc, ~c"/domain/os/firmware/feature[@name='secure-boot'][@enabled='yes']") != []
  end

  defp boot(doc) do
    ordered =
      doc
      |> nodes(~c"/domain/devices/*[boot/@order]")
      |> Enum.map(fn el -> {integer(text(el, ~c"boot/@order")), boot_name(el)} end)
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))

    legacy = for el <- nodes(doc, ~c"/domain/os/boot"), do: text(el, ~c"@dev")

    %{
      order: if(ordered == [], do: legacy, else: ordered),
      by_device: ordered,
      devices: boot_choices(doc),
      menu: text(doc, ~c"/domain/os/bootmenu/@enable") == "yes"
    }
  end

  # The disks and interfaces a VM can boot from: `%{id: "disk:vda", label: "Disk vda (a.qcow2)"}`.
  defp boot_choices(doc) do
    disks =
      for el <- nodes(doc, ~c"/domain/devices/disk"), text(el, ~c"target/@dev") != "" do
        kind = text(el, ~c"@device", "disk")
        dev = text(el, ~c"target/@dev")
        %{id: "#{kind}:#{dev}", label: "#{disk_kind(kind)} #{dev}#{source_hint(el)}"}
      end

    nics =
      for el <- nodes(doc, ~c"/domain/devices/interface"), text(el, ~c"mac/@address") != "" do
        mac = text(el, ~c"mac/@address")
        %{id: "interface:#{mac}", label: "Network interface #{mac}"}
      end

    disks ++ nics
  end

  defp disk_kind("cdrom"), do: "CD-ROM"
  defp disk_kind("floppy"), do: "Floppy"
  defp disk_kind(_), do: "Disk"

  defp source_hint(el) do
    case text(el, ~c"source/@file", text(el, ~c"source/@dev")) do
      "" -> ""
      path -> " (" <> Path.basename(path) <> ")"
    end
  end

  defp boot_name(el) do
    case text(el, ~c"name(.)") do
      "disk" -> "#{text(el, ~c"@device", "disk")}:#{text(el, ~c"target/@dev")}"
      "interface" -> "interface:#{text(el, ~c"mac/@address")}"
      other -> other
    end
  end

  defp tpm_of(doc) do
    case nodes(doc, ~c"/domain/devices/tpm") do
      [] ->
        nil

      [el | _] ->
        %{
          model: text(el, ~c"@model"),
          version: text(el, ~c"backend/@version"),
          backend: text(el, ~c"backend/@type")
        }
    end
  end

  defp watchdog_of(doc) do
    case nodes(doc, ~c"/domain/devices/watchdog") do
      [] -> nil
      [el | _] -> %{model: text(el, ~c"@model"), action: text(el, ~c"@action")}
    end
  end

  defp vsock_of(doc) do
    case nodes(doc, ~c"/domain/devices/vsock") do
      [] -> nil
      [el | _] -> %{cid: text(el, ~c"cid/@address"), model: text(el, ~c"@model")}
    end
  end

  defp memballoon(doc) do
    case nodes(doc, ~c"/domain/devices/memballoon") do
      [] -> nil
      [el | _] -> %{model: text(el, ~c"@model")}
    end
  end

  defp cputune_of(doc) do
    case nodes(doc, ~c"/domain/cputune") do
      [] ->
        nil

      [el | _] ->
        %{
          vcpupin:
            for(
              p <- nodes(el, ~c"vcpupin"),
              do: %{vcpu: text(p, ~c"@vcpu"), cpuset: text(p, ~c"@cpuset")}
            ),
          emulatorpin: text(el, ~c"emulatorpin/@cpuset"),
          iothreadpin:
            for(
              p <- nodes(el, ~c"iothreadpin"),
              do: %{iothread: text(p, ~c"@iothread"), cpuset: text(p, ~c"@cpuset")}
            ),
          shares: text(el, ~c"shares"),
          period: text(el, ~c"period"),
          quota: text(el, ~c"quota")
        }
    end
  end

  defp numatune_of(doc) do
    case nodes(doc, ~c"/domain/numatune") do
      [] ->
        nil

      [el | _] ->
        %{
          mode: text(el, ~c"memory/@mode"),
          nodeset: text(el, ~c"memory/@nodeset"),
          memnodes:
            for(
              m <- nodes(el, ~c"memnode"),
              do: %{
                cellid: text(m, ~c"@cellid"),
                mode: text(m, ~c"@mode"),
                nodeset: text(m, ~c"@nodeset")
              }
            )
        }
    end
  end

  defp clock_of(doc) do
    %{
      offset: text(doc, ~c"/domain/clock/@offset"),
      timers:
        for t <- nodes(doc, ~c"/domain/clock/timer") do
          %{
            name: text(t, ~c"@name"),
            tickpolicy: text(t, ~c"@tickpolicy"),
            present: text(t, ~c"@present")
          }
        end
    }
  end

  # --- text of the rows ---

  defp mem(0), do: ""
  defp mem(kib) when rem(kib, 1_048_576) == 0, do: "#{div(kib, 1_048_576)} GiB"
  defp mem(kib) when rem(kib, 1024) == 0, do: "#{div(kib, 1024)} MiB"
  defp mem(kib), do: "#{kib} KiB"

  defp hugepage(%{size_kib: 0}), do: "default size"
  defp hugepage(%{size_kib: size, nodeset: ""}), do: mem(size)
  defp hugepage(%{size_kib: size, nodeset: set}), do: "#{mem(size)} on node #{set}"

  defp vcpus(%{count: 0}), do: ""
  defp vcpus(%{count: n, max: max}) when max > n, do: "#{n} of #{max}"
  defp vcpus(%{count: n}), do: Integer.to_string(n)

  defp topology(%{sockets: 0}), do: ""

  defp topology(%{sockets: s, cores: c, threads: t}),
    do: "#{s} socket(s), #{c} core(s), #{t} thread(s)"

  defp firmware(%{type: type, secure_boot: sb}),
    do: if(sb, do: "#{type}, secure boot", else: type)

  defp tpm(nil), do: ""
  defp tpm(t), do: join([t.model, if(t.version != "", do: "v" <> t.version), t.backend], " ")

  defp watchdog(nil), do: ""
  defp watchdog(w), do: join([w.model, if(w.action != "", do: "action " <> w.action)], ", ")

  defp vsock(nil), do: ""
  defp vsock(%{cid: ""}), do: "yes"
  defp vsock(%{cid: cid}), do: "cid " <> cid

  defp cputune(nil), do: ""

  defp cputune(c) do
    pins = Enum.map(c.vcpupin, &"vcpu #{&1.vcpu} on #{&1.cpuset}")

    [
      pins,
      if(c.emulatorpin != "", do: ["emulator on " <> c.emulatorpin], else: []),
      Enum.map(c.iothreadpin, &"iothread #{&1.iothread} on #{&1.cpuset}"),
      if(c.shares != "", do: ["shares " <> c.shares], else: []),
      if(c.quota != "", do: ["quota " <> c.quota], else: [])
    ]
    |> List.flatten()
    |> join(", ")
  end

  defp numatune(nil), do: ""

  defp numatune(n) do
    base = join([n.mode, if(n.nodeset != "", do: "nodes " <> n.nodeset)], " ")
    nodes = Enum.map(n.memnodes, &"cell #{&1.cellid}: #{&1.mode} #{&1.nodeset}")
    join([base | nodes], "; ")
  end

  defp clock(%{offset: offset, timers: timers}) do
    join([offset | Enum.map(timers, &("#{&1.name} #{&1.tickpolicy}" |> String.trim()))], ", ")
  end

  defp yes_no(true), do: "yes"
  defp yes_no(false), do: "no"

  defp join(parts, sep), do: parts |> Enum.reject(&(&1 in [nil, "", false])) |> Enum.join(sep)

  # --- XML helpers (the same style as `Svmm.VmDevices`) ---

  defp kib(el, path, unit_path \\ nil) do
    unit_path = unit_path || path ++ ~c"/@unit"

    case integer(text(el, path)) do
      0 -> 0
      n -> round(n * unit_kib(text(el, unit_path, "KiB")))
    end
  end

  defp unit_kib(unit) when unit in ["b", "bytes"], do: 1 / 1024
  defp unit_kib(unit) when unit in ["KiB", "k"], do: 1
  defp unit_kib(unit) when unit in ["MiB", "M"], do: 1024
  defp unit_kib(unit) when unit in ["GiB", "G"], do: 1024 * 1024
  defp unit_kib(unit) when unit in ["TiB", "T"], do: 1024 * 1024 * 1024
  defp unit_kib(_unit), do: 1

  defp integer(text) do
    case Integer.parse(text) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp nodes(el, path), do: :xmerl_xpath.string(path, el)

  defp text(el, path, default \\ "") do
    case :xmerl_xpath.string(~c"string(" ++ path ++ ~c")", el) do
      {:xmlObj, :string, []} -> default
      {:xmlObj, :string, value} -> value |> List.to_string() |> String.trim()
      _ -> default
    end
  end
end
