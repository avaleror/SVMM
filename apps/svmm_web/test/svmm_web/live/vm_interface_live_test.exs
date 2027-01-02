defmodule SvmmWeb.VmInterfaceLiveTest do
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
  @mac1 "52:54:00:00:00:01"
  @mac2 "52:54:00:00:00:02"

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
    agent = "nic-agent-#{n}"
    uuid = "nic-vm-#{n}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: "nic-host-#{n}", hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    xml =
      "<domain><name>vm-one</name><uuid>#{uuid}</uuid><devices>" <>
        "<interface type='network'><mac address='#{@mac1}'/><source network='default'/><model type='virtio'/></interface>" <>
        "<interface type='bridge'><mac address='#{@mac2}'/><source bridge='br0'/><model type='e1000'/><link state='down'/></interface>" <>
        "</devices></domain>"

    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: "vm-one",
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: xml
    })

    {:ok, agent: agent, uuid: uuid}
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

  test "the buttons fit the link state", %{conn: conn} = ctx do
    view = open(conn, ctx)
    assert has_element?(view, "#vm-interfaces-0-link", "Unplug")
    assert has_element?(view, "#vm-interfaces-1-link", "Plug")
    assert has_element?(view, "#vm-interfaces-1", "unplugged")
    assert has_element?(view, "#vm-interfaces-0-remove")
    assert has_element?(view, "#vm-interfaces-add-form")
  end

  test "plug, unplug and remove send the command", %{conn: conn} = ctx do
    view = open(conn, ctx)
    agent = ctx.agent
    uuid = ctx.uuid

    view |> element("#vm-interfaces-0-link") |> render_click()

    assert_receive {:sent, ^agent,
                    %{
                      action: :change_interface,
                      params: %{vm_uuid: ^uuid, op: :set_link, mac: @mac1, link_up: false}
                    }}

    view |> element("#vm-interfaces-1-link") |> render_click()
    assert_receive {:sent, ^agent, %{params: %{op: :set_link, mac: @mac2, link_up: true}}}

    view |> element("#vm-interfaces-1-remove") |> render_click()
    assert_receive {:sent, ^agent, %{params: %{op: :remove, mac: @mac2}}}
  end

  test "the add and edit forms send what the operator described", %{conn: conn} = ctx do
    view = open(conn, ctx)
    agent = ctx.agent

    view
    |> form("#vm-interfaces-add-form", %{
      "nic" => %{"type" => "bridge", "source" => " br1 ", "model" => "e1000", "mac" => ""}
    })
    |> render_submit()

    assert_receive {:sent, ^agent,
                    %{
                      action: :change_interface,
                      params: %{op: :add, type: "bridge", source: "br1", model: "e1000", mac: ""}
                    }}

    view
    |> form("#vm-interfaces-0-edit-form", %{
      "nic" => %{
        "type" => "network",
        "source" => "lab",
        "model" => "virtio",
        "new_mac" => "52:54:00:aa:bb:cc"
      }
    })
    |> render_submit()

    assert_receive {:sent, ^agent,
                    %{
                      params: %{
                        op: :edit,
                        mac: @mac1,
                        new_mac: "52:54:00:aa:bb:cc",
                        source: "lab"
                      }
                    }}
  end

  test "a request that does not fit is refused before anything is sent", %{conn: conn} = ctx do
    view = open(conn, ctx)

    view
    |> form("#vm-interfaces-add-form", %{"nic" => %{"mac" => "nope"}})
    |> render_submit()

    assert has_element?(view, "#flash-error", "not valid")

    render_hook(view, "nic", %{"op" => "remove", "mac" => "52:54:00:99:99:99"})
    assert has_element?(view, "#flash-error", "not available")
    render_hook(view, "nic", %{"op" => "explode", "mac" => @mac1})
    render_hook(view, "nic_edit", %{"nic" => %{"mac" => "52:54:00:99:99:99"}})
    refute_receive {:sent, _, _}
  end

  test "the answer is reported", %{conn: conn} = ctx do
    view = open(conn, ctx)
    agent = ctx.agent

    view |> element("#vm-interfaces-0-link") |> render_click()
    assert_receive {:sent, ^agent, %{id: id}}
    :ok = Svmm.Agents.Commands.complete(id, agent, %{status: :ok, data: %{}})
    assert has_element?(view, "#flash-info", "Interface updated")

    view |> element("#vm-interfaces-0-link") |> render_click()
    assert_receive {:sent, ^agent, %{id: id2}}

    :ok =
      Svmm.Agents.Commands.complete(id2, agent, %{
        status: :error,
        error_code: :invalid_state,
        message: "the VM has no such NIC",
        data: %{}
      })

    assert has_element?(view, "#flash-error", "no such NIC")
  end

  test "the source is suggested from the host and an unknown one is refused",
       %{conn: conn} = ctx do
    send_event(ctx.agent, :host_resources, %{
      networks: [%{name: "lab", bridge: "virbr1"}],
      pools: [],
      interfaces: [%{name: "br0", kind: "bridge"}, %{name: "eth0", kind: "ethernet"}]
    })

    view = open(conn, ctx)
    agent = ctx.agent

    assert has_element?(view, "#vm-interfaces-add-sources option[value=lab]")
    assert has_element?(view, "#vm-interfaces-add-sources option[value=br0]")
    refute has_element?(view, "#vm-interfaces-add-sources option[value=eth0]")

    view
    |> form("#vm-interfaces-add-form", %{
      "nic" => %{"type" => "bridge", "source" => "nope", "model" => "virtio", "mac" => ""}
    })
    |> render_submit()

    assert render(view) =~ "the host has no bridge nope"
    refute_receive {:sent, ^agent, %{params: %{op: :add}}}

    view
    |> form("#vm-interfaces-add-form", %{
      "nic" => %{"type" => "network", "source" => "lab", "model" => "virtio", "mac" => ""}
    })
    |> render_submit()

    assert_receive {:sent, ^agent, %{params: %{op: :add, source: "lab"}}}
  end
end
