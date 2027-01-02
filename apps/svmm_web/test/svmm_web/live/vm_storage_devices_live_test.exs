defmodule SvmmWeb.VmStorageDevicesLiveTest do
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
    agent = "dev-agent-#{n}"
    uuid = "dev-vm-#{n}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: "dev-host-#{n}", hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    xml =
      "<domain><name>vm-dev</name><uuid>#{uuid}</uuid><devices>" <>
        "<disk type='file' device='disk'><driver name='qemu' type='qcow2' cache='none'/>" <>
        "<source file='/images/a.qcow2'/><target dev='vda' bus='virtio'/></disk>" <>
        "<filesystem type='mount' accessmode='passthrough'><driver type='virtiofs'/>" <>
        "<source dir='/srv/data'/><target dir='data'/><readonly/></filesystem>" <>
        "</devices></domain>"

    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: "vm-dev",
      state: :shutoff,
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

  test "the page lists the shared directories and the disk controls", %{conn: conn} = ctx do
    view = open(conn, ctx)
    assert has_element?(view, "#vm-shares-data", "/srv/data")
    assert has_element?(view, "#vm-shares-data", "read-only")
    assert has_element?(view, "#vm-disk-rows-vda-detach")
    assert has_element?(view, "#vm-disk-add-form")
  end

  test "detaching a disk of a running VM says to unmount it first", %{conn: conn} = ctx do
    hint = "#vm-disk-rows-vda-detach[data-confirm*='Unmount it in the guest first']"
    refute conn |> open(ctx) |> has_element?(hint)

    send_event(ctx.agent, :vm, %{
      change: :updated,
      uuid: ctx.uuid,
      name: "vm-dev",
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: ctx.xml
    })

    assert conn |> open(ctx) |> has_element?(hint)
  end

  test "the disk forms send what the operator described", %{conn: conn} = ctx do
    view = open(conn, ctx)
    agent = ctx.agent
    uuid = ctx.uuid

    view
    |> form("#vm-disk-add-form", %{
      "disk" => %{"size_gb" => "20", "format" => "qcow2", "bus" => "virtio", "cache" => "none"}
    })
    |> render_submit()

    # A size without a pool is not a valid source: refused before anything is sent.
    refute_receive {:sent, _, _}, 50
    assert has_element?(view, "#flash-error")

    view
    |> form("#vm-disk-add-form", %{
      "disk" => %{
        "pool" => "",
        "path" => " /images/b.qcow2 ",
        "bus" => "sata",
        "cache" => "default"
      }
    })
    |> render_submit()

    assert_receive {:sent, ^agent,
                    %{
                      action: :change_disk,
                      params: %{
                        vm_uuid: ^uuid,
                        op: :add,
                        path: "/images/b.qcow2",
                        bus: "sata",
                        cache: ""
                      }
                    }}

    view
    |> form("#vm-disk-rows-vda-edit", %{"disk" => %{"cache" => "writeback", "readonly" => "true"}})
    |> render_submit()

    assert_receive {:sent, ^agent,
                    %{params: %{op: :edit, target: "vda", cache: "writeback", readonly: true}}}

    view |> element("#vm-disk-rows-vda-delete") |> render_click()

    assert_receive {:sent, ^agent, %{params: %{op: :remove, target: "vda", delete_image: true}}}
  end

  test "sharing a directory and removing a share", %{conn: conn} = ctx do
    view = open(conn, ctx)
    agent = ctx.agent

    view
    |> form("#vm-shares-add-form", %{
      "share" => %{"source_dir" => " /srv/more ", "target" => "more", "readonly" => "true"}
    })
    |> render_submit()

    assert_receive {:sent, ^agent,
                    %{
                      action: :change_filesystem,
                      params: %{op: :add, source_dir: "/srv/more", target: "more", readonly: true}
                    }}

    view |> element("#vm-shares-data-remove") |> render_click()
    assert_receive {:sent, ^agent, %{params: %{op: :remove, target: "data"}}}

    view
    |> form("#vm-shares-add-form", %{"share" => %{"source_dir" => "relative", "target" => "x"}})
    |> render_submit()

    refute_receive {:sent, _, _}, 50
  end

  test "an operator cannot share a host directory or attach a disk by path",
       %{conn: conn} = ctx do
    {:ok, cluster} = Svmm.Topology.create_cluster("ops-#{System.unique_integer([:positive])}")
    host = Svmm.Inventory.get_vm(ctx.agent, ctx.uuid).host_uuid
    :ok = Svmm.Topology.assign_host(host, cluster.id)
    %{conn: conn} = log_in_as(conn, ["power_user"], [cluster.id])
    view = open(conn, ctx)

    html =
      view
      |> form("#vm-shares-add-form", %{"share" => %{"source_dir" => "/etc", "target" => "etc"}})
      |> render_submit()

    assert html =~ "for administrators"

    html =
      view
      |> form("#vm-disk-add-form", %{"disk" => %{"path" => "/images/b.qcow2"}})
      |> render_submit()

    assert html =~ "for administrators"
    refute_receive {:sent, _, _}, 50
  end

  test "the answer is reported", %{conn: conn} = ctx do
    view = open(conn, ctx)
    agent = ctx.agent

    view |> element("#vm-shares-data-remove") |> render_click()
    assert_receive {:sent, ^agent, %{id: id}}
    :ok = Svmm.Agents.Commands.complete(id, agent, %{status: :ok, data: %{}})
    assert has_element?(view, "#flash-info", "Saved")
  end
end
