defmodule SvmmWeb.CommandComponents do
  @moduledoc """
  How far a command has got: the progress of a long operation (a volume copy, creating a VM)
  and the list of what is running now. The data is the `progress` of a record of
  `Svmm.Agents.Commands`.
  """
  use Phoenix.Component

  alias SvmmWeb.Format

  @doc """
  The agent's last report on a running command: what it is doing, a bar (with a percentage when
  the agent knows one, otherwise a bar that only says "busy"), and the bytes moved. Nothing when
  there is no report.
  """
  attr :id, :string, required: true
  attr :progress, :map, default: nil, doc: "the record's `progress`, or nil"

  def command_progress(assigns) do
    ~H"""
    <div :if={@progress} id={@id} class="mt-1 w-full max-w-md text-xs text-base-content/70">
      <div class="flex justify-between gap-3">
        <span id={"#{@id}-text"}>{progress_text(@progress)}</span>
        <span :if={progress_detail(@progress)} id={"#{@id}-detail"} class="tabular-nums">
          {progress_detail(@progress)}
        </span>
      </div>
      <progress
        :if={@progress[:percent]}
        id={"#{@id}-bar"}
        class="progress progress-info h-1.5 w-full"
        value={@progress.percent}
        max="100"
      ></progress>
      <progress
        :if={is_nil(@progress[:percent])}
        id={"#{@id}-bar"}
        class="progress progress-info h-1.5 w-full"
      ></progress>
    </div>
    """
  end

  @doc "The commands that are running now, each with its progress."
  attr :id, :string, default: "running-commands"
  attr :commands, :list, required: true, doc: "records of `Svmm.Agents.Commands`"

  def running_commands(assigns) do
    ~H"""
    <section
      :if={@commands != []}
      id={@id}
      class="mb-4 rounded-xl border border-info/40 bg-info/5 p-3"
    >
      <h2 class="text-xs font-semibold uppercase tracking-wide text-base-content/65">
        Running now
      </h2>
      <ul class="mt-1 space-y-2 text-sm">
        <li :for={cmd <- @commands} id={"#{@id}-#{cmd.id}"}>
          <span class="font-medium">{action_text(cmd)}</span>
          <.command_progress id={"#{@id}-#{cmd.id}-progress"} progress={cmd.progress} />
        </li>
      </ul>
    </section>
    """
  end

  @doc "The action of a command as words (`change_volume` is \"change volume\")."
  @spec action_text(map()) :: String.t()
  def action_text(%{action: action}), do: action |> to_string() |> String.replace("_", " ")

  # "Copying a (2 of 5)": the agent's sentence, else its step name, with the position when known.
  defp progress_text(p) do
    base = if blank?(p[:message]), do: step_text(p[:step]), else: p.message

    case {p[:step_index], p[:step_count]} do
      {i, n} when is_integer(n) and n > 0 and is_integer(i) and i > 0 -> "#{base} (#{i} of #{n})"
      _ -> base
    end
  end

  defp step_text(step) when is_binary(step) and step != "", do: String.capitalize(step)
  defp step_text(_), do: "Working"

  defp blank?(s), do: s in [nil, ""]

  # "40% · 4 GiB of 10 GiB".
  defp progress_detail(p) do
    parts =
      [
        if(is_integer(p[:percent]), do: "#{p.percent}%"),
        if(is_integer(p[:bytes_total]) and p.bytes_total > 0,
          do: "#{Format.bytes(p[:bytes_done] || 0)} of #{Format.bytes(p.bytes_total)}"
        )
      ]
      |> Enum.reject(&is_nil/1)

    if parts == [], do: nil, else: Enum.join(parts, " · ")
  end
end
