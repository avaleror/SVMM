defmodule SvmmWeb.FencingComponents do
  @moduledoc """
  The fencing panel of a host page (admins only): the settings of its management controller
  (BMC) and the buttons that power the host through it (`Svmm.Fencing`).
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  attr :id, :string, default: "fencing"
  attr :settings, :any, required: true, doc: "`Svmm.Fencing.get/1`, or nil"
  attr :form, :any, required: true, doc: "a `to_form/2` named `fencing`"
  attr :busy, :boolean, default: false
  attr :result, :any, default: nil, doc: "`{:ok | :error, text}` of the last call"

  def fencing_panel(assigns) do
    ~H"""
    <details
      phx-mounted={JS.ignore_attributes(["open"])}
      id={@id}
      class="mt-8 rounded-xl border border-base-300 p-4"
      open={@settings == nil}
    >
      <summary class="cursor-pointer text-sm font-semibold uppercase tracking-wide text-base-content/65">
        Fencing (power control through the BMC)
      </summary>
      <p class="mt-2 text-xs text-base-content/65">
        Lets the server power this host off or on through its management controller, without the
        host's agent. Off and reset are hard: the host and its VMs stop at once. Use it for a host
        that no longer answers, before starting its VMs elsewhere.
      </p>

      <.form
        for={@form}
        id={"#{@id}-form"}
        phx-submit="fencing_save"
        class="mt-3 flex flex-wrap items-end gap-3 text-xs"
      >
        <label>
          Protocol
          <select
            name="fencing[kind]"
            id={"#{@id}-kind"}
            class="mt-1 block rounded-md border border-base-300 bg-base-100 px-2 py-1"
          >
            <option
              :for={k <- Svmm.Fencing.kinds()}
              value={k}
              selected={@form[:kind].value == k}
            >
              {k}
            </option>
          </select>
        </label>
        <label>
          Address
          <input
            type="text"
            name="fencing[address]"
            id={"#{@id}-address"}
            value={@form[:address].value}
            autocomplete="off"
            placeholder="bmc.example:443"
            class="mt-1 block w-48 rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono"
          />
          <.field_error errors={@form[:address].errors} />
        </label>
        <label>
          System (Redfish)
          <input
            type="text"
            name="fencing[system]"
            id={"#{@id}-system"}
            value={@form[:system].value}
            autocomplete="off"
            placeholder="only if there are several"
            title="The id of this host's computer system, when the controller manages several servers"
            class="mt-1 block w-44 rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono"
          />
          <.field_error errors={@form[:system].errors} />
        </label>
        <label>
          User
          <input
            type="text"
            name="fencing[username]"
            id={"#{@id}-username"}
            value={@form[:username].value}
            autocomplete="off"
            class="mt-1 block w-32 rounded-md border border-base-300 bg-base-100 px-2 py-1"
          />
          <.field_error errors={@form[:username].errors} />
        </label>
        <label>
          Password
          <input
            type="password"
            name="fencing[password]"
            id={"#{@id}-password"}
            autocomplete="new-password"
            placeholder={if @settings && @settings.password_set, do: "unchanged", else: ""}
            class="mt-1 block w-36 rounded-md border border-base-300 bg-base-100 px-2 py-1"
          />
          <.field_error errors={@form[:password].errors} />
        </label>
        <label class="flex items-center gap-1">
          <input type="hidden" name="fencing[verify_tls]" value="false" />
          <input
            type="checkbox"
            name="fencing[verify_tls]"
            id={"#{@id}-verify-tls"}
            value="true"
            checked={@form[:verify_tls].value in [true, "true"]}
          /> Check the certificate (Redfish)
        </label>
        <button
          type="submit"
          id={"#{@id}-save"}
          class="rounded-md border border-primary bg-primary px-3 py-1 text-primary-content"
        >
          Save
        </button>
        <button
          :if={@settings}
          type="button"
          id={"#{@id}-remove"}
          phx-click="fencing_remove"
          data-confirm="Remove the fencing settings of this host?"
          class="rounded-md border border-error/40 px-3 py-1 text-error hover:bg-error/10"
        >
          Remove
        </button>
      </.form>

      <div
        :if={@settings}
        id={"#{@id}-actions"}
        class="mt-4 flex flex-wrap items-center gap-2 text-xs"
      >
        <button
          type="button"
          id={"#{@id}-status"}
          phx-click="fencing_status"
          disabled={@busy}
          class="rounded-md border border-base-300 px-3 py-1 hover:bg-base-200 disabled:opacity-50"
        >
          Power state
        </button>
        <button
          :for={{action, label, confirm} <- actions()}
          type="button"
          id={"#{@id}-#{action}"}
          phx-click="fencing_power"
          phx-value-action={action}
          data-confirm={confirm}
          disabled={@busy}
          class="rounded-md border border-base-300 px-3 py-1 hover:bg-base-200 disabled:opacity-50"
        >
          {label}
        </button>
        <span :if={@busy} id={"#{@id}-busy"} class="text-base-content/65">Asking the controller…</span>
      </div>

      <p
        :if={@result}
        id={"#{@id}-result"}
        class={["mt-3 text-sm", elem(@result, 0) == :error && "text-error"]}
      >
        {elem(@result, 1)}
      </p>
    </details>
    """
  end

  attr :errors, :list, default: []

  defp field_error(assigns) do
    ~H"""
    <span :for={{msg, _} <- @errors} class="block text-error">{msg}</span>
    """
  end

  defp actions do
    [
      {"on", "Power on", nil},
      {"off", "Power off (hard)", "Power this host off now? Its VMs stop without shutting down."},
      {"reset", "Reset (hard)", "Reset this host now? Its VMs restart without shutting down."},
      {"cycle", "Power cycle", "Power cycle this host now? Its VMs stop without shutting down."}
    ]
  end
end
