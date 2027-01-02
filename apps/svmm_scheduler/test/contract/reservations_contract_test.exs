defmodule SvmmScheduler.ReservationsContractTest do
  # Contract for SVMM_ARCHITECTURE.md §23.2/§23.6: memory reservations for in-flight creates.
  use ExUnit.Case, async: false

  alias Svmm.Agents.{Commands, Event, Ingress, VmSpec}
  alias SvmmScheduler.Reservations

  @gib 1_073_741_824

  defmodule StubTransport do
    @moduledoc false
    @behaviour Svmm.Agents.Transport

    @impl true
    def send_command(_agent_id, _command), do: :ok

    @impl true
    def connected?(_agent_id), do: true

    @impl true
    def connected_count, do: 1
  end

  setup do
    previous = Application.fetch_env(:svmm, :agent_transport)
    Application.put_env(:svmm, :agent_transport, StubTransport)

    n = System.unique_integer([:positive])
    agent = "resv-agent-#{n}"
    host = "resv-host-#{n}"

    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{uuid: host, hostname: "kvm", os: %{}, cpu_model: "x", cpu_count: 1}
      }
    })

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:svmm, :agent_transport, value)
        :error -> Application.delete_env(:svmm, :agent_transport)
      end
    end)

    {:ok, agent: agent, host: host, n: n}
  end

  defp spec(name, gib) do
    {:ok, spec} = VmSpec.normalize(%{name: name, memory_bytes: gib * @gib, vcpus: 1})
    spec
  end

  defp held(host), do: Map.get(Reservations.reserved(), host, 0)

  defp vm_appears(agent, uuid) do
    Ingress.handle(%Event{
      kind: :vm,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: uuid,
        name: "vm",
        state: :shutoff,
        vcpus: 1,
        memory_bytes: 3 * @gib,
        xml: "<domain/>"
      }
    })
  end

  test "a create holds its memory until the command fails", ctx do
    assert {:ok, %{id: id, agent_id: agent, host_uuid: host}} =
             SvmmScheduler.create_vm({:spec, spec("r1-#{ctx.n}", 3)}, host_uuid: ctx.host)

    assert held(host) == 3 * @gib

    :ok =
      Commands.complete(id, agent, %{
        status: :error,
        error_code: :failed,
        message: "boom",
        data: %{}
      })

    assert held(host) == 0
  end

  test "a successful create holds its memory until the VM is in the inventory", ctx do
    uuid = "resv-vm-#{ctx.n}"

    assert {:ok, %{id: id, agent_id: agent, host_uuid: host}} =
             SvmmScheduler.create_vm({:spec, spec("r2-#{ctx.n}", 3)}, host_uuid: ctx.host)

    :ok =
      Commands.complete(id, agent, %{
        status: :ok,
        error_code: nil,
        message: "",
        data: %{"vm_uuid" => uuid, "name" => "r2"}
      })

    # Done, but the VM is not reported yet: it must not count twice nor zero times.
    assert held(host) == 3 * @gib

    vm_appears(agent, uuid)
    assert held(host) == 0
    Svmm.Topology.delete_vm(agent, uuid)
  end

  test "two creates in flight add up", ctx do
    assert {:ok, %{host_uuid: host}} =
             SvmmScheduler.create_vm({:spec, spec("r3-#{ctx.n}", 2)}, host_uuid: ctx.host)

    assert {:ok, %{host_uuid: ^host}} =
             SvmmScheduler.create_vm({:spec, spec("r4-#{ctx.n}", 5)}, host_uuid: ctx.host)

    assert held(host) == 7 * @gib
  end

  test "a raw XML create or a refused create holds nothing", ctx do
    assert {:ok, %{host_uuid: host}} =
             SvmmScheduler.create_vm({:xml, "<domain/>"}, host_uuid: ctx.host)

    assert held(host) == 0

    assert {:error, :host_not_found} =
             SvmmScheduler.create_vm({:spec, spec("r5-#{ctx.n}", 2)}, host_uuid: "nope")

    assert held("nope") == 0
  end

  test "a hold expires on its own when nothing ends it" do
    # Pure part: no process, explicit clock. A hold older than the limit is dropped
    # even when its command is still pending (a lost command must not hold memory forever).
    now = ~U[2026-12-17 12:00:00Z]
    holds = [%{host_uuid: "h", bytes: 1, command_id: "c", at: DateTime.add(now, -3600)}]
    assert Reservations.totals(holds, fn _ -> %{status: :pending} end, [], now) == %{}

    fresh = [%{host_uuid: "h", bytes: 1, command_id: "c", at: now}]
    assert Reservations.totals(fresh, fn _ -> %{status: :pending} end, [], now) == %{"h" => 1}
  end
end
