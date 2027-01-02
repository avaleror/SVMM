defmodule SvmmWeb.VmDeleteLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Commands, Event, Ingress}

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

  defp open_delete(conn, ctx) do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
    view |> element("#vm-action-delete") |> render_click()
    view
  end

  test "the dialog lists the disks: only the VM's own are checked", %{conn: conn} = ctx do
    view = open_delete(conn, ctx)

    assert has_element?(view, "#delete-disks input[value='/images/own.qcow2'][checked]")
    refute has_element?(view, "#delete-disks input[value='/images/base.qcow2'][checked]")
    refute has_element?(view, "#delete-disks input[value='/isos/install.iso'][checked]")
    refute has_element?(view, "#delete-disks input[value='/images/taken.qcow2'][checked]")
    assert has_element?(view, "#delete-disks input[value='/images/taken.qcow2'][disabled]")
    assert has_element?(view, "#delete-disks", "used by vm-two")
    assert has_element?(view, "#delete-disks", "CD-ROM")
    assert has_element?(view, "#delete-disks", "read-only")
  end

  test "deleting sends the checked disks and leaves the page", %{conn: conn} = ctx do
    view = open_delete(conn, ctx)
    refute_received {:sent, _, _}

    view |> form("#delete-vm-form") |> render_submit()

    agent = ctx.agent
    uuid = ctx.uuid

    assert_receive {:sent, ^agent,
                    %{action: :delete_vm, params: %{vm_uuid: ^uuid, remove_paths: paths}} = cmd}

    assert paths == ["/images/own.qcow2"]

    result = %{status: :ok, data: %{"removed" => "/images/own.qcow2", "kept" => ""}}
    :ok = Commands.complete(cmd.id, agent, result)
    assert_redirect(view, "/vms")
  end

  test "the operator can add an ISO, never a disk another VM uses", %{conn: conn} = ctx do
    view = open_delete(conn, ctx)

    view
    |> form("#delete-vm-form",
      delete: %{paths: ["/images/own.qcow2", "/isos/install.iso"]}
    )
    |> render_submit()

    assert_receive {:sent, _, %{action: :delete_vm, params: %{remove_paths: paths}}}
    assert Enum.sort(paths) == ["/images/own.qcow2", "/isos/install.iso"]
  end

  test "a forged path is dropped", %{conn: conn} = ctx do
    view = open_delete(conn, ctx)

    render_submit(view, "delete_vm", %{
      "delete" => %{"paths" => ["/etc/passwd", "/images/taken.qcow2"]}
    })

    assert_receive {:sent, _, %{action: :delete_vm, params: %{remove_paths: []}}}
  end

  test "a VM with snapshots says they go with it and can delete their files",
       %{conn: conn} = ctx do
    refute has_element?(open_delete(conn, ctx), "#delete-snapshots")

    send_event(ctx.agent, :vm, %{
      change: :modified,
      uuid: ctx.uuid,
      name: "vm-one",
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: ctx.xml,
      snapshot_count: 2
    })

    view = open_delete(conn, ctx)
    assert has_element?(view, "#delete-snapshots", "2 snapshot(s)")
    assert has_element?(view, "#delete-snapshot-files[checked]")

    view |> form("#delete-vm-form") |> render_submit()
    assert_receive {:sent, _, %{action: :delete_vm, params: %{remove_snapshot_files: true}}}
  end

  test "cancel closes the confirmation", %{conn: conn} = ctx do
    view = open_delete(conn, ctx)
    view |> element("#cancel-delete-vm") |> render_click()
    refute has_element?(view, "#delete-vm-form")
    refute_received {:sent, _, _}
  end

  test "a refusal from the agent is shown and the VM stays", %{conn: conn} = ctx do
    view = open_delete(conn, ctx)
    view |> form("#delete-vm-form") |> render_submit()
    assert_receive {:sent, agent, %{action: :delete_vm} = cmd}

    :ok =
      Commands.complete(cmd.id, agent, %{
        status: :error,
        error_code: :hypervisor_error,
        message: "cannot undefine"
      })

    assert render(view) =~ "cannot undefine"
    assert has_element?(view, "#vm-action-delete")
  end
end
