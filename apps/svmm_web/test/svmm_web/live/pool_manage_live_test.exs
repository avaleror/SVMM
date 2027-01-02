defmodule SvmmWeb.PoolManageLiveTest do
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
    {:ok, agent: "pool-agent-#{n}", host: "pool-host-#{n}", uuid: "pool-vm-#{n}"}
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

  defp pool(name, extra \\ %{}) do
    Map.merge(
      %{
        name: name,
        uuid: "u-" <> name,
        active: true,
        persistent: true,
        autostart: false,
        type: "dir",
        path: "/srv/" <> name,
        capacity_bytes: 100,
        allocation_bytes: 40,
        available_bytes: 60,
        volume_count: 1
      },
      extra
    )
  end

  defp report(agent, pools) do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{networks: [], pools: pools}
    })
  end

  defp open(conn, ctx), do: live(conn, ~p"/hosts/#{ctx.host}")

  test "a system connection gets the buttons that fit each pool's state", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host, :system)
    report(ctx.agent, [pool("up", %{autostart: true}), pool("down", %{active: false})])
    {:ok, view, _} = open(conn, ctx)
    id = fn name, action -> "#pools-#{ctx.agent}-#{name}-#{action}" end

    assert has_element?(view, id.("up", "stop"))
    assert has_element?(view, id.("up", "refresh"))
    assert has_element?(view, id.("up", "autostart-off"))
    assert has_element?(view, id.("up", "delete-volumes"))
    refute has_element?(view, id.("up", "start"))

    assert has_element?(view, id.("down", "start"))
    assert has_element?(view, id.("down", "autostart-on"))
    assert has_element?(view, id.("down", "delete"))
    refute has_element?(view, id.("down", "stop"))
    refute has_element?(view, id.("down", "delete-volumes"))
    assert has_element?(view, "#pool-create-#{ctx.agent}-form")
  end

  test "a session connection has none", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host, :session)
    report(ctx.agent, [pool("up")])
    {:ok, view, _} = open(conn, ctx)

    assert has_element?(view, "#pools-#{ctx.agent}-up")
    refute has_element?(view, "#pools-#{ctx.agent}-up-stop")
    refute has_element?(view, "#pool-create-#{ctx.agent}-form")
  end

  test "buttons send the command to the scheduler", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host, :system)
    report(ctx.agent, [pool("up"), pool("down", %{active: false})])
    {:ok, view, _} = open(conn, ctx)
    agent = ctx.agent

    view |> element("#pools-#{agent}-up-refresh") |> render_click()

    assert_receive {:sent, ^agent,
                    %{
                      action: :pool_action,
                      params: %{name: "up", op: :refresh, delete_volumes: false}
                    }}

    view |> element("#pools-#{agent}-up-delete-volumes") |> render_click()

    assert_receive {:sent, ^agent,
                    %{
                      action: :pool_action,
                      params: %{name: "up", op: :delete, delete_volumes: true}
                    }}

    view |> element("#pools-#{agent}-down-delete") |> render_click()

    assert_receive {:sent, ^agent,
                    %{action: :pool_action, params: %{name: "down", delete_volumes: false}}}
  end

  test "the create form sends the pool the operator described", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host, :system)
    report(ctx.agent, [])
    {:ok, view, _} = open(conn, ctx)
    agent = ctx.agent

    view
    |> form("#pool-create-#{agent}-form", %{
      "pool" => %{
        "name" => " share ",
        "type" => "netfs",
        "target_path" => "/mnt/share",
        "source_host" => "nas.lan",
        "source_dir" => "/export",
        "nfs_version" => "3",
        "owner" => " 107 ",
        "group" => "107",
        "mode" => "0770",
        "autostart" => "true",
        "start" => "false"
      }
    })
    |> render_submit()

    assert_receive {:sent, ^agent, %{action: :create_pool, params: params}}

    assert %{
             name: "share",
             type: :netfs,
             target_path: "/mnt/share",
             source_host: "nas.lan",
             source_dir: "/export",
             nfs_version: 3,
             owner: "107",
             group: "107",
             mode: "0770",
             autostart: true,
             start: false
           } = params
  end

  test "a request that does not fit is refused before anything is sent", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host, :system)
    report(ctx.agent, [pool("up")])
    {:ok, view, _} = open(conn, ctx)

    view
    |> form("#pool-create-#{ctx.agent}-form", %{
      "pool" => %{"name" => "p", "target_path" => "relative"}
    })
    |> render_submit()

    assert has_element?(view, "#flash-error", "not valid")

    render_hook(view, "pool", %{"agent" => "someone-else", "name" => "up", "op" => "stop"})
    assert has_element?(view, "#flash-error", "not available")
    render_hook(view, "pool", %{"agent" => ctx.agent, "name" => "unknown", "op" => "stop"})
    render_hook(view, "pool", %{"agent" => ctx.agent, "name" => "up", "op" => "explode"})
    render_hook(view, "create_pool", %{"pool" => %{"agent" => "someone-else"}})
    refute_receive {:sent, _, _}
  end

  test "the answer is reported", %{conn: conn} = ctx do
    register(ctx.agent, ctx.host, :system)
    report(ctx.agent, [pool("up")])
    {:ok, view, _} = open(conn, ctx)
    agent = ctx.agent

    view |> element("#pools-#{agent}-up-refresh") |> render_click()
    assert_receive {:sent, ^agent, %{id: id}}
    :ok = Commands.complete(id, agent, %{status: :ok, data: %{}})
    assert has_element?(view, "#flash-info", "Storage pool updated")

    view |> element("#pools-#{agent}-up-refresh") |> render_click()
    assert_receive {:sent, ^agent, %{id: id2}}

    :ok =
      Commands.complete(id2, agent, %{
        status: :error,
        error_code: :invalid_state,
        message: "a VM has a disk in the pool",
        data: %{}
      })

    assert has_element?(view, "#flash-error", "a VM has a disk in the pool")
  end
end
