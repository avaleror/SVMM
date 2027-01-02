defmodule Svmm.XmlLimitsContractTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Svmm.Xml

  @size 1_000_000
  # The best of three tries: the machine may be busy.
  @limit_ms 1_000

  defp fill(unit), do: String.duplicate(unit, div(@size, byte_size(unit)))
  defp attrs(n), do: Enum.map_join(1..n, " ", &"a#{&1}='1'")

  defp best_ms(xml) do
    Enum.reduce_while(1..3, nil, fn _, _ ->
      {ms, _} = timed = timed(xml)
      {if(ms < @limit_ms, do: :halt, else: :cont), timed}
    end)
  end

  defp timed(xml) do
    task = Task.async(fn -> :timer.tc(fn -> Xml.parse(xml) end) end)

    case Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, {us, result}} -> {div(us, 1000), result}
      _ -> {5_000, :timeout}
    end
  end

  slow = [
    {"one tag with very many attributes", quote(do: "<d " <> attrs(80_000) <> "/>")},
    {"many tags with two thousand attributes",
     quote(do: "<d>" <> fill("<e " <> attrs(2_000) <> "/>") <> "</d>")},
    {"many tags with three hundred attributes",
     quote(do: "<d>" <> fill("<e " <> attrs(300) <> "/>") <> "</d>")},
    {"namespaces declared one inside the other",
     quote(do: Enum.map_join(1..36_000, &"<e xmlns:p#{&1}='u#{&1}'>"))},
    {"a value with very many references", quote(do: "<d a='" <> fill("&amp;") <> "'/>")},
    {"many values with many references",
     quote(do: "<d>" <> fill("<e a='" <> String.duplicate("&#65;", 20_000) <> "'/>") <> "</d>")},
    {"references in the XML declaration",
     quote(do: "<?xml version='" <> fill("&amp;") <> "'?><d/>")},
    {"references in the encoding of the XML declaration",
     quote(do: "\uFEFF<?xml version='1.0' encoding='" <> fill("&lt;") <> "'?><d/>")},
    {"nothing but spaces", quote(do: fill(" "))},
    {"very many spaces in the XML declaration",
     quote(do: "<?xml version='1.0'" <> fill(" ") <> "encoding='latin1'?><d/>")},
    {"many namespaces and many elements",
     quote do
       "<d " <>
         Enum.map_join(1..250, " ", &"xmlns:p#{&1}='u#{&1}'") <>
         ">" <> String.duplicate("<p1:a p2:b='1'/>", 19_000) <> "</d>"
     end},
    {"one attribute again and again", quote(do: "<d " <> fill("a='1' ") <> "/>")},
    {"a very long name", quote(do: "<" <> fill("a") <> "/>")},
    {"a tag that does not end", quote(do: "<d " <> fill("a='>' "))},
    {"a quote that does not end", quote(do: "<d a='" <> fill("<e b=\"1\">"))},
    {"very deep", quote(do: fill("<a>"))}
  ]

  for {name, xml} <- slow do
    test "refused quickly: #{name}" do
      {ms, result} = best_ms(unquote(xml))
      assert {:error, _} = result
      assert ms < @limit_ms
    end
  end

  test "the reason is still the right one" do
    assert {:error, :too_many_attributes} = Xml.parse("<d " <> attrs(80_000) <> "/>")
    assert {:error, :too_many_attributes} = Xml.parse("<d><e " <> attrs(257) <> "/></d>")
    assert {:ok, _} = Xml.parse("<d><e " <> attrs(256) <> "/></d>")
  end

  test "what only looks like a tag with many attributes is read as before" do
    many = attrs(1_000)

    for {xml, text} <- [
          {"<d><!-- it's <e #{many}> \" --><n>x</n></d>", "x"},
          {"<d><n><![CDATA[<e #{many}>]]></n></d>", "<e #{many}>"},
          {"<d><?p <e #{many} ?><n>x</n></d>", "x"},
          {"<d><n>it's #{many} \"</n></d>", "it's #{many} \""},
          {"<?xml version='1.0' encoding='UTF-8'?>\n<d><n>x</n></d>", "x"},
          {<<0xEF, 0xBB, 0xBF>> <> "<d><n>x</n></d>", "x"}
        ] do
      assert {:ok, doc} = Xml.parse(xml)
      assert Xml.text(doc, "/d/n") == text
    end

    value = "a > b = 'c' / " <> String.duplicate("= ", 1_000) <> "end"
    assert {:ok, doc} = Xml.parse("<d><n v=\"#{value}\" w='\"'/><m/></d>")
    assert Xml.text(doc, "/d/n/@v") == value
    assert [_] = Xml.all(doc, "/d/m")
  end

  test "metadata whose elements each declare their namespace is read" do
    notes = Enum.map_join(1..100, &"<n:note xmlns:n='urn:tool' id='#{&1}'/>")
    xml = "<domain><name>t</name><metadata>#{notes}</metadata></domain>"
    assert :ok = Xml.check_raw(xml)
  end

  test "a big normal domain is read: long values, references and many devices" do
    disks =
      for i <- 1..500, into: "" do
        "<disk type='file' device='disk'><source file='/images/a&amp;b-#{i}.qcow2'/><target dev='d#{i}'/></disk>"
      end

    xml =
      "<domain type='kvm'><description>#{String.duplicate("é &lt; ", 5_000)}</description>" <>
        "<devices>#{disks}</devices><x v='#{String.duplicate("v", 20_000)}'/></domain>"

    assert {:ok, doc} = Xml.parse(xml)
    assert length(Xml.all(doc, "/domain/devices/disk")) == 500
    assert Xml.text(doc, "/domain/devices/disk/source/@file") == "/images/a&b-1.qcow2"
  end

  test "only UTF-8: another encoding cannot hide a DOCTYPE" do
    doc = "<!DOCTYPE d [<!ENTITY a 'b'>]><d><n>&a;</n></d>"

    for {encoding, bom} <- [
          {{:utf16, :little}, <<0xFF, 0xFE>>},
          {{:utf16, :big}, <<0xFE, 0xFF>>},
          {{:utf16, :little}, ""},
          {{:utf16, :big}, ""}
        ],
        text <- [doc, "<d><n>x</n></d>"] do
      assert {:error, _} = Xml.parse(bom <> :unicode.characters_to_binary(text, :utf8, encoding))
    end

    assert {:error, _} = Xml.parse("<d><n>\xFF</n></d>")
  end
end
