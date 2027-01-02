defmodule Svmm.Xml do
  @moduledoc """
  The one way to read the XML of a domain (what an agent reports, or what a user sends).

  The XML is read with OTP's SAX parser into a tree of plain strings (`Svmm.Xml.Element`). SAX
  makes no atoms, so no document, however strange, can use up the atom table (`:xmerl_scan` made
  an atom for every new element and attribute name, which needed a size limit, a pre-check and a
  budget of new names, and still left normal VMs unreadable once the budget was spent).

  A document is refused when it is too big, is not UTF-8, has a DOCTYPE or an entity, is nested too
  deeply, has too many elements, attributes, namespaces, references in attribute values or
  characters in one name, or is not well formed. The limits keep the time of a read small whatever
  the input; they are far above a real domain (some tens of KiB, a few hundred elements, a depth of
  about 8).

  What makes the parser itself slow (attributes, namespaces, references, long names) is counted in
  one pass over the bytes before the parser starts. That pass only counts: the parser still decides
  what is well formed. The other limits are checked while it reads, and the first one that is
  passed stops it.

  `all/2`, `first/2`, `attr/2` and `text/3` read the tree with a small subset of XPath: steps
  separated by `/` (a leading `/` starts at the document element), `*`, `@attribute` last, and the
  predicates `[@name='value']`, `[not(child)]` and `[child/@attr]`. Nothing else is understood, and a path outside
  the subset raises `ArgumentError`: the paths are written in the code, never by a user.

  `check_raw/1` is the policy for XML a user writes by hand: nothing outside of `<metadata>` may
  use an XML namespace libvirt does not define for domains, which is where `qemu:commandline`
  (arbitrary QEMU arguments, so arbitrary host files) lives.
  """

  defmodule Element do
    @moduledoc "An element: `name` (with its prefix, if any), `attrs`, its own `text` and `children`."
    @enforce_keys [:name]
    defstruct name: "", attrs: %{}, text: "", children: []

    @type t :: %__MODULE__{
            name: String.t(),
            attrs: %{String.t() => String.t()},
            text: String.t(),
            children: [t()]
          }
  end

  # A domain of a large VM is some tens of KiB.
  @max_bytes 1_048_576
  # The parser compares the names of a tag with each other, character by character. Also the limit
  # of a namespace URI, which is read again for every element that inherits it.
  @max_name 200
  @max_depth 64
  @max_elements 20_000
  # In one tag: the parser compares each attribute with all the others.
  @max_attrs 256
  # In the document: the parser looks through them for every name. libvirt declares one or two,
  # and a tool may declare its own again for every element of <metadata>.
  @max_namespaces 256
  # In the document: the parser compares a name with the namespaces and with the attributes before it
  # in the tag. This is the sum of those comparisons, for when many tags stay just under the limits.
  @max_work 262_144
  # The parser copies the rest of the document for a reference (`&lt;`) in an attribute value, which
  # takes as long as some hundred comparisons: 1,024 references are the most a document can have.
  @ref_work 256

  # Namespaces that may be used in the body of a domain: libosinfo only describes the guest.
  @allowed_ns ["http://libosinfo.org/xmlns/libvirt/domain/1.0"]
  @xml_ns "http://www.w3.org/XML/1998/namespace"

  @type reason ::
          :too_big
          | :encoding
          | :dtd
          | :too_deep
          | :too_many_elements
          | :too_many_attributes
          | :name_too_long
          | :too_many_namespaces
          | :parse
  @typep parsed :: {Element.t(), [String.t()]}

  @doc """
  Reads `xml`: `{:ok, root}` with the document element, or `{:error, reason}`. Never raises.
  """
  @spec parse(term()) :: {:ok, Element.t()} | {:error, reason()}
  def parse(xml) do
    with {:ok, {root, _foreign}} <- read(xml), do: {:ok, root}
  end

  @doc """
  Whether hand-written domain XML may be used: `:ok`, or `{:error, message}` that says what is
  not allowed. It also says that the XML is not valid, or too big.
  """
  @spec check_raw(term()) :: :ok | {:error, String.t()}
  def check_raw(xml) do
    case read(xml) do
      {:ok, {_root, []}} ->
        :ok

      {:ok, {_root, [uri | _]}} ->
        {:error,
         "The XML uses the namespace #{uri}, which is not allowed outside <metadata>. " <>
           "That is where qemu:commandline lives, and it can run any QEMU argument on the host."}

      {:error, :too_big} ->
        {:error, "That XML is too big (the limit is #{div(@max_bytes, 1024)} KiB)."}

      {:error, :encoding} ->
        {:error, "The XML must be UTF-8, and its first line may not say another encoding."}

      {:error, :dtd} ->
        {:error, "A DOCTYPE or an entity is not allowed in domain XML."}

      {:error, reason} when reason in [:too_deep, :too_many_elements, :too_many_attributes] ->
        {:error, "That XML is too complex (nested too deeply, or with too many elements)."}

      {:error, _} ->
        {:error, "That is not valid XML."}
    end
  end

  @spec read(term()) :: {:ok, parsed()} | {:error, reason()}
  defp read(xml) when is_binary(xml) do
    cond do
      byte_size(xml) > @max_bytes -> {:error, :too_big}
      not String.valid?(xml) or String.contains?(xml, "\0") -> {:error, :parse}
      String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) -> {:error, :dtd}
      not utf8_declaration?(xml) -> {:error, :encoding}
      true -> with :ok <- scan_text(xml, 0, 0), do: sax(xml)
    end
  end

  defp read(_xml), do: {:error, :parse}

  # A document that declares another encoding is refused: libvirt would follow it, and read other
  # names and paths than the ones checked here. The values are short, so the parser is quick too.
  defp utf8_declaration?(xml) do
    not Regex.match?(~r/\A\s*\x{FEFF}?\s*<\?xml\s/u, xml) or
      Regex.match?(
        ~r/\A\x{FEFF}?<\?xml\s+version\s*=\s*["']1\.[01]["'](\s+encoding\s*=\s*["']utf-8["'])?(\s+standalone\s*=\s*["'](yes|no)["'])?\s*\?>/iu,
        xml
      )
  end

  # -- counting before the parser starts ---------------------------------------------------

  # `spaces` and `work` count in the whole document, `attrs` and `name` (the characters of the name
  # being read, 0 between names) in one tag. An end tag has nothing to count, so it is read as text.
  defp scan_text(<<"<!--", rest::binary>>, spaces, work), do: skip(rest, "-->", spaces, work)
  defp scan_text(<<"<![CDATA[", rest::binary>>, spaces, work), do: skip(rest, "]]>", spaces, work)

  defp scan_text(<<"<?", rest::binary>>, spaces, work), do: skip(rest, "?>", spaces, work)
  defp scan_text(<<"</", rest::binary>>, spaces, work), do: scan_text(rest, spaces, work)

  defp scan_text(<<"<", _::utf8, rest::binary>>, spaces, work),
    do: scan_tag(rest, 1, 0, spaces, work + spaces)

  defp scan_text(<<_, rest::binary>>, spaces, work), do: scan_text(rest, spaces, work)
  defp scan_text(<<>>, _spaces, _work), do: :ok

  # Without its end, the rest is all comment (or CDATA...) for the parser too, which refuses it.
  defp skip(xml, stop, spaces, work) do
    case :binary.split(xml, stop) do
      [_, rest] -> scan_text(rest, spaces, work)
      [_] -> :ok
    end
  end

  defp scan_tag(_xml, name, _attrs, _spaces, _work) when name > @max_name,
    do: {:error, :name_too_long}

  defp scan_tag(_xml, _name, attrs, _spaces, _work) when attrs > @max_attrs,
    do: {:error, :too_many_attributes}

  defp scan_tag(_xml, _name, _attrs, spaces, _work) when spaces > @max_namespaces,
    do: {:error, :too_many_namespaces}

  defp scan_tag(_xml, _name, _attrs, _spaces, work) when work > @max_work,
    do: {:error, :too_many_attributes}

  defp scan_tag(<<">", rest::binary>>, _name, _attrs, spaces, work),
    do: scan_text(rest, spaces, work)

  defp scan_tag(<<quote, rest::binary>>, _name, attrs, spaces, work) when quote in [?', ?"],
    do: scan_value(rest, quote, attrs, spaces, work)

  defp scan_tag(<<c, rest::binary>>, _name, attrs, spaces, work) when c in ~c" \t\r\n=/",
    do: scan_tag(rest, 0, attrs, spaces, work)

  defp scan_tag(<<"xmlns", c, _::binary>> = xml, 0, attrs, spaces, work)
       when c in ~c":= \t\r\n" do
    <<_::binary-size(5), rest::binary>> = xml
    scan_tag(rest, 5, attrs, spaces + 1, work + spaces + attrs)
  end

  defp scan_tag(<<_::utf8, rest::binary>>, 0, attrs, spaces, work),
    do: scan_tag(rest, 1, attrs + 1, spaces, work + spaces + attrs)

  defp scan_tag(<<_::utf8, rest::binary>>, name, attrs, spaces, work),
    do: scan_tag(rest, name + 1, attrs, spaces, work)

  defp scan_tag(<<>>, _name, _attrs, _spaces, _work), do: :ok

  # A value without its end goes to the end of the document, for the parser too.
  defp scan_value(xml, quote, attrs, spaces, work) do
    [value | rest] = :binary.split(xml, <<quote>>)
    refs = length(:binary.matches(value, "&"))
    scan_tag(List.first(rest, ""), 0, attrs, spaces, work + refs * @ref_work)
  end

  # -- reading with SAX --------------------------------------------------------------------

  defp sax(xml) do
    state = %{stack: [], root: nil, elements: 0, metadata: 0, foreign: []}

    # After a byte order mark the parser reads UTF-8, whatever encoding the document declares.
    case :xmerl_sax_parser.stream("\uFEFF" <> xml, event_fun: &handle/3, event_state: state) do
      {:refused, _location, reason, _end_tags, _state} ->
        {:error, reason}

      {:ok, %{root: %Element{} = root, foreign: foreign}, _rest} ->
        {:ok, {root, Enum.reverse(foreign)}}

      _other ->
        {:error, :parse}
    end
  catch
    _kind, _reason -> {:error, :parse}
  end

  # The stack holds the elements being read, as `{element_so_far, text_chunks, children}`. What is
  # thrown here stops the parser and is its answer.
  defp handle({:startElement, uri, local, {prefix, _}, attrs}, _loc, st) do
    qname = qname(prefix, local)
    inside_metadata? = st.metadata > 0

    if st.elements + 1 > @max_elements, do: throw({:refused, :too_many_elements})
    if length(st.stack) >= @max_depth, do: throw({:refused, :too_deep})

    st = note_namespace(st, uri, inside_metadata?)

    {attr_map, st} =
      Enum.reduce(attrs, {%{}, st}, fn {a_uri, a_prefix, a_local, value}, {map, acc} ->
        {Map.put(map, List.to_string(qname(a_prefix, a_local)), List.to_string(value)),
         note_namespace(acc, a_uri, inside_metadata?)}
      end)

    element = %Element{name: List.to_string(qname), attrs: attr_map}

    %{
      st
      | stack: [{element, [], []} | st.stack],
        elements: st.elements + 1,
        metadata: if(qname == ~c"metadata", do: st.metadata + 1, else: st.metadata)
    }
  end

  defp handle({:startPrefixMapping, _prefix, uri}, _loc, st) do
    if length(uri) > @max_name, do: throw({:refused, :name_too_long})
    st
  end

  defp handle({:endElement, _uri, _local, _qname}, _loc, %{stack: [top | rest]} = st) do
    {element, chunks, children} = top
    done = %{element | text: chunks_to_string(chunks), children: Enum.reverse(children)}
    st = %{st | metadata: if(element.name == "metadata", do: st.metadata - 1, else: st.metadata)}

    case rest do
      [] ->
        %{st | stack: [], root: done}

      [{parent, text, siblings} | above] ->
        %{st | stack: [{parent, text, [done | siblings]} | above]}
    end
  end

  defp handle({kind, chars}, _loc, %{stack: [{element, chunks, children} | rest]} = st)
       when kind in [:characters, :ignorableWhitespace] do
    %{st | stack: [{element, [chars | chunks], children} | rest]}
  end

  defp handle(_other, _loc, st), do: st

  defp qname([], local), do: local
  defp qname(prefix, local), do: prefix ++ ~c":" ++ local

  defp chunks_to_string(chunks),
    do: chunks |> Enum.reverse() |> :unicode.characters_to_binary()

  # A namespace the body may not use (outside <metadata>). A set, small because of @max_namespaces.
  defp note_namespace(st, uri, inside_metadata?) do
    uri = to_string(uri)

    if uri == "" or inside_metadata? or uri in @allowed_ns or uri == @xml_ns or uri in st.foreign do
      st
    else
      %{st | foreign: [uri | st.foreign]}
    end
  end

  # -- reading the tree --------------------------------------------------------------------

  @doc """
  The elements `path` leads to, in document order. A path that ends in `@attr` has no elements:
  use `text/3` or `attr/2` for it.
  """
  @spec all(Element.t(), String.t()) :: [Element.t()]
  def all(%Element{} = el, path) do
    {absolute?, steps, nil} = compile(path)
    walk(el, absolute?, steps)
  end

  @doc "The first element `path` leads to, or `nil`."
  @spec first(Element.t(), String.t()) :: Element.t() | nil
  def first(%Element{} = el, path), do: el |> all(path) |> List.first()

  @doc "The attribute `name` of `el`, or `nil`."
  @spec attr(Element.t(), String.t()) :: String.t() | nil
  def attr(%Element{attrs: attrs}, name), do: Map.get(attrs, name)

  @doc """
  The text `path` leads to, trimmed, or `default` when there is none or it is empty: the value of
  the attribute when the path ends in `@attr`, else the text of the first element (all the text
  inside it, as XPath's `string()` has it). `"name(.)"` is the name of `el` itself.
  """
  @spec text(Element.t(), String.t(), String.t()) :: String.t()
  def text(el, path, default \\ "")
  def text(%Element{name: name}, "name(.)", _default), do: name

  def text(%Element{} = el, path, default) do
    {absolute?, steps, attribute} = compile(path)

    value =
      case {walk(el, absolute?, steps), attribute} do
        {[], _} -> ""
        {[node | _], nil} -> node |> string_value() |> String.trim()
        {[node | _], attribute} -> node.attrs |> Map.get(attribute, "") |> String.trim()
      end

    if value == "", do: default, else: value
  end

  @doc "All the text inside an element, its own and its descendants'."
  @spec string_value(Element.t()) :: String.t()
  def string_value(%Element{text: text, children: children}),
    do: IO.iodata_to_binary([text | Enum.map(children, &string_value/1)])

  defp walk(el, true, [{name, preds} | rest]) do
    if matches?(el, name, preds), do: walk_steps([el], rest), else: []
  end

  defp walk(_el, true, []), do: []
  defp walk(el, false, steps), do: walk_steps([el], steps)

  defp walk_steps(nodes, []), do: nodes

  defp walk_steps(nodes, [{name, preds} | rest]) do
    nodes
    |> Enum.flat_map(fn node -> Enum.filter(node.children, &matches?(&1, name, preds)) end)
    |> walk_steps(rest)
  end

  defp matches?(%Element{name: actual} = el, name, preds),
    do: (name == "*" or name == actual) and Enum.all?(preds, &predicate?(el, &1))

  defp predicate?(el, {:attr, name, value}), do: Map.get(el.attrs, name) == value

  defp predicate?(el, {:child_attr, child, name}),
    do: Enum.any?(el.children, &(&1.name == child and Map.has_key?(&1.attrs, name)))

  defp predicate?(el, {:no_child, name}), do: not Enum.any?(el.children, &(&1.name == name))

  # -- the path subset ---------------------------------------------------------------------

  # Paths are literals in the code, so each is compiled once, then read from a persistent term.
  defp compile(path) do
    key = {__MODULE__, :path, path}

    case :persistent_term.get(key, nil) do
      nil ->
        compiled = do_compile(path)
        :persistent_term.put(key, compiled)
        compiled

      compiled ->
        compiled
    end
  end

  defp do_compile(path) do
    {absolute?, rest} =
      case path do
        "/" <> rest -> {true, rest}
        rest -> {false, rest}
      end

    # Split on the slashes outside of [predicates].
    if String.starts_with?(rest, "/") or String.contains?(rest, "//"),
      do: raise(ArgumentError, "unsupported XML path: #{inspect(path)}")

    parts = ~r/(?:[^\/\[]|\[[^\]]*\])+/ |> Regex.scan(rest) |> List.flatten()

    {steps, attribute} =
      case List.last(parts) do
        "@" <> attribute -> {Enum.drop(parts, -1), attribute}
        _ -> {parts, nil}
      end

    {absolute?, Enum.map(steps, &step/1), attribute}
  end

  defp step(text) do
    case Regex.run(~r/^([A-Za-z_*][\w.:-]*)((?:\[[^\]]*\])*)$/, text) do
      [_, name, preds] -> {name, predicates(preds, text)}
      [_, name] -> {name, []}
      _ -> raise ArgumentError, "unsupported XML path step: #{inspect(text)}"
    end
  end

  defp predicates(text, whole) do
    ~r/\[([^\]]*)\]/
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(fn [inner] ->
      cond do
        match = Regex.run(~r/^@([\w.:-]+)='([^']*)'$/, inner) ->
          [_, name, value] = match
          {:attr, name, value}

        match = Regex.run(~r/^not\(([\w.:-]+)\)$/, inner) ->
          {:no_child, Enum.at(match, 1)}

        match = Regex.run(~r/^([\w.:-]+)\/@([\w.:-]+)$/, inner) ->
          [_, child, name] = match
          {:child_attr, child, name}

        true ->
          raise ArgumentError, "unsupported XML predicate in #{inspect(whole)}"
      end
    end)
  end
end
