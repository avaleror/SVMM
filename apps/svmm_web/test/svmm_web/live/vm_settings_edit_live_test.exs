defmodule SvmmWeb.VmSettingsEditLiveTest do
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
    agent = "set-agent-#{n}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      host: %{uuid: "set-host-#{n}", hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    off = "set-off-#{n}"
    on = "set-on-#{n}"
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
      xml: """
      <domain type="kvm"><name>#{name}</name><uuid>#{uuid}</uuid>
      <memory unit="KiB">1048576</memory><vcpu>2</vcpu>
      <os firmware="efi"><type arch="x86_64" machine="pc-q35-9.0">hvm</type><boot dev="hd"/></os>
      <devices></devices></domain>
      """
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

  test "the form starts from the saved definition", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}")
    view |> element("#edit-settings") |> render_click()

    assert has_element?(view, "#settings-form")
    assert has_element?(view, "#settings-name[value='vm-on']")
    assert has_element?(view, "#settings-memory[value='1024']")
    assert has_element?(view, "#settings-vcpus[value='2']")
    assert has_element?(view, "#settings-firmware option[value=uefi][selected]")
    assert has_element?(view, "#settings-boot1 option[value=hd][selected]")
  end

  test "only what changed is sent", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}")
    view |> element("#edit-settings") |> render_click()

    view
    |> form("#settings-form", settings: %{memory_mib: "2048", boot1: "cdrom", boot2: "hd"})
    |> render_submit()

    agent = ctx.agent
    uuid = ctx.on

    assert_receive {:sent, ^agent,
                    %{action: :change_vm_settings, params: %{vm_uuid: ^uuid} = params}}

    assert params.memory_bytes == 2048 * 1_048_576
    assert params.boot_order == ["cdrom", "hd"]
    refute Map.has_key?(params, :name)
    refute Map.has_key?(params, :vcpus)
    refute Map.has_key?(params, :firmware)
    refute has_element?(view, "#settings-form")
  end

  test "nothing changed sends nothing", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}")
    view |> element("#edit-settings") |> render_click()
    view |> form("#settings-form") |> render_submit()

    assert render(view) =~ "Nothing was changed."
    refute_received {:sent, _, _}
  end

  test "a new name needs a shut-off VM and a free name", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}")
    view |> element("#edit-settings") |> render_click()
    view |> form("#settings-form", settings: %{name: "renamed"}) |> render_submit()
    assert render(view) =~ "Stop the VM first"
    refute_received {:sent, _, _}

    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}")
    view |> element("#edit-settings") |> render_click()
    view |> form("#settings-form", settings: %{name: "vm-on"}) |> render_submit()
    assert render(view) =~ "already exists"
    refute_received {:sent, _, _}

    view |> form("#settings-form", settings: %{name: "renamed"}) |> render_submit()
    assert_receive {:sent, _, %{action: :change_vm_settings, params: %{name: "renamed"}}}
  end

  test "the result is told once in a flash", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}")
    view |> element("#edit-settings") |> render_click()
    view |> form("#settings-form", settings: %{vcpus: "4"}) |> render_submit()
    assert_receive {:sent, agent, %{action: :change_vm_settings} = cmd}

    :ok = Commands.complete(cmd.id, agent, %{status: :ok, data: %{}})
    assert render(view) =~ "Change settings: done."
  end

  test "cancel closes the form", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}")
    view |> element("#edit-settings") |> render_click()
    view |> element("#cancel-settings") |> render_click()
    refute has_element?(view, "#settings-form")
  end
end
