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
  no subscriptions.
  """
  use GenServer

  require Logger

  @done_limit_s 2 * 60
  @hold_limit_s 15 * 60

  @type hold :: %{
          host_uuid: String.t(),
          bytes: pos_integer(),
          command_id: String.t(),
          at: DateTime.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc """
  Runs `place` with the live totals (`%{host_uuid => bytes}`) and, when it returns
  `{:ok, %{id: command_id, host_uuid: host}}` and `bytes` is above 0, holds `bytes` on that
  host. Returns what `place` returned. Calls are serialized. If `place` raises or exits, the
  caller gets `{:error, :placement_failed}` and the holds already recorded stay.
  """
  @spec reserve(non_neg_integer(), (%{String.t() => non_neg_integer()} -> result)) :: result
        when result: {:ok, map()} | {:error, term()}
  def reserve(bytes, place) when is_integer(bytes) and is_function(place, 1),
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
    present = MapSet.new(vms, & &1.uuid)
    Enum.filter(holds, &counts?(&1, command_status.(&1.command_id), present, now))
  end

  defp counts?(hold, command, present, now) do
    DateTime.diff(now, hold.at, :second) <= @hold_limit_s and
      command_counts?(command, present, now)
  end

  defp command_counts?(%{status: :pending}, _present, _now), do: true

  defp command_counts?(%{status: :ok} = command, present, now) do
    vm_uuid = get_in(command, [:result, :data, "vm_uuid"])

    not MapSet.member?(present, vm_uuid) and
      not done_long_ago?(Map.get(command, :completed_at), now)
  end

  defp command_counts?(_unknown_or_failed, _present, _now), do: false

  defp done_long_ago?(%DateTime{} = at, now), do: DateTime.diff(now, at, :second) > @done_limit_s
  defp done_long_ago?(_at, _now), do: false

  # --- Server ---

  @impl true
  def init(_), do: {:ok, []}

  @impl true
  def handle_call(:reserved, _from, holds) do
    holds = prune(holds)
    {:reply, sum(holds), holds}
  end

  def handle_call({:reserve, bytes, place}, _from, holds) do
    holds = prune(holds)

    case run(place, sum(holds)) do
      {:ok, %{id: id, host_uuid: host}} = ok when bytes > 0 ->
        hold = %{host_uuid: host, bytes: bytes, command_id: id, at: DateTime.utc_now()}
        {:reply, ok, [hold | holds]}

      other ->
        {:reply, other, holds}
    end
  end

  # A create that raises (a busy `Svmm.Agents.Commands`, a bug) must not take the holds of the
  # other creates in flight with it.
  defp run(place, totals) do
    place.(totals)
  catch
    kind, reason ->
      Logger.error(
        "Placing a VM create failed: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      {:error, :placement_failed}
  end

  defp prune(holds),
    do: live(holds, &Svmm.Agents.command_status/1, Svmm.Inventory.list_vms(), DateTime.utc_now())

  defp sum(holds),
    do: Enum.reduce(holds, %{}, &Map.update(&2, &1.host_uuid, &1.bytes, fn n -> n + &1.bytes end))
end
