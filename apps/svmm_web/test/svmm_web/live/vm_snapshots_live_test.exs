defmodule SvmmWeb.VmSnapshotsLiveTest do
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

  @xml "<domain><name>snap-vm</name><devices>" <>
         "<disk type='file' device='disk'><driver name='qemu' type='qcow2'/><source file='/i/a.qcow2'/><target dev='vda'/></disk>" <>
         "</devices></domain>"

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
    agent = "snap-agent-#{n}"
    register(agent, "snap-host-#{n}", %{})
    {:ok, agent: agent, uuid: "snap-vm-#{n}", host: "snap-host-#{n}"}
  end

  defp event(agent, kind, payload),
    do:
      Ingress.handle(%Event{
        kind: kind,
        agent_id: agent,
        received_at: DateTime.utc_now(),
        payload: payload
      })

  defp register(agent, host, capabilities) do
    event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{
        uuid: host,
        hostname: "kvm",
        os: %{},
        cpu_model: "x",
        cpu_count: 1,
        capabilities: capabilities
      }
    })
  end

  defp vm(ctx, extra \\ %{}) do
    event(
      ctx.agent,
      :vm,
      Map.merge(
        %{
          change: :added,
          uuid: ctx.uuid,
          name: "snap-vm",
          state: :running,
          vcpus: 1,
          memory_bytes: 1024,
          persistent: true,
          autostart: false,
          xml: @xml
        },
        extra
      )
    )
  end

  defp snapshots(ctx, list) do
    event(ctx.agent, :vm_snapshots, %{
      vm_uuid: ctx.uuid,
      snapshots:
        for {name, parent, kind} <- list do
          %{
            name: name,
            parent: parent,
            description: "",
            state: "shutoff",
            created_at: DateTime.utc_now(),
            current: false,
            kind: kind,
            memory: false
          }
        end
    })
  end

  defp open(conn, ctx), do: live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=snapshots")

  test "the snapshot form takes a snapshot of a running VM", %{conn: conn} = ctx do
    vm(ctx)
    {:ok, view, _} = open(conn, ctx)

    assert has_element?(view, "#snapshot-form")
    assert has_element?(view, "#snapshot-form input[type=checkbox][name='snapshot[memory]']")
    refute has_element?(view, "#snapshots-blocked")

    view
    |> form("#snapshot-form", %{
      "snapshot" => %{"name" => "s1", "description" => "d", "memory" => "true"}
    })
    |> render_submit()

    agent = ctx.agent

    assert_receive {:sent, ^agent,
                    %{
                      action: :create_snapshot,
                      params: %{name: "s1", description: "d", kind: :internal, memory: true}
                    }}
  end

  test "memory is not offered for a VM that is off", %{conn: conn} = ctx do
    vm(ctx, %{state: :shutoff})
    {:ok, view, _} = open(conn, ctx)

    assert has_element?(view, "#snapshot-form")
    refute has_element?(view, "#snapshot-form input[name='snapshot[memory]']")
  end

  test "external is offered only when the host reports it", %{conn: conn} = ctx do
    vm(ctx)
    {:ok, view, _} = open(conn, ctx)
    assert has_element?(view, "#snapshot-form option[value=external]")

    register(ctx.agent, ctx.host, %{domain: %{disk_snapshot: true, external_snapshot: false}})
    vm(ctx, %{change: :modified})
    send(view.pid, :reload)

    refute has_element?(view, "#snapshot-form option[value=external]")
    assert has_element?(view, "#external-snapshots-blocked")
  end

  test "a host that cannot snapshot disables the form with the reason", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host, %{domain: %{disk_snapshot: false, external_snapshot: false}})
    vm(ctx)
    snapshots(ctx, [{"base", "", "internal"}])
    {:ok, view, _} = open(conn, ctx)

    assert has_element?(view, "#snapshots-blocked", Svmm.Capabilities.reason(:snapshots))
    assert has_element?(view, "#take-snapshot[disabled]")
    assert has_element?(view, "#revert-base-button[disabled]")
    assert has_element?(view, "#delete-snapshot-base-button[disabled]")
  end

  test "revert and delete act on one snapshot, with confirmations", %{conn: conn} = ctx do
    vm(ctx, %{snapshot_count: 2})
    snapshots(ctx, [{"base", "", "internal"}, {"child", "base", "internal"}])
    {:ok, view, _} = open(conn, ctx)

    assert has_element?(view, "#revert-base-button[data-confirm]")
    assert has_element?(view, "#delete-snapshot-base-button[data-confirm]")
    # Only a snapshot with children offers the option.
    assert has_element?(view, "#delete-snapshot-base-children")
    refute has_element?(view, "#delete-snapshot-child-children")

    view |> form("#revert-base", %{"revert" => %{"start" => "true"}}) |> render_submit()

    assert_receive {:sent, _,
                    %{
                      action: :revert_snapshot,
                      params: %{name: "base", start: true, force: false}
                    }}

    view
    |> form("#delete-snapshot-base", %{"remove" => %{"with_children" => "true"}})
    |> render_submit()

    assert_receive {:sent, _,
                    %{action: :delete_snapshot, params: %{name: "base", with_children: true}}}
  end

  test "a progress update of a running snapshot command is not shown as a failure",
       %{conn: conn} = ctx do
    vm(ctx, %{snapshot_count: 1, state: :shutoff})
    snapshots(ctx, [{"ext", "", "external"}])
    {:ok, view, _} = open(conn, ctx)

    view |> form("#revert-ext") |> render_submit()
    assert_receive {:sent, agent, %{action: :revert_snapshot} = cmd}

    :ok =
      Svmm.Agents.Commands.progress(cmd.id, agent, %{
        message: "Working",
        step: "x",
        percent: 10,
        step_index: 1,
        step_count: 2
      })

    refute render(view) =~ "no answer"
    :ok = Svmm.Agents.Commands.complete(cmd.id, agent, %{status: :ok, data: %{}})
    assert render(view) =~ "done"
  end

  test "an external snapshot is refused while the VM runs", %{conn: conn} = ctx do
    vm(ctx, %{snapshot_count: 1, state: :running})
    snapshots(ctx, [{"ext", "", "external"}])
    {:ok, view, _} = open(conn, ctx)

    assert has_element?(view, "#snapshot-ext-external")

    html = view |> form("#revert-ext") |> render_submit()
    assert html =~ "shut the VM off first"
    refute_receive {:sent, _, %{action: :revert_snapshot}}, 50
  end

  test "an external snapshot is reverted and deleted on a shut-off VM", %{conn: conn} = ctx do
    vm(ctx, %{snapshot_count: 1, state: :shutoff})
    snapshots(ctx, [{"ext", "", "external"}])
    {:ok, view, _} = open(conn, ctx)

    view |> form("#revert-ext") |> render_submit()
    assert_receive {:sent, _, %{action: :revert_snapshot, params: %{name: "ext"}}}

    view |> form("#delete-snapshot-ext") |> render_submit()
    assert_receive {:sent, _, %{action: :delete_snapshot, params: %{name: "ext"}}}
  end

  test "the autostart toggle flips the flag", %{conn: conn} = ctx do
    vm(ctx)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

    view |> element("#toggle-autostart") |> render_click()
    assert_receive {:sent, _, %{action: :set_autostart, params: %{autostart: true}}}
  end

  test "a transient VM has no autostart toggle", %{conn: conn} = ctx do
    vm(ctx, %{persistent: false})
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
    refute has_element?(view, "#toggle-autostart")
  end

  test "undefine sits in Advanced and asks for the name", %{conn: conn} = ctx do
    vm(ctx, %{state: :shutoff})
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=advanced")

    assert has_element?(view, "details#vm-advanced #undefine-form")
    assert has_element?(view, "#undefine-vm[data-confirm]")

    view |> form("#undefine-form", %{"undefine" => %{"confirm" => "wrong"}}) |> render_submit()
    refute_received {:sent, _, %{action: :undefine_vm}}

    view
    |> form("#undefine-form", %{
      "undefine" => %{"confirm" => "snap-vm", "remove_nvram" => "true"}
    })
    |> render_submit()

    assert_receive {:sent, _,
                    %{action: :undefine_vm, params: %{require_shutoff: true, remove_nvram: true}}}
  end

  test "undefine is disabled while the VM runs", %{conn: conn} = ctx do
    vm(ctx)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=advanced")
    assert has_element?(view, "#undefine-vm[disabled]")
  end

  test "deleting a VM that has snapshots is refused", %{conn: conn} = ctx do
    vm(ctx, %{snapshot_count: 2})
    {:ok, view, _} = open(conn, ctx)

    html = view |> element("button[phx-click=ask_delete]") |> render_click()
    assert html =~ "snapshot"
    refute has_element?(view, "#delete-form")
  end
end
