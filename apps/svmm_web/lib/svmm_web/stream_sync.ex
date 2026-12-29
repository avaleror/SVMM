defmodule SvmmWeb.StreamSync do
  @moduledoc """
  Keeps a LiveView stream equal to a list that is read again and again (the inventory) while
  sending the browser as little as possible.

  `stream(socket, name, rows, reset: true)` re-sends every row each time. `sync/4` remembers
  what the browser has and sends

    * nothing when the rows are the same,
    * only the rows that changed (`stream_insert/3` of an id the stream already has updates it
      in place) when the same rows come in the same order,
    * the whole list (`reset: true`) when a row appeared, went or moved: a filter or sort change,
      a new VM, a removed host.

  The stream needs `stream_configure/3` with a `:dom_id` that matches `id_fun`, and a first
  `stream(socket, name, [])` in `mount/3`.
  """
  import Phoenix.LiveView, only: [stream: 4, stream_insert: 3, put_private: 3]

  @key :stream_sync

  @spec sync(Phoenix.LiveView.Socket.t(), atom(), [term()], (term() -> String.t())) ::
          Phoenix.LiveView.Socket.t()
  def sync(socket, name, rows, id_fun) do
    ids = Enum.map(rows, id_fun)
    old = socket.private |> Map.get(@key, %{}) |> Map.get(name, %{ids: [], rows: %{}})
    by_id = Map.new(Enum.zip(ids, rows))

    socket =
      if ids == old.ids do
        for {id, row} <- by_id, Map.get(old.rows, id) != row, reduce: socket do
          acc -> stream_insert(acc, name, row)
        end
      else
        stream(socket, name, rows, reset: true)
      end

    put_private(
      socket,
      @key,
      socket.private |> Map.get(@key, %{}) |> Map.put(name, %{ids: ids, rows: by_id})
    )
  end
end
