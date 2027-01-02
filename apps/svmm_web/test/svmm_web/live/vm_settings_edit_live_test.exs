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
      proto_version: "0.14.0",
      host: %{uuid: "set-host-#{n}", hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    off = "set-off-#{n}"
    on = "set-on-#{n}"
    add_vm(agent, off, "vm-off", :shutoff)
    add_vm(agent, on, "vm-on", :running)

    tuned = "set-tuned-#{n}"
    add_tuned_vm(agent, tuned)

    devs = "set-devs-#{n}"
    add_device_boot_vm(agent, devs)

    {:ok, agent: agent, off: off, on: on, tuned: tuned, devs: devs}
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

  # Its boot order is set on the devices (the CD-ROM first, then the disk), as virt-manager does.
  defp add_device_boot_vm(agent, uuid) do
    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: "vm-devs",
      state: :shutoff,
      vcpus: 2,
      memory_bytes: 1024,
      xml: """
      <domain type="kvm"><name>vm-devs</name><uuid>#{uuid}</uuid>
      <memory unit="KiB">1048576</memory><vcpu>2</vcpu>
      <os><type arch="x86_64" machine="pc-q35-9.0">hvm</type></os>
      <devices>
        <disk type="file" device="disk"><source file="/pool/a.qcow2"/><target dev="vda" bus="virtio"/></disk>
        <disk type="file" device="cdrom"><source file="/iso/install.iso"/><target dev="sda" bus="sata"/><boot order="1"/></disk>
        <interface type="network"><mac address="52:54:00:aa:bb:cc"/><source network="default"/></interface>
      </devices></domain>
      """
    })
  end

  defp add_tuned_vm(agent, uuid) do
    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: "vm-tuned",
      state: :shutoff,
      vcpus: 2,
      memory_bytes: 1024,
      xml: """
      <domain type="kvm"><name>vm-tuned</name><uuid>#{uuid}</uuid>
      <memory unit="KiB">2097152</memory><vcpu>2</vcpu>
      <iothreads>1</iothreads>
      <cputune><vcpupin vcpu="0" cpuset="4"/><vcpupin vcpu="1" cpuset="5-6"/><emulatorpin cpuset="0-1"/></cputune>
      <memoryBacking><hugepages><page size="2048" unit="KiB"/></hugepages><locked/></memoryBacking>
      <os firmware="efi"><type arch="x86_64" machine="pc-q35-9.0">hvm</type><boot dev="hd"/></os>
      <cpu><topology sockets="1" cores="2" threads="1"/>
        <numa><cell id="0" cpus="0-1" memory="2097152" unit="KiB"/></numa></cpu>
      <devices><memballoon model="none"/>
        <channel type="unix"><target type="virtio" name="org.github.vhostmd.1"/></channel></devices></domain>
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
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}?tab=options")
    view |> element("#edit-settings") |> render_click()

    assert has_element?(view, "#settings-form")
    assert has_element?(view, "#settings-name[value='vm-on']")
    assert has_element?(view, "#settings-memory[value='1024']")
    assert has_element?(view, "#settings-vcpus[value='2']")
    assert has_element?(view, "#settings-firmware option[value=uefi][selected]")
    assert has_element?(view, "#settings-boot1 option[value=hd][selected]")
  end

  test "a VM ordered by device shows that order and changes it", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.devs}?tab=options")
    view |> element("#edit-settings") |> render_click()

    # The order by kind of device is not offered, the order by device starts from the saved one.
    refute has_element?(view, "#settings-boot1")
    assert has_element?(view, "#settings-bootdev1 option[value='cdrom:sda'][selected]")
    refute has_element?(view, "#settings-bootdev4")

    view
    |> form("#settings-form",
      settings: %{bootdev1: "disk:vda", bootdev2: "interface:52:54:00:aa:bb:cc", bootdev3: ""}
    )
    |> render_submit()

    agent = ctx.agent
    uuid = ctx.devs

    assert_receive {:sent, ^agent,
                    %{action: :change_vm_settings, params: %{vm_uuid: ^uuid} = params}}

    assert params.device_boot_order == ["disk:vda", "interface:52:54:00:aa:bb:cc"]
    refute Map.has_key?(params, :boot_order)
  end

  test "only what changed is sent", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}?tab=options")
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
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}?tab=options")
    view |> element("#edit-settings") |> render_click()
    view |> form("#settings-form") |> render_submit()

    assert render(view) =~ "Nothing was changed."
    refute_received {:sent, _, _}
  end

  test "a new name needs a shut-off VM and a free name", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}?tab=options")
    view |> element("#edit-settings") |> render_click()
    view |> form("#settings-form", settings: %{name: "renamed"}) |> render_submit()
    assert render(view) =~ "Stop the VM first"
    refute_received {:sent, _, _}

    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}?tab=options")
    view |> element("#edit-settings") |> render_click()
    view |> form("#settings-form", settings: %{name: "vm-on"}) |> render_submit()
    assert render(view) =~ "already exists"
    refute_received {:sent, _, _}

    view |> form("#settings-form", settings: %{name: "renamed"}) |> render_submit()
    assert_receive {:sent, _, %{action: :change_vm_settings, params: %{name: "renamed"}}}
  end

  test "the result is told once in a flash", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.off}?tab=options")
    view |> element("#edit-settings") |> render_click()
    view |> form("#settings-form", settings: %{vcpus: "4"}) |> render_submit()
    assert_receive {:sent, agent, %{action: :change_vm_settings} = cmd}

    :ok = Commands.complete(cmd.id, agent, %{status: :ok, data: %{}})
    assert render(view) =~ "Change settings: done."
  end

  test "cancel closes the form", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.on}?tab=options")
    view |> element("#edit-settings") |> render_click()
    view |> element("#cancel-settings") |> render_click()
    refute has_element?(view, "#settings-form")
  end

  test "the form shows the tuning the VM has", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.tuned}?tab=options")
    view |> element("#edit-settings") |> render_click()

    assert has_element?(view, "#settings-t-vcpu-pins[value='0=4; 1=5-6']")
    assert has_element?(view, "#settings-t-emulator-cpus[value='0-1']")
    assert has_element?(view, "#settings-t-iothreads[value='1']")
    assert has_element?(view, "#settings-t-cores[value='2']")
    assert has_element?(view, "#settings-t-numa[value='0=0-1/2048']")
    assert has_element?(view, "#settings-t-hugepages option[value='2048'][selected]")
    assert has_element?(view, "#settings-t-locked[checked]")
    assert has_element?(view, "#settings-t-vhostmd[checked]")
  end

  test "the tuning is sent whole, when it changed", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.tuned}?tab=options")
    view |> element("#edit-settings") |> render_click()

    view
    |> form("#settings-form",
      settings: %{
        t_vcpu_pins: "0=2; 1=3",
        t_hugepage_kib: "0",
        t_numa: "",
        t_vhostmd: "false"
      }
    )
    |> render_submit()

    assert_receive {:sent, _, %{action: :change_vm_settings, params: params}}
    refute Map.has_key?(params, :vcpus)
    t = params.tuning
    assert t.vcpu_pins == [%{vcpu: 0, host_cpus: "2"}, %{vcpu: 1, host_cpus: "3"}]
    assert t.hugepage_kib == 0 and t.numa_cells == [] and t.vhostmd == false
    # What the form did not touch is kept.
    assert t.emulator_cpus == "0-1" and t.locked_memory and t.no_balloon and t.iothreads == 1
  end

  test "a tuning that cannot be right is refused with its reason", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.tuned}?tab=options")
    view |> element("#edit-settings") |> render_click()

    view |> form("#settings-form", settings: %{t_cores: "3"}) |> render_submit()
    assert render(view) =~ "sockets x cores x threads must equal the vCPUs (2)"

    # The new vCPU count is what the topology is checked against.
    view
    |> form("#settings-form",
      settings: %{
        vcpus: "3",
        t_cores: "3",
        t_numa: "0=0-2/2048",
        t_vcpu_pins: "0=2",
        t_hugepage_kib: "0"
      }
    )
    |> render_submit()

    assert_receive {:sent, _, %{params: %{vcpus: 3, tuning: %{cores: 3}}}}
  end

  test "locked memory together with huge pages is refused, with the reason",
       %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.tuned}?tab=options")
    view |> element("#edit-settings") |> render_click()

    # The VM has both; a save that keeps both says why it cannot.
    view |> form("#settings-form", settings: %{t_vhostmd: "false"}) |> render_submit()
    assert render(view) =~ "huge pages are never swapped"
    refute_receive {:sent, _, %{action: :change_vm_settings}}, 50

    view |> form("#settings-form", settings: %{t_locked_memory: "false"}) |> render_submit()
    assert_receive {:sent, _, %{params: %{tuning: %{locked_memory: false, hugepage_kib: 2048}}}}
  end

  test "the NUMA cells are read from and written to the form", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.tuned}?tab=options")
    view |> element("#edit-settings") |> render_click()

    view
    |> form("#settings-form",
      settings: %{
        t_cores: "1",
        t_threads: "1",
        t_sockets: "2",
        t_numa: "0=0/1024/0; 1=1/1024",
        t_hugepage_kib: "0"
      }
    )
    |> render_submit()

    assert_receive {:sent, _, %{params: %{tuning: %{numa_cells: cells}}}}

    assert cells == [
             %{id: 0, vcpus: "0", memory_bytes: 1_073_741_824, host_node: 0},
             %{id: 1, vcpus: "1", memory_bytes: 1_073_741_824, host_node: nil}
           ]
  end
end
