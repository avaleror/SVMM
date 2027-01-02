defmodule SvmmWeb.VmConsoleWindowTest do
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
    {:ok, agent: "win-agent-#{n}", host: "win-host-#{n}", uuid: "win-vm-#{n}"}
  end

  defp setup_vm(ctx, state, type \\ :system) do
    now = DateTime.utc_now()

    Ingress.handle(%Event{
      kind: :registration,
      agent_id: ctx.agent,
      received_at: now,
      payload: %{
        connection_type: type,
        proto_version: "0.14.0",
        host: %{uuid: ctx.host, hostname: "h", os: %{}, cpu_model: "x", cpu_count: 1}
      }
    })

    Ingress.handle(%Event{
      kind: :vm,
      agent_id: ctx.agent,
      received_at: now,
      payload: %{
        change: :added,
        uuid: ctx.uuid,
        name: "win-vm",
        state: state,
        vcpus: 1,
        memory_bytes: 1024,
        xml: "<domain/>"
      }
    })
  end

  test "the VM page links to the console in a new window", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    assert has_element?(
             view,
             ~s(a#vm-action-console-window[target="_blank"][href="/vms/#{ctx.agent}/#{ctx.uuid}/console"])
           )
  end

  test "opening the window closes the inline console", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    view |> element("#vm-action-console") |> render_click()
    assert has_element?(view, "#vm-console-panel")
    open_before = Svmm.Console.count()
    assert has_element?(view, "#pop-out-console[target=_blank]")
    assert has_element?(view, "#vm-console-panel #console-toolbar")
    assert has_element?(view, "#console-ctrl-alt-del")
    assert has_element?(view, "#console-fullscreen")
    assert has_element?(view, "#console-keys option[value=alt-tab]")

    # Both links open the window, and the event they send closes the inline console.
    view |> element("#pop-out-console") |> render_click()
    refute has_element?(view, "#vm-console-panel")
    assert Svmm.Console.count() == open_before - 1
    assert has_element?(view, "#vm-action-console:not([disabled])")

    # With no inline console open the other link has nothing to close.
    view |> element("#vm-action-console-window") |> render_click()
    refute has_element?(view, "#vm-console-panel")
  end

  test "the serial console has no window link", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    view |> element("#vm-action-serial") |> render_click()
    assert has_element?(view, "#vm-console-panel")
    refute has_element?(view, "#console-toolbar")
    refute has_element?(view, "#pop-out-console")
  end

  test "no link for a stopped VM", %{conn: conn} = ctx do
    setup_vm(ctx, :shutoff)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
    refute has_element?(view, "#vm-action-console-window")
  end

  test "the window opens a session and shows the screen", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}/console")

    agent = ctx.agent
    assert_receive {:sent, ^agent, %{action: :open_console, params: %{session_key: key}}}
    assert has_element?(view, "#console-window-title", "win-vm")
    assert has_element?(view, "[phx-hook][data-session]")
    # The window is a page of its own: no topology tree beside the console.
    refute has_element?(view, "#tree-sidebar")
    refute render(view) =~ key
  end

  test "an agent that refuses is reported", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}/console")

    agent = ctx.agent
    assert_receive {:sent, ^agent, %{action: :open_console, id: cid}}

    :ok =
      Commands.complete(cid, ctx.agent, %{
        status: :error,
        error_code: :not_found,
        message: "no vnc",
        data: %{}
      })

    assert has_element?(view, "#console-error", "no vnc")
    refute has_element?(view, "[phx-hook]")
  end

  test "a VM that is not running has no console", %{conn: conn} = ctx do
    setup_vm(ctx, :shutoff)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}/console")
    assert has_element?(view, "#console-error", "not running")
  end

  test "an unknown VM is reported", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms/nobody/nothing/console")
    assert has_element?(view, "#console-error", "no longer exists")
  end
end
