defmodule Svmm.Xml do
  @moduledoc """
  The one way to read the XML of a domain (what an agent reports, or what a user sends).

  The XML is read with OTP's SAX parser into a tree of plain strings (`Svmm.Xml.Element`). SAX
  makes no atoms, so no document, however strange, can use up the atom table (`:xmerl_scan` made
  an atom for every new element and attribute name, which needed a size limit, a pre-check and a
  budget of new names, and still left normal VMs unreadable once the budget was spent).

  A document is refused when it is too big, has a DOCTYPE or an entity, is nested too deeply, has
  too many elements, attributes or characters in one name, or is not well formed. The limits keep
  the time of a read small whatever the input; they are far above a real domain (some tens of
  KiB, a few hundred elements, a depth of about 8).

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
  @max_name 200
  @max_depth 64
  @max_elements 20_000
  @max_attrs 256
  @max_foreign 64

  # Namespaces that may be used in the body of a domain: libosinfo only describes the guest.
  @allowed_ns ["http://libosinfo.org/xmlns/libvirt/domain/1.0"]
  @xml_ns "http://www.w3.org/XML/1998/namespace"

  @type reason ::
          :too_big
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

      {:error, :dtd} ->
        {:error, "A DOCTYPE or an entity is not allowed in domain XML."}

      {:error, reason} when reason in [:too_deep, :too_many_elements, :too_many_attributes] ->
        {:error, "That XML is too complex (nested too deeply, or with too many elements)."}

      {:error, _} ->
        {:error, "That is not valid XML."}
    end
  end

  # -- reading with SAX --------------------------------------------------------------------

  @spec read(term()) :: {:ok, parsed()} | {:error, reason()}
  defp read(xml) when is_binary(xml) do
    cond do
      byte_size(xml) > @max_bytes -> {:error, :too_big}
      String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) -> {:error, :dtd}
      true -> sax(xml)
    end
  end

  defp read(_xml), do: {:error, :parse}

  defp sax(xml) do
    state = %{stack: [], root: nil, elements: 0, metadata: 0, foreign: [], refused: nil}

    case :xmerl_sax_parser.stream(xml, event_fun: &event/3, event_state: state) do
      {:ok, %{refused: reason}, _rest} when reason != nil ->
        {:error, reason}

      {:ok, %{root: %Element{} = root, foreign: foreign}, _rest} ->
        {:ok, {root, Enum.reverse(foreign)}}

      _other ->
        {:error, :parse}
    end
  catch
    _kind, _reason -> {:error, :parse}
  end

  # A document over a limit is not read further: the parser still walks to its end (the size is
  # limited, so that is quick) but every event is skipped, and the reason is the answer.
  defp event(_event, _loc, %{refused: reason} = st) when reason != nil, do: st

  defp event(event, loc, st) do
    handle(event, loc, st)
  catch
    {:refused, reason} -> %{st | refused: reason}
  end

  # The stack holds the elements being read, as `{element_so_far, text_chunks, children}`.
  defp handle({:startElement, uri, local, {prefix, _}, attrs}, _loc, st) do
    qname = qname(prefix, local)
    inside_metadata? = st.metadata > 0

    if st.elements + 1 > @max_elements, do: throw({:refused, :too_many_elements})
    if length(st.stack) >= @max_depth, do: throw({:refused, :too_deep})
    if length(attrs) > @max_attrs, do: throw({:refused, :too_many_attributes})

    st = note_namespace(st, uri, inside_metadata?)

    {attr_map, st} =
      Enum.reduce(attrs, {%{}, st}, fn {a_uri, a_prefix, a_local, value}, {map, acc} ->
        {Map.put(map, name(qname(a_prefix, a_local)), List.to_string(value)),
         note_namespace(acc, a_uri, inside_metadata?)}
      end)

    element = %Element{name: name(qname), attrs: attr_map}

    %{
      st
      | stack: [{element, [], []} | st.stack],
        elements: st.elements + 1,
        metadata: if(qname == ~c"metadata", do: st.metadata + 1, else: st.metadata)
    }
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

  defp name(charlist) do
    if length(charlist) > @max_name, do: throw({:refused, :name_too_long})
    List.to_string(charlist)
  end

  defp chunks_to_string(chunks),
    do: chunks |> Enum.reverse() |> :unicode.characters_to_binary()

  # A namespace the body may not use (outside <metadata>). A set, capped: a document with a
  # thousand different namespaces is refused instead of compared with itself a million times.
  defp note_namespace(st, uri, inside_metadata?) do
    uri = to_string(uri)

    if uri == "" or inside_metadata? or uri in @allowed_ns or uri == @xml_ns or uri in st.foreign do
      st
    else
      if length(st.foreign) >= @max_foreign, do: throw({:refused, :too_many_namespaces})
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
