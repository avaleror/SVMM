defmodule SvmmScheduler.Application do
  @moduledoc """
  Starts the scheduler's one process, `SvmmScheduler.Reservations`, which holds the memory of
  VM creates still in flight. Only on a primary: a replica places nothing and runs as little
  as possible (it only holds a copy of the database).
  """
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(children(Svmm.Config.load()),
      strategy: :one_for_one,
      name: SvmmScheduler.Supervisor
    )
  end

  @doc "The children for this node's role: the reservations on a primary, nothing on a replica."
  @spec children(map()) :: [module()]
  def children(config) do
    if Svmm.Config.node_role(config) == :primary, do: [SvmmScheduler.Reservations], else: []
  end
end
