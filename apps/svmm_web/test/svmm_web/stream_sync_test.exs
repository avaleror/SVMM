defmodule SvmmWeb.StreamSyncTest do
  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Socket
  alias SvmmWeb.StreamSync

  defp socket do
    %Socket{
      assigns: %{__changed__: %{}},
      private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
    }
    |> Phoenix.LiveView.stream_configure(:rows, dom_id: &"row-#{&1.id}")
    |> Phoenix.LiveView.stream(:rows, [])
    |> clear_pending()
  end

  # What the next render would send: the stream keeps its pending operations in the assigns.
  defp clear_pending(socket) do
    update_in(socket.assigns.streams.rows, &Phoenix.LiveView.LiveStream.prune/1)
  end

  defp sync(socket, rows), do: StreamSync.sync(socket, :rows, rows, &"row-#{&1.id}")

  defp pending(socket) do
    stream = socket.assigns.streams.rows

    {stream.reset?,
     Enum.map(Enum.reverse(stream.inserts), fn {id, _at, _item, _limit, _update} -> id end)}
  end

  test "the first rows, and a different list, are sent whole" do
    s = sync(socket(), [%{id: 1, n: 1}, %{id: 2, n: 1}])
    assert pending(s) == {true, ["row-1", "row-2"]}

    s = s |> clear_pending() |> sync([%{id: 2, n: 1}])
    assert pending(s) == {true, ["row-2"]}
  end

  test "the same list sends nothing" do
    s = sync(socket(), [%{id: 1, n: 1}, %{id: 2, n: 1}]) |> clear_pending()
    s = sync(s, [%{id: 1, n: 1}, %{id: 2, n: 1}])
    assert pending(s) == {false, []}
  end

  test "only the row that changed is sent, in place" do
    s = sync(socket(), [%{id: 1, n: 1}, %{id: 2, n: 1}, %{id: 3, n: 1}]) |> clear_pending()
    s = sync(s, [%{id: 1, n: 1}, %{id: 2, n: 2}, %{id: 3, n: 1}])
    assert pending(s) == {false, ["row-2"]}
  end

  test "a new order is sent whole" do
    s = sync(socket(), [%{id: 1, n: 1}, %{id: 2, n: 1}]) |> clear_pending()
    s = sync(s, [%{id: 2, n: 1}, %{id: 1, n: 1}])
    assert {true, ["row-2", "row-1"]} = pending(s)
  end
end
