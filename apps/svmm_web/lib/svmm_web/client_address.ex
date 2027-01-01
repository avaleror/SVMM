defmodule SvmmWeb.ClientAddress do
  @moduledoc """
  The address a request comes from. Behind a proxy (`WEB_TLS=proxy`) it is the last one in
  `X-Forwarded-For`, which is the one the proxy itself added; the ones before it can be made up.
  Without a proxy the header is not read. Only the proxy may reach the port of the server then:
  whoever reaches it directly can say any address.
  """

  @doc "The address, as text."
  @spec text(Plug.Conn.t()) :: String.t()
  def text(conn), do: conn |> address() |> :inet.ntoa() |> to_string()

  @doc """
  What to count requests by: the IPv4 address, or the /64 network of an IPv6 address, since one
  machine can use all the addresses of its network.
  """
  @spec network(Plug.Conn.t()) :: :inet.ip_address()
  def network(conn) do
    case address(conn) do
      {a, b, c, d, _, _, _, _} -> {a, b, c, d, 0, 0, 0, 0}
      ipv4 -> ipv4
    end
  end

  defp address(conn), do: conn |> forwarded() |> ipv4_mapped()

  defp forwarded(conn) do
    with :proxy <- Application.get_env(:svmm_web, :web_tls, [])[:mode],
         [_ | _] = values <- Plug.Conn.get_req_header(conn, "x-forwarded-for"),
         last = values |> List.last() |> String.split(",") |> List.last() |> String.trim(),
         # The header may hold any bytes.
         {:ok, address} <- last |> :binary.bin_to_list() |> :inet.parse_strict_address() do
      address
    else
      _ -> conn.remote_ip
    end
  end

  # A server that listens on `::` sees an IPv4 client as ::ffff:a.b.c.d.
  defp ipv4_mapped({0, 0, 0, 0, 0, 0xFFFF, _, _} = ip), do: :inet.ipv4_mapped_ipv6_address(ip)
  defp ipv4_mapped(ip), do: ip
end
