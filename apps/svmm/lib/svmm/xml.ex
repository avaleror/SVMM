defmodule Svmm.Xml do
  @moduledoc """
  The one way to read the XML of a domain (what an agent reports, or what a user sends).

  `:xmerl_scan` turns every element and attribute name into an atom, and atoms are never freed:
  about a hundred requests with names nobody has used before would fill the atom table (1,048,576)
  and stop the whole VM. So the XML is first read with the SAX parser, which makes no atoms, and
  refused when it is too big, has a DOCTYPE or an entity, has a name that is too long, or would
  add more new names than the budget allows. Only then is it handed to `:xmerl_scan`.

  Libvirt's own element names are a fixed set, so the budget is only spent by names this server has
  not seen before: a few hundred in a lifetime, never one per request.

  `check_raw/1` is the policy for XML a user writes by hand: nothing outside of `<metadata>` may
  use an XML namespace libvirt does not define for domains, which is where `qemu:commandline`
  (arbitrary QEMU arguments, so arbitrary host files) lives.
  """

  # A domain of a large VM is some tens of KiB.
  @max_bytes 1_048_576
  @max_name 200
  # New atoms this server will ever make for XML names.
  @budget 4_096
  @counter {__MODULE__, :new_names}

  # Namespaces that may be used in the body of a domain: libosinfo only describes the guest.
  @allowed_ns ["http://libosinfo.org/xmlns/libvirt/domain/1.0"]

  @doc """
  Like `:xmerl_scan.string/2` with `quiet: true`, returning `{doc, rest}`, but safe for XML from
  anyone. Raises when the XML is refused; callers already treat any exception as "not valid XML".
  """
  @spec scan(String.t()) :: {tuple(), term()}
  def scan(xml) when is_binary(xml) do
    %{names: names} = walk!(xml)
    spend!(names)
    :xmerl_scan.string(String.to_charlist(xml), quiet: true)
  end

  @doc """
  Whether hand-written domain XML may be used: `:ok`, or `{:error, message}` that says what is
  not allowed. It also says that the XML is not valid, or too big.
  """
  @spec check_raw(String.t()) :: :ok | {:error, String.t()}
  def check_raw(xml) when is_binary(xml) do
    case walk(xml) do
      {:ok, %{foreign: []}} ->
        :ok

      {:ok, %{foreign: [uri | _]}} ->
        {:error,
         "The XML uses the namespace #{uri}, which is not allowed outside <metadata>. " <>
           "That is where qemu:commandline lives, and it can run any QEMU argument on the host."}

      {:error, :too_big} ->
        {:error, "That XML is too big (the limit is #{div(@max_bytes, 1024)} KiB)."}

      {:error, :dtd} ->
        {:error, "A DOCTYPE or an entity is not allowed in domain XML."}

      {:error, _} ->
        {:error, "That is not valid XML."}
    end
  end

  def check_raw(_), do: {:error, "That is not valid XML."}

  @doc "How many new names this server may still learn (for tests and the log)."
  @spec budget_left() :: non_neg_integer()
  def budget_left, do: @budget - :counters.get(counter(), 1)

  # -- reading with SAX --------------------------------------------------------------------

  defp walk!(xml) do
    case walk(xml) do
      {:ok, found} -> found
      {:error, reason} -> raise ArgumentError, "refused XML: #{inspect(reason)}"
    end
  end

  defp walk(xml) do
    cond do
      byte_size(xml) > @max_bytes ->
        {:error, :too_big}

      String.contains?(xml, ["<!DOCTYPE", "<!ENTITY"]) ->
        {:error, :dtd}

      true ->
        sax(xml)
    end
  end

  defp sax(xml) do
    state = %{stack: [], names: MapSet.new(), foreign: []}

    case :xmerl_sax_parser.stream(xml, event_fun: &event/3, event_state: state) do
      {:ok, found, _rest} -> check_names(found)
      other -> {:error, {:sax, other}}
    end
  catch
    _kind, _reason -> {:error, :parse}
  end

  defp check_names(%{names: names} = found) do
    if Enum.any?(names, &(length(&1) > @max_name)),
      do: {:error, :name_too_long},
      else: {:ok, %{found | foreign: Enum.reverse(found.foreign)}}
  end

  defp event({:startElement, uri, local, {prefix, _}, attrs}, _loc, st) do
    inside_metadata? = "metadata" in st.stack
    st = note(st, uri, qname(prefix, local), local, inside_metadata?)

    st =
      Enum.reduce(attrs, st, fn {a_uri, a_prefix, a_local, _value}, acc ->
        note(acc, a_uri, qname(a_prefix, a_local), a_local, inside_metadata?)
      end)

    %{st | stack: [List.to_string(local) | st.stack]}
  end

  defp event({:endElement, _uri, _local, _qname}, _loc, st), do: %{st | stack: tl(st.stack)}
  defp event(_other, _loc, st), do: st

  defp qname([], local), do: local
  defp qname(prefix, local), do: prefix ++ ~c":" ++ local

  # Every name xmerl would turn into an atom; a namespace the body may not use.
  defp note(st, uri, qname, local, inside_metadata?) do
    st = %{st | names: st.names |> MapSet.put(qname) |> MapSet.put(local)}
    uri = to_string(uri)

    if uri == "" or inside_metadata? or uri in @allowed_ns or
         uri == "http://www.w3.org/XML/1998/namespace",
       do: st,
       else: %{st | foreign: [uri | st.foreign] |> Enum.uniq()}
  end

  # -- the atom budget ---------------------------------------------------------------------

  defp spend!(names) do
    new = Enum.count(names, &(not known?(&1)))
    counter = counter()

    cond do
      new == 0 ->
        :ok

      :counters.get(counter, 1) + new > @budget ->
        raise ArgumentError, "refused XML: too many new element or attribute names"

      true ->
        :counters.add(counter, 1, new)
    end
  end

  defp known?(name) do
    _ = List.to_existing_atom(name)
    true
  rescue
    ArgumentError -> false
  end

  defp counter do
    case :persistent_term.get(@counter, nil) do
      nil ->
        ref = :counters.new(1, [:atomics])
        :persistent_term.put(@counter, ref)
        ref

      ref ->
        ref
    end
  end
end
