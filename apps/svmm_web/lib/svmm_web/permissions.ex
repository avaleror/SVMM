defmodule SvmmWeb.Permissions do
  @moduledoc """
  Who may open which page and send which event in the web UI. One table, so the whole
  authorization of the UI can be read in one place (the REST API checks the same
  `Svmm.Auth.Policy` permissions, per endpoint).

    * a **page** needs a permission to open (`:view` for everybody, `:admin` for the user
      pages and the infrastructure page);
    * an **event** (a button or form) is, by default, a change and needs `:operate`. The
      events listed in `@open_events` need only what the page needs (a viewer can open a
      console, filter and sort). The events in `@admin_events` need `:admin`;
    * a changing event is recorded in the audit trail (`Svmm.Audit`) as `ui.<page>.<event>`,
      with only the safe values of its parameters (never a password, a secret or an XML).
  """
  alias Svmm.Auth.Policy

  @pages %{
    SvmmWeb.OverviewLive => :read,
    SvmmWeb.ServerLive => :admin,
    SvmmWeb.SecurityLive => :admin,
    SvmmWeb.AboutLive => :view,
    SvmmWeb.AccountLive.Tokens => :view,
    SvmmWeb.AccountLive.Password => :view,
    SvmmWeb.UserLive.Index => :admin,
    SvmmWeb.ClusterLive.Index => :read,
    SvmmWeb.ClusterLive.Show => :read,
    SvmmWeb.HostLive.Index => :read,
    SvmmWeb.HostLive.Show => :read,
    SvmmWeb.NetworkLive.Index => :read,
    SvmmWeb.StorageLive.Index => :read,
    SvmmWeb.VmLive.Index => :view,
    SvmmWeb.VmLive.New => :manage,
    SvmmWeb.VmLive.Show => :view,
    SvmmWeb.VmLive.Console => :view
  }

  @open_events %{
    SvmmWeb.VmLive.Index => :all,
    SvmmWeb.HostLive.Index => :all,
    SvmmWeb.NetworkLive.Index => :all,
    SvmmWeb.StorageLive.Index => :all,
    SvmmWeb.SecurityLive => ~w(filter refresh),
    SvmmWeb.VmLive.Show => ~w(open_console close_console console_ended),
    SvmmWeb.VmLive.Console => :all,
    SvmmWeb.AccountLive.Tokens => :all,
    SvmmWeb.AccountLive.Password => :all
  }

  @admin_events %{
    SvmmWeb.ClusterLive.Show => ~w(move_to_default image_download set_vhostmd),
    SvmmWeb.ClusterLive.Index => ~w(create edit cancel_edit rename delete),
    # Hand-written domain XML can attach host disks and directories to a VM.
    SvmmWeb.VmLive.Show => ~w(save_xml),
    SvmmWeb.HostLive.Show =>
      ~w(assign image_download create_pool fencing_save fencing_remove fencing_status fencing_power),
    SvmmWeb.UserLive.Index => :all
  }

  # Events that change nothing: not worth an audit entry.
  @quiet ~w(validate filter sort tab edit cancel_edit ask_unlock cancel_unlock ask_delete
            cancel_delete ask_settings cancel_settings edit_xml close_console console_ended)

  # Pages that write their own, more precise, audit entries.
  @self_audited [SvmmWeb.AccountLive.Tokens, SvmmWeb.AccountLive.Password, SvmmWeb.UserLive.Index]

  # Parameters that are safe to keep in the audit trail.
  @safe_keys ~w(uuid agent agent_id name op pool mac target username id role action type source size_bytes format kind address system)

  @doc "The permission a page needs, or `nil` for a page this table does not know."
  @spec page(module()) :: atom() | nil
  def page(view), do: Map.get(@pages, view)

  @doc "Whether the principal may open the page."
  @spec page_allowed?(Policy.principal(), module()) :: boolean()
  def page_allowed?(principal, view) do
    case page(view) do
      nil -> false
      permission -> Policy.allowed?(principal, permission)
    end
  end

  @doc "The permission an event needs."
  @spec event_permission(module(), String.t(), map()) :: atom()
  def event_permission(view, event, params \\ %{}) do
    cond do
      listed?(@admin_events, view, event) -> :admin
      # A storage pool, with the files in it, is deleted by an administrator.
      view == SvmmWeb.HostLive.Show and event == "pool" and params["op"] == "delete" -> :admin
      listed?(@open_events, view, event) -> Map.fetch!(@pages, view)
      true -> :operate
    end
  end

  @doc "Whether the principal may send `event` on `view`."
  @spec event_allowed?(Policy.principal(), module(), String.t(), map()) :: boolean()
  def event_allowed?(principal, view, event, params \\ %{}),
    do: Policy.allowed?(principal, event_permission(view, event, params))

  @doc "Whether the event is recorded in the audit trail."
  @spec audited?(module(), String.t()) :: boolean()
  def audited?(view, event), do: view not in @self_audited and event not in @quiet

  @doc "The audit action name of an event, for example `ui.vm.show.nic_add`."
  @spec action(module(), String.t()) :: String.t()
  def action(view, event) do
    page =
      view
      |> Module.split()
      |> Enum.drop(1)
      |> Enum.map_join(".", fn part ->
        part |> String.replace_suffix("Live", "") |> Macro.underscore()
      end)
      |> String.replace_prefix(".", "")

    "ui.#{page}.#{event}"
  end

  @doc "The values of the event parameters that may go in the audit trail."
  @spec safe_detail(String.t(), map()) :: map()
  def safe_detail(event, params) when is_map(params) do
    params
    |> Enum.flat_map(fn
      {_key, %{} = nested} -> Map.to_list(nested)
      pair -> [pair]
    end)
    |> Enum.filter(fn {key, value} -> key in @safe_keys and is_binary(value) end)
    |> Map.new(fn
      # The address of a controller may have a password in it. The event is recorded before its
      # parameters are checked, so their shape is not known here.
      {"address", value} when event == "fencing_save" ->
        {"address", Svmm.Fencing.Address.for_audit(value)}

      {key, value} ->
        {key, String.slice(value, 0, 120)}
    end)
  end

  def safe_detail(_event, _params), do: %{}

  defp listed?(table, view, event) do
    case Map.get(table, view) do
      :all -> true
      nil -> false
      events -> event in events
    end
  end
end
