defmodule SvmmWeb.VmMediaLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}

  defmodule StubTransport do
    @moduledoc false
    @behaviour Svmm.Agents.Transport

    @impl true
    def send_command(agent_id, command) do
      send(Application.fetch_env!(:svmm, :stub_pid), {:sent, agent_id, command})
      :ok
    end

    @impl true
    def connected?(_agent_id), do: true

    @impl true
    def connected_count, do: 1
  end

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    previous = Application.fetch_env(:svmm, :agent_transport)
    Application.put_env(:svmm, :agent_transport, StubTransport)
    Application.put_env(:svmm, :stub_pid, self())

    on_exit(fn ->
      Application.delete_env(:svmm, :stub_pid)

      case previous do
        {:ok, value} -> Application.put_env(:svmm, :agent_transport, value)
        :error -> Application.delete_env(:svmm, :agent_transport)
      end
    end)

    n = System.unique_integer([:positive])
    agent = "del-agent-#{n}"
    uuid = "del-vm-#{n}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: "del-host-#{n}", hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    disk = fn dev, path, extra ->
      "<disk type='file' device='#{dev}'><source file='#{path}'/><target dev='#{Path.basename(path)}'/>#{extra}</disk>"
    end

    xml =
      "<domain><name>vm-one</name><uuid>#{uuid}</uuid><devices>" <>
        disk.("disk", "/images/own.qcow2", "") <>
        disk.("disk", "/images/base.qcow2", "<readonly/>") <>
        disk.("disk", "/images/taken.qcow2", "") <>
        disk.("cdrom", "/isos/install.iso", "") <> "</devices></domain>"

    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid <> "-two",
      name: "vm-two",
      state: :shutoff,
      vcpus: 1,
      memory_bytes: 1024,
      xml:
        "<domain><name>vm-two</name><devices>" <>
          disk.("disk", "/images/taken.qcow2", "") <> "</devices></domain>"
    })

    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: "vm-one",
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: xml
    })

    {:ok, agent: agent, uuid: uuid, xml: xml}
  end

  defp send_event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  defp open(conn, ctx) do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=hardware")
    view
  end

  test "the VM page lists its CD-ROM drive with the inserted image", %{conn: conn} = ctx do
    view = open(conn, ctx)
    assert has_element?(view, "#vm-cdroms")

    assert has_element?(view, "#cdrom-install_iso", "") or
             has_element?(view, "#vm-cdroms", "/isos/install.iso")

    assert has_element?(view, "#cdrom-install_iso-eject")
  end

  test "inserting sends change_media with the typed path", %{conn: conn} = ctx do
    view = open(conn, ctx)

    view
    |> form("#cdrom-install_iso-form", media: %{target: "install.iso", path: " /isos/other.iso "})
    |> render_submit()

    agent = ctx.agent
    uuid = ctx.uuid

    assert_receive {:sent, ^agent,
                    %{
                      action: :change_media,
                      params: %{vm_uuid: ^uuid, target: "install.iso", path: "/isos/other.iso"}
                    }}
  end

  test "eject sends an empty path", %{conn: conn} = ctx do
    view = open(conn, ctx)
    view |> element("#cdrom-install_iso-eject") |> render_click()
    assert_receive {:sent, _, %{action: :change_media, params: %{path: ""}}}
  end

  test "an unknown drive is refused", %{conn: conn} = ctx do
    view = open(conn, ctx)
    render_click(view, "change_media", %{"target" => "nope", "path" => ""})
    assert render(view) =~ "not available"
    refute_received {:sent, _, _}
  end

  test "a relative path is refused", %{conn: conn} = ctx do
    view = open(conn, ctx)

    render_submit(view, "change_media", %{
      "media" => %{"target" => "install.iso", "path" => "a.iso"}
    })

    assert render(view) =~ "absolute path"
    refute_received {:sent, _, _}
  end
end
