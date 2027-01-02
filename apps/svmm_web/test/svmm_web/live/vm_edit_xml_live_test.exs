defmodule SvmmWeb.VmEditXmlLiveTest do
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
    agent = "ed-agent-#{n}"
    uuid = "ed-vm-#{n}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: "ed-host-#{n}", hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    xml = "<domain><name>vm-one</name><uuid>#{uuid}</uuid><devices/></domain>"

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

  defp open_editor(conn, ctx) do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=advanced")
    view |> element("#edit-xml") |> render_click()
    view
  end

  defp save(view, xml),
    do: view |> form("#xml-edit-form", xml_edit: %{xml: xml}) |> render_submit()

  test "the XML is edited and sent to the agent that owns the VM", %{conn: conn} = ctx do
    view = open_editor(conn, ctx)
    assert has_element?(view, "#xml-edit-form textarea", "vm-one")
    refute has_element?(view, "#vm-xml")

    edited =
      String.replace(
        ctx.xml,
        "<devices/>",
        "<devices><graphics type='vnc' listen='127.0.0.1'/></devices>"
      )

    save(view, edited)

    agent = ctx.agent

    assert_receive {:sent, ^agent,
                    %{action: :define_vm, params: %{xml: ^edited, start: false}} = cmd}

    :ok = Commands.complete(cmd.id, agent, %{status: :ok})
    _ = render(view)
    refute has_element?(view, "#xml-edit-form")
    assert has_element?(view, "#vm-xml")
  end

  test "a name or UUID that changed is refused, nothing is sent", %{conn: conn} = ctx do
    view = open_editor(conn, ctx)

    save(view, String.replace(ctx.xml, "vm-one", "other"))
    assert has_element?(view, "#xml-edit-error", "must stay vm-one")

    save(view, String.replace(ctx.xml, ctx.uuid, "another-uuid"))
    assert has_element?(view, "#xml-edit-error", "UUID")

    save(view, "<domain")
    assert has_element?(view, "#xml-edit-error", "not valid XML")
    refute_received {:sent, _, _}
  end

  test "VNC on every interface is refused", %{conn: conn} = ctx do
    view = open_editor(conn, ctx)

    save(
      view,
      String.replace(
        ctx.xml,
        "<devices/>",
        "<devices><graphics type='vnc' listen='0.0.0.0'/></devices>"
      )
    )

    assert has_element?(view, "#xml-edit-error", "0.0.0.0")
    refute_received {:sent, _, _}
  end

  test "cancel leaves the XML as it was", %{conn: conn} = ctx do
    view = open_editor(conn, ctx)
    view |> element("#cancel-edit") |> render_click()
    refute has_element?(view, "#xml-edit-form")
    assert has_element?(view, "#vm-xml")
  end
end
