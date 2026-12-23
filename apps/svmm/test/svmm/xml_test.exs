defmodule Svmm.XmlTest do
  use ExUnit.Case, async: false

  alias Svmm.Xml

  @qemu "http://libvirt.org/schemas/domain/qemu/1.0"

  defp domain(body, attrs \\ ""),
    do: "<domain type='kvm'#{attrs}><name>t</name><devices>#{body}</devices></domain>"

  defp novel(count) do
    n = System.unique_integer([:positive])
    Enum.map_join(1..count, fn i -> "<x#{n}e#{i} k#{n}a#{i}='1'/>" end)
  end

  describe "scan/1" do
    test "reads a domain like :xmerl_scan does" do
      {doc, _} = Xml.scan(domain("<disk device='disk'/>"))
      assert [_] = :xmerl_xpath.string(~c"/domain/devices/disk", doc)
    end

    test "a document of names nobody used does not fill the atom table" do
      before = :erlang.system_info(:atom_count)

      # 5,000 elements and 5,000 attributes with names this node has never seen.
      assert_raise ArgumentError, fn -> Xml.scan(domain(novel(5_000))) end

      # What the SAX parser creates once (its own modules and options) is small and constant.
      assert :erlang.system_info(:atom_count) - before < 500
    end

    test "new names are paid for from a budget, and the budget is not spent by a refusal" do
      left = Xml.budget_left()
      assert_raise ArgumentError, fn -> Xml.scan(domain(novel(5_000))) end
      assert Xml.budget_left() == left

      Xml.scan(domain(novel(10)))
      assert Xml.budget_left() == left - 20
    end

    test "a name that was seen before is free" do
      xml = domain(novel(3))
      Xml.scan(xml)
      left = Xml.budget_left()
      Xml.scan(xml)
      assert Xml.budget_left() == left
    end

    test "refuses a DOCTYPE, an entity, a name that is too long and a document that is too big" do
      assert_raise ArgumentError, fn -> Xml.scan("<!DOCTYPE d [<!ENTITY a 'b'>]><domain/>") end

      assert_raise ArgumentError, fn ->
        Xml.scan("<domain><#{String.duplicate("a", 300)}/></domain>")
      end

      assert_raise ArgumentError, fn -> Xml.scan(domain(String.duplicate("<a/>", 400_000))) end
      assert_raise ArgumentError, fn -> Xml.scan("<domain>") end
    end
  end

  describe "check_raw/1" do
    test "a plain domain is fine, and so is libosinfo metadata" do
      assert :ok = Xml.check_raw(domain("<disk device='disk'/>"))

      assert :ok =
               Xml.check_raw(
                 "<domain type='kvm' xmlns:libosinfo='http://libosinfo.org/xmlns/libvirt/domain/1.0'>" <>
                   "<metadata><libosinfo:libosinfo><libosinfo:os id='x'/></libosinfo:libosinfo></metadata></domain>"
               )
    end

    test "qemu:commandline is refused, with or without the prefix qemu" do
      for prefix <- ["qemu", "q"] do
        xml =
          "<domain type='kvm' xmlns:#{prefix}='#{@qemu}'><name>t</name>" <>
            "<#{prefix}:commandline><#{prefix}:arg value='-fw_cfg'/></#{prefix}:commandline></domain>"

        assert {:error, message} = Xml.check_raw(xml)
        assert message =~ @qemu
      end
    end

    test "a foreign namespace in the body is refused, in <metadata> it is not" do
      ns = "xmlns:x='urn:other'"

      assert {:error, _} = Xml.check_raw("<domain #{ns}><devices><x:thing/></devices></domain>")
      assert {:error, _} = Xml.check_raw("<domain #{ns}><devices x:flag='1'/></domain>")
      assert :ok = Xml.check_raw("<domain #{ns}><metadata><x:thing/></metadata></domain>")
    end

    test "not valid XML, a DOCTYPE and a document that is too big are refused" do
      assert {:error, "That is not valid XML."} = Xml.check_raw("<domain>")
      assert {:error, "A DOCTYPE" <> _} = Xml.check_raw("<!DOCTYPE d [<!ENTITY a 'b'>]><domain/>")

      assert {:error, "That XML is too big" <> _} =
               Xml.check_raw(String.duplicate("a", 2_000_000))

      assert {:error, _} = Xml.check_raw(nil)
    end
  end
end
