defmodule SvmmWeb.OriginLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()

    on_exit(fn ->
      for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "workloads/")),
          do: EKV.delete(:svmm_cluster, key)
    end)

    n = System.unique_integer([:positive])
    {:ok, cluster} = Inventory.create_cluster("Origin #{n}")
    agent = "or-agent-#{n}"
    host = "or-host-#{n}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: host, hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    :ok = Inventory.assign_host(host, cluster.id)

    for {uuid, name, xml} <- [
          {"or-ext-#{n}", "outsider", "<domain/>"},
          {"or-own-#{n}", "ours",
           "<domain><metadata><svmm:vm xmlns:svmm=\"https://svmm.io/xmlns/vm/1\"><svmm:origin>created</svmm:origin></svmm:vm></metadata></domain>"}
        ] do
      send_event(agent, :vm, %{
        change: :added,
        uuid: uuid,
        name: name,
        state: :running,
        vcpus: 1,
        memory_bytes: 1024,
        xml: xml
      })
    end

    {:ok, agent: agent, ext: "or-ext-#{n}", own: "or-own-#{n}", cluster: cluster}
  end

  defp send_event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  test "the list marks the VMs made outside SVMM and filters on them", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms")
    assert has_element?(view, "#origin-#{ctx.ext}")
    refute has_element?(view, "#origin-#{ctx.own}")

    view |> form("#vm-filters", %{"filters" => %{"origin" => "managed"}}) |> render_change()
    assert has_element?(view, "main a", "ours")
    refute has_element?(view, "main a", "outsider")

    view |> form("#vm-filters", %{"filters" => %{"origin" => "external"}}) |> render_change()
    assert has_element?(view, "main a", "outsider")
    refute has_element?(view, "main a", "ours")
  end

  test "the VM page says where the VM came from and adopts it", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.own}")
    assert has_element?(view, "#vm-origin", "made by SVMM")
    refute has_element?(view, "#adopt-vm")

    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.ext}")
    assert has_element?(view, "#vm-origin", "external")
    view |> element("#adopt-vm") |> render_click()

    assert has_element?(view, "#vm-origin", "adopted")
    refute has_element?(view, "#adopt-vm")
    assert %{origin: :managed} = Inventory.get_vm(ctx.agent, ctx.ext)
  end

  test "the cluster page offers to adopt every external VM", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/clusters/#{ctx.cluster.id}")
    assert has_element?(view, "#externals", "1 VM")

    view |> element("#adopt-all") |> render_click()
    refute has_element?(view, "#externals")
    assert %{origin: :managed} = Inventory.get_vm(ctx.agent, ctx.ext)
  end

  test "a viewer cannot adopt", %{conn: conn} = ctx do
    %{conn: conn} = log_in_as(conn, ["viewer"], [ctx.cluster.id])
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.ext}")
    refute has_element?(view, "#adopt-vm")
  end
end
