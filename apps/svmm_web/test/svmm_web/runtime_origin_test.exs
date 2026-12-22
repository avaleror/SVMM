defmodule SvmmWeb.RuntimeOriginTest do
  # runtime.exs reads the OS environment, so these tests set it and cannot run together.
  use ExUnit.Case, async: false

  @runtime Path.expand("../../../../config/runtime.exs", __DIR__)
  @vars ~w(PHX_HOST PHX_HOST_ALIASES SECRET_KEY_BASE WEB_TLS NODE_ROLE DNS_CLUSTER_QUERY SERVER_IP)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    Enum.each(@vars, &System.delete_env/1)
    System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
    System.put_env("WEB_TLS", "proxy")
    System.put_env("PHX_HOST", "lab.internal")

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)
  end

  defp endpoint_config do
    @runtime
    |> Config.Reader.read!(env: :prod, target: :host)
    |> Keyword.fetch!(:svmm_web)
    |> Keyword.fetch!(SvmmWeb.Endpoint)
  end

  test "without aliases Phoenix keeps its own check against PHX_HOST" do
    refute Keyword.has_key?(endpoint_config(), :check_origin)
    assert endpoint_config()[:url][:host] == "lab.internal"
  end

  test "aliases are trusted together with PHX_HOST; spaces, scheme and path are dropped, a port stays" do
    System.put_env(
      "PHX_HOST_ALIASES",
      " lab.local, 172.16.96.102 ,https://svmm.example.com:8443/x,*.corp.test,,lab.internal"
    )

    assert endpoint_config()[:check_origin] ==
             [
               "//lab.internal",
               "//lab.local",
               "//172.16.96.102",
               "//svmm.example.com:8443",
               "//*.corp.test"
             ]
  end

  test "blank aliases mean none" do
    System.put_env("PHX_HOST_ALIASES", " , ")
    refute Keyword.has_key?(endpoint_config(), :check_origin)
  end

  test "Phoenix accepts the origins the setting produces" do
    System.put_env("PHX_HOST_ALIASES", "lab.local,172.16.96.102,*.corp.test")
    origins = endpoint_config()[:check_origin]

    allowed? = fn origin ->
      conn =
        Plug.Test.conn(:get, "https://lab.internal/live/websocket")
        |> Plug.Conn.put_req_header("origin", origin)

      conn =
        Phoenix.Socket.Transport.check_origin(
          conn,
          SvmmWeb.ConsoleSocket,
          SvmmWeb.Endpoint,
          [check_origin: origins],
          & &1
        )

      not conn.halted
    end

    for ok <- [
          "https://lab.internal",
          "https://lab.local",
          "https://172.16.96.102",
          "http://172.16.96.102:4443",
          "https://x.corp.test",
          # Phoenix lets *.corp.test match corp.test itself
          "https://corp.test"
        ],
        do: assert(allowed?.(ok), ok)

    for bad <- ["https://evil.example", "https://lab.local.evil.example", "https://xcorp.test"],
        do: refute(allowed?.(bad), bad)
  end
end
