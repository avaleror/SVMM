defmodule SvmmWeb.VmSettingsLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}

  setup [:register_and_log_in]

  @live """
  <domain type='kvm'><name>vm-one</name><memory unit='MiB'>4096</memory><vcpu current='2'>4</vcpu>
    <os><type arch='x86_64' machine='q35'>hvm</type></os>
    <cpu mode='host-passthrough'><topology sockets='1' cores='2' threads='2'/></cpu>
    <devices><tpm model='tpm-crb'><backend type='emulator' version='2.0'/></tpm></devices></domain>
  """

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    agent = "set-agent-#{n}"
    uuid = "set-vm-#{n}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: "set-host-#{n}", hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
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

  defp vm(ctx, extra \\ %{}) do
    send_event(
      ctx.agent,
      :vm,
      Map.merge(
        %{
          change: :added,
          uuid: ctx.uuid,
          name: "vm-one",
          state: :running,
          vcpus: 2,
          memory_bytes: 4_294_967_296,
          xml: @live
        },
        extra
      )
    )
  end

  test "the settings are read from the XML", %{conn: conn} = ctx do
    vm(ctx)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=options")

    assert has_element?(view, "#setting-memory_max", "4 GiB")
    assert has_element?(view, "#setting-vcpus", "2 of 4")
    assert has_element?(view, "#setting-topology", "1 socket(s), 2 core(s), 2 thread(s)")
    assert has_element?(view, "#setting-cpu_mode", "host-passthrough")
    assert has_element?(view, "#setting-tpm", "tpm-crb v2.0 emulator")
    assert has_element?(view, "#setting-machine", "x86_64 / q35")
    refute has_element?(view, "#pending-changes")
  end

  test "a saved definition that differs says what waits for a restart", %{conn: conn} = ctx do
    saved = String.replace(@live, "<vcpu current='2'>4</vcpu>", "<vcpu>8</vcpu>")
    vm(ctx, %{inactive_xml: saved})
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=options")

    assert has_element?(view, "#pending-changes", "Changes pending until the VM restarts")
    assert has_element?(view, "#pending-vcpus", "2 of 4 now, 8 after the restart")
  end

  test "autostart and persistence are shown, unknown when the agent did not say",
       %{conn: conn} = ctx do
    vm(ctx)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
    assert has_element?(view, "#vm-autostart", "unknown")
    assert has_element?(view, "#vm-persistent", "unknown")

    vm(ctx, %{change: :modified, autostart: true, persistent: false})
    send(view.pid, :reload)
    assert render(view) =~ "starts with the host"
    assert has_element?(view, "#vm-persistent", "transient")
  end

  test "the snapshots are listed, with the current one marked", %{conn: conn} = ctx do
    vm(ctx, %{snapshot_count: 2})
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=snapshots")
    assert has_element?(view, "#snapshots-empty")

    send_event(ctx.agent, :vm_snapshots, %{
      vm_uuid: ctx.uuid,
      snapshots: [
        %{
          name: "base",
          parent: "",
          description: "clean install",
          state: "shutoff",
          created_at: DateTime.utc_now(),
          current: false,
          kind: "internal",
          memory: false
        },
        %{
          name: "patched",
          parent: "base",
          description: "",
          state: "running",
          created_at: DateTime.utc_now(),
          current: true,
          kind: "external",
          memory: true
        }
      ]
    })

    # The page reloads on the next report of the VM.
    vm(ctx, %{change: :modified, snapshot_count: 2})
    send(view.pid, :reload)
    assert has_element?(view, "#snapshots-count", "2")
    assert has_element?(view, "#snapshot-base", "clean install")
    assert has_element?(view, "#snapshot-patched", "current")
    assert has_element?(view, "#snapshot-patched", "external")
    refute has_element?(view, "#snapshots-empty")
  end

  test "a snapshot without a name is audited with its VM", %{conn: conn} = ctx do
    vm(ctx)
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=snapshots")

    for name <- ["", " "],
        do: view |> form("#snapshot-form", %{"snapshot" => %{"name" => name}}) |> render_submit()

    entries = Svmm.Audit.list(action: "ui.vm.show.snapshot_create")
    assert Enum.count(entries, &(&1.target == ctx.uuid)) == 2
  end

  describe "navigation" do
    test "the page opens on the summary; each section is its own page", %{conn: conn} = ctx do
      vm(ctx)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

      assert has_element?(view, "#vm-tab-summary[aria-current=page]")
      assert has_element?(view, "#vm-summary")
      assert has_element?(view, "#overview-disks")
      assert has_element?(view, "#overview-nics")
      refute has_element?(view, "#vm-settings")
      refute has_element?(view, "#vm-xml")

      view |> element("#vm-tab-options") |> render_click()
      assert has_element?(view, "#vm-tab-options[aria-current=page]")
      assert has_element?(view, "#vm-settings")
      refute has_element?(view, "#vm-summary")

      view |> element("#vm-tab-advanced") |> render_click()
      assert has_element?(view, "#vm-xml")
      assert has_element?(view, "#vm-actions")
    end

    test "an unknown tab shows the summary", %{conn: conn} = ctx do
      vm(ctx)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=nope")
      assert has_element?(view, "#vm-tab-summary[aria-current=page]")
    end

    test "the actions stay in every section", %{conn: conn} = ctx do
      vm(ctx)

      for tab <- ~w(summary hardware options snapshots advanced) do
        {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}?tab=#{tab}")
        assert has_element?(view, "#vm-action-stop"), tab
        assert has_element?(view, "#vm-action-clone"), tab
        assert has_element?(view, "#vm-action-delete"), tab
      end
    end

    test "the summary says what needs attention, and nothing when all is well",
         %{conn: conn} = ctx do
      vm(ctx)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      assert has_element?(view, "#attention-none")

      vm(ctx, %{
        change: :modified,
        xml: @live,
        inactive_xml: String.replace(@live, "4096", "8192")
      })

      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      assert has_element?(view, "#attention-pending", "restart")
    end

    test "the boot order is on the summary and its link opens the edit form",
         %{conn: conn} = ctx do
      vm(ctx)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")

      view |> element("#change-boot-order") |> render_click()
      assert has_element?(view, "#settings-form")
      assert has_element?(view, "#settings-boot1")
    end
  end
end
