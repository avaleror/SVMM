defmodule SvmmWeb.DeviceComponents do
  @moduledoc """
  The forms that change what a VM has attached: add, edit and detach disks, share and unshare
  directories (virtiofs). The VM page shows them under the disk table when the VM's host is up
  and the host reported the capability (`Svmm.Capabilities`).
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  import SvmmWeb.InventoryComponents, only: [empty_state: 1]

  @caches ~w(default none writeback writethrough directsync unsafe)
  @discards ~w(default unmap ignore)
  @ios ~w(default native threads io_uring)

  attr :id, :string, required: true
  attr :disks, :list, required: true
  attr :running, :boolean, default: false, doc: "the VM runs: image removal needs it shut off"

  @doc "Edit and detach buttons for each disk (a hard disk or a CD-ROM), as a row of forms."
  def disk_rows(assigns) do
    ~H"""
    <div :if={@disks != []} id={@id} class="mt-3 space-y-2">
      <div
        :for={disk <- Enum.filter(@disks, &(&1.device == "disk"))}
        id={"#{@id}-#{disk.target}"}
        class="rounded-lg border border-base-300 px-4 py-2 text-sm"
      >
        <div class="flex flex-wrap items-center justify-between gap-2">
          <span class="font-mono text-xs">{disk.target}</span>
          <div class="flex gap-2">
            <button
              type="button"
              id={"#{@id}-#{disk.target}-edit-toggle"}
              phx-click={JS.toggle(to: "##{@id}-#{disk.target}-edit")}
              class="rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
            >
              Edit
            </button>
            <button
              type="button"
              id={"#{@id}-#{disk.target}-detach"}
              phx-click="disk_remove"
              phx-value-target={disk.target}
              data-confirm={"Detach #{disk.target}? #{if @running, do: "Unmount it in the guest first, or the guest can lose data. "}The image stays on the host."}
              class="rounded-md border border-error/40 px-2 py-0.5 text-xs text-error hover:bg-error/10"
            >
              Detach
            </button>
            <button
              :if={not @running}
              type="button"
              id={"#{@id}-#{disk.target}-delete"}
              phx-click="disk_remove"
              phx-value-target={disk.target}
              phx-value-delete_image="true"
              data-confirm={"Detach #{disk.target} and DELETE its image #{disk.source}? This cannot be undone."}
              class="rounded-md border border-error/40 px-2 py-0.5 text-xs text-error hover:bg-error/10"
            >
              Detach and delete image
            </button>
          </div>
        </div>
        <.form
          for={
            to_form(
              %{
                "target" => disk.target,
                "cache" => blank_default(disk.cache),
                "discard" => blank_default(disk.discard),
                "io" => blank_default(disk.io),
                "readonly" => disk.readonly?,
                "shareable" => disk.shareable?
              },
              as: :disk
            )
          }
          id={"#{@id}-#{disk.target}-edit"}
          phx-submit="disk_edit"
          class="mt-2 hidden flex-wrap items-end gap-3"
        >
          <input type="hidden" name="disk[target]" value={disk.target} />
          <.select
            name="disk[cache]"
            label="Cache"
            value={blank_default(disk.cache)}
            options={caches()}
            id={"#{@id}-#{disk.target}-cache"}
          />
          <.select
            name="disk[discard]"
            label="Discard"
            value={blank_default(disk.discard)}
            options={discards()}
            id={"#{@id}-#{disk.target}-discard"}
          />
          <.select
            name="disk[io]"
            label="I/O mode"
            value={blank_default(disk.io)}
            options={ios()}
            id={"#{@id}-#{disk.target}-io"}
          />
          <label class="text-xs">
            <input type="hidden" name="disk[readonly]" value="false" />
            <input
              type="checkbox"
              name="disk[readonly]"
              value="true"
              checked={disk.readonly?}
              class="mr-1"
            /> Read-only
          </label>
          <label class="text-xs">
            <input type="hidden" name="disk[shareable]" value="false" />
            <input
              type="checkbox"
              name="disk[shareable]"
              value="true"
              checked={disk.shareable?}
              class="mr-1"
            /> Shareable
          </label>
          <button
            type="submit"
            id={"#{@id}-#{disk.target}-edit-submit"}
            class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
          >
            Save
          </button>
          <p class="basis-full text-xs text-base-content/65">
            Changes the saved definition; they apply the next time the VM starts.
          </p>
        </.form>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :buses, :list, required: true, doc: "bus types the host reported"
  attr :formats, :list, default: ["qcow2", "raw"]
  attr :pools, :list, default: [], doc: "names of the pools of the VM's host"

  @doc "The form that adds a disk: from a pool volume, an image path or a new image."
  def disk_add(assigns) do
    ~H"""
    <details
      phx-mounted={JS.ignore_attributes(["open"])}
      id={@id}
      class="mt-3 rounded-xl border border-base-300 p-3"
    >
      <summary class="cursor-pointer text-sm font-medium">Add a disk</summary>
      <.form
        for={to_form(%{}, as: :disk)}
        id={"#{@id}-form"}
        phx-submit="disk_add"
        class="mt-3 flex flex-wrap items-end gap-3"
      >
        <.select name="disk[pool]" label="Pool" value="" options={["" | @pools]} id={"#{@id}-pool"} />
        <.text
          name="disk[volume]"
          label="Volume (existing, or the name of a new one)"
          id={"#{@id}-volume"}
        />
        <.text name="disk[path]" label="or image path" id={"#{@id}-path"} mono />
        <.text name="disk[size_gb]" label="Size (GiB), a new volume only" id={"#{@id}-size"} />
        <.select
          name="disk[format]"
          label="Format of a new volume"
          value="qcow2"
          options={@formats}
          id={"#{@id}-format"}
        />
        <.select name="disk[bus]" label="Bus" value="virtio" options={@buses} id={"#{@id}-bus"} />
        <.select
          name="disk[cache]"
          label="Cache"
          value="default"
          options={caches()}
          id={"#{@id}-cache"}
        />
        <button
          type="submit"
          id={"#{@id}-submit"}
          class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
        >
          Add disk
        </button>
        <p class="basis-full text-xs text-base-content/65">
          Give a pool and a volume name (with a size to create it), or an image path alone.
          Applies to the running VM and its saved definition (a running VM only takes virtio, scsi and usb disks).
        </p>
      </.form>
    </details>
    """
  end

  attr :id, :string, required: true
  attr :filesystems, :list, required: true
  attr :manage, :boolean, default: false
  attr :running, :boolean, default: false

  @doc "The shared directories of the VM, with the form that adds one (a shut-off VM only)."
  def filesystems_table(assigns) do
    ~H"""
    <.empty_state :if={@filesystems == []} id={"#{@id}-empty"} message="No shared directories." />
    <div :if={@filesystems != []} class="overflow-x-auto rounded-xl border border-base-300">
      <table class="w-full text-sm" id={@id}>
        <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
          <tr>
            <th class="px-4 py-2">Host directory</th>
            <th class="px-4 py-2">Mount tag</th>
            <th class="px-4 py-2">Driver</th>
            <th class="px-4 py-2">Access</th>
            <th :if={@manage} class="px-4 py-2"><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody class="divide-y divide-base-300">
          <tr :for={fs <- @filesystems} id={"#{@id}-#{fs.target}"}>
            <td class="px-4 py-2 font-mono text-xs break-all">{fs.source}</td>
            <td class="px-4 py-2 font-mono text-xs">{fs.target}</td>
            <td class="px-4 py-2">{fs.driver}</td>
            <td class="px-4 py-2">{if fs.readonly?, do: "read-only", else: "read-write"}</td>
            <td :if={@manage} class="px-4 py-2 text-right">
              <button
                type="button"
                id={"#{@id}-#{fs.target}-remove"}
                phx-click="share_remove"
                phx-value-target={fs.target}
                disabled={@running}
                data-confirm={"Stop sharing #{fs.source}?"}
                class="rounded-md border border-error/40 px-2 py-0.5 text-xs text-error hover:bg-error/10 disabled:opacity-40"
              >
                Remove
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <details
      :if={@manage}
      phx-mounted={JS.ignore_attributes(["open"])}
      id={"#{@id}-add"}
      class="mt-3 rounded-xl border border-base-300 p-3"
    >
      <summary class="cursor-pointer text-sm font-medium">Share a directory</summary>
      <.form
        for={to_form(%{}, as: :share)}
        id={"#{@id}-add-form"}
        phx-submit="share_add"
        class="mt-3 flex flex-wrap items-end gap-3"
      >
        <.text name="share[source_dir]" label="Host directory" id={"#{@id}-add-dir"} mono />
        <.text name="share[target]" label="Mount tag" id={"#{@id}-add-tag"} />
        <label class="text-xs">
          <input type="hidden" name="share[readonly]" value="false" />
          <input type="checkbox" name="share[readonly]" value="true" class="mr-1" /> Read-only
        </label>
        <button
          type="submit"
          id={"#{@id}-add-submit"}
          disabled={@running}
          class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content disabled:opacity-40"
        >
          Share
        </button>
        <p class="basis-full text-xs text-base-content/65">
          Shut the VM off first: a shared directory is added to the saved definition only. In the guest: <code>mount -t virtiofs &lt;tag&gt; /mnt</code>.
        </p>
      </.form>
    </details>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :id, :string, required: true
  attr :mono, :boolean, default: false

  defp text(assigns) do
    ~H"""
    <label class="text-xs">
      {@label}
      <input
        type="text"
        name={@name}
        id={@id}
        autocomplete="off"
        class={[
          "mt-1 block rounded-md border border-base-300 bg-base-100 px-2 py-1 text-xs",
          @mono && "w-64 font-mono"
        ]}
      />
    </label>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :id, :string, required: true
  attr :value, :string, default: ""
  attr :options, :list, required: true

  defp select(assigns) do
    ~H"""
    <label class="text-xs">
      {@label}
      <select
        name={@name}
        id={@id}
        class="mt-1 block rounded-md border border-base-300 bg-base-100 px-2 py-1 text-xs"
      >
        <option :for={o <- @options} value={o} selected={o == @value}>
          {if o == "", do: "-", else: o}
        </option>
      </select>
    </label>
    """
  end

  defp caches, do: @caches
  defp discards, do: @discards
  defp ios, do: @ios

  defp blank_default(""), do: "default"
  defp blank_default(value), do: value
end
