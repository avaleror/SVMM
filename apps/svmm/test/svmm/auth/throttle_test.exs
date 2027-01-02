defmodule Svmm.Auth.ThrottleTest do
  use ExUnit.Case, async: false

  alias Svmm.Auth.Throttle

  setup do
    :ets.delete_all_objects(Throttle)
    on_exit(fn -> :ets.delete_all_objects(Throttle) end)
  end

  @a {10, 0, 0, 1}
  @b {10, 0, 0, 2}

  test "the wait starts at the fifth failure and doubles up to five minutes" do
    waits =
      Enum.map_reduce(1..16, 0, fn _n, now ->
        assert Throttle.attempt(@a, "admin", now) == :ok

        case Throttle.attempt(@a, "admin", now) do
          :ok ->
            {0, now}

          {:wait, s} ->
            assert {:wait, ^s} = Throttle.attempt(@a, "admin", now + 1)
            {s, now + s * 1000}
        end
      end)
      |> elem(0)

    # While there is no wait, each round makes two attempts.
    assert waits |> Enum.drop_while(&(&1 == 0)) |> Enum.take(10) ==
             [1, 2, 4, 8, 16, 32, 64, 128, 256, 300]
  end

  test "another address is not kept out, and a good login starts again" do
    for _ <- 1..5, do: assert(Throttle.attempt(@a, "admin", 0) == :ok)
    assert {:wait, 1} = Throttle.attempt(@a, "admin", 0)
    assert Throttle.attempt(@b, "admin", 0) == :ok
    assert Throttle.attempt(@a, "other", 0) == :ok

    assert Throttle.attempt(@a, "admin", 1000) == :ok
    Throttle.succeeded(@a, "admin")
    for _ <- 1..5, do: assert(Throttle.attempt(@a, "admin", 1000) == :ok)
  end

  test "many users from one address have to wait too, good logins do not count" do
    for n <- 1..100 do
      assert Throttle.attempt(@a, "good#{n}", 0) == :ok
      Throttle.succeeded(@a, "good#{n}")
    end

    for n <- 1..20, do: assert(Throttle.attempt(@a, "user#{n}", 0) == :ok)
    assert {:wait, 1} = Throttle.attempt(@a, "user21", 0)
  end

  test "a good login takes back the wait of the address too" do
    for n <- 1..19, do: assert(Throttle.attempt(@a, "user#{n}", 0) == :ok)
    assert Throttle.attempt(@a, "good", 0) == :ok
    assert {:wait, 1} = Throttle.attempt(@a, "other", 0)
    Throttle.succeeded(@a, "good", 0)
    assert Throttle.attempt(@a, "other", 0) == :ok
    assert {:wait, 1} = Throttle.attempt(@a, "another", 0)
  end

  test "an attempt that started a moment before another does not wait" do
    assert Throttle.attempt(@a, "admin", 10) == :ok
    assert Throttle.attempt(@a, "admin", 0) == :ok
  end

  test "attempts at the same time do not get more tries" do
    for round <- 1..200 do
      # They all wait for the same message, to start together.
      tasks =
        for _ <- 1..30 do
          Task.async(fn ->
            receive do: (:go -> Throttle.attempt({:round, round}, "admin", 0))
          end)
        end

      Enum.each(tasks, &send(&1.pid, :go))
      assert tasks |> Task.await_many() |> Enum.count(&(&1 == :ok)) == 5
    end
  end

  test "a good login whose count is gone leaves no wait behind" do
    Throttle.succeeded(@a, "admin")
    assert Throttle.attempt(@a, "admin") == :ok
  end

  test "an old count is forgotten, and leaves the table" do
    for _ <- 1..5, do: Throttle.attempt(@a, "admin", 0)
    Throttle.forget(3_500_000)
    assert [_] = :ets.lookup(Throttle, @a)
    Throttle.forget(3_700_000)
    assert :ets.tab2list(Throttle) == []
    for _ <- 1..5, do: assert(Throttle.attempt(@a, "admin", 3_700_000) == :ok)
  end
end
