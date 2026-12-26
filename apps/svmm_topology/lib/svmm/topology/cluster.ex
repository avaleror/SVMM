defmodule Svmm.Topology.Cluster do
  @moduledoc """
  An operator-defined group of hosts.

  `require_vhostmd` says whether every host of the cluster must have vhostmd working (SAP needs
  it to read host metrics). It is on unless the cluster was made without it. A cluster stored
  before the field existed has no such key and counts as on: read it with
  `Svmm.Topology.require_vhostmd?/1`.
  """
  @enforce_keys [:id, :name]
  defstruct [:id, :name, :created_at, require_vhostmd: true]

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          created_at: DateTime.t() | nil,
          require_vhostmd: boolean()
        }
end
