defmodule SvmmWeb.VmNewLiveTest do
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
    agent = "new-agent-#{n}"
    host = "new-host-#{n}"

    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: host,
          hostname: "kvm-#{n}",
          os: %{},
          cpu_model: "x",
          cpu_count: 8,
          memory_bytes: 16 * 1_073_741_824,
          capabilities: %{guest_architectures: ["x86_64"], hardware_virtualization: true}
        }
      }
    })

    {:ok, agent: agent, host: host, name: "created-#{n}"}
  end

  defp add_vm(agent, uuid, name) do
    Ingress.handle(%Event{
      kind: :vm,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: uuid,
        name: name,
        state: :shutoff,
        vcpus: 1,
        memory_bytes: 1024,
        xml: "<domain/>"
      }
    })
  end

  defp options_form(ctx, overrides \\ %{}) do
    Map.merge(
      %{"name" => ctx.name, "memory_mib" => "1024", "vcpus" => "1", "source_path" => "/a.iso"},
      overrides
    )
  end

  test "Automatic stays inside the cluster picked in the header", %{conn: conn} = ctx do
    {:ok, mine} = Svmm.Inventory.create_cluster("pick-mine")
    {:ok, other} = Svmm.Inventory.create_cluster("pick-other")
    :ok = Svmm.Inventory.assign_host(ctx.host, mine.id)

    # A bigger host in the other cluster, which the scheduler would prefer.
    big_agent = ctx.agent <> "-big"

    Ingress.handle(%Event{
      kind: :registration,
      agent_id: big_agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: ctx.host <> "-big",
          hostname: "big-kvm",
          os: %{},
          cpu_model: "x",
          cpu_count: 64,
          memory_bytes: 512 * 1_073_741_824,
          capabilities: %{guest_architectures: ["x86_64"], hardware_virtualization: true}
        }
      }
    })

    :ok = Svmm.Inventory.assign_host(ctx.host <> "-big", other.id)

    conn = Plug.Test.init_test_session(conn, %{"cluster" => mine.id})
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()

    agent = ctx.agent
    assert_receive {:sent, ^agent, %{action: :create_vm}}
    refute_received {:sent, ^big_agent, _}
  end

  test "the VMs page links to the form", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms")
    assert has_element?(view, "#create-vm-link")
    {:ok, _view, html} = live(conn, ~p"/vms/new")
    assert html =~ "Create VM"
  end

  # Changing a field re-renders the form; the Tuning section must stay open while you fill it.
  test "the tuning section keeps its open state across re-renders", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    assert has_element?(view, "#tuning[phx-mounted]")
  end

  test "the storage pool of a new disk is a list of the pools the hosts have",
       %{conn: conn} = ctx do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        networks: [],
        devices: [],
        interfaces: [],
        pools: [
          %{name: "fast", type: "dir", active: true, path: "/fast"},
          %{name: "off", type: "dir", active: false, path: "/off"}
        ]
      }
    })

    {:ok, view, _} = live(conn, ~p"/vms/new")
    assert has_element?(view, "select#vm_pool option[value='']")
    assert has_element?(view, "select#vm_pool option[value=fast]")
    # An inactive pool cannot take a disk.
    refute has_element?(view, "select#vm_pool option[value=off]")
  end

  defp report_progress(id, agent, attrs) do
    Svmm.Agents.Ingress.handle(%Svmm.Agents.Event{
      kind: :command_progress,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload:
        Map.merge(
          %{command_id: id, step: "copying", message: "Copying a", step_index: 0, step_count: 0},
          attrs
        )
    })
  end

  test "the page shows how far the agent has got", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()
    agent = ctx.agent
    assert_receive {:sent, ^agent, %{id: id, action: :create_vm}}
    refute has_element?(view, "#create-progress")

    report_progress(id, agent, %{
      percent: 40,
      bytes_done: 4_294_967_296,
      bytes_total: 10_737_418_240
    })

    assert render(view) =~ "create-progress"
    assert has_element?(view, "#create-progress-text", "Copying a")
    assert has_element?(view, "#create-progress-detail", "40%")
    assert has_element?(view, "#create-progress-bar[value=\"40\"]")

    report_progress(id, agent, %{percent: nil, bytes_done: 0, bytes_total: 0, message: "Defining"})

    assert has_element?(view, "#create-progress-text", "Defining")
    refute has_element?(view, "#create-progress-detail")
    refute has_element?(view, "#create-progress-bar[value]")
  end

  test "creating from options sends create_vm to the scheduler's host", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")

    view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()

    agent = ctx.agent
    assert_receive {:sent, ^agent, %{id: id, action: :create_vm, params: params}}

    assert %{start: true, spec: %{name: name, memory_bytes: 1_073_741_824, vcpus: 1} = spec} =
             params

    assert name == ctx.name
    assert spec.source == %{kind: :iso, path: "/a.iso"}
    assert has_element?(view, "#create-pending")

    # The agent answers; the page opens the VM once it is reported.
    uuid = "created-uuid-#{System.unique_integer([:positive])}"
    add_vm(agent, uuid, ctx.name)
    :ok = Commands.complete(id, agent, %{status: :ok, data: %{"vm_uuid" => uuid, "name" => name}})

    assert_redirect(view, "/vms/#{agent}/#{uuid}")
  end

  test "a VM made after the timeout is opened too", %{conn: conn, agent: agent} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()
    assert_receive {:sent, ^agent, %{id: id, action: :create_vm}}

    send(view.pid, {:command_updated, %{Commands.get(id) | status: :timeout}})
    assert has_element?(view, "#create-failure", "did not answer in time")

    uuid = "late-uuid-#{System.unique_integer([:positive])}"
    add_vm(agent, uuid, ctx.name)
    :ok = Commands.complete(id, agent, %{status: :ok, data: %{"vm_uuid" => uuid}})
    assert_redirect(view, "/vms/#{agent}/#{uuid}")
  end

  test "a late VM is opened while a retry runs, and after it failed", %{conn: conn} = ctx do
    for retry <- [:pending, :error] do
      {:ok, view, _} = live(conn, ~p"/vms/new")
      first = submit_create(view, ctx)
      send(view.pid, {:command_updated, %{Commands.get(first) | status: :timeout}})
      second = submit_create(view, ctx)
      assert second != first

      if retry == :error,
        do: :ok = Commands.complete(second, ctx.agent, %{status: :error, message: "no space"})

      uuid = "late-uuid-#{System.unique_integer([:positive])}"
      :ok = Commands.complete(first, ctx.agent, %{status: :ok, data: %{"vm_uuid" => uuid}})
      # Until the inventory has the VM: no failure on the page, and no third create.
      refute has_element?(view, "#create-failure")
      view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()
      refute_receive {:sent, _, %{action: :create_vm}}, 50

      add_vm(ctx.agent, uuid, ctx.name)
      assert_redirect(view, "/vms/#{ctx.agent}/#{uuid}", 2_000)
    end
  end

  test "a timed out create that fails late does not end the retry", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    first = submit_create(view, ctx)
    send(view.pid, {:command_updated, %{Commands.get(first) | status: :timeout}})
    submit_create(view, ctx)
    :ok = Commands.complete(first, ctx.agent, %{status: :error, message: "no space"})
    assert has_element?(view, "#create-failure", "no space")
    view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()
    refute_receive {:sent, _, %{action: :create_vm}}, 50
  end

  defp submit_create(view, %{agent: agent} = ctx) do
    view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()
    assert_receive {:sent, ^agent, %{id: id, action: :create_vm}}
    id
  end

  test "the tuning section is sent with the spec", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")

    view
    |> form("#create-vm-form",
      vm:
        options_form(ctx, %{
          "vcpus" => "4",
          "memory_mib" => "2048",
          "t_sockets" => "1",
          "t_cores" => "2",
          "t_threads" => "2",
          "t_vcpu_pins" => "0=4; 1=5-6",
          "t_emulator_cpus" => "0-1",
          "t_hugepage_kib" => "2048",
          "t_vhostmd" => "true"
        })
    )
    |> render_submit()

    agent = ctx.agent
    assert_receive {:sent, ^agent, %{action: :create_vm, params: %{spec: %{tuning: t}}}}
    assert t.sockets == 1 and t.cores == 2 and t.threads == 2
    assert t.vcpu_pins == [%{vcpu: 0, host_cpus: "4"}, %{vcpu: 1, host_cpus: "5-6"}]
    assert t.emulator_cpus == "0-1" and t.hugepage_kib == 2048 and t.vhostmd
    refute t.locked_memory
  end

  test "a form without tuning sends none", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()
    agent = ctx.agent
    assert_receive {:sent, ^agent, %{action: :create_vm, params: %{spec: %{tuning: nil}}}}
  end

  test "tuning errors are shown on its fields and nothing is sent", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")

    html =
      view
      |> form("#create-vm-form",
        vm: options_form(ctx, %{"vcpus" => "4", "t_sockets" => "3", "t_vcpu_pins" => "9=1"})
      )
      |> render_submit()

    assert html =~ "must equal the vCPUs"
    assert html =~ "vCPU number below 4"
    refute_received {:sent, _, _}
  end

  test "field errors are shown and nothing is sent", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")

    html =
      view
      |> form("#create-vm-form",
        vm: options_form(ctx, %{"name" => "bad name", "memory_mib" => "1"})
      )
      |> render_submit()

    assert html =~ "letters, digits"
    assert html =~ "At least 64 MiB"
    refute_received {:sent, _, _}
  end

  test "nothing to boot is refused", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")

    view
    |> form("#create-vm-form",
      vm: options_form(ctx, %{"disk_kind" => "none", "source_kind" => "none"})
    )
    |> render_submit()

    assert has_element?(view, "#create-base-error", "Nothing to boot")
    refute_received {:sent, _, _}
  end

  test "the XML tab sends define_vm", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> element("#tab-xml") |> render_click()
    assert has_element?(view, "#xml-panel")
    refute has_element?(view, "#options-panel")

    html = view |> form("#create-vm-form", vm: %{"xml" => "  "}) |> render_submit()
    assert html =~ "Paste the domain XML"

    view
    |> form("#create-vm-form",
      vm: %{"xml" => "<domain/>", "host" => ctx.host, "start" => "false"}
    )
    |> render_submit()

    agent = ctx.agent

    assert_receive {:sent, ^agent,
                    %{action: :define_vm, params: %{xml: "<domain/>", start: false}}}
  end

  test "the XML tab starts from the options, with VNC on loopback", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms/new")

    view
    |> form("#create-vm-form", vm: %{"name" => "web1", "memory_mib" => "512"})
    |> render_change()

    view |> element("#tab-xml") |> render_click()

    xml = view |> element("#create-vm-form textarea") |> render()
    assert xml =~ "web1"
    assert xml =~ "127.0.0.1"
    refute xml =~ "0.0.0.0"
  end

  test "XML whose VNC listens on every interface is refused", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> element("#tab-xml") |> render_click()

    xml = "<domain><devices><graphics type='vnc' listen='0.0.0.0'/></devices></domain>"
    html = view |> form("#create-vm-form", vm: %{"xml" => xml}) |> render_submit()

    assert html =~ "listens on 0.0.0.0"
    refute_received {:sent, _, _}
    _ = ctx
  end

  test "errors show on fields nobody touched", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> element("#tab-xml") |> render_click()

    view
    |> element("#create-vm-form")
    |> render_submit(%{"vm" => %{"_unused_xml" => "", "xml" => ""}})

    assert render(view) =~ "Paste the domain XML"
  end

  test "changes made in the XML show in the options, and back", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> form("#create-vm-form", vm: %{"name" => "web1"}) |> render_change()
    view |> element("#tab-xml") |> render_click()

    xml = """
    <domain type="kvm"><name>db1</name><memory unit="GiB">4</memory><vcpu>8</vcpu>
    <devices><graphics type="vnc" autoport="yes" listen="127.0.0.1"/>
    <interface type="network"><source network="lab"/></interface></devices></domain>
    """

    view |> form("#create-vm-form", vm: %{"xml" => xml}) |> render_change()
    view |> element("#tab-options") |> render_click()

    assert has_element?(view, "#create-vm-form input[name='vm[name]'][value=db1]")
    assert has_element?(view, "#create-vm-form input[name='vm[memory_mib]'][value='4096']")
    assert has_element?(view, "#create-vm-form input[name='vm[vcpus]'][value='8']")
    assert has_element?(view, "#create-vm-form input[name='vm[network]'][value=lab]")

    assert has_element?(
             view,
             "#create-vm-form select[name='vm[disk_kind]'] option[value=none][selected]"
           )

    assert has_element?(view, "#form-locked")
    assert has_element?(view, "#options-panel[disabled]")

    view |> element("#unlock-form") |> render_click()
    assert has_element?(view, "#unlock-dialog", "made again from the form")
    view |> element("#confirm-unlock") |> render_click()
    refute has_element?(view, "#form-locked")
    refute has_element?(view, "#options-panel[disabled]")

    view |> form("#create-vm-form", vm: %{"vcpus" => "3"}) |> render_change()
    view |> element("#tab-xml") |> render_click()
    assert view |> element("#create-vm-form textarea") |> render() =~ "&lt;vcpu&gt;3&lt;/vcpu&gt;"
  end

  test "XML that was edited and not touched in the options is kept", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> element("#tab-xml") |> render_click()
    custom = "<domain><name>keep-me</name><devices/></domain>"
    view |> form("#create-vm-form", vm: %{"xml" => custom}) |> render_change()
    view |> element("#tab-options") |> render_click()
    view |> element("#tab-xml") |> render_click()
    assert view |> element("#create-vm-form textarea") |> render() =~ "keep-me"
  end

  test "cancelling the unlock dialog keeps the form read-only", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> element("#tab-xml") |> render_click()
    custom = "<domain><name>keep-me</name><devices/></domain>"
    view |> form("#create-vm-form", vm: %{"xml" => custom}) |> render_change()
    view |> element("#tab-options") |> render_click()

    view |> element("#unlock-form") |> render_click()
    view |> element("#cancel-unlock") |> render_click()
    refute has_element?(view, "#unlock-dialog")
    assert has_element?(view, "#options-panel[disabled]")
  end

  test "a form that matches its XML is not locked", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> element("#tab-xml") |> render_click()
    view |> element("#tab-options") |> render_click()
    refute has_element?(view, "#form-locked")
  end

  test "a locked form creates the XML, not the options", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> element("#tab-xml") |> render_click()
    custom = "<domain><name>keep-me</name><devices/></domain>"
    view |> form("#create-vm-form", vm: %{"xml" => custom}) |> render_change()
    view |> element("#tab-options") |> render_click()

    view |> form("#create-vm-form", vm: %{"host" => ctx.host}) |> render_submit()
    agent = ctx.agent
    assert_receive {:sent, ^agent, %{action: :define_vm, params: %{xml: ^custom}}}
  end

  test "a failed command is shown, and links the VM when it was defined", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")
    view |> form("#create-vm-form", vm: options_form(ctx)) |> render_submit()
    agent = ctx.agent
    assert_receive {:sent, ^agent, %{id: id}}

    result = %{
      status: :error,
      error_code: :hypervisor_error,
      message: "could not start",
      data: %{"vm_uuid" => "half-made"}
    }

    :ok = Commands.complete(id, agent, result)

    assert render_until(view, "#create-failure")
    assert has_element?(view, "#create-failure", "hypervisor error: could not start")
    assert has_element?(view, ~s(#create-failure a[href="/vms/#{agent}/half-made"]))
    refute has_element?(view, "#create-pending")
  end

  test "scheduling errors are shown", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/new")

    # 1 TiB does not fit in a 16 GiB host.
    view
    |> form("#create-vm-form", vm: options_form(ctx, %{"memory_mib" => "1048576"}))
    |> render_submit()

    assert has_element?(view, "#create-error", "enough free memory")

    # A host that vanished since the page was loaded.
    render_hook(view, "create", %{"vm" => options_form(ctx, %{"host" => "nope"})})
    assert has_element?(view, "#create-error", "no longer exists")
    refute_received {:sent, _, _}
  end

  defp render_until(view, selector, tries \\ 20) do
    cond do
      has_element?(view, selector) -> true
      tries == 0 -> false
      true -> Process.sleep(50) && render_until(view, selector, tries - 1)
    end
  end
end
