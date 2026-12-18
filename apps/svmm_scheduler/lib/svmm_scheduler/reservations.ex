defmodule SvmmScheduler.Reservations do
  @moduledoc """
  Memory held for VM creates that are in flight (SVMM_ARCHITECTURE.md §23.2).

  A create is placed on the inventory, but the new VM only shows up there once its agent
  reports it. Without a hold, two quick creates read the same stale inventory and can land
  on a host that has room for one of them. `reserve/2` places and records the hold in one
  call, so creates are serialized and each sees the ones before it.

  A hold is dropped when its command is unknown or ended in anything but `:ok`, when its VM
  is in the inventory, when its command ended `:ok` more than 2 minutes ago (the VM report
  got lost), or when the hold is older than 15 minutes, whatever the command says (a lost
  command must not hold memory forever). Holds are pruned when they are read: no timers,
  no subscriptions. A VM is matched by agent and uuid, since uuids are caller supplied.

  If reading the commands or the inventory fails, the holds stay as they were: losing them
  would let the next creates overcommit. A VM reported while its command is still pending
  is counted twice for those seconds; that can only refuse a create, never overcommit.
  """
  use GenServer

  require Logger

  @done_limit_s 2 * 60
  @hold_limit_s 15 * 60

  @type hold :: %{
          required(:host_uuid) => String.t(),
          optional(:agent_id) => String.t(),
          required(:bytes) => pos_integer(),
          required(:command_id) => String.t(),
          required(:at) => DateTime.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc """
  Runs `place` with the live totals (`%{host_uuid => bytes}`) and, when it returns
  `{:ok, %{id: command_id, host_uuid: host}}` (and `agent_id`) and `bytes` is above 0, holds
  `bytes` on that host. Returns what `place` returned. Calls are serialized. A `place` of
  arity 2 also gets the inventory's VMs, the same list the holds were pruned with, so a VM
  that shows up in between is not counted twice. If `place` raises or exits, the caller gets
  `{:error, :placement_failed}` and the holds already recorded stay. If the inventory cannot
  be read, the caller gets `{:error, :inventory_unavailable}`.
  """
  @spec reserve(non_neg_integer(), place) :: result
        when result: {:ok, map()} | {:error, term()},
             place:
               (%{String.t() => non_neg_integer()} -> result)
               | (%{String.t() => non_neg_integer()}, [map()] -> result)
  def reserve(bytes, place)
      when is_integer(bytes) and (is_function(place, 1) or is_function(place, 2)),
      do: GenServer.call(__MODULE__, {:reserve, bytes, place}, 30_000)

  @doc "The memory held per host, `%{host_uuid => bytes}`."
  @spec reserved() :: %{String.t() => non_neg_integer()}
  def reserved, do: GenServer.call(__MODULE__, :reserved)

  @doc """
  Sums the holds that still count, per host. Pure: `command_status` is
  `Svmm.Agents.command_status/1`, `vms` the inventory's VMs (`%{uuid: ...}`) and `now` the clock.
  """
  @spec totals([hold()], (String.t() -> map() | nil), [map()], DateTime.t()) ::
          %{String.t() => non_neg_integer()}
  def totals(holds, command_status, vms, now) do
    holds |> live(command_status, vms, now) |> sum()
  end

  defp live(holds, command_status, vms, now) do
    present = MapSet.new(vms, &{Map.get(&1, :agent_id), &1.uuid})
    uuids = MapSet.new(vms, & &1.uuid)
    Enum.filter(holds, &counts?(&1, command_status.(&1.command_id), {present, uuids}, now))
  end

  defp counts?(hold, command, present, now) do
    DateTime.diff(now, hold.at, :second) <= @hold_limit_s and
      command_counts?(hold, command, present, now)
  end

  defp command_counts?(_hold, %{status: :pending}, _present, _now), do: true

  defp command_counts?(hold, %{status: :ok} = command, present, now) do
    vm_uuid = get_in(command, [:result, :data, "vm_uuid"])

    not reported?(hold, vm_uuid, present) and
      not done_long_ago?(Map.get(command, :completed_at), now)
  end

  defp command_counts?(_hold, _unknown_or_failed, _present, _now), do: false

  # The same uuid on another agent is another VM. A hold without an agent (tests, older
  # callers) falls back to the uuid alone.
  defp reported?(%{agent_id: agent}, uuid, {present, _uuids}) when is_binary(agent),
    do: MapSet.member?(present, {agent, uuid})

  defp reported?(_hold, uuid, {_present, uuids}), do: MapSet.member?(uuids, uuid)

  defp done_long_ago?(%DateTime{} = at, now), do: DateTime.diff(now, at, :second) > @done_limit_s
  defp done_long_ago?(_at, _now), do: false

  # --- Server ---

  @impl true
  def init(_), do: {:ok, []}

  @impl true
  def handle_call(:reserved, _from, holds) do
    holds =
      case inventory() do
        {:ok, vms} -> prune(holds, vms)
        :error -> holds
      end

    {:reply, sum(holds), holds}
  end

  def handle_call({:reserve, bytes, place}, _from, holds) do
    case inventory() do
      {:ok, vms} ->
        holds = prune(holds, vms)
        reply_reserve(run(place, sum(holds), vms), bytes, holds)

      :error ->
        {:reply, {:error, :inventory_unavailable}, holds}
    end
  end

  defp reply_reserve({:ok, %{id: id, host_uuid: host} = placed} = ok, bytes, holds)
       when bytes > 0 do
    hold = %{host_uuid: host, bytes: bytes, command_id: id, at: DateTime.utc_now()}

    hold =
      if is_binary(placed[:agent_id]), do: Map.put(hold, :agent_id, placed.agent_id), else: hold

    {:reply, ok, [hold | holds]}
  end

  defp reply_reserve(other, _bytes, holds), do: {:reply, other, holds}

  # A create that raises (a busy `Svmm.Agents.Commands`, a bug) must not take the holds of the
  # other creates in flight with it.
  defp run(place, totals, vms) do
    if is_function(place, 2), do: place.(totals, vms), else: place.(totals)
  catch
    kind, reason ->
      Logger.error(
        "Placing a VM create failed: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      {:error, :placement_failed}
  end

  defp inventory, do: guarded(fn -> {:ok, Svmm.Inventory.list_vms()} end, :error)

  # Reading a command can time out too; then every hold stays, none is lost.
  defp prune(holds, vms) do
    guarded(fn -> live(holds, &Svmm.Agents.command_status/1, vms, DateTime.utc_now()) end, holds)
  end

  defp guarded(fun, fallback) do
    fun.()
  catch
    kind, reason ->
      Logger.error(
        "Reservations kept their holds: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      fallback
  end

  defp sum(holds),
    do: Enum.reduce(holds, %{}, &Map.update(&2, &1.host_uuid, &1.bytes, fn n -> n + &1.bytes end))
end
