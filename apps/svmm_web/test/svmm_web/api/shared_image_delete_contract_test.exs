defmodule SvmmWeb.SharedImageDeleteContractTest do
  @moduledoc false
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.{Inventory, VmActions}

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
    def connected_count, do: 2
  end

  setup [:register_and_log_in]

  # Two hosts mount the export nas:/vms, each under its own pool name and path. Each also has a
  # local pool at the same path, which is not the same storage.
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
    a = host("shared-a-#{n}", "nas", "/mnt/nas", "NAS:/vms/")
    b = host("shared-b-#{n}", "images", "/srv/img", "nas:/vms")
    {:ok, a: a, b: b}
  end

  defp host(agent, pool, path, source) do
    event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.10.0",
      proto_version: "0.14.0",
      host: %{uuid: "host-" <> agent, hostname: agent, os: %{}, cpu_model: "x", cpu_count: 1}
    })

    event(agent, :host_resources, %{
      networks: [],
      pools: [
        %{pool(pool, "netfs", path) | source: source},
        pool("local", "dir", "/var/lib/libvirt/images")
      ]
    })

    agent
  end

  defp pool(name, type, path),
    do: %{
      name: name,
      uuid: "p-" <> name,
      active: true,
      persistent: true,
      type: type,
      path: path,
      source: "",
      autostart: false,
      capacity_bytes: 100,
      allocation_bytes: 40,
      available_bytes: 60,
      volume_count: 1
    }

  defp vm(agent, name, disks) do
    uuid = name <> "-" <> agent

    event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: name,
      state: :shutoff,
      vcpus: 1,
      memory_bytes: 1024,
      xml: "<domain><name>#{name}</name><uuid>#{uuid}</uuid><devices>#{disks}</devices></domain>"
    })

    Enum.find(Inventory.list_vms(), &(&1.agent_id == agent and &1.uuid == uuid))
  end

  defp file(path, target \\ "vda", extra \\ ""),
    do:
      "<disk type='file' device='disk'><source file='#{path}'/><target dev='#{target}'/>#{extra}</disk>"

  defp volume(pool, name),
    do:
      "<disk type='volume' device='disk'><source pool='#{pool}' volume='#{name}'/><target dev='vda'/></disk>"

  defp event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  defp delete_vm(vm, paths),
    do:
      SvmmScheduler.submit(:delete_vm, %{
        agent_id: vm.agent_id,
        vm_uuid: vm.uuid,
        remove_storage: false,
        remove_paths: paths,
        remove_snapshot_files: false
      })

  defp delete_volume(agent, pool, name),
    do: SvmmScheduler.submit(:delete_volume, %{agent_id: agent, pool: pool, name: name})

  defp remove_disk(vm, target, image?),
    do:
      SvmmScheduler.submit(:change_disk, %{
        agent_id: vm.agent_id,
        vm_uuid: vm.uuid,
        op: :remove,
        target: target,
        delete_image: image?
      })

  describe "what the dialog and the API offer" do
    test "an image that a VM of another host uses is taken, and the note names that VM", ctx do
      mine = vm(ctx.a, "mine", file("/mnt/nas/shared.qcow2") <> file("/mnt/nas/own.qcow2", "vdb"))
      vm(ctx.b, "theirs", file("/srv/img/shared.qcow2"))

      assert [shared, own] = VmActions.delete_disks(mine)
      assert %{path: "/mnt/nas/shared.qcow2", taken?: true, checked?: false} = shared
      assert shared.note =~ "theirs"
      assert shared.note =~ ctx.b
      assert %{taken?: false, checked?: true, note: "only this VM uses it"} = own
    end

    test "a VM of another host that names the image by pool and volume counts too", ctx do
      mine = vm(ctx.a, "mine", file("/mnt/nas/shared.qcow2"))
      vm(ctx.b, "theirs", volume("images", "shared.qcow2"))
      assert [%{taken?: true, checked?: false}] = VmActions.delete_disks(mine)
    end

    test "a VM of the same host that names the image by pool and volume counts too", ctx do
      mine = vm(ctx.a, "mine", file("/var/lib/libvirt/images/x.qcow2"))
      vm(ctx.a, "other", volume("local", "x.qcow2"))
      assert [%{taken?: true, checked?: false, note: note}] = VmActions.delete_disks(mine)
      assert note =~ "other"
    end

    test "the same path in a local pool of another host is another image", ctx do
      mine = vm(ctx.a, "mine", file("/var/lib/libvirt/images/x.qcow2"))
      vm(ctx.b, "theirs", file("/var/lib/libvirt/images/x.qcow2"))
      assert [%{taken?: false, checked?: true}] = VmActions.delete_disks(mine)
    end

    test "a user of the same host is named as before", ctx do
      mine = vm(ctx.a, "mine", file("/mnt/nas/shared.qcow2"))
      vm(ctx.a, "near", file("/mnt/nas/shared.qcow2"))
      assert [%{taken?: true, note: "used by near: it stays"}] = VmActions.delete_disks(mine)
    end

    test "a host whose pools are not known yet may use an image with the same file name", ctx do
      mine = vm(ctx.a, "mine", file("/mnt/nas/shared.qcow2") <> file("/mnt/nas/own.qcow2", "vdb"))
      local = vm(ctx.a, "local", file("/var/lib/libvirt/images/shared.qcow2"))
      Svmm.Agents.HostResources.delete(ctx.b)
      vm(ctx.b, "theirs", file("/srv/img/shared.qcow2"))

      assert [%{taken?: true, note: note}, %{taken?: false}] = VmActions.delete_disks(mine)
      assert note =~ "not known yet"
      assert [%{taken?: false}] = VmActions.delete_disks(local)
      assert {:error, {:conflict, _}} = delete_vm(mine, ["/mnt/nas/shared.qcow2"])
      assert {:ok, _} = delete_vm(mine, ["/mnt/nas/own.qcow2"])
      assert {:error, {:conflict, _}} = delete_volume(ctx.a, "nas", "shared.qcow2")
      assert {:ok, _} = delete_volume(ctx.a, "local", "shared.qcow2")

      # With a shared disk next to it, a local one is still only local.
      vm(ctx.b, "more", file("/srv/img/only.qcow2"))
      disks = file("/mnt/nas/free.qcow2") <> file("/var/lib/libvirt/images/only.qcow2", "vdb")
      both = vm(ctx.a, "both", disks)
      assert [%{taken?: false}, %{taken?: false}] = VmActions.delete_disks(both)
    end

    test "a host that has not reported its pools gets nothing by the name of a pool", ctx do
      mine = vm(ctx.a, "mine", file("/a.qcow2"))
      vm(ctx.b, "theirs", file("/srv/img/shared.qcow2"))
      Svmm.Agents.HostResources.delete(ctx.a)

      for {action, params} <- [
            {:pool_action, %{name: "nas", op: :delete, delete_volumes: true}},
            {:delete_volume, %{pool: "nas", name: "shared.qcow2"}},
            {:change_disk, %{vm_uuid: mine.uuid, op: :add, pool: "nas", volume: "shared.qcow2"}}
          ] do
        assert {:error, {:conflict, message}} =
                 SvmmScheduler.submit(action, Map.put(params, :agent_id, ctx.a))

        assert message =~ "not known yet"
      end
    end

    test "the host of the VM itself may be the one that has not reported", ctx do
      mine = vm(ctx.a, "mine", file("/mnt/nas/shared.qcow2"))
      vm(ctx.b, "theirs", file("/srv/img/shared.qcow2"))
      Svmm.Agents.HostResources.delete(ctx.a)
      assert [%{taken?: true}] = VmActions.delete_disks(mine)

      # On one host two paths are two images.
      other = vm(ctx.a, "other", file("/a/x.qcow2"))
      vm(ctx.a, "near", file("/b/x.qcow2"))
      assert [%{taken?: false}] = VmActions.delete_disks(other)
    end
  end

  describe "what is sent to the agent" do
    setup ctx do
      mine = vm(ctx.a, "mine", file("/mnt/nas/shared.qcow2") <> file("/mnt/nas/own.qcow2", "vdb"))
      vm(ctx.b, "theirs", file("/srv/img/shared.qcow2"))
      {:ok, mine: mine}
    end

    test "deleting a VM with an image another host uses is refused, whoever asks", ctx do
      assert {:error, {:conflict, message}} =
               delete_vm(ctx.mine, ["/mnt/nas/own.qcow2", "/mnt/nas/shared.qcow2"])

      assert message =~ "theirs"
      assert message =~ "shared.qcow2"
      refute_received {:sent, _, _}

      assert {:ok, _} = delete_vm(ctx.mine, ["/mnt/nas/own.qcow2"])

      assert_received {:sent, _,
                       %{action: :delete_vm, params: %{remove_paths: ["/mnt/nas/own.qcow2"]}}}

      assert {:ok, _} = delete_vm(ctx.mine, [])

      assert {:error, {:conflict, _}} =
               SvmmScheduler.submit(:delete_vm, %{
                 agent_id: ctx.a,
                 vm_uuid: ctx.mine.uuid,
                 remove_storage: true
               })
    end

    test "a read-only image that many use does not stop a delete of all the VM owns", ctx do
      vm(ctx.b, "reader", file("/srv/img/base.qcow2", "vda", "<readonly/>"))
      mine = vm(ctx.a, "two", file("/mnt/nas/base.qcow2", "vda", "<readonly/>"))
      all = %{agent_id: ctx.a, vm_uuid: mine.uuid, remove_storage: true}
      assert {:ok, _} = SvmmScheduler.submit(:delete_vm, all)
    end

    test "removing a disk with its image is refused, without its image it is not", ctx do
      assert {:error, {:conflict, message}} = remove_disk(ctx.mine, "vda", true)
      assert message =~ "theirs"
      refute_received {:sent, _, _}

      assert {:ok, _} = remove_disk(ctx.mine, "vda", false)
      assert {:ok, _} = remove_disk(ctx.mine, "vdb", true)
    end

    test "deleting a pool with its volumes is refused while another host uses one", ctx do
      params = %{agent_id: ctx.a, name: "nas", op: :delete, delete_volumes: true}
      assert {:error, {:conflict, message}} = SvmmScheduler.submit(:pool_action, params)
      assert message =~ "theirs"
      refute_received {:sent, _, _}

      assert {:ok, _} = SvmmScheduler.submit(:pool_action, %{params | delete_volumes: false})
      assert {:ok, _} = SvmmScheduler.submit(:pool_action, %{params | name: "local"})
    end
  end

  test "a dialog opened before the other VM appeared deletes nothing of it",
       %{conn: conn} = ctx do
    mine = vm(ctx.a, "mine", file("/mnt/nas/shared.qcow2"))
    {:ok, view, _} = live(conn, ~p"/vms/#{mine.agent_id}/#{mine.uuid}")
    view |> element("#vm-action-delete") |> render_click()
    assert has_element?(view, "#delete-disks input[value='/mnt/nas/shared.qcow2'][checked]")

    vm(ctx.b, "theirs", file("/srv/img/shared.qcow2"))
    html = view |> form("#delete-vm-form") |> render_submit()
    assert html =~ "theirs"
    refute_received {:sent, _, %{action: :delete_vm}}
  end

  test "the page of the host says why a pool with its volumes stays", %{conn: conn} = ctx do
    vm(ctx.b, "theirs", file("/srv/img/shared.qcow2"))
    {:ok, view, _} = live(conn, ~p"/hosts/host-#{ctx.a}")
    html = view |> element("#pools-#{ctx.a}-nas-delete-volumes") |> render_click()
    assert html =~ "shared.qcow2 is used by theirs"
    refute html =~ ":conflict"
    refute_received {:sent, _, %{action: :pool_action}}
  end
end
