defmodule Svmm.CpuSet do
  @moduledoc """
  Reads a libvirt cpuset (`"4"`, `"0-3,8"`, `"0-7,^3"`) in bounded time.

  A cpuset comes from a domain XML or a request, so anybody may write one. Expanding every range
  into a list, and subtracting lists, took seconds for a long text full of wide ranges. Here a
  set is a bitmask: a range is one shift, a union is one `bor`, so the work depends on the number
  of parts, not on their width. Anything outside the limits is `:error`, never "an empty set":
  a caller that cannot read a set must not take it for one that holds nothing.

  Limits: 4096 bytes, 512 parts, CPU numbers up to 8191 (the kernel's `NR_CPUS` is at most 8192).
  """

  import Bitwise

  @max_bytes 4096
  @max_parts 512
  @max_cpu 8191

  @doc "The highest CPU number accepted."
  @spec max_cpu() :: non_neg_integer()
  def max_cpu, do: @max_cpu

  @doc """
  The CPUs of `text` as a sorted list, or `:error` when it is not a cpuset or too big.

  Options: `exclusions: true` allows libvirt's `^3` (the CPU is left out of the rest).
  """
  @spec parse(term(), keyword()) :: {:ok, [non_neg_integer()]} | :error
  def parse(text, opts \\ [])

  def parse(text, opts) when is_binary(text) and byte_size(text) <= @max_bytes do
    parts = text |> String.trim() |> String.split(",")

    with true <- length(parts) <= @max_parts,
         {:ok, plus, minus} <- masks(parts, Keyword.get(opts, :exclusions, false), 0, 0) do
      {:ok, to_list(plus &&& bnot(minus))}
    else
      _ -> :error
    end
  end

  def parse(_text, _opts), do: :error

  defp masks([], _exclusions?, plus, minus), do: {:ok, plus, minus}

  defp masks([part | rest], exclusions?, plus, minus) do
    case String.trim(part) do
      "^" <> range when exclusions? ->
        with {:ok, mask} <- mask(range), do: masks(rest, exclusions?, plus, minus ||| mask)

      range ->
        with {:ok, mask} <- mask(range), do: masks(rest, exclusions?, plus ||| mask, minus)
    end
  end

  defp mask(range) do
    case String.split(range, "-") do
      [a] -> span(a, a)
      [a, b] -> span(a, b)
      _ -> :error
    end
  end

  defp span(a, b) do
    with {from, ""} when from >= 0 <- Integer.parse(a),
         {to, ""} when to >= from and to <= @max_cpu <- Integer.parse(b) do
      {:ok, ((1 <<< (to - from + 1)) - 1) <<< from}
    else
      _ -> :error
    end
  end

  defp to_list(0), do: []
  defp to_list(mask), do: for(cpu <- 0..@max_cpu, (mask >>> cpu &&& 1) == 1, do: cpu)
end
