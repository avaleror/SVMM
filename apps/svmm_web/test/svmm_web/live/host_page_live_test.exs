defmodule SvmmWeb.HostPageLiveTest do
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
    {:ok, agent: "pg-agent-#{n}", host: "pg-host-#{n}", uuid: "pg-vm-#{n}"}
  end

  @xml """
  <domain type='kvm'><name>vm-one</name>
    <devices>
      <disk type='file' device='disk'><source file='/var/lib/libvirt/images/vm-one.qcow2'/><target dev='vda' bus='virtio'/></disk>
      <interface type='network'><source network='default'/><model type='virtio'/></interface>
    </devices>
  </domain>
  """

  defp setup_host(ctx, state) do
    send_event(ctx.agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: ctx.host, hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 8}
    })

    send_event(ctx.agent, :vm, %{
      change: :added,
      uuid: ctx.uuid,
      name: "vm-one",
      state: state,
      vcpus: 2,
      memory_bytes: 2_147_483_648,
      xml: @xml
    })

    send_event(ctx.agent, :host_resources, %{
      networks: [
        %{
          name: "default",
          uuid: "n1",
          active: true,
          persistent: true,
          autostart: true,
          bridge: "virbr0",
          forward_mode: "nat",
          address: "192.168.122.1/24",
          dhcp: true
        }
      ],
      pools: [
        %{
          name: "images",
          uuid: "p1",
          active: true,
          persistent: true,
          autostart: true,
          type: "dir",
          path: "/var/lib/libvirt/images",
          capacity_bytes: 40_000_000_000,
          allocation_bytes: 2_390_000_000,
          volume_count: 1
        }
      ]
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

  test "networks and storage are collapsed cards with a count", %{conn: conn} = ctx do
    setup_host(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

    # The page re-renders on every heartbeat; without this a card the user opened closes again.
    for card <- ~w(networks-card pools-card host-interfaces-card devices-card) do
      assert has_element?(view, "##{card}[phx-mounted]"), card
    end

    assert has_element?(view, "#networks-card #networks-count", "1")
    assert has_element?(view, "#pools-card #pools-count", "1")
    refute has_element?(view, "#networks-card[open]")
    assert has_element?(view, "#networks-#{ctx.agent}-default-detail")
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

  test "a running operation of the host is listed with its progress", %{conn: conn} = ctx do
    setup_host(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    refute has_element?(view, "#running-commands")

    :ok =
      Svmm.Agents.Commands.track(
        %Svmm.Agents.Command{id: "hp-copy", action: :change_volume, params: %{}},
        ctx.agent
      )

    report_progress("hp-copy", ctx.agent, %{
      percent: 25,
      bytes_done: 1024,
      bytes_total: 4096,
      step_index: 2,
      step_count: 5
    })

    assert has_element?(view, "#running-commands-hp-copy", "change volume")
    assert has_element?(view, "#running-commands-hp-copy-progress-text", "Copying a (2 of 5)")

    :ok = Svmm.Agents.Commands.complete("hp-copy", ctx.agent, %{status: :ok, data: %{}})
    refute has_element?(view, "#running-commands")
  end

  test "the topology, assignable devices and network detail of the host are shown",
       %{conn: conn} = ctx do
    setup_host(ctx, :running)

    send_event(ctx.agent, :host_resources, %{
      networks: [
        %{
          name: "default",
          uuid: "n1",
          active: true,
          persistent: true,
          autostart: true,
          bridge: "virbr0",
          forward_mode: "nat",
          address: "192.168.122.1/24",
          dhcp: true,
          dhcp_start: "192.168.122.2",
          dhcp_end: "192.168.122.254",
          domain: "lab.test",
          ipv6_address: "fd00::1/64",
          static_hosts: [%{mac: "52:54:00:00:00:09", name: "db", ip: "192.168.122.9"}],
          leases: [
            %{mac: "52:54:00:00:00:0a", ip: "192.168.122.10", hostname: "web", expires_at: nil}
          ]
        }
      ],
      pools: [],
      devices: [
        %{
          name: "pci_0",
          type: "pci",
          address: "0000:00:02.0",
          vendor_id: "8086",
          product_id: "1",
          vendor: "Intel",
          product: "GPU",
          class: "vga",
          iommu_group: 1,
          driver: "i915",
          numa_node: 0,
          assignable: false,
          assignable_reason: "used by the host"
        },
        %{
          name: "pci_1",
          type: "pci",
          address: "0000:01:00.0",
          vendor_id: "10de",
          product_id: "2",
          vendor: "Nvidia",
          product: "T4",
          class: "3d",
          iommu_group: 2,
          driver: "vfio-pci",
          numa_node: 1,
          assignable: true,
          assignable_reason: ""
        },
        %{
          name: "pci_2",
          type: "pci",
          address: "0000:02:00.0",
          vendor_id: "1",
          product_id: "3",
          vendor: "V",
          product: "P",
          class: "net",
          iommu_group: -1,
          driver: "",
          numa_node: -1,
          assignable: nil,
          assignable_reason: ""
        }
      ],
      topology: %{
        sockets: 2,
        cores_per_socket: 8,
        threads_per_core: 2,
        cpu_mhz: 2900,
        memory_bytes: 68_719_476_736,
        hugepages: [%{size_kib: 2048, total: 100, free: 40}],
        numa_cells: [
          %{
            id: 0,
            memory_bytes: 34_359_738_368,
            free_bytes: 10_737_418_240,
            cpus: [0, 1, 2, 3, 8],
            hugepages: [],
            distances: [10, 21]
          },
          %{
            id: 1,
            memory_bytes: 34_359_738_368,
            free_bytes: 20_000_000_000,
            cpus: [4, 5, 6, 7],
            hugepages: [],
            distances: [21, 10]
          }
        ]
      }
    })

    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

    assert has_element?(view, "#topology-card[phx-mounted]")
    assert has_element?(view, "#topology-summary", "2 NUMA cells")
    assert has_element?(view, "#host-topology-cpu", "2 socket(s)")
    assert has_element?(view, "#host-topology-hugepages", "40 of 100 free")
    assert has_element?(view, "#host-topology-cell-0", "0-3, 8")
    assert has_element?(view, "#host-topology-cell-1", "4-7")

    assert has_element?(view, "[id$=assignable]", "used by the host")
    assert has_element?(view, "#host-devices-0000_01_00_0-assignable", "yes")
    assert has_element?(view, "#host-devices-0000_02_00_0-assignable", "unknown")

    base = "#networks-#{ctx.agent}-default"
    assert has_element?(view, "#{base}-range", "192.168.122.2 - 192.168.122.254")
    assert has_element?(view, "#{base}-detail", "lab.test")
    assert has_element?(view, "#{base}-detail", "fd00::1/64")
    assert has_element?(view, "#{base}-static-hosts", "db 192.168.122.9")
    assert has_element?(view, "#{base}-leases", "web")
  end

  test "an agent that sends no proto version is read-only and the page says so",
       %{conn: conn} = ctx do
    setup_host(ctx, :running)
    # The same agent registers again, as one built before svmm-proto v0.14.0 would.
    send_event(ctx.agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.10.0",
      host: %{uuid: ctx.host, hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 8}
    })

    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    assert has_element?(view, "#conn-#{ctx.agent}-compat", "no command can be sent")

    {:ok, index, _} = live(conn, ~p"/hosts")
    assert render(index) =~ "no command can be sent"

    assert {:error, {:conflict, text}} = SvmmScheduler.submit(:reboot_vm, %{vm_uuid: ctx.uuid})
    assert text =~ "read-only"
    refute_received {:sent, _, _}
  end

  test "a current agent shows no compatibility note", %{conn: conn} = ctx do
    setup_host(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    refute has_element?(view, "#conn-#{ctx.agent}-compat")
  end

  test "a host whose agent said goodbye shows why it is away", %{conn: conn} = ctx do
    setup_host(ctx, :running)
    send_event(ctx.agent, :goodbye, %{reason: :reboot, message: "", expected_seconds: 0})
    _ = :sys.get_state(Svmm.Agents.Registry)

    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    assert has_element?(view, "[data-goodbye=reboot]", "rebooting")

    {:ok, index, _} = live(conn, ~p"/hosts")
    assert has_element?(index, "[data-goodbye=reboot]", "rebooting")
  end

  test "an unlike host is refused by the cluster, and the page says why", %{conn: conn} = ctx do
    other_agent = ctx.agent <> "-b"
    other_host = ctx.host <> "-b"

    for {agent, host, formats} <- [
          {ctx.agent, ctx.host, ["qcow2"]},
          {other_agent, other_host, ["raw"]}
        ] do
      send_event(agent, :registration, %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: host,
          hostname: "kvm-" <> host,
          os: %{},
          cpu_model: "x",
          cpu_count: 8,
          capabilities: %{hypervisor_type: "QEMU", image_formats: formats}
        }
      })
    end

    {:ok, cluster} = Svmm.Inventory.create_cluster("alike-#{System.unique_integer([:positive])}")
    :ok = Svmm.Inventory.assign_host(ctx.host, cluster.id)

    {:ok, view, _} = live(conn, ~p"/hosts/#{other_host}")
    html = view |> form("#assign-form", %{cluster_id: cluster.id}) |> render_change()

    assert html =~ "not like the hosts of that cluster"
    assert html =~ "disk image formats"
    assert %{cluster_id: nil} = Svmm.Inventory.get_host(other_host)
  end

  test "the host page lists the host's own interfaces and PCI devices", %{conn: conn} = ctx do
    setup_host(ctx, :running)

    send_event(ctx.agent, :host_resources, %{
      networks: [],
      pools: [],
      devices: [
        %{
          name: "pci_0000_01_00_0",
          type: "pci",
          address: "0000:01:00.0",
          vendor_id: "10de",
          product_id: "2684",
          vendor: "NVIDIA Corporation",
          product: "AD102 [GeForce RTX 4090]",
          class: "0x030000",
          iommu_group: 14,
          driver: "vfio-pci",
          numa_node: 1
        },
        %{
          name: "pci_0000_00_1f_3",
          type: "pci",
          address: "0000:00:1f.3",
          vendor_id: "8086",
          product_id: "1",
          vendor: "",
          product: "",
          class: "0x040300",
          iommu_group: -1,
          numa_node: -1,
          driver: ""
        }
      ],
      interfaces: [
        %{
          name: "br0",
          kind: "bridge",
          mac: "aa:bb",
          mtu: 1500,
          link_up: true,
          speed_mbps: 0,
          addresses: ["10.0.0.2/24"],
          master: "",
          driver: ""
        },
        %{
          name: "eno1",
          kind: "physical",
          mac: "aa:cc",
          mtu: 1500,
          link_up: true,
          speed_mbps: 10_000,
          addresses: [],
          master: "br0",
          driver: "ixgbe"
        }
      ]
    })

    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    assert has_element?(view, "#devices-card #devices-count", "2")
    assert has_element?(view, "#host-devices", "AD102 [GeForce RTX 4090]")
    assert has_element?(view, "#host-devices", "vfio-pci")
    assert has_element?(view, "#host-devices", "14")
    assert has_element?(view, "#host-interfaces-card #host-interfaces-count", "2")
    assert has_element?(view, "#host-interfaces-br0", "10.0.0.2/24")
    assert has_element?(view, "#host-interfaces-eno1", "10 Gbit/s")
    assert has_element?(view, "#host-interfaces-eno1", "ixgbe")
  end

  test "details name the VMs that use a network and a pool", %{conn: conn} = ctx do
    setup_host(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

    assert has_element?(view, "#networks-#{ctx.agent}-default-detail a", "vm-one")
    assert has_element?(view, "#pools-#{ctx.agent}-images-detail a", "vm-one")
    assert has_element?(view, "#networks-#{ctx.agent}-default-toggle")
  end

  test "a running VM offers shut down, a stopped one start", %{conn: conn} = ctx do
    setup_host(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    row = "#vm-#{ctx.agent}-#{ctx.uuid}"

    assert has_element?(view, "#{row}-stop")
    refute has_element?(view, "#{row}-start")
    assert has_element?(view, "#{row}-console")

    agent = ctx.agent
    vm = ctx.uuid
    view |> element("#{row}-stop") |> render_click()
    assert_receive {:sent, ^agent, %{action: :stop_vm, params: %{vm_uuid: ^vm, force: false}}}
  end

  test "a stopped VM can be started and has no console", %{conn: conn} = ctx do
    setup_host(ctx, :shutoff)
    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    row = "#vm-#{ctx.agent}-#{ctx.uuid}"

    assert has_element?(view, "#{row}-start")
    refute has_element?(view, "#{row}-console")

    agent = ctx.agent
    view |> element("#{row}-start") |> render_click()
    assert_receive {:sent, ^agent, %{action: :start_vm}}
  end

  describe "volumes" do
    alias Svmm.Agents.PoolVolumes

    defp report_volumes(agent) do
      PoolVolumes.put(agent, %{
        pool: "images",
        truncated: false,
        volumes: [
          %{
            name: "vm-one.qcow2",
            path: "/var/lib/libvirt/images/vm-one.qcow2",
            format: "qcow2",
            capacity_bytes: 40_000_000_000,
            allocation_bytes: 2_390_000_000
          },
          %{
            name: "orphan.qcow2",
            path: "/var/lib/libvirt/images/orphan.qcow2",
            format: "qcow2",
            capacity_bytes: 1_000,
            allocation_bytes: 10
          }
        ]
      })
    end

    test "nothing is listed until the agent is asked", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      pool = "#pools-#{ctx.agent}-images"

      assert has_element?(view, "#{pool}-volumes-load", "Show volumes")
      refute has_element?(view, "#{pool}-volumes-table")

      view |> element("#{pool}-volumes-load") |> render_click()
      agent = ctx.agent
      assert_receive {:sent, ^agent, %{action: :list_volumes, params: %{pool: "images"}}}
    end

    test "the report shows size, who uses a volume and a refresh", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      report_volumes(ctx.agent)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      pool = "#pools-#{ctx.agent}-images"

      assert has_element?(view, "#{pool}-volumes-load", "Refresh")
      assert has_element?(view, "#{pool}-volumes-age")
      assert has_element?(view, "#{pool}-vol-vm-one_qcow2", "vm-one")
      assert has_element?(view, "#{pool}-vol-vm-one_qcow2", "2.")
      assert has_element?(view, "#{pool}-vol-vm-one_qcow2-delete[disabled]")
      refute has_element?(view, "#{pool}-vol-orphan_qcow2-delete[disabled]")
    end

    test "deleting an unused volume sends the command", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      report_volumes(ctx.agent)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      view |> element("#pools-#{ctx.agent}-images-vol-orphan_qcow2-delete") |> render_click()
      agent = ctx.agent

      assert_receive {:sent, ^agent,
                      %{action: :delete_volume, params: %{pool: "images", name: "orphan.qcow2"}}}
    end

    test "create, resize and clone send the command", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      report_volumes(ctx.agent)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      pool = "#pools-#{ctx.agent}-images"
      agent = ctx.agent

      view
      |> form("#{pool}-volume-new-form", %{
        "volume" => %{"name" => "data.qcow2", "size_gb" => "2", "format" => "qcow2"}
      })
      |> render_submit()

      assert_receive {:sent, ^agent,
                      %{
                        action: :change_volume,
                        params: %{
                          op: :create,
                          pool: "images",
                          name: "data.qcow2",
                          capacity_bytes: 2_147_483_648,
                          format: "qcow2"
                        }
                      }}

      view
      |> form("#{pool}-vol-orphan_qcow2-resize-form", %{"volume" => %{"size_gb" => "3"}})
      |> render_submit()

      assert_receive {:sent, ^agent,
                      %{
                        params: %{
                          op: :resize,
                          name: "orphan.qcow2",
                          capacity_bytes: 3_221_225_472
                        }
                      }}

      view
      |> form("#{pool}-vol-orphan_qcow2-clone-form", %{
        "volume" => %{"new_name" => "copy.raw", "format" => "raw"}
      })
      |> render_submit()

      assert_receive {:sent, ^agent,
                      %{params: %{op: :clone, new_name: "copy.raw", format: "raw"}}}

      view
      |> form("#{pool}-vol-orphan_qcow2-resize-form", %{"volume" => %{"size_gb" => ""}})
      |> render_submit()

      refute_receive {:sent, _, _}, 50
      assert has_element?(view, "#flash-error")
    end

    test "a pool the page does not show is refused", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      render_click(view, "volumes", %{"agent" => ctx.agent, "pool" => "nope"})
      assert render(view) =~ "not available"
      refute_received {:sent, _, _}
    end
  end

  test "the hosts list expands to the connections of a host", %{conn: conn} = ctx do
    setup_host(ctx, :running)
    {:ok, view, _} = live(conn, ~p"/hosts")

    assert has_element?(view, "#host-#{ctx.host}-connections")
    assert has_element?(view, "#host-#{ctx.host}-conn-#{ctx.agent}", ctx.agent)
  end

  describe "storage alerts" do
    test "no alert for a pool with room", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      refute has_element?(view, "#storage-alerts")
    end

    test "a nearly full pool and an over-committed pool are flagged", %{conn: conn} = ctx do
      setup_host(ctx, :running)

      send_event(ctx.agent, :host_resources, %{
        networks: [],
        pools: [
          %{
            name: "images",
            uuid: "p1",
            active: true,
            persistent: true,
            autostart: true,
            source: "",
            type: "dir",
            path: "/var/lib/libvirt/images",
            capacity_bytes: 40_000_000_000,
            allocation_bytes: 39_000_000_000,
            available_bytes: 1_000_000_000,
            volume_count: 2
          }
        ]
      })

      Svmm.Agents.PoolVolumes.put(ctx.agent, %{
        pool: "images",
        truncated: false,
        volumes: [
          %{
            name: "a",
            path: "/a",
            format: "qcow2",
            capacity_bytes: 30_000_000_000,
            allocation_bytes: 1
          },
          %{
            name: "b",
            path: "/b",
            format: "qcow2",
            capacity_bytes: 30_000_000_000,
            allocation_bytes: 1
          }
        ]
      })

      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      assert has_element?(view, "#storage-alerts li", "only 2.5% free")
      assert has_element?(view, "#storage-alerts li", "over-committed")
    end
  end

  describe "image formats" do
    test "only the formats the host supports are offered, and others are refused",
         %{conn: conn} = ctx do
      setup_host(ctx, :running)

      send_event(ctx.agent, :registration, %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: ctx.host,
          hostname: "kvm",
          os: %{},
          cpu_model: "x",
          cpu_count: 8,
          capabilities: %{image_formats: ["raw"]}
        }
      })

      Svmm.Agents.PoolVolumes.put(ctx.agent, %{pool: "images", volumes: [], truncated: false})

      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      form = "#pools-#{ctx.agent}-images-volume-new-form"

      assert has_element?(view, "#{form} select[name='volume[format]'] option[value=raw]")
      refute has_element?(view, "#{form} select[name='volume[format]'] option[value=qcow2]")

      # A hand-made request for another format is refused by the server, not just hidden.
      render_click(view, "volume_create", %{
        "volume" => %{
          "agent" => ctx.agent,
          "pool" => "images",
          "name" => "x.qcow2",
          "size_gb" => "1",
          "format" => "qcow2"
        }
      })

      assert has_element?(view, "#flash-error", "cannot use the qcow2 format")
      refute_received {:sent, _, _}
    end
  end

  describe "fencing" do
    setup ctx do
      on_exit(fn -> Svmm.Fencing.delete(ctx.host) end)
      SvmmWeb.FencingStub.install("Off")
      :ok
    end

    test "an admin saves the settings, reads the state and powers the host",
         %{conn: conn} = ctx do
      setup_host(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      assert has_element?(view, "#fencing-form")
      refute has_element?(view, "#fencing-actions")

      view
      |> form("#fencing-form", %{
        "fencing" => %{
          "kind" => "redfish",
          "address" => "bmc.example",
          "username" => "root",
          "password" => "s3cret"
        }
      })
      |> render_submit()

      assert has_element?(view, "#fencing-result", "saved")
      assert has_element?(view, "#fencing-actions")
      refute render(view) =~ "s3cret"

      view |> element("#fencing-status") |> render_click()
      render_async(view)
      assert has_element?(view, "#fencing-result", "powered off")

      view |> element("#fencing-on") |> render_click()
      render_async(view)
      assert has_element?(view, "#fencing-result", "accepted")
      assert_receive {:redfish_reset, "On"}

      view |> element("#fencing-remove") |> render_click()
      refute has_element?(view, "#fencing-actions")
      assert Svmm.Fencing.get(ctx.host) == nil
    end

    test "the audit trail says which host", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      view
      |> form("#fencing-form", %{
        "fencing" => %{
          "kind" => "redfish",
          "address" => "bmc.example",
          "system" => "1",
          "username" => "bmc-user",
          "password" => "s3cret"
        }
      })
      |> render_submit()

      view |> element("#fencing-on") |> render_click()
      render_async(view)

      entries =
        for %{target: target} = e <- Svmm.Audit.list(action: "ui.host.show."),
            target == ctx.host,
            do: {e.action, e.detail}

      assert {"ui.host.show.fencing_power", %{"action" => "on"}} in entries

      assert {"ui.host.show.fencing_save",
              %{
                "kind" => "redfish",
                "address" => "bmc.example",
                "system" => "1",
                "username" => "bmc-user"
              }} in entries
    end

    test "an address that is not valid is not kept in the audit trail", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      for address <- ["https://root:s3cret@bmc.example", "root:s3cret"] do
        view
        |> form("#fencing-form", %{"fencing" => %{"address" => address, "username" => "root"}})
        |> render_submit()
      end

      entries = Enum.filter(Svmm.Audit.list(), &(&1.target == ctx.host))
      assert [_, _] = entries
      assert Enum.all?(entries, &(&1.detail["address"] == "(not valid)"))
      refute inspect(entries) =~ "s3cret"
    end

    test "a controller with several systems needs the one of this host", %{conn: conn} = ctx do
      SvmmWeb.FencingStub.install("On", ["Blade1", "Blade2"])
      setup_host(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      save = fn system ->
        view
        |> form("#fencing-form", %{
          "fencing" => %{
            "kind" => "redfish",
            "address" => "chassis.example",
            "system" => system,
            "username" => "root",
            "password" => "s3cret"
          }
        })
        |> render_submit()
      end

      save.("")
      view |> element("#fencing-off") |> render_click()
      render_async(view)
      assert has_element?(view, "#fencing-result", "several systems (Blade1, Blade2)")
      refute_received {:redfish_reset, _}

      save.("Blade2")
      assert has_element?(view, "#fencing-system[value=Blade2]")
      view |> element("#fencing-off") |> render_click()
      assert has_element?(view, "#fencing-result", "checking that the host is off")
      render_async(view, 5_000)
      assert_receive {:redfish_reset, "ForceOff"}
      assert_receive {:redfish_system, "Blade2"}
      # This controller goes on saying that the host is on.
      assert has_element?(view, "#fencing-result.text-error", "do not start its VMs elsewhere")

      SvmmWeb.FencingStub.install("Off", ["Blade1", "Blade2"])
      view |> element("#fencing-off") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#fencing-result", "The host is off")
    end

    test "invalid settings show their errors and save nothing", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      html =
        view
        |> form("#fencing-form", %{"fencing" => %{"address" => "-x y", "username" => ""}})
        |> render_submit()

      assert html =~ "must be a host name"
      assert Svmm.Fencing.get(ctx.host) == nil
    end

    test "a controller that cannot be reached is reported", %{conn: conn} = ctx do
      setup_host(ctx, :running)

      {:ok, _} =
        Svmm.Fencing.put(ctx.host, %{
          "kind" => "ipmi",
          "address" => "10.0.0.1",
          "username" => "root",
          "password" => "pw"
        })

      Application.put_env(:svmm, :fencing_ipmitool, nil)
      on_exit(fn -> Application.delete_env(:svmm, :fencing_ipmitool) end)

      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      view |> element("#fencing-status") |> render_click()
      render_async(view)
      assert has_element?(view, "#fencing-result", "ipmitool is not installed")
    end
  end

  describe "downloading an image into a pool" do
    defp more_pools(ctx) do
      pool = fn name, type, path ->
        %{
          name: name,
          uuid: "u-#{name}",
          active: true,
          persistent: true,
          autostart: true,
          type: type,
          path: path,
          capacity_bytes: 100_000_000_000,
          allocation_bytes: 10_000_000_000,
          volume_count: 0
        }
      end

      send_event(ctx.agent, :host_resources, %{
        networks: [],
        pools: [
          Map.put(pool.("images", "dir", "/var/lib/libvirt/images"), :outside_pool_roots, true),
          pool.("nas", "netfs", "/mnt/nas"),
          pool.("vg0", "logical", "/dev/vg0"),
          %{pool.("off", "dir", "/srv/off") | active: false}
        ]
      })
    end

    defp image(ctx, pool, extra \\ %{}) do
      Map.merge(
        %{
          "agent" => ctx.agent,
          "pool" => pool,
          "format" => "iso",
          "name" => "debian.iso",
          "url" => "https://mirror.example.org/debian.iso",
          "sha256" => String.duplicate("a", 64)
        },
        extra
      )
    end

    test "the pool is chosen from the pools that keep files, and each says where it is",
         %{
           conn: conn
         } = ctx do
      setup_host(ctx, :running)
      more_pools(ctx)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      form = "#image-download-#{ctx.agent}"

      assert has_element?(view, "#{form}-pool option[value=images]", "local")
      assert has_element?(view, "#{form}-pool option[value=nas]", "shared")
      refute has_element?(view, "#{form}-pool option[value=vg0]")
      refute has_element?(view, "#{form}-pool option[value=off]")

      pools = "#pools-#{ctx.agent}"
      assert has_element?(view, "#{pools}-images-where", "local")
      assert has_element?(view, "#{pools}-nas-where", "shared")
      refute has_element?(view, "#{pools}-images-holds")

      # A pool the agent would not make (defined with virsh) is labelled; the others are not.
      assert has_element?(view, "#{pools}-images-outside", "outside pool roots")
      refute has_element?(view, "#{pools}-nas-outside")
    end

    test "submitting sends the download to the agent of that pool", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      more_pools(ctx)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      view
      |> form("#image-download-#{ctx.agent}-form", image: image(ctx, "nas"))
      |> render_submit()

      agent = ctx.agent

      assert_receive {:sent, ^agent,
                      %{
                        action: :change_volume,
                        params: %{
                          op: :download,
                          pool: "nas",
                          name: "debian.iso",
                          format: "iso",
                          url: "https://mirror.example.org/debian.iso"
                        }
                      }}
    end

    test "a bad address is refused before it is sent", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      more_pools(ctx)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      html =
        render_hook(view, "image_download", %{
          "image" => image(ctx, "nas", %{"url" => "http://mirror.example.org/debian.iso"})
        })

      assert html =~ "The request is not valid."
      refute_receive {:sent, _, _}
    end

    test "a pool that keeps no files, or an unknown one, is not accepted", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      more_pools(ctx)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      for pool <- ["vg0", "off", "nope"] do
        html = render_hook(view, "image_download", %{"image" => image(ctx, pool)})
        assert html =~ "cannot take a download"
      end

      refute_receive {:sent, _, _}
    end

    test "only an administrator sees the form or can send the event", %{conn: conn} = ctx do
      setup_host(ctx, :running)
      more_pools(ctx)
      {:ok, cluster} = Svmm.Inventory.create_cluster("dl-#{ctx.host}")
      :ok = Svmm.Inventory.assign_host(ctx.host, cluster.id)
      %{conn: conn} = log_in_as(conn, ["power_user"], [cluster.id])
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      refute has_element?(view, "#image-download-#{ctx.agent}")
      render_hook(view, "image_download", %{"image" => image(ctx, "nas")})
      refute_receive {:sent, _, _}
    end
  end
end
