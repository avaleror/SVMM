defmodule SvmmWeb.API.FencingController do
  @moduledoc """
  Fencing of a host through its management controller (`Svmm.Fencing`). Admin only: whoever
  can power a host off can stop every VM on it, and the settings hold a BMC credential (which
  is never returned).
  """
  use SvmmWeb.API.Controller

  alias Svmm.Fencing

  @doc "The settings of a host (`fencing` is null when there are none), without the password."
  def show(conn, %{"uuid" => uuid}) do
    with :ok <- authorize(conn, :admin),
         {:ok, _host} <- fetch_host(conn, uuid) do
      json(conn, %{fencing: Fencing.get(uuid)})
    end
  end

  @doc """
  Saves the settings: `{"kind": "redfish"|"ipmi", "address", "system", "username", "password",
  "verify_tls"}`. An empty `password` keeps the stored one, as long as the kind and
  the address are the same and the certificate check is not turned off. `system` is the Redfish id of the
  host's computer system, needed only when the controller has several;
  without the field the stored one stays, as long as the address is the same.
  """
  def update(conn, %{"uuid" => uuid} = params) do
    detail =
      params
      |> Map.take(~w(kind address system username))
      |> Map.replace_lazy("address", &Fencing.Address.for_audit/1)

    conn = audit(conn, "fencing.configure", uuid, detail)

    with :ok <- authorize(conn, :admin),
         {:ok, _host} <- fetch_host(conn, uuid),
         {:ok, settings} <- Fencing.put(uuid, params) |> invalid() do
      json(conn, %{fencing: settings})
    end
  end

  def delete(conn, %{"uuid" => uuid}) do
    conn = audit(conn, "fencing.remove", uuid)

    with :ok <- authorize(conn, :admin),
         {:ok, _host} <- fetch_host(conn, uuid),
         :ok <- Fencing.delete(uuid) do
      send_resp(conn, 204, "")
    end
  end

  @doc "Asks the controller for the power state of the host."
  def power_status(conn, %{"uuid" => uuid}) do
    with :ok <- authorize(conn, :admin),
         {:ok, _host} <- fetch_host(conn, uuid),
         {:ok, state} <- Fencing.status(uuid) |> failed() do
      json(conn, %{power: to_string(state)})
    end
  end

  @doc """
  Powers the host: `{"action": "on" | "off" | "reset" | "cycle"}`. `off` and `reset` are hard
  (the host is not shut down first). Answers 200 when the controller accepted it.

  `off` then waits up to 30 seconds more for the host to be off and adds `confirmed`. When it is `false` the
  host may still run (`message` says what was seen): its VMs must not be started elsewhere.
  """
  def power(conn, %{"uuid" => uuid, "action" => action}) do
    conn = audit(conn, "fencing.#{action}", uuid)

    with :ok <- authorize(conn, :admin),
         {:ok, _host} <- fetch_host(conn, uuid),
         {:ok, action} <- action_atom(action),
         {:ok, seen} <- Fencing.power(uuid, action) |> accepted() |> failed() do
      conn
      |> audit("fencing.#{action}", uuid, Map.take(seen, [:confirmed]))
      |> json(%{power: Map.merge(%{action: to_string(action), accepted: true}, seen)})
    end
  end

  def power(_conn, _params),
    do: {:error, {:invalid, %{action: "one of " <> Enum.join(Fencing.actions(), ", ")}}}

  defp accepted(:ok), do: {:ok, %{}}
  defp accepted({:ok, :confirmed}), do: {:ok, %{confirmed: true}}

  defp accepted({:ok, {:unconfirmed, _} = result}),
    do: {:ok, %{confirmed: false, message: Fencing.describe(result)}}

  defp accepted({:error, _} = error), do: error

  defp action_atom(name) do
    case Enum.find(Fencing.actions(), &(Atom.to_string(&1) == name)) do
      nil -> {:error, {:invalid, %{action: "one of " <> Enum.join(Fencing.actions(), ", ")}}}
      action -> {:ok, action}
    end
  end

  defp invalid({:ok, _} = ok), do: ok
  defp invalid({:error, fields}), do: {:error, {:invalid, fields}}

  defp failed({:error, reason}), do: {:error, {:fencing, reason}}
  defp failed(other), do: other
end
