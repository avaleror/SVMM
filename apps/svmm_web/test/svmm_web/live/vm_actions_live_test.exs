defmodule SvmmWeb.VmActionsLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Commands, Event, Ingress}

  defmodule StubTransport do
    @moduledoc false
    @behaviour Svmm.Agents.Transport

    @impl true
    def send_command(agent_id, command) do
      send(Application.fetch_env!(:svmm, :stub_pid), {:sent, agent_id, command})
      Application.get_env(:svmm, :stub_result, :ok)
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
      Application.delete_env(:svmm, :stub_result)

      case previous do
        {:ok, value} -> Application.put_env(:svmm, :agent_transport, value)
        :error -> Application.delete_env(:svmm, :agent_transport)
      end
    end)

    # A fresh agent and VM per test: command records outlive a test.
    n = System.unique_integer([:positive])
    {:ok, agent: "act-agent-#{n}", uuid: "act-vm-#{n}", host: "act-host-#{n}"}
  end

  defp setup_vm(ctx, state, type \\ :system) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: type,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{uuid: ctx.host, hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
      }
    })

    Ingress.handle(%Event{
      kind: :vm,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: ctx.uuid,
        name: "vm-one",
        state: state,
        vcpus: 1,
        memory_bytes: 1024,
        xml: "<domain/>"
      }
    })
  end

  defp action_buttons(view) do
    view
    |> element("#vm-actions")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("button")
    |> Enum.map(fn button ->
      button |> LazyHTML.attribute("id") |> List.first() |> String.replace("vm-action-", "")
    end)
    # The console, clone and delete are not power actions.
    |> Enum.reject(&(&1 in ["console", "serial", "delete", "clone"]))
  end

  test "a VM whose VNC listens on every interface is flagged before the console is tried",
       %{conn: conn} = ctx do
    setup_vm(ctx, :running)

    Ingress.handle(%Event{
      kind: :vm,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :modified,
        uuid: ctx.uuid,
        name: "vm-one",
        state: :running,
        vcpus: 1,
        memory_bytes: 1024,
        xml: "<domain><devices><graphics type='vnc' listen='0.0.0.0'/></devices></domain>"
      }
    })

    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
    assert has_element?(view, "#vnc-exposed", "0.0.0.0")
  end

  test "a running VM offers pause, reboot and stop, not start", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    assert action_buttons(view) == ~w(pause reboot stop force_stop)
  end

  test "a paused VM offers resume; a shut off VM offers start", %{conn: conn} = ctx do
    setup_vm(ctx, :paused)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
    assert action_buttons(view) == ~w(resume force_stop)

    setup_vm(ctx, :shutoff)
    send(view.pid, :reload)
    assert render_until(view, "#vm-action-start")
    assert action_buttons(view) == ["start"]
  end

  test "pressing a button sends the command and shows it as pending", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    view |> element("#vm-action-reboot") |> render_click()

    agent = ctx.agent
    uuid = ctx.uuid

    assert_receive {:sent, ^agent, %{action: :reboot_vm, id: id, params: %{vm_uuid: ^uuid}}}
    assert has_element?(view, "#vm-commands li[data-status=pending]", "Reboot")
    # One command at a time: the buttons are locked until it is answered.
    assert has_element?(view, "#vm-action-pause[disabled]")

    :ok = Commands.complete(id, ctx.agent, %{status: :ok})
    assert render_until(view, "#vm-commands li[data-status=ok]")
    refute has_element?(view, "#vm-action-pause[disabled]")
  end

  test "stop sends a graceful stop and force off a forced one", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
    agent = ctx.agent

    view |> element("#vm-action-stop") |> render_click()
    assert_receive {:sent, ^agent, %{action: :stop_vm, id: id, params: %{force: false}}}
    :ok = Commands.complete(id, ctx.agent, %{status: :ok})
    assert render_until(view, "#vm-commands li[data-status=ok]")

    view |> element("#vm-action-force_stop") |> render_click()
    assert_receive {:sent, ^agent, %{action: :stop_vm, params: %{force: true}}}
  end

  test "a failed result shows the error code and message", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    view |> element("#vm-action-pause") |> render_click()
    agent = ctx.agent
    assert_receive {:sent, ^agent, %{id: id}}

    result = %{status: :error, error_code: :invalid_state, message: "not allowed"}
    :ok = Commands.complete(id, ctx.agent, result)

    assert render_until(view, "#vm-commands li[data-status=error]")
    assert has_element?(view, "#vm-commands li[data-status=error]", "invalid state: not allowed")
    assert has_element?(view, "#vm-commands li[data-status=error]", "failed")
  end

  test "a command nobody answered shows as no answer", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    view |> element("#vm-action-pause") |> render_click()
    # Expire it the way the periodic sweep does.
    Commands.sweep(Commands, DateTime.add(DateTime.utc_now(), 3600))

    assert render_until(view, "#vm-commands li[data-status=timeout]")
    assert has_element?(view, "#vm-commands li[data-status=timeout]", "no answer")
  end

  test "a command that cannot be sent is reported and not listed", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    Application.put_env(:svmm, :stub_result, {:error, :not_connected})
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    html = view |> element("#vm-action-pause") |> render_click()

    assert html =~ "agent is not connected"
    assert has_element?(view, "#vm-commands-empty")
    refute has_element?(view, "#vm-commands li[data-status]")
  end

  test "an action that the state does not allow is refused", %{conn: conn} = ctx do
    setup_vm(ctx, :shutoff)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    html = render_hook(view, "vm_action", %{"action" => "reboot"})
    assert html =~ "not available"
    html = render_hook(view, "vm_action", %{"action" => "no_such_thing"})
    assert html =~ "not available"
    refute_received {:sent, _, _}
  end

  test "an offline host shows no buttons", %{conn: conn} = ctx do
    setup_vm(ctx, :running)
    long_ago = DateTime.add(DateTime.utc_now(), -3600)

    Ingress.handle(%Event{
      kind: :registration,
      agent_id: ctx.agent,
      received_at: long_ago,
      payload: %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{uuid: ctx.host, hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
      }
    })

    Svmm.Agents.Registry.touch_at(ctx.agent, %{}, long_ago)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
    assert action_buttons(view) == []
  end

  describe "console" do
    test "a running VM on a system connection has a console button", %{conn: conn} = ctx do
      setup_vm(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      assert has_element?(view, "#vm-action-console")
      refute has_element?(view, "#vm-console-panel")
    end

    test "serial is offered for a running VM on any connection", %{conn: conn} = ctx do
      setup_vm(ctx, :running, :session)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      assert has_element?(view, "#vm-action-serial")
      refute has_element?(view, "#vm-action-console")
    end

    test "opening the serial console shows a serial panel", %{conn: conn} = ctx do
      setup_vm(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

      view |> element("#vm-action-serial") |> render_click()

      agent = ctx.agent
      assert_receive {:sent, ^agent, %{action: :open_console, params: %{kind: :serial}}}
      assert has_element?(view, "#console-title", "Serial console")
      # A colocated hook is registered under a qualified name; a bare ".Serial" matches nothing.
      assert render(view) =~ ~r/phx-hook="[^".][^"]*\.Serial"/
      refute render(view) =~ ~s(phx-hook=".Serial")
    end

    test "no console button for a stopped VM or a session connection", %{conn: conn} = ctx do
      setup_vm(ctx, :shutoff)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      refute has_element?(view, "#vm-action-console")

      other = %{ctx | agent: ctx.agent <> "-s", uuid: ctx.uuid <> "-s"}
      setup_vm(other, :running, :session)
      {:ok, view, _} = live(conn, ~p"/vms/#{other.agent}/#{other.uuid}")
      refute has_element?(view, "#vm-action-console")
    end

    test "opening a console shows the panel with a session for the hook", %{conn: conn} = ctx do
      setup_vm(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

      view |> element("#vm-action-console") |> render_click()

      agent = ctx.agent
      assert_receive {:sent, ^agent, %{action: :open_console, id: cid, params: params}}
      assert %{session_key: key} = params

      assert has_element?(view, "#vm-console-panel [phx-hook]")

      # The inline VNC console has the toolbar and a qualified hook name, as the console window does.
      assert has_element?(view, "#vm-console-panel #console-fullscreen")
      assert render(view) =~ ~r/phx-hook="[^".][^"]*\.Console"/
      assert has_element?(view, "#vm-action-console[disabled]")

      # The page shows the browser's id, never the agent's key.
      html = render(view)
      assert html =~ ~s(data-session=")
      refute html =~ key

      :ok = Commands.complete(cid, ctx.agent, %{status: :ok})
      assert has_element?(view, "#vm-console-panel")

      view |> element("#close-console") |> render_click()
      refute has_element?(view, "#vm-console-panel")
    end

    test "the console closes with the reason when the agent refuses", %{conn: conn} = ctx do
      setup_vm(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      view |> element("#vm-action-console") |> render_click()

      agent = ctx.agent
      assert_receive {:sent, ^agent, %{id: cid}}

      refusal = %{status: :error, error_code: :unsupported, message: "VNC listens on 0.0.0.0"}
      :ok = Commands.complete(cid, ctx.agent, refusal)

      assert render_until(view, "#flash-error")
      refute has_element?(view, "#vm-console-panel")
      assert render(view) =~ "VNC listens on 0.0.0.0"
    end

    test "an unsendable console command leaves no panel", %{conn: conn} = ctx do
      setup_vm(ctx, :running)
      Application.put_env(:svmm, :stub_result, {:error, :not_connected})
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

      html = view |> element("#vm-action-console") |> render_click()
      assert html =~ "not connected"
      refute has_element?(view, "#vm-console-panel")
    end
  end

  defp render_until(view, selector, tries \\ 20) do
    cond do
      has_element?(view, selector) -> true
      tries == 0 -> false
      true -> Process.sleep(50) && render_until(view, selector, tries - 1)
    end
  end
end
