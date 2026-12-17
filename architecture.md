# Architecture Decisions

## Collapsible Hierarchy Tree and Navigation Modernization

### Decision Date
2026-12-17

### Context
SVMM represents a physical and virtual compute hierarchy:
- **Cluster** contains 0..n **Hosts**
- **Host** executes 0..n **VMs**
- **Networks** and **Storage** are cross-cutting fabrics (configured per host, shared among VMs/hosts, defining VM communication visibility).
- **System / Control Plane** holds SVMM server internal health (EKV store, gRPC streams, nodes, tokens).

The current web interface used flat horizontal navigation tabs (`Overview | Clusters | Hosts | VMs | Users | Infrastructure`), which flattened this natural hierarchy and forced users to navigate through disconnected tables.

### Decision
1. **Collapsible Left Sidebar Tree**:
   - Provide a persistent, collapsible tree component (`<SvmmWeb.TreeComponents.hierarchy_tree>`) in the main application shell.
   - The tree displays:
     - Clusters (with host count, VM count)
     - Hosts belonging to each cluster (with liveness indicator `alive?`, CPU, memory)
     - VMs executing on each host (with power state badge: running, shutoff, paused, crashed)
     - Unassigned hosts in a dedicated collapsible branch.
   - Expand/collapse state is persisted in client localStorage via a colocated JS Hook (`.SidebarToggle` / `.TreeToggle`).
   - Active tree node highlights the current context (Cluster, Host, or VM) based on route assigns.
2. **Distinct Top-Level Navigation Tabs**:
   - `Inventory` (Compute/Overview)
   - `Networks` (Future network visibility matrix + SVG topology)
   - `Storage` (Future shared/local pools + volume manager)
   - `Users` (Admin only)
   - `Control Plane` (Internal SVMM cluster, EKV, gRPC health)
3. **Context-Aware Preselection**:
   - Actions like "Create VM", "Add Storage Pool", or "Create Network" inherit the currently selected host/cluster as preselected defaults without locking the dropdowns.

### Consequences
- **Positive**:
  - Direct 1-click drill-down to any VM, host, or cluster without back-and-forth tabular navigation.
  - Clear mental model matching the libvirt hypervisor physical and virtual layout.
  - Preserves full responsiveness by allowing the tree sidebar to collapse to an icon rail or toggle off.
- **Negative / Constraints**:
  - Layout width: Content area needs responsive flex/grid wrappers (`lg:grid-cols-[auto_1fr]`).
  - Tree subscriptions: Updates to `"agents"` topic and `Commands.topic()` must keep tree state updated in real-time without flickering.

### Implementation Rules
- Must use standard LiveView components and Tailwind CSS.
- No heavy external JS libraries; use colocated hooks for client-side expand/collapse toggles if needed.
- Follow TDD: write tests for tree rendering and selection state first.
