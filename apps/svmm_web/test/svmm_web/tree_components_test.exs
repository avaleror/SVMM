defmodule SvmmWeb.TreeComponentsTest do
  use SvmmWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  alias SvmmWeb.TreeComponents

  describe "hierarchy_tree/1" do
    test "renders empty tree placeholder when no clusters or hosts exist" do
      assigns = %{
        clusters: [],
        unassigned_hosts: [],
        current_selection: nil
      }

      html = render_component(&TreeComponents.hierarchy_tree/1, assigns)
      assert html =~ "tree-sidebar"
      assert html =~ "No clusters or hosts yet"
    end

    test "renders clusters, member hosts, and VMs with status badges" do
      clusters = [
        %{
          id: "c-prod",
          name: "Production",
          hosts: [
            %{
              uuid: "h-01",
              hostname: "node-01.infra",
              alive?: true,
              vms: [
                %{
                  uuid: "vm-100",
                  agent_id: "agent-01",
                  name: "sap-db",
                  effective_state: :running
                },
                %{
                  uuid: "vm-101",
                  agent_id: "agent-01",
                  name: "sap-app",
                  effective_state: :shutoff
                }
              ]
            }
          ]
        }
      ]

      unassigned_hosts = [
        %{
          uuid: "h-02",
          hostname: "staging-spare",
          alive?: false,
          vms: []
        }
      ]

      assigns = %{
        clusters: clusters,
        unassigned_hosts: unassigned_hosts,
        current_selection: %{type: :vm, id: "vm-100"}
      }

      html = render_component(&TreeComponents.hierarchy_tree/1, assigns)

      assert html =~ "Production"
      assert html =~ "node-01.infra"
      assert html =~ "sap-db"
      assert html =~ "sap-app"
      assert html =~ "staging-spare"
      assert html =~ ~s(id="tree-cluster-c-prod")
      assert html =~ ~s(id="tree-host-h-01")
      assert html =~ ~s(id="tree-vm-vm-100")
      assert html =~ ~s(data-selected="true")
    end
  end
end
