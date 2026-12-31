defmodule SvmmWeb.InventoryComponents do
  @moduledoc "Small building blocks shared by the inventory pages."
  use Phoenix.Component

  import SvmmWeb.CoreComponents, only: [icon: 1]

  alias SvmmWeb.Format

  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  slot :actions

  def page_header(assigns) do
    ~H"""
    <div class="mb-6 flex flex-wrap items-end justify-between gap-4">
      <div>
        <h1 class="text-2xl font-semibold tracking-tight">{@title}</h1>
        <p :if={@subtitle} class="mt-1 text-sm text-base-content/65">{@subtitle}</p>
      </div>
      <div class="flex items-center gap-2">{render_slot(@actions)}</div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :hint, :string, default: nil
  attr :id, :string, default: nil

  def stat(assigns) do
    ~H"""
    <div id={@id} class="rounded-xl border border-base-300 bg-base-100 p-4">
      <div class="text-xs font-medium uppercase tracking-wide text-base-content/65">{@label}</div>
      <div class="mt-1 text-2xl font-semibold tabular-nums">{@value}</div>
      <div :if={@hint} class="mt-0.5 text-xs text-base-content/65">{@hint}</div>
    </div>
    """
  end

  attr :alive, :boolean, required: true
  attr :goodbye, :map, default: nil, doc: "the agent's announced absence (`goodbye`), or nil"
  attr :class, :string, default: nil

  @doc """
  Alive or offline. An agent that announced it is leaving (a reboot, a poweroff, maintenance or
  its own restart) says so instead of plain "offline".
  """
  def alive_badge(assigns) do
    assigns = assign(assigns, :announced, goodbye_text(assigns.goodbye))

    ~H"""
    <span
      class={[
        "inline-flex items-center gap-1.5 rounded-full px-2 py-0.5 text-xs font-medium",
        @alive && !@announced && "bg-success/10 text-success",
        @announced && "bg-warning/10 text-warning",
        !@alive && !@announced && "bg-base-300/60 text-base-content/65",
        @class
      ]}
      data-alive={to_string(@alive)}
      data-goodbye={@goodbye && to_string(@goodbye.reason)}
    >
      <%!-- A shape as well as a colour, so the state does not depend on colour alone. --%>
      <.icon
        name={
          (@announced && "hero-exclamation-triangle-micro") ||
            (@alive && "hero-check-circle-micro") || "hero-minus-circle-micro"
        }
        class="size-3.5"
      />
      {@announced || if(@alive, do: "alive", else: "offline")}
    </span>
    """
  end

  @doc "The words for an announced absence, or nil."
  def goodbye_text(%{reason: :reboot}), do: "rebooting"
  def goodbye_text(%{reason: :poweroff}), do: "powering off"
  def goodbye_text(%{reason: :maintenance}), do: "maintenance"
  def goodbye_text(%{reason: :agent_restart}), do: "agent restarting"
  def goodbye_text(%{}), do: "leaving"
  def goodbye_text(nil), do: nil

  attr :id, :string, required: true
  attr :label, :string, required: true
  # 0..100, or nil while nothing can be said yet.
  attr :percent, :any, default: nil
  attr :detail, :string, default: nil

  @doc "A usage bar; turns red above 90 %. With no percentage it says it is waiting."
  def usage_bar(assigns) do
    assigns = assign(assigns, :width, if(assigns.percent, do: min(max(assigns.percent, 0), 100)))

    ~H"""
    <div id={@id} class="min-w-48">
      <div class="mb-1 flex justify-between text-xs">
        <span class="text-base-content/65">{@label}</span>
        <span class="tabular-nums" data-role="detail">{@detail || "waiting"}</span>
      </div>
      <div
        class="h-2 overflow-hidden rounded-full bg-base-300"
        role="progressbar"
        aria-label={@label}
        aria-valuemin="0"
        aria-valuemax="100"
        aria-valuenow={@width && round(@width)}
      >
        <div
          :if={@width}
          class={["h-full rounded-full", if(@width > 90, do: "bg-error", else: "bg-primary")]}
          style={"width: #{@width}%"}
        >
        </div>
      </div>
    </div>
    """
  end

  attr :state, :atom, required: true

  def state_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-xs font-medium",
      state_class(@state)
    ]}>
      <.icon name={state_icon(@state)} class="size-3.5" />
      {Format.state_label(@state)}
    </span>
    """
  end

  attr :type, :atom, required: true
  attr :user, :string, default: nil

  def connection_badge(assigns) do
    ~H"""
    <span class="inline-flex items-center rounded-md border border-base-300 px-1.5 py-0.5 text-xs">
      {Format.connection_label(@type)}<span :if={@user not in [nil, ""]} class="text-base-content/65">&nbsp;({@user})</span>
    </span>
    """
  end

  attr :message, :string, required: true
  attr :id, :string, default: nil

  def empty_state(assigns) do
    ~H"""
    <div
      id={@id}
      class="rounded-xl border border-dashed border-base-300 px-6 py-10 text-center text-sm text-base-content/65"
    >
      {@message}
    </div>
    """
  end

  # A shape per state next to the label: colour alone must not carry the meaning.
  defp state_icon(:running), do: "hero-play-micro"
  defp state_icon(:paused), do: "hero-pause-micro"
  defp state_icon(:blocked), do: "hero-no-symbol-micro"
  defp state_icon(:crashed), do: "hero-x-circle-micro"

  defp state_icon(s) when s in [:unknown_host_offline, :unknown_session_closed],
    do: "hero-question-mark-circle-micro"

  defp state_icon(_), do: "hero-stop-micro"

  defp state_class(:running), do: "bg-success/10 text-success"
  defp state_class(:paused), do: "bg-warning/10 text-warning"
  defp state_class(:blocked), do: "bg-warning/10 text-warning"
  defp state_class(:crashed), do: "bg-error/10 text-error"

  defp state_class(s) when s in [:unknown_host_offline, :unknown_session_closed],
    do: "bg-base-300/60 text-base-content/65 italic"

  defp state_class(_), do: "bg-base-300/60 text-base-content/70"
end
