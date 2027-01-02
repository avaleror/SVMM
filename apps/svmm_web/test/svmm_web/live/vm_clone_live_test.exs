defmodule SvmmWeb.VmCloneLiveTest do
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
    agent = "clone-agent-#{n}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: "clone-host-#{n}", hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    off = "clone-off-#{n}"
    on = "clone-on-#{n}"
    add_vm(agent, off, "vm-off", :shutoff)
    add_vm(agent, on, "vm-on", :running)

    {:ok, agent: agent, off: off, on: on}
  end

  defp add_vm(agent, uuid, name, state) do
    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: name,
      state: state,
      vcpus: 1,
      memory_bytes: 1024,
      xml: "<domain><name>#{name}</name><uuid>#{uuid}</uuid></domain>"
    })
  end

  defp send_event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  test "a shut-off VM opens the clone dialog with a suggested name", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}")
    view |> element("#vm-action-clone") |> render_click()

    assert has_element?(view, "#clone-vm-form")
    assert has_element?(view, "#clone-name[value='vm-off-clone']")
    refute_received {:sent, _, _}
  end

  test "a running VM cannot be cloned", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}")
    view |> element("#vm-action-clone") |> render_click()

    refute has_element?(view, "#clone-vm-form")
    assert render(view) =~ "Stop the VM first"
  end

  test "cloning sends the command and opens the copy when it is made", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}")
    view |> element("#vm-action-clone") |> render_click()

    view |> form("#clone-vm-form", clone: %{name: "the-copy"}) |> render_submit()

    agent = ctx.agent
    source = ctx.off

    assert_receive {:sent, ^agent,
                    %{
                      action: :clone_vm,
                      params: %{vm_uuid: ^source, name: "the-copy", uuid: new_uuid}
                    } = cmd}

    assert new_uuid != ""
    assert render(view) =~ "Cloning..."

    :ok =
      Commands.complete(cmd.id, agent, %{
        status: :ok,
        data: %{
          "vm_uuid" => new_uuid,
          "name" => "the-copy",
          "volumes" => "/p/x",
          "notes" => "The network interfaces have new MAC addresses."
        }
      })

    # The agent answers before it reports the new VM: the page waits for it.
    add_vm(agent, new_uuid, "the-copy", :shutoff)
    assert_redirect(view, ~p"/vms/#{agent}/#{new_uuid}", 2000)
  end

  test "a name that is taken is refused without sending anything", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}")
    view |> element("#vm-action-clone") |> render_click()
    view |> form("#clone-vm-form", clone: %{name: "vm-on"}) |> render_submit()

    assert render(view) =~ "already exists"
    refute_received {:sent, _, _}
  end

  test "a refusal from the agent is shown and the VM stays", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}")
    view |> element("#vm-action-clone") |> render_click()
    view |> form("#clone-vm-form", clone: %{name: "copy"}) |> render_submit()
    assert_receive {:sent, agent, %{action: :clone_vm} = cmd}

    :ok =
      Commands.complete(cmd.id, agent, %{
        status: :error,
        error_code: :invalid_params,
        message: "disk vdb is shareable"
      })

    assert render(view) =~ "disk vdb is shareable"
    assert has_element?(view, "#vm-action-clone")
  end

  test "cancel closes the dialog", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}")
    view |> element("#vm-action-clone") |> render_click()
    view |> element("#cancel-clone-vm") |> render_click()
    refute has_element?(view, "#clone-vm-form")
  end
end
