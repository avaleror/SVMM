defmodule SvmmWeb.ClientAddressTest do
  use ExUnit.Case, async: false

  alias SvmmWeb.ClientAddress

  defp conn(ip, forwarded \\ []) do
    Enum.reduce(forwarded, %{Plug.Test.conn(:get, "/") | remote_ip: ip}, fn value, conn ->
      %{conn | req_headers: conn.req_headers ++ [{"x-forwarded-for", value}]}
    end)
  end

  test "an IPv6 client counts as its /64 network, an IPv4 one as itself" do
    v6 = conn({0x2001, 0xDB8, 1, 2, 3, 4, 5, 6})
    assert ClientAddress.text(v6) == "2001:db8:1:2:3:4:5:6"
    assert ClientAddress.network(v6) == {0x2001, 0xDB8, 1, 2, 0, 0, 0, 0}

    # As a server that listens on :: sees it: two of them are not the same network.
    mapped = conn({0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001})
    assert ClientAddress.text(mapped) == "10.0.0.1"
    assert ClientAddress.network(mapped) == {10, 0, 0, 1}
  end

  test "the forwarded address is used only behind a proxy, and only the last one" do
    conn = conn({127, 0, 0, 1}, ["1.1.1.1", "6.6.6.6, 10.0.0.7"])
    assert ClientAddress.text(conn) == "127.0.0.1"

    previous = Application.get_env(:svmm_web, :web_tls)
    Application.put_env(:svmm_web, :web_tls, mode: :proxy)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:svmm_web, :web_tls, previous),
        else: Application.delete_env(:svmm_web, :web_tls)
    end)

    assert ClientAddress.text(conn) == "10.0.0.7"

    for odd <- ["nonsense", "", ",", <<0xFF>>, "10.0.0.1:80"] do
      assert ClientAddress.text(conn({127, 0, 0, 1}, [odd])) == "127.0.0.1"
    end

    assert ClientAddress.text(conn({127, 0, 0, 1})) == "127.0.0.1"
  end
end
