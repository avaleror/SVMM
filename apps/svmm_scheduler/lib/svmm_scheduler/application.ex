defmodule SvmmScheduler.Application do
  @moduledoc """
  Starts the scheduler's one process, `SvmmScheduler.Reservations`, which holds the memory of
  VM creates still in flight.
  """
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([SvmmScheduler.Reservations],
      strategy: :one_for_one,
      name: SvmmScheduler.Supervisor
    )
  end
end
