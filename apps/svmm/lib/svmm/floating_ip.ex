defmodule Svmm.FloatingIp do
  @moduledoc """
  The guard of a primary that has a floating IP (`FLOATING_IP`).

  The floating IP is the one address agents, browsers and replicas use for the primary. SVMM never
  moves it and never decides who holds it: the operator does, with `svmm-promote`, as part of
  promoting a replica (architecture §10.1). What SVMM does is refuse to start as a primary when
  it would be a second one:

    1. the address must be on one of this machine's interfaces; if it is not, the operator has not
       moved it here yet (or this is the wrong node);
    2. nobody else may answer for it: `arping -D` (duplicate address detection) is sent on that
       interface. A TCP connection cannot tell, because once the address is local it would reach
       this node itself. Without `arping`, or without the right to open a raw socket, the check
       is skipped and a warning says so.

  Without `FLOATING_IP` nothing here runs and the ping of `Svmm.Application.verify_no_existing_primary/1`
  stays the only guard.
  """
  require Logger

  @type opts :: [
          interfaces: [{charlist(), [tuple()]}],
          arping: (String.t(), String.t() -> term())
        ]

  @doc "Checks the floating IP of `config`: `:ok`, `:skipped` (none set) or raises with what to do."
  @spec verify(map(), opts()) :: :ok | :skipped
  def verify(config, opts \\ []) do
    case Svmm.Config.floating_ip(config) do
      nil -> :skipped
      ip -> verify_ip(ip, opts)
    end
  end

  defp verify_ip(ip, opts) do
    case interface_of(ip, opts) do
      nil ->
        raise """
        FLOATING_IP=#{ip} is not on any interface of this machine, so this node cannot be the primary.
        Move the address here as part of the promotion, then start again:

            svmm-promote take

        If this is a replica, start it with NODE_ROLE=replica.
        """

      iface ->
        duplicate_check(ip, iface, opts)
    end
  end

  defp duplicate_check(ip, iface, opts) do
    arping = Keyword.get(opts, :arping, &run_arping/2)

    case arping.(iface, ip) do
      :free ->
        :ok

      :duplicate ->
        raise """
        Another machine answers for the floating IP #{ip} (duplicate address detection on #{iface}).
        The old primary still holds it. Stop it, or take the address away, before this node starts as primary:

            svmm-promote release     (on the old primary)
        """

      {:unavailable, reason} ->
        Logger.warning(
          "FLOATING_IP=#{ip}: the duplicate address check was not done (#{reason}). " <>
            "Install arping and run SVMM with the right to open raw sockets to enable it."
        )

        :ok
    end
  end

  @doc "The name of the interface that holds `ip`, or `nil`."
  @spec interface_of(String.t(), opts()) :: String.t() | nil
  def interface_of(ip, opts \\ []) do
    interfaces =
      Keyword.get_lazy(opts, :interfaces, fn ->
        case :inet.getifaddrs() do
          {:ok, list} -> list
          _ -> []
        end
      end)

    Enum.find_value(interfaces, fn {name, props} ->
      held? =
        props
        |> Keyword.get_values(:addr)
        |> Enum.any?(fn addr -> addr |> :inet.ntoa() |> to_string() == ip end)

      if held?, do: to_string(name)
    end)
  end

  # iputils' `arping -D`: exit 0 when nobody replied, 1 when a duplicate answered.
  defp run_arping(iface, ip) do
    with path when is_binary(path) <- System.find_executable("arping"),
         {_out, code} <-
           System.cmd(path, ["-D", "-q", "-c", "2", "-w", "4", "-I", iface, ip],
             stderr_to_stdout: true
           ) do
      case code do
        0 -> :free
        1 -> :duplicate
        other -> {:unavailable, "arping exited with #{other}: usually a missing permission"}
      end
    else
      nil -> {:unavailable, "arping is not installed"}
    end
  rescue
    e -> {:unavailable, Exception.message(e)}
  end
end
