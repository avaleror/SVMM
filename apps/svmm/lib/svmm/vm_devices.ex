defmodule Svmm.VmDevices do
  @moduledoc """
  The disks and network interfaces of a VM, read from its libvirt domain XML.

  Everything the page shows about a VM's devices is in the XML the agent already
  reports, so no extra agent message is needed. Parsing is done with OTP's `:xmerl`
  (nothing to install). The XML may have been written by an operator (`define_vm`), so
  documents with a DTD or entities are refused before parsing, which closes the entity
  expansion attacks, and anything that does not parse gives `{:error, :invalid_xml}`
  instead of raising.
  """

  @type disk :: %{
          device: String.t(),
          target: String.t(),
          bus: String.t(),
          format: String.t(),
          source: String.t(),
          type: String.t(),
          cache: String.t(),
          discard: String.t(),
          io: String.t(),
          readonly?: boolean(),
          shareable?: boolean()
        }
  @type filesystem :: %{
          driver: String.t(),
          source: String.t(),
          target: String.t(),
          readonly?: boolean()
        }
  @type interface :: %{
          type: String.t(),
          mac: String.t(),
          model: String.t(),
          source: String.t(),
          target: String.t(),
          link: String.t()
        }

  @doc "Disks (hard disks, CD-ROMs, floppies) and network interfaces of the domain XML."
  @spec parse(String.t() | nil) ::
          {:ok, %{disks: [disk()], interfaces: [interface()], filesystems: [filesystem()]}}
          | {:error, :invalid_xml}
  def parse(xml) when is_binary(xml) do
    if String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) do
      {:error, :invalid_xml}
    else
      scan(xml)
    end
  end

  def parse(_xml), do: {:error, :invalid_xml}

  @doc """
  The address a VNC display of the domain listens on when it is not local, or `nil`.

  The agent only relays a console whose VNC listens on a loopback address or a unix socket
  (anything else is open to the network without SVMM's login), so a domain that fails this
  can be flagged before anybody presses Console. A domain that does not say where it listens
  (libvirt picks it when the VM starts) gives `nil`: only the running XML tells.
  """
  @spec vnc_exposed(String.t() | nil) :: String.t() | nil
  def vnc_exposed(xml) when is_binary(xml) do
    if String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) do
      nil
    else
      {doc, _rest} = Svmm.Xml.scan(xml)

      doc
      |> nodes(~c"/domain/devices/graphics[@type='vnc']")
      |> Enum.find_value(&exposed_address/1)
    end
  catch
    _kind, _reason -> nil
  end

  def vnc_exposed(_xml), do: nil

  defp exposed_address(el) do
    socket? = text(el, ~c"@socket") != "" or nodes(el, ~c"listen[@type='socket']") != []

    address =
      case text(el, ~c"@listen") do
        "" -> text(el, ~c"listen[@type='address']/@address")
        address -> address
      end

    if socket? or address == "" or loopback?(address), do: nil, else: address
  end

  defp loopback?("localhost"), do: true

  defp loopback?(address) do
    case :inet.parse_address(String.to_charlist(address)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  @doc """
  The name and UUID in a domain XML (`""` for what it does not say), or `:error` when it
  does not parse. Used to check that an edit still describes the same VM.
  """
  @spec identity(String.t() | nil) :: {:ok, %{name: String.t(), uuid: String.t()}} | :error
  def identity(xml) when is_binary(xml) do
    if String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) do
      :error
    else
      {doc, _rest} = Svmm.Xml.scan(xml)
      {:ok, %{name: text(doc, ~c"/domain/name"), uuid: text(doc, ~c"/domain/uuid")}}
    end
  catch
    _kind, _reason -> :error
  end

  def identity(_xml), do: :error

  @doc """
  What the create form can say about a domain XML: name, memory in MiB, vCPUs, whether it has
  a VNC display and a serial console, plus its disks and interfaces. `:error` when it does not
  parse. Values the XML does not state come back empty (`""`, `0` or `false`).
  """
  @spec overview(String.t() | nil) :: {:ok, map()} | :error
  def overview(xml) when is_binary(xml) do
    if String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) do
      :error
    else
      {doc, _rest} = Svmm.Xml.scan(xml)
      {:ok, %{disks: disks, interfaces: interfaces}} = scan(xml)

      {:ok,
       %{
         name: text(doc, ~c"/domain/name"),
         memory_mib: memory_mib(doc),
         vcpus: integer(text(doc, ~c"/domain/vcpu")),
         vnc?: nodes(doc, ~c"/domain/devices/graphics[@type='vnc']") != [],
         serial?:
           nodes(doc, ~c"/domain/devices/serial") != [] or
             nodes(doc, ~c"/domain/devices/console") != [],
         disks: disks,
         interfaces: interfaces
       }}
    end
  catch
    _kind, _reason -> :error
  end

  def overview(_xml), do: :error

  defp memory_mib(doc) do
    kib =
      case integer(text(doc, ~c"/domain/memory")) do
        0 -> 0
        n -> round(n * unit_kib(text(doc, ~c"/domain/memory/@unit", "KiB")))
      end

    div(kib, 1024)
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

  defp scan(xml) do
    {doc, _rest} = Svmm.Xml.scan(xml)

    {:ok,
     %{
       disks: doc |> nodes(~c"/domain/devices/disk") |> Enum.map(&disk/1),
       interfaces: doc |> nodes(~c"/domain/devices/interface") |> Enum.map(&interface/1),
       filesystems: doc |> nodes(~c"/domain/devices/filesystem") |> Enum.map(&filesystem/1)
     }}
  catch
    _kind, _reason -> {:error, :invalid_xml}
  end

  defp disk(el) do
    type = text(el, ~c"@type")

    %{
      device: text(el, ~c"@device", "disk"),
      target: text(el, ~c"target/@dev"),
      bus: text(el, ~c"target/@bus"),
      format: text(el, ~c"driver/@type"),
      source: disk_source(el, type),
      type: type,
      cache: text(el, ~c"driver/@cache"),
      discard: text(el, ~c"driver/@discard"),
      io: text(el, ~c"driver/@io"),
      readonly?: nodes(el, ~c"readonly") != [],
      shareable?: nodes(el, ~c"shareable") != []
    }
  end

  # What the disk points at depends on the disk type.
  defp disk_source(el, "file"), do: text(el, ~c"source/@file")
  defp disk_source(el, "block"), do: text(el, ~c"source/@dev")
  defp disk_source(el, "dir"), do: text(el, ~c"source/@dir")

  defp disk_source(el, "volume"),
    do: text(el, ~c"source/@pool") <> "/" <> text(el, ~c"source/@volume")

  defp disk_source(el, "network") do
    protocol = text(el, ~c"source/@protocol")
    name = text(el, ~c"source/@name")
    if protocol == "", do: name, else: protocol <> "://" <> name
  end

  defp disk_source(_el, _type), do: ""

  defp filesystem(el) do
    %{
      driver: text(el, ~c"driver/@type", "path"),
      source: text(el, ~c"source/@dir"),
      target: text(el, ~c"target/@dir"),
      readonly?: nodes(el, ~c"readonly") != []
    }
  end

  defp interface(el) do
    type = text(el, ~c"@type")

    %{
      type: type,
      mac: text(el, ~c"mac/@address"),
      model: text(el, ~c"model/@type"),
      source: interface_source(el, type),
      target: text(el, ~c"target/@dev"),
      link: text(el, ~c"link/@state", "up")
    }
  end

  defp interface_source(el, "network"), do: text(el, ~c"source/@network")
  defp interface_source(el, "bridge"), do: text(el, ~c"source/@bridge")
  defp interface_source(el, "direct"), do: text(el, ~c"source/@dev")
  defp interface_source(_el, _type), do: ""

  defp nodes(el, path), do: :xmerl_xpath.string(path, el)

  defp text(el, path, default \\ "") do
    case :xmerl_xpath.string(~c"string(" ++ path ++ ~c")", el) do
      {:xmlObj, :string, []} -> default
      {:xmlObj, :string, value} -> List.to_string(value)
      _ -> default
    end
  end
end
