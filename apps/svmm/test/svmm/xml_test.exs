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

  describe "parse/1" do
    test "reads elements, attributes and text" do
      xml =
        "<domain type='kvm'><name> t </name><devices>" <>
          "<disk device='disk'><target dev='vda'/></disk><disk device='cdrom'/></devices></domain>"

      assert {:ok, doc} = Xml.parse(xml)
      assert doc.name == "domain"
      assert [_, _] = Xml.all(doc, "/domain/devices/disk")

      assert [%{attrs: %{"device" => "cdrom"}}] =
               Xml.all(doc, "/domain/devices/disk[@device='cdrom']")

      assert Xml.text(doc, "/domain/name") == "t"
      assert Xml.text(doc, "/domain/@type") == "kvm"
      assert Xml.text(doc, "/domain/devices/disk/target/@dev") == "vda"
      assert Xml.text(doc, "/domain/nope", "dflt") == "dflt"
      assert Xml.text(doc, "/domain/devices/disk[@device='cdrom']/target/@dev", "none") == "none"
      assert Xml.attr(doc, "type") == "kvm"
    end

    test "predicates and wildcards" do
      {:ok, doc} =
        Xml.parse(
          "<domain><devices><a><boot order='1'/></a><b/><c><boot/></c></devices>" <>
            "<features><acpi/><apic/></features></domain>"
        )

      assert [%{name: "a"}] = Xml.all(doc, "/domain/devices/*[boot/@order]")
      assert [%{name: "b"}] = Xml.all(doc, "/domain/devices/*[not(boot)]")

      assert ["acpi", "apic"] =
               for(el <- Xml.all(doc, "/domain/features/*"), do: Xml.text(el, "name(.)"))

      assert [] = Xml.all(doc, "/other/devices")
      assert_raise ArgumentError, fn -> Xml.all(doc, "//devices") end
    end

    test "entities and character references are decoded, text in pieces is joined" do
      {:ok, doc} = Xml.parse("<domain><name>a &amp; b &#65; <![CDATA[<c>]]></name></domain>")
      assert Xml.text(doc, "/domain/name") == "a & b A <c>"
    end

    test "a name nobody used before makes no atom, however many" do
      before = :erlang.system_info(:atom_count)

      # 5,000 elements and 5,000 attributes with names this node has never seen.
      assert {:ok, doc} = Xml.parse(domain(novel(5_000)))
      assert length(Xml.all(doc, "/domain/devices/*")) == 5_000

      # What the SAX parser creates once (its own modules and options) is small and constant, and
      # a second round of other names makes none at all.
      grown = :erlang.system_info(:atom_count) - before
      assert grown < 500

      mid = :erlang.system_info(:atom_count)
      assert {:ok, _} = Xml.parse(domain(novel(5_000)))
      assert :erlang.system_info(:atom_count) == mid
    end

    test "refuses a DOCTYPE, an entity, a name that is too long and a document that is too big" do
      assert {:error, :dtd} = Xml.parse("<!DOCTYPE d [<!ENTITY a 'b'>]><domain/>")
      assert {:error, :dtd} = Xml.parse("<domain><!ENTITY a 'b'></domain>")

      assert {:error, :name_too_long} =
               Xml.parse("<domain><#{String.duplicate("a", 300)}/></domain>")

      assert {:error, :too_big} = Xml.parse(domain(String.duplicate("<a/>", 400_000)))
      assert {:error, :parse} = Xml.parse("<domain>")
      assert {:error, :parse} = Xml.parse("")
      assert {:error, :parse} = Xml.parse(nil)
    end

    test "deep nesting, many elements, many attributes and many namespaces are refused, quickly" do
      deep = String.duplicate("<a>", 100_000) <> String.duplicate("</a>", 100_000)
      many = "<domain>" <> String.duplicate("<a/>", 50_000) <> "</domain>"
      attrs = "<domain " <> Enum.map_join(1..1_000, " ", &"a#{&1}='1'") <> "/>"

      spaces =
        "<domain " <>
          Enum.map_join(1..2_000, " ", &"xmlns:p#{&1}='urn:n#{&1}'") <>
          ">" <> Enum.map_join(1..2_000, &"<p#{&1}:a/>") <> "</domain>"

      {micros, results} =
        :timer.tc(fn ->
          for xml <- [deep, many, attrs, spaces], do: Xml.parse(xml)
        end)

      assert [
               {:error, :too_deep},
               {:error, :too_many_elements},
               {:error, :too_many_attributes},
               error
             ] =
               results

      assert error == {:error, :too_many_namespaces}
      assert micros < 2_000_000
    end

    test "what is slow only when many tags do it together is refused too" do
      # The parser copies the rest of the document for each of these references.
      refs = String.duplicate("<e a='&lt;'/>", 2_000)
      assert {:error, :too_many_attributes} = Xml.parse(domain(refs))

      long = String.duplicate("p", 180)
      attrs = Enum.map_join(1..250, " ", &"#{long}1:a#{&1}='1'")
      spaces = Enum.map_join(1..60, &" xmlns:#{long}#{&1}='urn:#{&1}'")
      tags = String.duplicate("<e #{attrs}/>", 20)
      assert {:error, :too_many_attributes} = Xml.parse(domain(tags, spaces))

      # Every element inherits this URI, and has its own copy of it.
      uri = " xmlns='#{String.duplicate("u", 500_000)}'"
      assert {:error, :name_too_long} = Xml.parse(domain(String.duplicate("<a/>", 15_000), uri))
    end

    test "a declaration may only say UTF-8, because libvirt would follow another encoding" do
      body = "<domain><name>é</name></domain>"

      for start <- [
            "<?xml version='1.0'?>",
            "<?xml version=\"1.0\" encoding=\"utf-8\" standalone='yes' ?>\n",
            "\uFEFF<?xml version='1.0' encoding='UTF-8'?>",
            "<?xml-stylesheet href='x'?>"
          ] do
        assert {:ok, doc} = Xml.parse(start <> body)
        assert Xml.text(doc, "/domain/name") == "é"
      end

      for start <- [
            "<?xml version='1.0' encoding='iso-8859-1'?>",
            "<?xml\nversion='1.0'\nencoding = \"latin1\"?>",
            "\uFEFF<?xml version='1.0' encoding='utf-16'?>",
            "<?xml version='?>' encoding='iso-8859-1'?>",
            "\n<?xml version='1.0' encoding='iso-8859-1'?>"
          ] do
        assert {:error, :encoding} = Xml.parse(start <> body)
      end

      assert {:error, "The XML must be UTF-8" <> _} =
               Xml.check_raw("<?xml version='1.0' encoding='iso-8859-1'?>" <> body)
    end

    test "an attribute whose name only starts like xmlns is an attribute" do
      many = String.duplicate("<e xmlnsExtra='1'/>", 300)
      assert {:ok, _} = Xml.parse("<d>#{many}</d>")

      attrs = Enum.map_join(1..256, " ", &"a#{&1}='1'")
      assert {:ok, _} = Xml.parse("<d #{attrs}/>")
      assert {:error, :too_many_attributes} = Xml.parse("<d #{attrs} xmlnsExtra='1'/>")

      assert {:error, :too_many_namespaces} =
               Xml.parse("<d>#{String.duplicate("<e xmlns = 'u'/>", 300)}</d>")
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

      assert {:error, "That XML is too complex" <> _} =
               Xml.check_raw(String.duplicate("<a>", 1_000) <> String.duplicate("</a>", 1_000))

      assert {:error, "A DOCTYPE" <> _} = Xml.check_raw("<!DOCTYPE d [<!ENTITY a 'b'>]><domain/>")

      assert {:error, "That XML is too big" <> _} =
               Xml.check_raw(String.duplicate("a", 2_000_000))

      assert {:error, _} = Xml.check_raw(nil)
    end
  end
end
