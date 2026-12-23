defmodule SvmmWeb.AboutLive do
  @moduledoc "About SVMM: the license, the components it is built from and the project links."
  use SvmmWeb, :live_view

  @links [
    {"SVMM, the control plane", "https://github.com/virtmm/SVMM"},
    {"svmm-agent, the compute node agent", "https://github.com/virtmm/svmm-agent"},
    {"svmm-proto, the wire contract", "https://github.com/virtmm/svmm-proto"}
  ]

  # {label, what it does, the OTP application whose version is shown (nil: no version)}
  @components [
    {"Elixir", "Language of the control plane", :elixir},
    {"Erlang/OTP", "Runtime, clustering and distribution", nil},
    {"Phoenix", "Web framework and REST API", :phoenix},
    {"Phoenix LiveView", "Real-time user interface", :phoenix_live_view},
    {"EKV", "Distributed, durable key-value store (SQLite)", :ekv},
    {"gRPC for Elixir", "Transport to the agents", :grpc},
    {"Protocol Buffers", "Wire format of the agent messages", :protobuf},
    {"CloudEvents", "Envelope of every agent message", nil},
    {"libvirt and QEMU/KVM", "Hypervisor, driven by the agent on each host", nil},
    {"noVNC and xterm.js", "Graphical and serial consoles in the browser", nil}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "About")
     |> assign(:server_version, Svmm.Version.server())
     |> assign(:links, @links)
     |> assign(:components, Enum.map(@components, &component/1))}
  end

  defp component({label, purpose, app}) do
    %{label: label, purpose: purpose, version: version(label, app)}
  end

  defp version("Erlang/OTP", _), do: System.otp_release()
  defp version(_label, nil), do: nil

  defp version(_label, app) do
    case Application.spec(app, :vsn) do
      nil -> nil
      vsn -> to_string(vsn)
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} active={:about}>
      <.page_header title="About SVMM" subtitle="Simple Virtual Machine Manager" />

      <section class="space-y-2" aria-label="Version and license">
        <p id="about-version">Version <span class="font-mono">{@server_version}</span></p>
        <p id="about-license">
          SVMM is open source software, released under the <a
            class="underline"
            href="https://www.apache.org/licenses/LICENSE-2.0"
            target="_blank"
            rel="noopener noreferrer"
          >
            Apache License 2.0
          </a>.
        </p>
      </section>

      <section class="mt-8" aria-label="Project">
        <h2 class="mb-2 text-lg font-semibold">Project</h2>
        <ul id="about-links" class="list-disc space-y-1 pl-5">
          <li :for={{label, url} <- @links}>
            <a class="underline" href={url} target="_blank" rel="noopener noreferrer">{label}</a>
          </li>
        </ul>
      </section>

      <section class="mt-8" aria-label="Components">
        <h2 class="mb-2 text-lg font-semibold">Components</h2>
        <table id="about-components" class="w-full max-w-3xl text-left text-sm">
          <thead>
            <tr class="border-b border-base-300">
              <th class="py-1 pr-4">Component</th>
              <th class="py-1 pr-4">Used for</th>
              <th class="py-1">Version</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={c <- @components} class="border-b border-base-200">
              <td class="py-1 pr-4">{c.label}</td>
              <td class="py-1 pr-4 text-base-content/70">{c.purpose}</td>
              <td class="py-1 font-mono">{c.version || "-"}</td>
            </tr>
          </tbody>
        </table>
      </section>
    </Layouts.app>
    """
  end
end
