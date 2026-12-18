defmodule SvmmScheduler.ApplicationTest do
  use ExUnit.Case, async: true

  test "only a primary runs the reservations; a replica runs nothing of the scheduler" do
    assert SvmmScheduler.Application.children(%{}) == [SvmmScheduler.Reservations]

    assert SvmmScheduler.Application.children(%{"NODE_ROLE" => "primary"}) == [
             SvmmScheduler.Reservations
           ]

    assert SvmmScheduler.Application.children(%{"NODE_ROLE" => "replica"}) == []
  end
end
