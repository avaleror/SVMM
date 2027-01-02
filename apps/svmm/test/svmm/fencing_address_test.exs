defmodule Svmm.Fencing.AddressTest do
  use ExUnit.Case, async: true

  alias Svmm.Fencing.Address

  test "a name or an IP, with an optional port and scheme" do
    for {text, scheme, host, port, url} <- [
          {"bmc.example", nil, "bmc.example", nil, "https://bmc.example"},
          {"10.0.0.9:623", nil, "10.0.0.9", 623, "https://10.0.0.9:623"},
          {"httpbox", nil, "httpbox", nil, "https://httpbox"},
          {"https-bmc:8443", nil, "https-bmc", 8443, "https://https-bmc:8443"},
          {"http://bmc:8000", "http", "bmc", 8000, "http://bmc:8000"},
          {"https://10.0.0.9", "https", "10.0.0.9", nil, "https://10.0.0.9"},
          {"2001:db8::1", nil, "2001:db8::1", nil, "https://[2001:db8::1]"},
          {"[2001:db8::1]", nil, "2001:db8::1", nil, "https://[2001:db8::1]"},
          {"[::1]:623", nil, "::1", 623, "https://[::1]:623"},
          {"http://[::1]:8000", "http", "::1", 8000, "http://[::1]:8000"}
        ] do
      assert {:ok, %{scheme: ^scheme, host: ^host, port: ^port} = address} = Address.parse(text)
      assert Address.url(address) == url
    end
  end

  test "the audit trail keeps only a valid address" do
    assert Address.for_audit(" https://bmc:8443 ") == "https://bmc:8443"

    for typed <- ["https://root:s3cret@bmc", "root:s3cret@bmc", "root:s3cret", "", nil, %{}] do
      assert Address.for_audit(typed) == "(not valid)"
    end
  end

  test "anything else is refused" do
    for text <- [
          "",
          "-oProxy",
          "a b",
          "bmc:",
          "bmc:0",
          "bmc:65536",
          "bmc:x",
          "bmc:1:2",
          "[bmc]:623",
          "[::1",
          "[::1]x",
          "[-H]",
          "fe80::1%eth0",
          "https://",
          "https://https://bmc",
          "ftp://bmc",
          "https://bmc/redfish",
          "user@bmc",
          "bmc\n"
        ] do
      assert Address.parse(text) == :error, text
    end
  end
end
