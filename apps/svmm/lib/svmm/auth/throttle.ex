defmodule Svmm.Auth.Throttle do
  @moduledoc """
  Slows down the guessing of passwords: after some failed logins, each one has to wait longer
  than the one before (1, 2, 4... seconds, 5 minutes at most). In memory only.

  Two things are counted: the failures of one user from one address (5 without a wait), and all
  the failures from that address (20). A user is never counted alone, or anybody could keep the
  administrator out from another machine. (A proxy without `WEB_TLS=proxy` makes everybody the
  same address.)

  An attempt counts as failed from its start, so many at the same time do not get more tries.
  """
  @table __MODULE__
  @user_free 5
  @address_free 20
  @max_wait 300
  # A count that nobody added to for this long after its wait is forgotten.
  @forget_ms 3_600_000

  @doc "Whether this login may be tried now, or in how many seconds."
  @spec attempt(term(), String.t(), integer()) :: :ok | {:wait, pos_integer()}
  def attempt(address, username, now \\ now()) do
    # The address goes first: it limits how many user names can be added to the table.
    with :ok <- count(address, @address_free, now),
         {:wait, _} = wait <- count(user_key(address, username), @user_free, now) do
      give_back(address, now)
      wait
    end
  end

  @doc "The attempt was a good login: it does not count."
  @spec succeeded(term(), String.t(), integer()) :: :ok
  def succeeded(address, username, now \\ now()) do
    give_back(address, now)
    :ets.delete(@table, user_key(address, username))
    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)

  # What the client sends may be long.
  defp user_key(address, username), do: {address, :crypto.hash(:sha256, username)}

  # The wait goes too: the attempt could only start because the one before it was over.
  defp give_back(address, now) do
    with [{_key, failed, _until} = row] <- :ets.lookup(@table, address),
         false <- swap(row, {address, max(failed - 1, 0), now}) do
      give_back(address, now)
    else
      # Done, or forgotten meanwhile.
      _ -> :ok
    end
  end

  # Replaces the row only when it is still the one it read, and tries again when it is not.
  defp count(key, free, now) do
    row = List.first(:ets.lookup(@table, key))

    case row do
      # Under the free ones the time is only when it was counted.
      {_key, failed, until} when failed >= free and until > now ->
        {:wait, div(until - now + 999, 1000)}

      _ ->
        failed = if row && elem(row, 2) + @forget_ms > now, do: elem(row, 1) + 1, else: 1
        new = {key, failed, now + wait_ms(failed - free)}
        if :rand.uniform(100) == 1, do: forget(now)
        if swap(row, new), do: :ok, else: count(key, free, now)
    end
  end

  defp swap(nil, new), do: :ets.insert_new(@table, new)

  defp swap(old, new),
    do: :ets.select_replace(@table, [{old, [], [{:const, new}]}]) == 1

  defp wait_ms(over) when over < 0, do: 0
  defp wait_ms(over), do: 1000 * min(Integer.pow(2, min(over, 10)), @max_wait)

  @doc false
  # It reads the whole table, so not at every attempt.
  def forget(now),
    do: :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now - @forget_ms}], [true]}])
end
