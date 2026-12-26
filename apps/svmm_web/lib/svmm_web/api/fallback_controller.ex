defmodule SvmmWeb.API.FallbackController do
  @moduledoc "Turns the `{:error, reason}` an API action returns into a JSON error."
  use Phoenix.Controller, formats: [:json]

  import SvmmWeb.API, only: [error: 4, error: 5]

  def call(conn, {:error, :forbidden}),
    do: error(conn, 403, "forbidden", "Your role does not allow this.")

  def call(conn, {:error, :not_found}), do: error(conn, 404, "not_found", "Not found.")

  def call(conn, {:error, {:invalid, fields}}) when is_map(fields),
    do: error(conn, 422, "invalid", "The request is not valid.", %{fields: fields})

  def call(conn, {:error, {:invalid, message}}) when is_binary(message),
    do: error(conn, 422, "invalid", message)

  def call(conn, {:error, :invalid_params}),
    do: error(conn, 422, "invalid", "The parameters are not valid.")

  def call(conn, {:error, :conflict}), do: error(conn, 409, "conflict", "Already exists.")

  def call(conn, {:error, {:incompatible, findings}}) do
    error(
      conn,
      409,
      "incompatible_host",
      "The host differs from the hosts of the cluster, so a VM could not run on all of them.",
      %{differences: Enum.map(findings, &Map.take(&1, [:subject, :message, :hosts]))}
    )
  end

  def call(conn, {:error, {:requirement, findings}}) do
    error(
      conn,
      409,
      "requirement_not_met",
      "Some hosts of the cluster do not have what the requirement needs, so the cluster cannot require it yet.",
      %{differences: Enum.map(findings, &Map.take(&1, [:subject, :message, :hosts]))}
    )
  end

  def call(conn, {:error, {:conflict, message}}) when is_binary(message),
    do: error(conn, 409, "invalid_state", message)

  def call(conn, {:error, :not_empty}),
    do: error(conn, 409, "not_empty", "Still has hosts: move them first.")

  def call(conn, {:error, :invalid_state}),
    do: error(conn, 409, "invalid_state", "Not possible in the VM's current state.")

  def call(conn, {:error, {:fencing, :not_configured = reason}}),
    do: error(conn, 409, "not_configured", Svmm.Fencing.describe(reason))

  # The controller (BMC) did not do it: not our error, not the caller's.
  def call(conn, {:error, {:fencing, reason}}),
    do: error(conn, 502, "fencing_failed", Svmm.Fencing.describe(reason))

  def call(conn, {:error, {:vhostmd_unavailable, text}}),
    do:
      error(
        conn,
        409,
        "invalid_state",
        "This VM needs the vhostmd channel (host metrics for SAP). #{text}"
      )

  def call(conn, {:error, {:hugepages_unavailable, text}}),
    do:
      error(
        conn,
        409,
        "invalid_state",
        "This VM is backed by huge pages, and the host does not have them reserved. #{text}"
      )

  def call(conn, {:error, {:devices_unavailable, text}}),
    do:
      error(
        conn,
        409,
        "invalid_state",
        "The PCI devices this VM asks for are not free on the host. #{text}"
      )

  def call(conn, {:error, {:resources_taken, text}}),
    do:
      error(
        conn,
        409,
        "invalid_state",
        "Another VM of the host holds what this VM needs exclusively. #{text}"
      )

  def call(conn, {:error, :system_connection_required}),
    do:
      error(
        conn,
        409,
        "invalid_state",
        "This VM pins CPUs, reserves memory or uses host PCI devices, which needs a system libvirt connection; the host has only a session one."
      )

  def call(conn, {:error, reason})
      when reason in [:host_offline, :not_connected, :no_transport, :no_host_available],
      do: error(conn, 503, "unavailable", "The host or its agent is not available (#{reason}).")

  def call(conn, {:error, reason}),
    do: error(conn, 422, "rejected", "The request could not be carried out (#{inspect(reason)}).")
end
