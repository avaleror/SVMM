defmodule SvmmWeb.NetworkManageLiveTest do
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
    {:ok, agent: "net-agent-#{n}", host: "net-host-#{n}", uuid: "net-vm-#{n}"}
  end

  defp register(agent, host, type) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: type,
        user: if(type == :session, do: "alice", else: ""),
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{uuid: host, hostname: "kvm-" <> host, os: %{}, cpu_model: "x", cpu_count: 8}
      }
    })
  end

  defp net(name, extra \\ %{}) do
    Map.merge(
      %{
        name: name,
        uuid: "u-" <> name,
        active: true,
        persistent: true,
        autostart: false,
        bridge: "virbr-" <> name,
        forward_mode: "nat",
        address: "192.168.122.1/24",
        dhcp: true
      },
      extra
    )
  end

  defp report(agent, networks) do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{networks: networks, pools: []}
    })
  end

  defp add_vm(ctx, state, xml) do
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
        xml: xml
      }
    })
  end

  defp open(conn, ctx), do: live(conn, ~p"/hosts/#{ctx.host}")

  describe "controls" do
    test "a system connection gets the buttons that fit each network's state",
         %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :system)
      report(ctx.agent, [net("up", %{autostart: true}), net("down", %{active: false})])
      {:ok, view, _} = open(conn, ctx)

      row = fn name, action -> "#networks-#{ctx.agent}-#{name}-#{action}" end

      assert has_element?(view, row.("up", "stop"))
      refute has_element?(view, row.("up", "start"))
      refute has_element?(view, row.("up", "delete"))
      assert has_element?(view, row.("up", "autostart"), "Disable autostart")
      assert has_element?(view, row.("up", "autostart-state"), "On")

      assert has_element?(view, row.("down", "start"))
      refute has_element?(view, row.("down", "stop"))
      assert has_element?(view, row.("down", "delete"))
      assert has_element?(view, row.("down", "autostart"), "Enable autostart")
      assert has_element?(view, row.("down", "autostart-state"), "Off")

      assert has_element?(view, "#network-create-#{ctx.agent}-form")
    end

    test "a session connection has none", %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :session)
      report(ctx.agent, [net("up")])
      {:ok, view, _} = open(conn, ctx)

      assert has_element?(view, "#networks-#{ctx.agent}-up")
      refute has_element?(view, "#networks-#{ctx.agent}-up-stop")
      refute has_element?(view, "#network-create-#{ctx.agent}-form")
    end
  end

  describe "actions" do
    test "a button sends the command to the scheduler", %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :system)
      report(ctx.agent, [net("up"), net("down", %{active: false})])
      {:ok, view, _} = open(conn, ctx)
      agent = ctx.agent

      view |> element("#networks-#{agent}-up-stop") |> render_click()
      assert_receive {:sent, ^agent, %{action: :network_action, params: %{name: "up", op: :stop}}}

      view |> element("#networks-#{agent}-down-delete") |> render_click()

      assert_receive {:sent, ^agent,
                      %{action: :network_action, params: %{name: "down", op: :delete}}}

      view |> element("#networks-#{agent}-down-autostart") |> render_click()

      assert_receive {:sent, ^agent,
                      %{action: :network_action, params: %{name: "down", op: :autostart_on}}}
    end

    test "the create form sends the network the operator described", %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :system)
      report(ctx.agent, [])
      {:ok, view, _} = open(conn, ctx)
      agent = ctx.agent

      view
      |> form("#network-create-#{agent}-form", %{
        "network" => %{
          "name" => " lab ",
          "mode" => "isolated",
          "address" => "10.9.0.1/24",
          "dhcp" => "true",
          "autostart" => "false",
          "start" => "true"
        }
      })
      |> render_submit()

      assert_receive {:sent, ^agent, %{action: :create_network, params: params}}

      assert %{
               name: "lab",
               mode: :isolated,
               address: "10.9.0.1/24",
               bridge: "",
               dhcp: true,
               autostart: false,
               start: true
             } = params
    end

    test "a bad name is refused before anything is sent", %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :system)
      report(ctx.agent, [])
      {:ok, view, _} = open(conn, ctx)

      view
      |> form("#network-create-#{ctx.agent}-form", %{"network" => %{"name" => "a b"}})
      |> render_submit()

      assert has_element?(view, "#flash-error", "not valid")
      refute_receive {:sent, _, _}
    end

    test "an agent that is not this host's cannot be driven from the page", %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :system)
      report(ctx.agent, [net("up")])
      {:ok, view, _} = open(conn, ctx)

      render_hook(view, "network", %{"agent" => "someone-else", "name" => "up", "op" => "stop"})
      assert has_element?(view, "#flash-error", "not available")

      render_hook(view, "network", %{"agent" => ctx.agent, "name" => "up", "op" => "explode"})
      assert has_element?(view, "#flash-error", "not available")

      render_hook(view, "create_network", %{"network" => %{"agent" => "someone-else"}})
      refute_receive {:sent, _, _}
    end

    test "it is refused for a session connection even if the event is forged",
         %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :session)
      report(ctx.agent, [net("up")])
      {:ok, view, _} = open(conn, ctx)

      render_hook(view, "network", %{"agent" => ctx.agent, "name" => "up", "op" => "stop"})
      assert has_element?(view, "#flash-error", "not available")
      refute_receive {:sent, _, _}
    end
  end

  describe "the answer" do
    test "success and failure are reported", %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :system)
      report(ctx.agent, [net("up", %{active: false})])
      {:ok, view, _} = open(conn, ctx)
      agent = ctx.agent

      view |> element("#networks-#{agent}-up-start") |> render_click()
      assert_receive {:sent, ^agent, %{id: id}}
      :ok = Commands.complete(id, agent, %{status: :ok, data: %{}})
      assert has_element?(view, "#flash-info", "Network updated")

      view |> element("#networks-#{agent}-up-start") |> render_click()
      assert_receive {:sent, ^agent, %{id: id2}}

      :ok =
        Commands.complete(id2, agent, %{
          status: :error,
          error_code: :hypervisor_error,
          message: "address in use",
          data: %{}
        })

      assert has_element?(view, "#flash-error", "address in use")
    end
  end

  describe "VMs on the network" do
    @xml """
    <domain><devices>
      <interface type='network'><mac address='52:54:00:aa:bb:cc'/><source network='up'/></interface>
    </devices></domain>
    """

    test "the page counts them and warns before stopping or deleting", %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :system)
      report(ctx.agent, [net("up"), net("down", %{active: false})])
      add_vm(ctx, :running, @xml)
      {:ok, view, _} = open(conn, ctx)

      assert has_element?(view, "#networks-#{ctx.agent}-up td.text-right", "1")

      html = view |> element("#networks-#{ctx.agent}-up-stop") |> render()
      assert html =~ "data-confirm"
      assert html =~ "running VM"

      # A network nobody uses is stopped without a question.
      refute view |> element("#networks-#{ctx.agent}-down-delete") |> render() =~ "will not start"
    end

    test "a bridge interface counts for the network that has that bridge", %{conn: conn} = ctx do
      register(ctx.agent, ctx.host, :system)
      report(ctx.agent, [net("lan", %{active: false, bridge: "br9", forward_mode: "bridge"})])

      add_vm(ctx, :shutoff, """
      <domain><devices><interface type='bridge'><source bridge='br9'/></interface></devices></domain>
      """)

      {:ok, view, _} = open(conn, ctx)

      assert view |> element("#networks-#{ctx.agent}-lan-delete") |> render() =~ "will not start"
    end
  end
end
