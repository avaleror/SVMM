defmodule SvmmWeb.PermissionsTest do
  use ExUnit.Case, async: true

  alias SvmmWeb.Permissions

  test "events that need an administrator are told apart from the ones an operator may send" do
    # A hand-sent event is stopped by its handler, and the audit trail must say denied, not ok.
    for event <- ~w(move_to_default image_download) do
      assert Permissions.event_permission(SvmmWeb.ClusterLive.Show, event) == :admin,
             "#{event} must need an administrator"
    end

    assert Permissions.event_permission(SvmmWeb.HostLive.Show, "image_download") == :admin
    assert Permissions.event_permission(SvmmWeb.ClusterLive.Show, "adopt_all") == :operate
  end
end
