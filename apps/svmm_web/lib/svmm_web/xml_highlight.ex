defmodule SvmmWeb.XmlHighlight do
  @moduledoc """
  Minimal, dependency-free XML syntax highlighting.

  Every piece of the input is HTML-escaped before any markup is added, so the
  result is safe to render even for hostile XML.
  """

  @tag ~r/(<!--.*?-->|<(?:[^>"']|"[^"]*"|'[^']*')*>)/s

  @doc "Returns safe HTML with `<span>` classes for tags, attributes, values and comments."
  @spec to_safe_html(String.t() | nil) :: Phoenix.HTML.safe()
  def to_safe_html(nil), do: {:safe, ""}

  def to_safe_html(xml) when is_binary(xml) do
    html =
      @tag
      |> Regex.split(xml, include_captures: true)
      |> Enum.map_join(&piece/1)

    {:safe, html}
  end

  defp piece("<!--" <> _ = comment), do: span("text-base-content/65 italic", escape(comment))
  defp piece("<" <> _ = tag), do: highlight_tag(tag)
  defp piece(text), do: escape(text)

  defp highlight_tag(tag) do
    case Regex.run(~r/\A<(\/?[?!]?[\w:.-]*)(.*?)(\/?\??>)\z/s, tag) do
      [_, name, attrs, close] ->
        span("text-primary", escape("<" <> name)) <>
          highlight_attrs(attrs) <> span("text-primary", escape(close))

      _ ->
        escape(tag)
    end
  end

  defp highlight_attrs(attrs) do
    ~r/([\w:.-]+)(\s*=\s*)("[^"]*"|'[^']*')|([^\s=]+)|(\s+)/
    |> Regex.scan(attrs)
    |> Enum.map_join(fn
      [_, name, eq, value] ->
        span("text-secondary", escape(name)) <> escape(eq) <> span("text-success", escape(value))

      [whole | _] ->
        escape(whole)
    end)
  end

  defp span(class, content), do: ~s(<span class="#{class}">#{content}</span>)

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
