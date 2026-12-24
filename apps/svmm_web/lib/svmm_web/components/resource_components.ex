defmodule SvmmWeb.ResourceComponents do
  @moduledoc """
  Tables for what a libvirt connection offers (virtual networks, storage pools) and for
  what a VM has attached (disks, network interfaces).
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  import SvmmWeb.InventoryComponents, only: [empty_state: 1, usage_bar: 1]
  import SvmmWeb.CoreComponents, only: [icon: 1, input: 1]

  alias SvmmWeb.Format

  attr :id, :string, required: true
  attr :networks, :list, required: true
  # With `agent_id` set, the table has the buttons to start, stop, delete and set autostart
  # of each network, and sends them as "network" events.
  attr :agent_id, :string, default: nil
  # Network name => %{total: VMs using it, running: how many of them run}.
  attr :users, :map, default: %{}

  def networks_table(assigns) do
    ~H"""
    <.empty_state :if={@networks == []} id={"#{@id}-empty"} message="No virtual networks." />
    <div :if={@networks != []} class="overflow-x-auto rounded-xl border border-base-300">
      <table class="w-full text-sm" id={@id}>
        <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
          <tr>
            <th class="px-4 py-2">Name</th>
            <th class="px-4 py-2">State</th>
            <th class="px-4 py-2" title="Whether the network starts by itself when the host boots">
              Autostart
            </th>
            <th class="px-4 py-2">Mode</th>
            <th class="px-4 py-2">Bridge</th>
            <th class="px-4 py-2">Address</th>
            <th class="px-4 py-2">DHCP</th>
            <th class="px-4 py-2"><span class="sr-only">Details</span></th>
            <th :if={@agent_id} class="px-4 py-2 text-right">VMs</th>
            <th :if={@agent_id} class="px-4 py-2 text-right">Actions</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-base-300">
          <tr :for={net <- @networks} id={"#{@id}-#{net.name}"}>
            <td class="px-4 py-2 font-medium">{net.name}</td>
            <td class="px-4 py-2"><.active_badge active={net.active} autostart={false} /></td>
            <td class="px-4 py-2" id={"#{@id}-#{net.name}-autostart-state"}>
              <span class={[
                "text-xs font-medium",
                if(net.autostart, do: "text-success", else: "text-base-content/65")
              ]}>
                {if net.autostart, do: "On", else: "Off"}
              </span>
            </td>
            <td class="px-4 py-2">{blank(net.forward_mode, "isolated")}</td>
            <td class="px-4 py-2 font-mono text-xs">{blank(net.bridge)}</td>
            <td class="px-4 py-2 font-mono text-xs">{blank(net.address)}</td>
            <td class="px-4 py-2">{if net.dhcp, do: "yes", else: "no"}</td>
            <td class="px-4 py-2 text-right">
              <.detail_toggle id={"#{@id}-#{net.name}-toggle"} target={"#{@id}-#{net.name}-detail"} />
            </td>
            <td :if={@agent_id} class="px-4 py-2 text-right">
              {users(@users, net.name).total}
            </td>
            <td :if={@agent_id} class="px-4 py-2 text-right">
              <div class="flex justify-end gap-1">
                <.net_button
                  :if={!net.active}
                  id={"#{@id}-#{net.name}-start"}
                  agent_id={@agent_id}
                  net={net.name}
                  op="start"
                >
                  Start
                </.net_button>
                <.net_button
                  :if={net.active}
                  id={"#{@id}-#{net.name}-stop"}
                  agent_id={@agent_id}
                  net={net.name}
                  op="stop"
                  confirm={stop_warning(users(@users, net.name), net.name)}
                >
                  Stop
                </.net_button>
                <.net_button
                  id={"#{@id}-#{net.name}-autostart"}
                  agent_id={@agent_id}
                  net={net.name}
                  op={if net.autostart, do: "autostart_off", else: "autostart_on"}
                >
                  {if net.autostart, do: "Disable autostart", else: "Enable autostart"}
                </.net_button>
                <.net_button
                  :if={!net.active}
                  id={"#{@id}-#{net.name}-delete"}
                  agent_id={@agent_id}
                  net={net.name}
                  op="delete"
                  confirm={delete_warning(users(@users, net.name), net.name)}
                  danger
                >
                  Delete
                </.net_button>
              </div>
            </td>
          </tr>
          <tr
            :for={net <- @networks}
            id={"#{@id}-#{net.name}-detail"}
            class="hidden bg-base-200/30"
          >
            <td colspan="9" class="px-4 py-3">
              <dl class="grid gap-x-6 gap-y-1 text-xs sm:grid-cols-2">
                <div>
                  <dt class="inline text-base-content/65">UUID:</dt><dd class="inline font-mono">
                    {blank(net.uuid)}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">Defined:</dt><dd class="inline">
                    {if net.persistent, do: "persistent", else: "transient"}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">Autostart:</dt><dd class="inline">
                    {if net.autostart, do: "yes", else: "no"}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">IPv4 address:</dt><dd class="inline font-mono">
                    {blank(net.address)}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">DHCP:</dt><dd class="inline">
                    {if net.dhcp, do: "enabled", else: "off"}
                  </dd>
                </div>
                <div :if={Map.get(net, :dhcp_start, "") != ""} id={"#{@id}-#{net.name}-range"}>
                  <dt class="inline text-base-content/65">DHCP range:</dt><dd class="inline font-mono">
                    {net.dhcp_start} - {net.dhcp_end}
                  </dd>
                </div>
                <div :if={Map.get(net, :domain, "") != ""}>
                  <dt class="inline text-base-content/65">Domain:</dt><dd class="inline">
                    {net.domain}
                  </dd>
                </div>
                <div :if={Map.get(net, :ipv6_address, "") != ""}>
                  <dt class="inline text-base-content/65">IPv6 address:</dt><dd class="inline font-mono">
                    {net.ipv6_address}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">VMs using it:</dt>
                  <dd class="inline">
                    <span :if={users(@users, net.name).vms == []}>none</span>
                    <span :for={vm <- users(@users, net.name).vms}>
                      <.link navigate={"/vms/#{vm.agent_id}/#{vm.uuid}"} class="hover:underline">{vm.name}</.link>{" "}
                    </span>
                  </dd>
                </div>
              </dl>
              <div
                :if={Map.get(net, :static_hosts, []) != []}
                id={"#{@id}-#{net.name}-static-hosts"}
                class="mt-2 text-xs"
              >
                <span class="text-base-content/65">Static DHCP entries:</span>
                <span :for={h <- net.static_hosts} class="ml-2 font-mono">
                  {h.name} {h.ip} {h.mac}
                </span>
              </div>
              <div
                :if={Map.get(net, :leases, []) != []}
                id={"#{@id}-#{net.name}-leases"}
                class="mt-2 text-xs"
              >
                <span class="text-base-content/65">DHCP leases ({length(net.leases)}):</span>
                <span :for={l <- net.leases} class="ml-2 font-mono">
                  {l.ip} {l.mac}{if l.hostname not in [nil, ""], do: " " <> l.hostname}
                </span>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :agent_id, :string, required: true
  attr :net, :string, required: true
  attr :op, :string, required: true
  attr :confirm, :string, default: nil
  attr :danger, :boolean, default: false
  slot :inner_block, required: true

  defp net_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="network"
      phx-value-agent={@agent_id}
      phx-value-name={@net}
      phx-value-op={@op}
      data-confirm={@confirm}
      class={[
        "rounded-md border px-2 py-0.5 text-xs transition-colors",
        if(@danger,
          do: "border-error/40 text-error hover:bg-error/10",
          else: "border-base-300 hover:bg-base-200"
        )
      ]}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  attr :id, :string, required: true
  attr :target, :string, required: true

  defp detail_toggle(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click={JS.toggle(to: "#" <> @target, display: "table-row")}
      class="rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
    >
      Details
    </button>
    """
  end

  # A name made safe for a DOM id and a CSS selector (volume names have dots).
  defp dom_name(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")

  defp users(users, name), do: Map.get(users, name, %{total: 0, running: 0, vms: []})

  defp stop_warning(%{running: 0}, _name), do: nil

  defp stop_warning(%{running: n}, name),
    do: "#{n} running VM(s) use the network #{name}. Stopping it cuts their network. Stop it?"

  defp delete_warning(%{total: 0}, name), do: "Delete the network #{name}?"

  defp delete_warning(%{total: n}, name),
    do: "#{n} VM(s) use the network #{name} and will not start without it. Delete it?"

  attr :id, :string, required: true
  attr :agent_id, :string, default: nil
  attr :form, :any, required: true, doc: "a `to_form/2` of the network params, named `network`"

  attr :agents, :list,
    default: nil,
    doc:
      "`[{label, agent_id}]`: the form then lets one choose the host; otherwise it is for `agent_id`"

  @doc "The form that defines a virtual network; it sends a \"create_network\" event."
  def network_form(assigns) do
    ~H"""
    <details
      phx-mounted={JS.ignore_attributes(["open"])}
      id={@id}
      class="mt-3 rounded-xl border border-base-300 p-3"
    >
      <summary class="cursor-pointer text-sm font-medium">Create a network</summary>
      <.form
        for={@form}
        id={"#{@id}-form"}
        phx-submit="create_network"
        class="mt-3 grid gap-x-4 sm:grid-cols-2"
      >
        <.input :if={@agents == nil} field={@form[:agent]} type="hidden" value={@agent_id} />
        <.input
          :if={@agents != nil}
          field={@form[:agent]}
          type="select"
          label="Host"
          options={@agents}
        />
        <.input field={@form[:name]} label="Name" autocomplete="off" required />
        <.input
          field={@form[:mode]}
          type="select"
          label="Type"
          options={[
            {"NAT (guests reach the outside through the host)", "nat"},
            {"Isolated (guests only reach each other)", "isolated"},
            {"Bridge to an existing host bridge", "bridge"}
          ]}
        />
        <.input
          field={@form[:address]}
          label="Address (NAT and isolated)"
          placeholder="192.168.150.1/24"
        />
        <.input field={@form[:bridge]} label="Bridge (bridge type, or a name for the new one)" />
        <div class="flex flex-wrap items-center gap-x-6 sm:col-span-2">
          <.input field={@form[:dhcp]} type="checkbox" label="DHCP" />
          <.input field={@form[:autostart]} type="checkbox" label="Autostart" />
          <.input field={@form[:start]} type="checkbox" label="Start now" />
          <button
            type="submit"
            id={"#{@id}-submit"}
            class="ml-auto rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
          >
            Create network
          </button>
        </div>
      </.form>
    </details>
    """
  end

  attr :id, :string, required: true
  attr :agent_id, :string, required: true
  attr :pool, :string, required: true
  attr :op, :string, required: true
  attr :volumes, :boolean, default: false
  attr :confirm, :string, default: nil
  attr :danger, :boolean, default: false
  slot :inner_block, required: true

  defp pool_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="pool"
      phx-value-agent={@agent_id}
      phx-value-name={@pool}
      phx-value-op={@op}
      phx-value-volumes={to_string(@volumes)}
      data-confirm={@confirm}
      class={[
        "rounded-md border px-2 py-0.5 text-xs transition-colors",
        if(@danger,
          do: "border-error/40 text-error hover:bg-error/10",
          else: "border-base-300 hover:bg-base-200"
        )
      ]}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  defp pool_stop_warning([], _name), do: nil

  defp pool_stop_warning(vms, name),
    do:
      "#{length(vms)} VM(s) have a disk in the pool #{name}. Stopping it makes them fail to start. Stop it?"

  attr :id, :string, required: true
  attr :agent_id, :string, required: true
  attr :form, :any, required: true, doc: "a `to_form/2` of the pool params, named `pool`"

  @doc "The form that defines a storage pool (directory or NFS); it sends a \"create_pool\" event."
  def pool_form(assigns) do
    ~H"""
    <details
      phx-mounted={JS.ignore_attributes(["open"])}
      id={@id}
      class="mt-3 rounded-xl border border-base-300 p-3"
    >
      <summary class="cursor-pointer text-sm font-medium">Create a storage pool</summary>
      <.form
        for={@form}
        id={"#{@id}-form"}
        phx-submit="create_pool"
        class="mt-3 grid gap-x-4 sm:grid-cols-2"
      >
        <.input field={@form[:agent]} type="hidden" value={@agent_id} />
        <.input field={@form[:name]} label="Name" autocomplete="off" required />
        <.input
          field={@form[:type]}
          type="select"
          label="Type"
          options={[{"Directory on the host", "dir"}, {"NFS share", "netfs"}]}
        />
        <.input
          field={@form[:target_path]}
          label="Target path (where volumes live, or the mount point)"
          placeholder="/var/lib/libvirt/images"
          required
        />
        <.input
          field={@form[:source_host]}
          label="NFS server (NFS only)"
          placeholder="nas.example.org"
        />
        <.input field={@form[:source_dir]} label="NFS export (NFS only)" placeholder="/export/vms" />
        <.input
          field={@form[:nfs_version]}
          type="select"
          label="NFS version (NFS only)"
          options={[{"Let the mount choose", ""}, {"NFSv3", "3"}, {"NFSv4", "4"}]}
        />
        <.input
          field={@form[:owner]}
          label="Owner of the directory (numeric, optional)"
          placeholder="107"
        />
        <.input field={@form[:group]} label="Group (numeric, optional)" placeholder="107" />
        <.input field={@form[:mode]} label="Mode (octal, optional)" placeholder="0755" />
        <div class="flex flex-wrap items-center gap-x-6 sm:col-span-2">
          <.input field={@form[:autostart]} type="checkbox" label="Autostart" />
          <.input field={@form[:start]} type="checkbox" label="Start now" />
          <button
            type="submit"
            id={"#{@id}-submit"}
            class="ml-auto rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
          >
            Create pool
          </button>
        </div>
      </.form>
    </details>
    """
  end

  attr :id, :string, required: true
  attr :agent_id, :string, required: true

  attr :pools, :list,
    required: true,
    doc: "the pools of the connection; only file pools are offered"

  @doc """
  The form that has the agent download an ISO or an image into a pool (event "image_download").
  Only active pools that keep files (directory, `fs`, NFS) are offered, each with where it is, whether
  it is shared and how much room it has.
  """
  def image_download_form(assigns) do
    assigns = assign(assigns, :options, Enum.map(file_pools(assigns.pools), &pool_option/1))

    ~H"""
    <details
      :if={@options != []}
      phx-mounted={JS.ignore_attributes(["open"])}
      id={@id}
      class="mt-3 rounded-xl border border-base-300 p-3"
    >
      <summary class="cursor-pointer text-sm font-medium">Download an ISO or an image</summary>
      <p class="mt-2 text-xs text-base-content/65">
        The host fetches the file itself (https only, never from a private address) into the pool you
        choose, checks its SHA-256 and that it really is the format you say, and refuses a qcow2
        that points to other files. On a shared pool (NFS) every host that mounts it sees the file.
      </p>
      <.form
        for={to_form(%{"agent" => @agent_id, "format" => "iso"}, as: :image)}
        id={"#{@id}-form"}
        phx-submit="image_download"
        class="mt-3 grid gap-x-4 gap-y-2 sm:grid-cols-2"
      >
        <input type="hidden" name="image[agent]" value={@agent_id} />
        <label class="text-sm">
          Store it in
          <select
            name="image[pool]"
            id={"#{@id}-pool"}
            class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1"
          >
            <option :for={{label, value} <- @options} value={value}>{label}</option>
          </select>
        </label>
        <label class="text-sm">
          Kind of file
          <select
            name="image[format]"
            id={"#{@id}-format"}
            class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1"
          >
            <option value="iso">ISO (CD/DVD image)</option>
            <option value="qcow2">qcow2 disk image</option>
            <option value="raw">raw disk image</option>
          </select>
        </label>
        <label class="text-sm sm:col-span-2">
          Address (https)
          <input
            type="url"
            name="image[url]"
            id={"#{@id}-url"}
            required
            placeholder="https://mirror.example.org/debian-13.iso"
            class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1"
          />
        </label>
        <label class="text-sm">
          Name of the volume
          <input
            type="text"
            name="image[name]"
            id={"#{@id}-name"}
            required
            autocomplete="off"
            placeholder="debian-13.iso"
            class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1"
          />
        </label>
        <label class="text-sm">
          SHA-256 (required)
          <input
            type="text"
            name="image[sha256]"
            id={"#{@id}-sha256"}
            required
            autocomplete="off"
            pattern="[0-9a-fA-F]{64}"
            class="mt-1 block w-full rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono text-xs"
          />
        </label>
        <div class="sm:col-span-2">
          <button
            type="submit"
            id={"#{@id}-submit"}
            class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
          >
            Download
          </button>
        </div>
      </.form>
    </details>
    """
  end

  @file_pool_types ~w(dir fs netfs)

  @doc "The pools a file can be downloaded into: active and keeping files in a directory."
  @spec file_pools([map()]) :: [map()]
  def file_pools(pools), do: Enum.filter(pools, &(&1.active and &1.type in @file_pool_types))

  defp pool_option(pool) do
    where = if Svmm.Storage.shared?(pool), do: "shared", else: "local"
    free = Format.bytes(max(pool.capacity_bytes - pool.allocation_bytes, 0))
    {"#{pool.name} (#{pool.type}, #{where}, #{blank(pool.path)}, #{free} free)", pool.name}
  end

  attr :id, :string, required: true
  attr :pools, :list, required: true
  # Pool name => the VMs with a disk in it.
  attr :users, :map, default: %{}
  # With `agent_id` set, a pool's details can list its volumes (asked of the agent) and delete
  # them; the events are "volumes" and "delete_volume".
  attr :agent_id, :string, default: nil
  # Pool name => the last report of its volumes (`Svmm.Agents.PoolVolumes`).
  attr :volumes, :map, default: %{}
  # Volume path => the VMs that have it as a disk.
  attr :volume_users, :map, default: %{}
  # With `manage` the details row has the pool buttons (events "pool"); the host page sets it for
  # system connections only.
  attr :manage, :boolean, default: false
  attr :now, :any, default: nil
  # The image formats the host supports (`Svmm.Capabilities.volume_formats/1`).
  attr :formats, :list, default: ~w(qcow2 raw)

  def pools_table(assigns) do
    ~H"""
    <.empty_state :if={@pools == []} id={"#{@id}-empty"} message="No storage pools." />
    <div :if={@pools != []} class="overflow-x-auto rounded-xl border border-base-300">
      <table class="w-full text-sm" id={@id}>
        <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
          <tr>
            <th class="px-4 py-2">Name</th>
            <th class="px-4 py-2">State</th>
            <th class="px-4 py-2">Type</th>
            <th class="px-4 py-2">Where</th>
            <th class="px-4 py-2">Path</th>
            <th class="px-4 py-2">Used</th>
            <th class="px-4 py-2 text-right">Volumes</th>
            <th class="px-4 py-2"><span class="sr-only">Details</span></th>
          </tr>
        </thead>
        <tbody class="divide-y divide-base-300">
          <tr :for={pool <- @pools} id={"#{@id}-#{pool.name}"}>
            <td class="px-4 py-2 font-medium">{pool.name}</td>
            <td class="px-4 py-2">
              <.active_badge active={pool.active} autostart={pool.autostart} />
            </td>
            <td class="px-4 py-2">{blank(pool.type)}</td>
            <td class="px-4 py-2" id={"#{@id}-#{pool.name}-where"}>
              <span class={[Svmm.Storage.shared?(pool) && "font-medium text-info"]}>
                {if Svmm.Storage.shared?(pool), do: "shared", else: "local"}
              </span>
            </td>
            <td class="px-4 py-2 font-mono text-xs">
              {blank(pool.path)}
              <span
                :if={Map.get(pool, :outside_pool_roots) == true}
                id={"#{@id}-#{pool.name}-outside"}
                title="This pool is outside the directories the agent allows for pools (it was defined with virsh or before this rule). It keeps working; SVMM does not make pools there."
                class="ml-1 rounded bg-warning/20 px-1.5 py-0.5 font-sans text-[10px] font-medium text-warning-content"
              >
                outside pool roots
              </span>
            </td>
            <td class="px-4 py-2">
              <.usage_bar
                :if={pool.active and pool.capacity_bytes > 0}
                id={"#{@id}-#{pool.name}-used"}
                label=""
                percent={100 * pool.allocation_bytes / pool.capacity_bytes}
                detail={"#{Format.bytes(pool.allocation_bytes)} of #{Format.bytes(pool.capacity_bytes)}"}
              />
              <span :if={!pool.active or pool.capacity_bytes == 0} class="text-base-content/65">-</span>
            </td>
            <td class="px-4 py-2 text-right tabular-nums">
              {if pool.active, do: pool.volume_count, else: "-"}
            </td>
            <td class="px-4 py-2 text-right">
              <.detail_toggle id={"#{@id}-#{pool.name}-toggle"} target={"#{@id}-#{pool.name}-detail"} />
            </td>
          </tr>
          <tr
            :for={pool <- @pools}
            id={"#{@id}-#{pool.name}-detail"}
            class="hidden bg-base-200/30"
          >
            <td colspan="9" class="px-4 py-3">
              <div
                :if={@manage and @agent_id}
                id={"#{@id}-#{dom_name(pool.name)}-actions"}
                class="mb-3 flex flex-wrap gap-2"
              >
                <.pool_button
                  :if={!pool.active}
                  id={"#{@id}-#{dom_name(pool.name)}-start"}
                  agent_id={@agent_id}
                  pool={pool.name}
                  op="start"
                >
                  Start
                </.pool_button>
                <.pool_button
                  :if={pool.active}
                  id={"#{@id}-#{dom_name(pool.name)}-stop"}
                  agent_id={@agent_id}
                  pool={pool.name}
                  op="stop"
                  confirm={pool_stop_warning(Map.get(@users, pool.name, []), pool.name)}
                >
                  Stop
                </.pool_button>
                <.pool_button
                  :if={pool.active}
                  id={"#{@id}-#{dom_name(pool.name)}-refresh"}
                  agent_id={@agent_id}
                  pool={pool.name}
                  op="refresh"
                >
                  Refresh
                </.pool_button>
                <.pool_button
                  :if={!pool.autostart}
                  id={"#{@id}-#{dom_name(pool.name)}-autostart-on"}
                  agent_id={@agent_id}
                  pool={pool.name}
                  op="autostart_on"
                >
                  Autostart on
                </.pool_button>
                <.pool_button
                  :if={pool.autostart}
                  id={"#{@id}-#{dom_name(pool.name)}-autostart-off"}
                  agent_id={@agent_id}
                  pool={pool.name}
                  op="autostart_off"
                >
                  Autostart off
                </.pool_button>
                <.pool_button
                  id={"#{@id}-#{dom_name(pool.name)}-delete"}
                  agent_id={@agent_id}
                  pool={pool.name}
                  op="delete"
                  danger
                  confirm={"Delete the pool #{pool.name}? Its volumes stay on disk."}
                >
                  Delete
                </.pool_button>
                <.pool_button
                  :if={pool.active}
                  id={"#{@id}-#{dom_name(pool.name)}-delete-volumes"}
                  agent_id={@agent_id}
                  pool={pool.name}
                  op="delete"
                  volumes
                  danger
                  confirm={"Delete the pool #{pool.name} AND every volume in it? This cannot be undone."}
                >
                  Delete with volumes
                </.pool_button>
              </div>
              <dl class="grid gap-x-6 gap-y-1 text-xs sm:grid-cols-2">
                <div>
                  <dt class="inline text-base-content/65">UUID:</dt><dd class="inline font-mono">
                    {blank(pool.uuid)}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">Defined:</dt><dd class="inline">
                    {if pool.persistent, do: "persistent", else: "transient"}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">Autostart:</dt><dd class="inline">
                    {if pool.autostart, do: "yes", else: "no"}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">Capacity:</dt><dd class="inline">
                    {Format.bytes(pool.capacity_bytes)}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">Allocated:</dt><dd class="inline">
                    {Format.bytes(pool.allocation_bytes)}
                  </dd>
                </div>
                <div>
                  <dt class="inline text-base-content/65">Available:</dt><dd class="inline">
                    {Format.bytes(max(pool.capacity_bytes - pool.allocation_bytes, 0))}
                  </dd>
                </div>
                <div class="sm:col-span-2">
                  <dt class="inline text-base-content/65">VMs with a disk here:</dt>
                  <dd class="inline">
                    <span :if={Map.get(@users, pool.name, []) == []}>none</span>
                    <span :for={vm <- Map.get(@users, pool.name, [])}>
                      <.link navigate={"/vms/#{vm.agent_id}/#{vm.uuid}"} class="hover:underline">{vm.name}</.link>{" "}
                    </span>
                  </dd>
                </div>
              </dl>
              <div :if={@agent_id} id={"#{@id}-#{pool.name}-volumes"} class="mt-3 text-xs">
                <div class="flex items-center gap-3">
                  <span class="font-semibold uppercase tracking-wide text-base-content/65">Volumes</span>
                  <button
                    :if={pool.active}
                    type="button"
                    id={"#{@id}-#{pool.name}-volumes-load"}
                    phx-click="volumes"
                    phx-value-agent={@agent_id}
                    phx-value-pool={pool.name}
                    class="rounded-md border border-base-300 px-2 py-0.5 hover:bg-base-200"
                  >
                    {if Map.get(@volumes, pool.name), do: "Refresh", else: "Show volumes"}
                  </button>
                  <span :if={!pool.active} class="text-base-content/65">The pool is not active.</span>
                  <span
                    :if={Map.get(@volumes, pool.name)}
                    id={"#{@id}-#{pool.name}-volumes-age"}
                    class="text-base-content/65"
                  >
                    as of {Format.ago(Map.get(@volumes, pool.name).reported_at, @now)}
                  </span>
                </div>
                <% report = Map.get(@volumes, pool.name) %>
                <p
                  :if={report && report.volumes == []}
                  id={"#{@id}-#{pool.name}-volumes-empty"}
                  class="mt-1 text-base-content/65"
                >
                  No volumes in this pool.
                </p>
                <p
                  :if={report && report.truncated}
                  id={"#{@id}-#{pool.name}-volumes-truncated"}
                  class="mt-1 text-warning"
                >
                  The pool has more volumes than are listed.
                </p>
                <table
                  :if={report && report.volumes != []}
                  id={"#{@id}-#{pool.name}-volumes-table"}
                  class="mt-2 w-full"
                >
                  <thead class="text-left uppercase text-base-content/65">
                    <tr>
                      <th class="py-1 pr-3">Name</th>
                      <th class="py-1 pr-3">Format</th>
                      <th class="py-1 pr-3">Used / defined</th>
                      <th class="py-1 pr-3">Used by</th>
                      <th class="py-1 text-right">Actions</th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-base-300">
                    <tr
                      :for={vol <- report.volumes}
                      id={"#{@id}-#{pool.name}-vol-#{dom_name(vol.name)}"}
                    >
                      <td class="py-1 pr-3 font-mono" title={vol.path}>{vol.name}</td>
                      <td class="py-1 pr-3">{blank(vol.format)}</td>
                      <td class="py-1 pr-3 tabular-nums">
                        {Format.bytes(vol.allocation_bytes)} / {Format.bytes(vol.capacity_bytes)}
                      </td>
                      <td class="py-1 pr-3">
                        <span :if={Map.get(@volume_users, vol.path, []) == []}>-</span>
                        <span :for={vm <- Map.get(@volume_users, vol.path, [])}>
                          <.link
                            navigate={"/vms/#{vm.agent_id}/#{vm.uuid}"}
                            class="hover:underline"
                          >{vm.name}</.link>{" "}
                        </span>
                      </td>
                      <td class="py-1 text-right">
                        <button
                          type="button"
                          id={"#{@id}-#{pool.name}-vol-#{dom_name(vol.name)}-more-toggle"}
                          phx-click={
                            JS.toggle(
                              to: "##{@id}-#{pool.name}-vol-#{dom_name(vol.name)}-more",
                              display: "table-row"
                            )
                          }
                          class="mr-1 rounded-md border border-base-300 px-2 py-0.5 hover:bg-base-200"
                        >
                          Resize or clone
                        </button>
                        <button
                          type="button"
                          id={"#{@id}-#{pool.name}-vol-#{dom_name(vol.name)}-delete"}
                          phx-click="delete_volume"
                          phx-value-agent={@agent_id}
                          phx-value-pool={pool.name}
                          phx-value-name={vol.name}
                          disabled={Map.get(@volume_users, vol.path, []) != []}
                          title={
                            if Map.get(@volume_users, vol.path, []) != [],
                              do: "A VM uses this volume."
                          }
                          data-confirm={"Delete the volume #{vol.name}? This cannot be undone."}
                          class="rounded-md border border-error/40 px-2 py-0.5 text-error hover:bg-error/10 disabled:cursor-not-allowed disabled:opacity-40"
                        >
                          Delete
                        </button>
                      </td>
                    </tr>
                    <tr
                      :for={vol <- report.volumes}
                      id={"#{@id}-#{pool.name}-vol-#{dom_name(vol.name)}-more"}
                      class="hidden"
                    >
                      <td colspan="5" class="pb-2">
                        <.form
                          for={to_form(%{}, as: :volume)}
                          id={"#{@id}-#{pool.name}-vol-#{dom_name(vol.name)}-resize-form"}
                          phx-submit="volume_resize"
                          class="flex flex-wrap items-end gap-2"
                        >
                          <input type="hidden" name="volume[agent]" value={@agent_id} />
                          <input type="hidden" name="volume[pool]" value={pool.name} />
                          <input type="hidden" name="volume[name]" value={vol.name} />
                          <label>
                            Grow to (GiB)
                            <input
                              type="number"
                              min="1"
                              name="volume[size_gb]"
                              class="mt-1 block w-24 rounded-md border border-base-300 bg-base-100 px-2 py-1"
                            />
                          </label>
                          <button
                            type="submit"
                            class="rounded-md border border-primary/40 px-2 py-1 text-primary hover:bg-primary/10"
                          >Resize</button>
                        </.form>
                        <.form
                          for={to_form(%{}, as: :volume)}
                          id={"#{@id}-#{pool.name}-vol-#{dom_name(vol.name)}-clone-form"}
                          phx-submit="volume_clone"
                          class="mt-2 flex flex-wrap items-end gap-2"
                        >
                          <input type="hidden" name="volume[agent]" value={@agent_id} />
                          <input type="hidden" name="volume[pool]" value={pool.name} />
                          <input type="hidden" name="volume[name]" value={vol.name} />
                          <label>
                            Clone as
                            <input
                              type="text"
                              name="volume[new_name]"
                              autocomplete="off"
                              class="mt-1 block w-48 rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono"
                            />
                          </label>
                          <label>
                            Format (converts)
                            <select
                              name="volume[format]"
                              class="mt-1 block rounded-md border border-base-300 bg-base-100 px-2 py-1"
                            >
                              <option value="">same</option>
                              <option :for={f <- @formats} value={f}>{f}</option>
                            </select>
                          </label>
                          <button
                            type="submit"
                            class="rounded-md border border-primary/40 px-2 py-1 text-primary hover:bg-primary/10"
                          >Clone</button>
                        </.form>
                        <p class="mt-1 text-base-content/65">
                          A volume can only grow. A volume a running VM writes cannot be cloned.
                        </p>
                      </td>
                    </tr>
                  </tbody>
                </table>
                <details
                  :if={report}
                  phx-mounted={JS.ignore_attributes(["open"])}
                  id={"#{@id}-#{pool.name}-volume-new"}
                  class="mt-3 rounded-lg border border-base-300 p-2"
                >
                  <summary class="cursor-pointer font-medium">New volume</summary>
                  <.form
                    for={to_form(%{}, as: :volume)}
                    id={"#{@id}-#{pool.name}-volume-new-form"}
                    phx-submit="volume_create"
                    class="mt-2 flex flex-wrap items-end gap-2"
                  >
                    <input type="hidden" name="volume[agent]" value={@agent_id} />
                    <input type="hidden" name="volume[pool]" value={pool.name} />
                    <label>
                      Name
                      <input
                        type="text"
                        name="volume[name]"
                        autocomplete="off"
                        placeholder="data.qcow2"
                        class="mt-1 block w-48 rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono"
                      />
                    </label>
                    <label>
                      Size (GiB)
                      <input
                        type="number"
                        min="1"
                        name="volume[size_gb]"
                        class="mt-1 block w-24 rounded-md border border-base-300 bg-base-100 px-2 py-1"
                      />
                    </label>
                    <label>
                      Format
                      <select
                        name="volume[format]"
                        class="mt-1 block rounded-md border border-base-300 bg-base-100 px-2 py-1"
                      >
                        <option :for={f <- @formats} value={f}>{f}</option>
                      </select>
                    </label>
                    <button
                      type="submit"
                      id={"#{@id}-#{pool.name}-volume-new-submit"}
                      class="rounded-md border border-primary bg-primary px-3 py-1 text-primary-content"
                    >Create</button>
                  </.form>
                </details>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :disks, :list, required: true

  def disks_table(assigns) do
    ~H"""
    <.empty_state :if={@disks == []} id={"#{@id}-empty"} message="No disks." />
    <div :if={@disks != []} class="overflow-x-auto rounded-xl border border-base-300">
      <table class="w-full text-sm" id={@id}>
        <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
          <tr>
            <th class="px-4 py-2">Target</th>
            <th class="px-4 py-2">Device</th>
            <th class="px-4 py-2">Bus</th>
            <th class="px-4 py-2">Format</th>
            <th class="px-4 py-2">Source</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-base-300">
          <tr :for={disk <- @disks} id={"#{@id}-#{disk.target}"}>
            <td class="px-4 py-2 font-mono text-xs">{blank(disk.target)}</td>
            <td class="px-4 py-2">
              {disk.device}<span :if={disk.readonly?} class="text-base-content/65"> (read-only)</span>
            </td>
            <td class="px-4 py-2">{blank(disk.bus)}</td>
            <td class="px-4 py-2">{blank(disk.format)}</td>
            <td class="px-4 py-2 font-mono text-xs break-all">{blank(disk.source, "empty")}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :interfaces, :list, required: true
  # With `manage` each row has the NIC buttons (events "nic" and "nic_edit") and the table is
  # followed by the add form (event "nic_add"). The VM page sets it for a VM whose host is up.
  attr :manage, :boolean, default: false
  attr :add_form, :any, default: nil, doc: "a `to_form/2` of the NIC params, named `nic`"
  # The IP addresses found for the VM (`Svmm.Agents.VmAddresses.get/3`), shown by MAC.
  attr :addresses, :list, default: []
  # What the host offers (`Svmm.NicSources`, or `:unknown`): shown as suggestions for the source.
  attr :sources, :any, default: :unknown

  def interfaces_table(assigns) do
    ~H"""
    <.empty_state :if={@interfaces == []} id={"#{@id}-empty"} message="No network interfaces." />
    <div :if={@interfaces != []} class="overflow-x-auto rounded-xl border border-base-300">
      <table class="w-full text-sm" id={@id}>
        <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
          <tr>
            <th class="px-4 py-2">Type</th>
            <th class="px-4 py-2">Connected to</th>
            <th class="px-4 py-2">Model</th>
            <th class="px-4 py-2">MAC</th>
            <th class="px-4 py-2">Link</th>
            <th class="px-4 py-2">IP address</th>
            <th class="px-4 py-2">Host device</th>
            <th :if={@manage} class="px-4 py-2"><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody class="divide-y divide-base-300">
          <%= for {nic, i} <- Enum.with_index(@interfaces) do %>
            <tr id={"#{@id}-#{i}"}>
              <td class="px-4 py-2">{nic.type}</td>
              <td class="px-4 py-2">{blank(nic.source)}</td>
              <td class="px-4 py-2">{blank(nic.model)}</td>
              <td class="px-4 py-2 font-mono text-xs">{blank(nic.mac)}</td>
              <td class="px-4 py-2 text-xs" id={"#{@id}-#{i}-ips"}>
                <.guest_addresses addresses={addresses_of(@addresses, nic.mac)} />
              </td>
              <td class="px-4 py-2">{if nic.link == "down", do: "unplugged", else: "plugged"}</td>
              <td class="px-4 py-2 font-mono text-xs">{blank(nic.target)}</td>
              <td :if={@manage} class="px-4 py-2">
                <div class="flex flex-wrap justify-end gap-2">
                  <button
                    type="button"
                    id={"#{@id}-#{i}-link"}
                    phx-click="nic"
                    phx-value-op={if nic.link == "down", do: "plug", else: "unplug"}
                    phx-value-mac={nic.mac}
                    class="rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
                  >
                    {if nic.link == "down", do: "Plug", else: "Unplug"}
                  </button>
                  <button
                    type="button"
                    id={"#{@id}-#{i}-edit-toggle"}
                    phx-click={JS.toggle(to: "##{@id}-#{i}-edit", display: "table-row")}
                    class="rounded-md border border-base-300 px-2 py-0.5 text-xs hover:bg-base-200"
                  >
                    Edit
                  </button>
                  <button
                    type="button"
                    id={"#{@id}-#{i}-remove"}
                    phx-click="nic"
                    phx-value-op="remove"
                    phx-value-mac={nic.mac}
                    data-confirm={"Remove the interface #{nic.mac}? The guest loses this network card."}
                    class="rounded-md border border-error/40 px-2 py-0.5 text-xs text-error hover:bg-error/10"
                  >
                    Remove
                  </button>
                </div>
              </td>
            </tr>
            <tr :if={@manage} id={"#{@id}-#{i}-edit"} class="hidden bg-base-200/30">
              <td colspan="7" class="px-4 py-3">
                <.form
                  for={
                    to_form(
                      %{
                        "mac" => nic.mac,
                        "type" => edit_type(nic),
                        "source" => nic.source,
                        "model" => nic.model,
                        "new_mac" => ""
                      },
                      as: :nic
                    )
                  }
                  id={"#{@id}-#{i}-edit-form"}
                  phx-submit="nic_edit"
                  class="flex flex-wrap items-end gap-3"
                >
                  <input type="hidden" name="nic[mac]" value={nic.mac} />
                  <.nic_fields id={"#{@id}-#{i}-edit"} nic={nic} sources={@sources} />
                  <label class="text-xs">
                    New MAC (VM shut off)
                    <input
                      type="text"
                      name="nic[new_mac]"
                      id={"#{@id}-#{i}-edit-new-mac"}
                      autocomplete="off"
                      placeholder="unchanged"
                      class="mt-1 block w-44 rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono text-xs"
                    />
                  </label>
                  <button
                    type="submit"
                    id={"#{@id}-#{i}-edit-submit"}
                    class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
                  >
                    Save
                  </button>
                  <p class="basis-full text-xs text-base-content/65">
                    Changes the saved definition; they apply the next time the VM starts.
                  </p>
                </.form>
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    <details
      :if={@manage and @add_form}
      phx-mounted={JS.ignore_attributes(["open"])}
      id={"#{@id}-add"}
      class="mt-3 rounded-xl border border-base-300 p-3"
    >
      <summary class="cursor-pointer text-sm font-medium">Add an interface</summary>
      <.form
        for={@add_form}
        id={"#{@id}-add-form"}
        phx-submit="nic_add"
        class="mt-3 flex flex-wrap items-end gap-3"
      >
        <.nic_fields
          id={"#{@id}-add"}
          nic={%{type: "network", source: "", model: "virtio"}}
          sources={@sources}
        />
        <label class="text-xs">
          MAC (empty: generated)
          <input
            type="text"
            name="nic[mac]"
            id={"#{@id}-add-mac"}
            autocomplete="off"
            class="mt-1 block w-44 rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono text-xs"
          />
        </label>
        <button
          type="submit"
          id={"#{@id}-add-submit"}
          class="rounded-md border border-primary bg-primary px-3 py-1 text-sm text-primary-content"
        >
          Add interface
        </button>
        <p class="basis-full text-xs text-base-content/65">
          Applies to the running VM and to its saved definition. A user-mode interface needs a
          session connection.
        </p>
      </.form>
    </details>
    """
  end

  attr :id, :string, required: true
  attr :nic, :map, required: true
  attr :sources, :any, default: :unknown

  defp nic_fields(assigns) do
    ~H"""
    <label class="text-xs">
      Type
      <select
        name="nic[type]"
        id={"#{@id}-type"}
        class="mt-1 block rounded-md border border-base-300 bg-base-100 px-2 py-1 text-xs"
      >
        <option
          :for={t <- ["network", "bridge", "user"]}
          value={t}
          selected={t == edit_type(@nic)}
        >
          {t}
        </option>
      </select>
    </label>
    <label class="text-xs">
      Network or bridge
      <input
        type="text"
        name="nic[source]"
        id={"#{@id}-source"}
        list={@sources != :unknown && "#{@id}-sources"}
        value={@nic.source}
        autocomplete="off"
        placeholder="default"
        class="mt-1 block w-40 rounded-md border border-base-300 bg-base-100 px-2 py-1 font-mono text-xs"
      />
    </label>
    <datalist :if={@sources != :unknown} id={"#{@id}-sources"}>
      <option :for={n <- @sources.networks} value={n}>network</option>
      <option :for={b <- @sources.bridges} value={b}>bridge</option>
    </datalist>
    <label class="text-xs">
      Model
      <select
        name="nic[model]"
        id={"#{@id}-model"}
        class="mt-1 block rounded-md border border-base-300 bg-base-100 px-2 py-1 text-xs"
      >
        <option
          :for={m <- ["virtio", "e1000", "e1000e", "rtl8139"]}
          value={m}
          selected={m == ((@nic.model != "" && @nic.model) || "virtio")}
        >
          {m}
        </option>
      </select>
    </label>
    """
  end

  # The addresses of the interface with this MAC.
  defp addresses_of(interfaces, mac) when is_binary(mac) do
    mac = String.downcase(mac)

    Enum.flat_map(interfaces, fn i ->
      if String.downcase(i.mac) == mac, do: i.addresses, else: []
    end)
  end

  defp addresses_of(_interfaces, _mac), do: []

  attr :addresses, :list, required: true

  defp guest_addresses(assigns) do
    ~H"""
    <span :if={@addresses == []} class="text-base-content/65">-</span>
    <div :for={a <- @addresses} class="font-mono">
      {a.ip}<span :if={a.prefix > 0}>/{a.prefix}</span>
      <span
        class="ml-1 font-sans text-base-content/65"
        title={source_title(a.source)}
      >
        {source_label(a.source)}
      </span>
    </div>
    """
  end

  defp source_label("agent"), do: "guest agent"
  defp source_label("lease"), do: "DHCP lease"
  defp source_label("arp"), do: "ARP"
  defp source_label(other), do: other

  defp source_title("agent"), do: "Reported by the guest agent inside the VM"
  defp source_title("lease"), do: "From the DHCP lease of the libvirt network"
  defp source_title("arp"), do: "Seen in the host's ARP table: no netmask known"
  defp source_title(_), do: ""

  attr :id, :string, required: true
  attr :interfaces, :list, required: true

  @doc "The network interfaces of the host itself: physical, bridge, bond, VLAN, virtual."
  def host_interfaces_table(assigns) do
    ~H"""
    <.empty_state :if={@interfaces == []} id={"#{@id}-empty"} message="No interfaces reported." />
    <div :if={@interfaces != []} class="overflow-x-auto rounded-xl border border-base-300">
      <table class="w-full text-sm" id={@id}>
        <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
          <tr>
            <th class="px-4 py-2">Name</th>
            <th class="px-4 py-2">Kind</th>
            <th class="px-4 py-2">Link</th>
            <th class="px-4 py-2">Speed</th>
            <th class="px-4 py-2">MTU</th>
            <th class="px-4 py-2">MAC</th>
            <th class="px-4 py-2">Addresses</th>
            <th class="px-4 py-2">Port of</th>
            <th class="px-4 py-2">Driver</th>
            <th class="px-4 py-2">Assignable</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-base-300">
          <tr :for={i <- @interfaces} id={"#{@id}-#{dom_name(i.name)}"}>
            <td class="px-4 py-2 font-medium">{i.name}</td>
            <td class="px-4 py-2">{i.kind}</td>
            <td class="px-4 py-2">
              <span class={if i.link_up, do: "text-success", else: "text-base-content/65"}>
                {if i.link_up, do: "up", else: "down"}
              </span>
            </td>
            <td class="px-4 py-2">{speed(i.speed_mbps)}</td>
            <td class="px-4 py-2">{blank(positive_or_nil(i.mtu))}</td>
            <td class="px-4 py-2 font-mono text-xs">{blank(i.mac)}</td>
            <td class="px-4 py-2 font-mono text-xs">
              <span :if={i.addresses == []} class="text-base-content/65">-</span>
              <div :for={a <- i.addresses}>{a}</div>
            </td>
            <td class="px-4 py-2">{blank(i.master)}</td>
            <td class="px-4 py-2">{blank(i.driver)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp speed(mbps) when is_integer(mbps) and mbps >= 1000 and rem(mbps, 1000) == 0,
    do: "#{div(mbps, 1000)} Gbit/s"

  defp speed(mbps) when is_integer(mbps) and mbps > 0, do: "#{mbps} Mbit/s"
  defp speed(_), do: "-"

  defp positive_or_nil(n) when is_integer(n) and n > 0, do: n
  defp positive_or_nil(_), do: nil

  attr :id, :string, required: true
  attr :devices, :list, required: true

  @doc """
  The PCI devices of the host, with the IOMMU group they must be assigned in and the driver
  that holds them. A device is shown as taken by the host unless `vfio-pci` (or no driver)
  has it.
  """
  def node_devices_table(assigns) do
    ~H"""
    <.empty_state :if={@devices == []} id={"#{@id}-empty"} message="No PCI devices reported." />
    <div :if={@devices != []} class="overflow-x-auto rounded-xl border border-base-300">
      <table class="w-full text-sm" id={@id}>
        <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
          <tr>
            <th class="px-4 py-2">Address</th>
            <th class="px-4 py-2">Device</th>
            <th class="px-4 py-2">Class</th>
            <th class="px-4 py-2">IOMMU group</th>
            <th class="px-4 py-2">NUMA</th>
            <th class="px-4 py-2">Driver</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-base-300">
          <tr :for={d <- @devices} id={"#{@id}-#{dom_name(d.address)}"}>
            <td class="px-4 py-2 font-mono text-xs">{d.address}</td>
            <td class="px-4 py-2">
              {blank(d.product, d.product_id)}
              <span class="block text-xs text-base-content/65">
                {blank(d.vendor, d.vendor_id)} &middot; {d.vendor_id}:{d.product_id}
              </span>
            </td>
            <td class="px-4 py-2 font-mono text-xs">{blank(d.class)}</td>
            <td class="px-4 py-2">{if d.iommu_group >= 0, do: d.iommu_group, else: "-"}</td>
            <td class="px-4 py-2">{if d.numa_node >= 0, do: d.numa_node, else: "-"}</td>
            <td class="px-4 py-2">
              <span class={if d.driver == "vfio-pci", do: "text-success"}>{blank(d.driver, "none")}</span>
            </td>
            <td class="px-4 py-2" id={"#{@id}-#{dom_name(d.address)}-assignable"}>
              <span :if={Map.get(d, :assignable) == true} class="text-success">yes</span>
              <span :if={Map.get(d, :assignable) == false} class="text-warning">
                no<span class="block text-xs text-base-content/65">{Map.get(d, :assignable_reason)}</span>
              </span>
              <span :if={Map.get(d, :assignable) == nil} class="text-base-content/65">unknown</span>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :id, :string, required: true

  attr :topology, :map,
    required: true,
    doc: "`HostResources` `topology`: CPU, NUMA cells, huge pages"

  @doc "CPU layout, memory, NUMA cells and huge pages of a host."
  def host_topology(assigns) do
    ~H"""
    <div id={@id}>
      <dl class="grid gap-x-6 gap-y-1 text-sm sm:grid-cols-2">
        <div id={"#{@id}-cpu"}>
          <dt class="inline text-base-content/65">CPU:</dt>
          <dd class="inline">
            {@topology.sockets} socket(s) &times; {@topology.cores_per_socket} core(s) &times; {@topology.threads_per_core} thread(s)
            <span :if={@topology.cpu_mhz > 0} class="text-base-content/65">
              at {@topology.cpu_mhz} MHz
            </span>
          </dd>
        </div>
        <div id={"#{@id}-memory"}>
          <dt class="inline text-base-content/65">Memory:</dt>
          <dd class="inline">{Format.bytes(@topology.memory_bytes)}</dd>
        </div>
        <div :if={@topology.hugepages != []} id={"#{@id}-hugepages"}>
          <dt class="inline text-base-content/65">Huge pages:</dt>
          <dd class="inline">{hugepages_text(@topology.hugepages)}</dd>
        </div>
      </dl>
      <div
        :if={@topology.numa_cells != []}
        class="mt-3 overflow-x-auto rounded-xl border border-base-300"
      >
        <table class="w-full text-sm" id={"#{@id}-numa"}>
          <thead class="bg-base-200/60 text-left text-xs uppercase text-base-content/65">
            <tr>
              <th class="px-4 py-2">NUMA cell</th>
              <th class="px-4 py-2">CPUs</th>
              <th class="px-4 py-2 text-right">Memory</th>
              <th class="px-4 py-2 text-right">Free</th>
              <th class="px-4 py-2">Huge pages</th>
              <th class="px-4 py-2">Distances</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-base-300">
            <tr :for={cell <- @topology.numa_cells} id={"#{@id}-cell-#{cell.id}"}>
              <td class="px-4 py-2">{cell.id}</td>
              <td class="px-4 py-2 font-mono text-xs">{cpu_ranges(cell.cpus)}</td>
              <td class="px-4 py-2 text-right tabular-nums">{Format.bytes(cell.memory_bytes)}</td>
              <td class="px-4 py-2 text-right tabular-nums">{Format.bytes(cell.free_bytes)}</td>
              <td class="px-4 py-2 text-xs">{hugepages_text(cell.hugepages)}</td>
              <td class="px-4 py-2 font-mono text-xs">{Enum.join(cell.distances, " ")}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  # "2 MiB: 10 of 64 free, 1 GiB: 2 of 4 free"
  defp hugepages_text([]), do: "-"

  defp hugepages_text(pages) do
    Enum.map_join(pages, ", ", fn p ->
      "#{Format.bytes(p.size_kib * 1024)}: #{p.free} of #{p.total} free"
    end)
  end

  # [0, 1, 2, 3, 8] -> "0-3, 8"
  defp cpu_ranges([]), do: "-"

  defp cpu_ranges(cpus) do
    cpus
    |> Enum.sort()
    |> Enum.chunk_while(
      nil,
      fn
        n, nil -> {:cont, {n, n}}
        n, {from, to} when n == to + 1 -> {:cont, {from, n}}
        n, range -> {:cont, range, {n, n}}
      end,
      fn range -> {:cont, range, nil} end
    )
    |> Enum.map_join(", ", fn
      {a, a} -> Integer.to_string(a)
      {a, b} -> "#{a}-#{b}"
    end)
  end

  defp edit_type(%{type: type}) when type in ["network", "bridge", "user"], do: type
  defp edit_type(_nic), do: "network"

  attr :active, :boolean, required: true
  attr :autostart, :boolean, default: false

  defp active_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center gap-1 text-xs font-medium",
      if(@active, do: "text-success", else: "text-base-content/65")
    ]}>
      <.icon
        name={if @active, do: "hero-check-circle-micro", else: "hero-minus-circle-micro"}
        class="size-3.5"
      />
      {if @active, do: "active", else: "inactive"}
    </span>
    <span :if={@autostart} class="ml-1 text-xs text-base-content/65">autostart</span>
    """
  end

  defp blank(value, default \\ "-")
  defp blank(value, default) when value in [nil, ""], do: default
  defp blank(value, _default), do: value
end
