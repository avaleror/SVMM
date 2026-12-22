# SVMM Roadmap & Contributor Backlog

Items marked *(spec)* come from the Cockpit machines specification in `../docs/cockpit-spec/`
(summary and rules: `SVMM_ARCHITECTURE.md` section 22). Describe behaviour in our own words, do not
copy its text. *(new)* means the spec itself says Cockpit does not have it.

## Up next (as of 2026-12-22)

Ordered; the detail is in the sections below.

1. **Upgrades between versions (high priority)** (section 11, architecture §24.1): a data version in EKV, numbered migrations run by the primary at boot before it serves, a node refusing data newer than its code, the upgrade order (back up, primary, replicas, agents), a restore as the only downgrade, and a CI test that boots each release's data. Needed now that `zypper update` installs new versions.
2. **Agent version strategy** (section 11, architecture §24.2): `proto_version` in the registration (additive proto release), a table of the first proto version of each command and field, the scheduler and the UI refusing or hiding what an agent is too old for, the supported skew (server minor n with agents n and n-1) and the version pairs in the release notes.
3. **Backup and restore of the control plane** (section 11, architecture §24.3, §24.4): `svmm backup` with `EKV.backup/2` (online, on a replica when there is one), `svmm replica-status` (synced or how far behind), a systemd timer in the package, and a tested restore.
4. **Packages:** tried for real on 2026-12-18 (0.5.2, Leap 16.1 x86_64): server and replica in two Leap 16.1 containers with systemd on the lab, the agent package on the lab host against its libvirt (10 VMs reported, a command round trip), install, web login, REST, mutual TLS, replica (runs no web, gRPC or scheduler; catches up after a reconnect), reinstall over a running server, removal. Found and fixed: nothing provided `group(svmm)` (0.5.1 and the first 0.5.2 build could not be installed; fixed on OBS with sysuser-tools), certificates unreadable by the service, the guide's `chmod` glob, a replica never reconnecting after the primary restarted, runtime firewall entries left after removal, latin1 warning of `svmm rpc`. The last four need a 0.5.3 release. **Found on 2026-12-22:** the specs and changelogs in OBS were copies committed by hand and the server's `OBS_TOKEN` seems to run the agent's service, so the server 0.5.4 and 0.5.5 were never built (the repositories kept 0.5.3) and the agent 0.5.1 was built from the 0.5.0 spec (old `/etc` layout, new binary). Fix: an `extract_file` service in both `packaging/_service` files (in git; to commit in OBS by hand once), and a token for each package. Not tried: SLES, aarch64, a real upgrade between two versions, the Pi (Debian, no package).
5. **Lab, real checks** (2026-12-18, done: a VM created through REST on the system connection with topology, vCPU and emulator pins, I/O thread, no balloon, cache passthrough and the vhostmd channel; it started, libvirt made the socket, and inside an Alpine guest `/dev/virtio-ports/org.github.vhostmd.1` existed and a `GET /metrics/XML` on it returned vhostmd's host metrics (TotalPhyMem 31986, NumCPUs 12, HostName, the VM's own CPU time); not done: huge pages (the host has none reserved, reserving them was refused), `vm-dump-metrics` itself (the shell protocol was used), autostart, the create form (it closed its Tuning section after the first field: fixed with `ignore_attributes`, to retry after deploy); the rest of this list is still open): a guest that reads the host metrics (`vm-dump-metrics -i` in a VM with the channel; vhostmd runs on the lab with the virtio transport added by hand), a pinned VM with huge pages on the system connection, snapshot revert and delete, autostart, the create form on a system connection, `delete_vm`, CD-ROM and NIC changes (still mocks only).
6. **NFS and upload** (section 4): the download from a URL is built (REST and the host page, admin only; to try on the lab with a real mirror and a qcow2 with a backing file that must be refused); next the `qemu-img` gate for clone, attach and images put in by hand, and the streamed upload tunnel (§21.30 rules); default volume format by pool type, NFS owner/group/mode in `create_pool`, timeouts on pool operations, iSCSI pools and block disks; test on real NFS first, iSCSI after.
7. **SAP profile and placement** (section 6): capability gates (IOMMU, VFIO, huge pages configured, TuneD), exclusive CPU and device accounting, pinned versus cluster-managed workloads, the SAP profile in the create form; the VM page shows the vhostmd channel; raw XML checked for it.
8. **Workloads and failover** (section 6): workload store and reactive reconciler (identity is the VM `uuid`; a generation counter in the domain metadata marks each incarnation; `<genid/>` on x86 VMs to notice a revert or clone outside SVMM; `<hwuuid>` for a licensed hardware identity needs libvirt 11.7 and SLES 16.0 has 11.4, so refuse it with a clear error until then), cluster-managed restart, cordon and drain, `migrate_vm`, automatic use of fencing.
9. **Live migration (vMotion) and storage migration** (section 6 and section 2, architecture §23.5): `migrate_vm` live on shared storage first (compatibility checks, progress, abort, UI), then with copied storage (`--copy-storage-all`) for hosts without shared storage; **storage migration** (the storage vMotion equivalent: move a VM's disks to another pool of the same host while it runs, `virDomainBlockCopy`, and offline with the existing volume copy). Needed for cordon and drain, host maintenance and moving VMs off a local disk to NFS. Not built; only the design exists.
10. **Metrics at VM, host and cluster level** (section 3, architecture §24.8): CPU, memory, storage capacity, network I/O and storage I/O per VM (per disk and per interface), per host and per cluster, exposed first as a **Prometheus** scrape endpoint (the long-term store, alerting and dashboards are Prometheus and Grafana's job), with only a short in-memory history on the primary for the graphs in the UI. Today only the VM's CPU and memory (instant, no history) are reported; the Monitoring item (14) covers SVMM itself, not the VMs.
11. **VM backup and disaster recovery** (section 4, section 11, architecture §24.3 and §24.9): after the control-plane backup (item 3), back up the VMs themselves (full and incremental through the libvirt backup API, schedules, retention, a copy outside the host), restore a VM to the same or another host, and the disaster-recovery plan around it: what is lost in each failure (a VM, a host, a pool, the primary, the site), the recovery point and time each backup gives, a runbook, and a recovery test that is run, not only written. Not built; the control-plane part is designed (§24.3), the VM part is a single line today.
12. **Relationship views and diagrams** (section 3, `docs/inventory-views.md` §13): show how clusters, hosts, VMs, pools, networks and the control plane relate, in the UI (a map per cluster, "uses" and "used by" on every object, the effect of losing a host, pool or network) and in the documentation (the diagrams of the architecture and the wiki redrawn and kept in step). Not built; the inventory has no graph view.
13. **`svmmctl`** (`../svmmctl`): the first contributions are under review (PRs #2, the skeleton, and #3, `vm` and `command` commands); see section 8.
14. **Monitoring** (section 11, architecture §24.5): `/healthz`, Prometheus metrics, replica lag on the primary.
15. **Security:** `svmm pki` and `svmm-agent enroll`, certificate renewal, replica security, SBOM in the release (sections 7 and 9).

### Recently done

Done on 2026-12-18 (not committed when this was written): a replica runs nothing of the scheduler and of the gRPC transport (no `SvmmScheduler.Reservations`, no `CommandDispatcher`); it runs only clustering and the EKV observer (architecture §10). The OBS packages build for SLES and Leap 16.0 and 16.1 on x86_64 and aarch64 (server 0.5.1, agent 0.5.0), and each GitHub release starts a new build. The tool versions are Elixir 1.20.5 and OTP 28.5, as on OBS. Done since 2026-12-10: the documentation, the CI fix, the proto v0.3.0 pin and the lab update are committed and green; the lab was used for the first real create-VM and snapshot run (2026-12-10, session connection), which fixed the snapshot-support parser bug and added the early refusal of an internal snapshot of a running VM without memory. Done on 2026-12-17 (not committed when this was written): **clone a VM** (`clone_vm`, proto v0.7.0 tagged; agent, scheduler, REST, VM page, tests and docs; mocks only, see section 2 and architecture §21.31). Done on 2026-12-15 (not committed when this was written): `tuning` and `uuid` pass through the server (spec, encoder, REST, create form), the scheduler needs a system connection for pinning and keeps a vhostmd VM off a host known to lack it, the agent reports vhostmd (checked on the lab against the real package and service), REST refuses a `host_uuid` outside the given `cluster_id`, and the dependencies were updated.

- **Change VM settings:** `change_vm_settings` is built through the whole stack (proto **v0.9.0**, agent, server, REST `PATCH /vms/:agent/:uuid/settings`, an *Edit* form on the VM page, tests, docs; architecture §21.32). **Tried for real on the lab (2026-12-17, scratch clone of `new-vm`, deleted afterwards):** memory and vCPUs, boot order, rename, BIOS to UEFI (q35) and back, and the refusals (0 vCPUs, unknown boot device, secure boot on BIOS); `virsh dumpxml --inactive` showed each change and the NVRAM note was returned. Also tried: the Edit form in the browser (Playwright: "Nothing was changed.", save with name, memory and vCPUs) and a pinned VM refusing fewer vCPUs ("vCPU 1 is pinned to host CPUs"). Not tried for real: a running VM. **Tuning editor (proto v0.10.0, `ChangeVmSettingsCommand.tuning`):** built through the whole stack (agent `ReplaceTuning`, server, REST `tuning` object, a *Tuning* section in the Edit form). **Tried for real on the lab (2026-12-17, scratch clone, deleted afterwards):** topology, vCPU, emulator and I/O thread pins, a NUMA cell bound to node 0, cache passthrough, no balloon, vhostmd and locked memory saved through REST and the browser form, replacing the earlier tuning each time; refused: a CPU the host lacks (99) and a NUMA node it lacks (3); the VM then started with pins, emulator pin, strict NUMA binding and the vhostmd socket (`virsh vcpupin`, `emulatorpin`, `numatune`), also with locked memory; a change while running was saved for the next start. Not tried for real: huge pages (the lab host has none reserved, the 1 GiB size was accepted because it is listed), the session-connection refusal, and one start with every option and locked memory crashed QEMU (`failed to allocate memory for stack`, thread creation); on 2026-12-21 it crashed twice in about 20 starts, never in 16 later ones, and the locked memory once came within 17 MB of the 2 GiB libvirt limit: the server now refuses locked memory together with huge pages (redundant), the cause is not proven and locked memory without huge pages is still allowed. Found and fixed: libvirt's `dies='1' clusters='1'` made an identical tuning look changed (agent change, to commit and deploy). Not built: hot-plug of memory and vCPUs, CPU model, machine type.
- **Clone:** proto `v0.7.0` is tagged (CI green) and the agent and the server are pinned to it and pass their checks (`GOWORK=off`, `mix precommit`); committed and deployed to the lab; `new-vm` (qcow2) was cloned for real on 2026-12-17. `sles16-2026-3-20` (UEFI and TPM) was cloned, booted and deleted for real. Still to try on real libvirt: a VM with the vhostmd channel, one on NFS; the iSCSI VM must be refused. A source that has snapshots is now refused (server and agent).
- **Snapshots:** proto v0.8.0 is tagged and the lab runs it. Tried for real on 2026-12-17 on a scratch clone: clone, two external snapshots, revert, merge-delete, delete of the VM with its snapshot files (two bugs found and fixed: pool refresh, chain from qemu-img). Also tried: the UI (Playwright against the lab: clone, snapshots, revert, delete dialog), a live external snapshot, NFS pool clones and snapshots, a vhostmd-channel clone, and the clone refusals. Still to try: memory snapshots (refused by the agent), merging a chain of three or more overlays.
- **Proto v0.4.0** is tagged (`HostCapabilities.vhostmd`, `VmSpec.uuid`, protoc 37.0; proto CI green) and the agent and the server are pinned to it and pass their checks; what remains is to commit the agent and server changes and the wiki, and to deploy to the lab (`git pull --ff-only` in the three clones, build, `redeploy-agents.sh`, `start-dev.sh`).

Documentation: the wiki pages *Storage*, *SAP workloads* and the CI and release section of the *Developer guide* describe what exists and what was tested; `SVMM_ARCHITECTURE.md` §21.29 has the design notes.

## 1. Agent & Hypervisor Layer (`svmm-agent`)

- [x] Real libvirt `Hypervisor` for `svmm-agent` (`internal/libvirt`, CGO bindings `libvirt.org/go/libvirt`, mockable `Conn`/`Domain` interfaces)
- [x] `svmm-agent` reports `registration`, `vm`, and `vm_sync_complete` from libvirt (`Agent.announce`)
- [x] Collect live VM CPU and memory usage from libvirt domain statistics (`vm_usage` event every 10 s; CPU % from two samples, memory from the balloon driver; runtime only) *(spec: `vm.md` §7)*
  - [ ] Disk (block) usage and history/graphs: part of the metrics item in section 3 (network and storage I/O, host and cluster level)
- [x] Agent reconnect resilience (exponential backoff & reconnect handshake)
- [x] Report host capabilities: libvirt and hypervisor version, hardware virtualization, max vCPUs, guest architectures, available tools (shown on the host page; node memory is already in the hardware) *(spec: `architecture.md` §5)*
- [x] Report domain and hypervisor capabilities used as feature gates (`DomainCapabilities` in the registration, `Svmm.Capabilities` gates; used by the host page and the create form) *(spec: `vm.md` §3)*
  - [ ] Capabilities for every guest architecture and machine type, not only the host's own
- [ ] Device attach/detach/update helper that picks libvirt flags from VM state, persistence and "keep after reboot" *(spec: `vm.md` §4)*
- [x] Live and inactive XML per VM (`Vm.inactive_xml`, sent only when the saved definition differs), so pending changes are computed (`Svmm.VmSettings.pending/2`; VM page and REST `pending_changes`) *(spec: `vm.md` §1, §6.8)*
- [~] Re-emit state after changes made outside SVMM: libvirt lifecycle, device and metadata events trigger a comparison that sends changed and removed VMs (state, XML), seen in under a second; a comparison every minute is the safety net, and a connection without events polls every 5 s. Tried on a real libvirt host, including a libvirtd restart. Config-only edits that libvirt does not announce (`virsh setvcpus --config`) wait for the minute; volumes, autostart and snapshots are not covered *(spec: `architecture.md` §4)*
- [x] Error codes on command results: added already exists, in use, busy, no space, permission denied and cancelled (proto 8-13); the agent classifies libvirt errors in one place (`hypervisor.Classifier`) *(spec: `grpc-api.md` §1)*
- [~] Progress for long operations: `CommandProgress` event, shown on the VM, create and host pages and in `GET /commands`; sent today by volume clone/copy and VM creation; migrate and download will use it when they exist (§21.24)
- [ ] Console byte streams (VNC, serial) restricted to the VM's own endpoint *(spec: `vm.md` §9.1, §9.2)*

## 2. VM Lifecycle & Control Plane

- [x] Command protocol: `ping`, `start_vm`, `stop_vm`, `reboot_vm`, `pause_vm`, `resume_vm`, `full_refresh` with tracked results (`Svmm.Agents.command/3`)
- [x] Start/stop buttons on the VM page, showing pending/failed results (subscribe to `Svmm.Agents.Commands.topic/0`)
- [x] `define_vm` command (raw XML, passed to libvirt untouched; server dispatch + agent execution)
- [x] `delete_vm` command: destroys the VM and removes its definition (NVRAM, snapshot metadata); optionally the disk images only it uses (never CD-ROMs, read-only or shared images, or images another VM uses); Delete button with confirmation on the VM page. Not tried against a real libvirt yet
- [x] Extended VM commands: `reboot_vm`, `pause_vm`, `resume_vm`
- [ ] Command timeout per action: a command is marked `timeout` 60 s after its last news (`command_ttl_s`, one value for every action, `Svmm.Agents.Commands`), so a slow `stop_vm` or `reboot_vm` of a guest that takes minutes to shut down is reported `timeout` even though it may still succeed, and `svmmctl ... -wait 5m` ends after about a minute. Give long actions their own TTL (or have the agent send progress while it waits for the guest), and say in the result when the outcome is unknown rather than failed. Found while reviewing svmmctl#3 (2026-12-18)
- [ ] Force reboot, NMI, send key *(spec: `vm.md` §5.2)*
- [~] Rename (shut off only) and description are not done; autostart is (§21.28) *(spec: `vm.md` §5.2, §5.7)*
- [~] Delete: snapshots are removed with the VM and `remove_snapshot_files` also deletes the files they left (mocks only, needs proto v0.8.0); transient VMs vanish after stop *(spec: `vm.md` §5.4)*
- [x] Clone a VM: `clone_vm` makes a full copy of a shut-off VM on its own host (disks, UEFI variable store, new UUID, MACs and `genid`; CD-ROMs shared, virtiofs left out, empty TPM; refuses shareable, block and network disks, host devices and qcow2 with a backing file; cleans up on failure). VM page *Clone* button and REST `POST /vms/:agent_id/:uuid/clone`; the clone is recorded as created by SVMM (§21.31). **Mocks and the fake agent only; the rewritten XML was also checked offline against eight real definitions from the lab (which found and fixed the lost `<metadata>` namespaces), but a clone was not run on a real libvirt host.** Not done: linked clones, a running source, another host, the pool choice in the UI, the TPM state *(spec: `vm.md` §5.5)*
- [ ] Migrate a VM (live, persistent or temporary, shared or copied storage) *(spec: `vm.md` §5.6)*. Live migration (**vMotion**): see section 6, `migrate_vm`. Storage migration (**storage vMotion**): see the next item
- [ ] **Storage migration** (storage vMotion; it makes sense: it is how a VM leaves a local disk for NFS, how a pool is retired and how a host with local storage is drained): (1) move one disk or all of a *running* VM's disks to another file pool of the same host with `virDomainBlockCopy` and a pivot, with `CommandProgress` and an abort; (2) the same for a shut-off VM with the existing volume copy and a redefine of the disk path; (3) with `migrate_vm` copied storage (non-shared disks, NBD) so a live move between hosts that share nothing works. Gates: a system connection, no shareable or block disks, a qcow2 chain with backing files or external snapshots refused (as for clone), room in the target pool, the `qemu-img` gate; the source volume is deleted only after the pivot and only when the operator asks. Not built (architecture §23.5)
- [~] VM settings: shown read-only (memory, vCPU and topology, CPU, machine, firmware, boot order, TPM, watchdog, vsock, balloon, huge pages, IO threads, pinning, NUMA, clock, events) from the XML (`Svmm.VmSettings`, VM page and REST `settings`); editing them is not done *(spec: `vm.md` §6)*
- [ ] "Changes pending" indicator with shutdown-and-restart action *(spec: `vm.md` §6.8)*
- [~] Snapshots: listed (`vm_snapshots` event, VM page and REST `snapshots`); create, revert and delete are done (§21.28) *(spec: `vm.md` §8)*
- [x] Create VM button on the host page (host preselected)
- [x] Create VM from options (x86_64 and aarch64 hosts): ISO path on the host, PXE, existing disk image or none; new qcow2/raw disk made through the libvirt storage API; scheduler picks the host; UI at `/vms/new` with Options and XML tabs. tried on the real lab host (session connection, 2026-12-10): a qcow2 VM was created and ran; system connection and PXE not tried *(spec: `vm.md` §10)*
- [ ] Create VM from a URL (download), cloud image, disk size and format choices beyond qcow2/raw
- [ ] Cloud-init install (agent builds the seed), OS auto-detect from osinfo-db XML; unattended OS install is a later decision *(spec: `vm.md` §10.3, §10.6)*
- [x] Agent builds domain XML itself with `libvirtxml` (`internal/domainxml`); no `virt-install`, `virt-clone` or `virt-xml`, no Python on hosts *(decided)*
- [ ] Replace SPICE with VNC *(spec: `vm.md` §6.10)*

## 3. Inventory & Resource Visibility

- [x] Show number of hosts, CPU, memory available on each host (`/hosts`, `/hosts/:uuid`)
- [x] Show Keepalive state (alive/offline from `last_seen`, see `docs/inventory-views.md`)
- [x] Show XML of the VM (`/vms/:agent_id/:uuid`)
- [x] Show running VM CPU and memory usage in UI (bars on the VM page, CPU column in the list) *(spec: `vm.md` §7)*
- [ ] **Relationship views (design: `docs/inventory-views.md` §13).** Today every page lists its own objects and links to the next; nothing shows how they connect or what depends on what:
  - [ ] A map per cluster: hosts with their VMs, the pools each host mounts (a shared pool shown once, joined to every host that has it), the networks and bridges, and the problems the cluster checks found drawn on the edge they concern (a pool missing on one host, a network that differs)
  - [ ] "Uses" and "used by" on every object: a VM uses its host, pools (disks, ISOs), networks and the snapshots and backing files of its disks; a pool is used by these VMs and mounted on these hosts; a network by these VMs and hosts; click through both ways
  - [ ] Impact: pick a host, pool or network and see what stops or loses redundancy if it goes (VMs that run on it, VMs whose disks are on it, VMs that could restart or migrate elsewhere and which could not and why); the same answer as REST `GET /clusters/:id/impact?host=|pool=|network=`
  - [ ] Control plane map (server page): primary, replicas, the agents connected to each, their state and lag; the floating IP and who holds it
  - [ ] Links between VMs: clone and snapshot parents, workload replicas and spread, the VMs that share a disk or a shared directory
  - [ ] Rendering: built from the inventory on the server (`Svmm.Relations`, nothing stored), drawn as SVG by a LiveView hook or in the template, with a table of the same data for keyboard and screen-reader users and a legend; filters by kind and status; large clusters collapse to hosts and pools first
- [ ] **Metrics at VM, host and cluster level (architecture §24.8).** Today: the VM's CPU % and memory used (instant, every 10 s, runtime only, no history); the host's capacity and free memory (instant). Missing, all of it additive in the proto and the agent first:
  - [ ] VM: network I/O (bytes, packets, errors, drops per interface), storage I/O (read and write bytes, operations and latency per disk) from `virDomainListGetStats` (extend `VmUsage.Sample`), with the rates computed on the server from counters (a counter that goes back is a restart); disk capacity and allocation per volume
  - [ ] Host: CPU (user, system, iowait, steal), memory (used, cache, swap), load, network I/O per NIC, storage I/O per disk and the capacity and free space of every pool (a new `HostUsage` event; `/proc` and `virNodeGetCPUStats`/`virNodeGetMemoryStats`)
  - [ ] Cluster: totals computed from its hosts and VMs: vCPUs allocated against CPUs (overcommit), memory allocated against installed, storage by pool (shared pools counted once), and the I/O sums; the top VMs by CPU, memory, network and disk
  - [ ] **Prometheus first:** a `/metrics` endpoint on the primary (`telemetry_metrics_prometheus` or `prom_ex`; a replica serves none) with the VM, host and cluster series and the `cluster`, `host`, `vm` (name and uuid) labels, separate from the endpoint of SVMM's own health (section 11); authenticated with a scrape token (a token role that can read metrics only, so Prometheus never holds an admin token) and the cluster scope respected; counters exposed as counters (Prometheus computes rates), so the server keeps no rate history for it; the cardinality limited (per-disk and per-interface series are optional and off by default); example scrape config, recording rules and a Grafana dashboard (cluster, host and VM) in the docs
  - [ ] History for the UI: a small bounded in-memory series on the primary (for example 10 s for 1 hour and 1 minute for 24 hours), only so the pages can draw a graph without a Prometheus; not in EKV (replicated, a write per sample per VM); lost on a restart, which is acceptable because Prometheus holds the long term. Optional later: the UI reads a configured Prometheus (`PROMETHEUS_URL`) instead
  - [ ] REST `GET /vms/:agent/:uuid/metrics`, `/hosts/:uuid/metrics`, `/clusters/:id/metrics` with `range` and `step` (from the in-memory series), for `svmmctl` and scripts
  - [ ] UI: graphs on the VM, host and cluster pages; the disk "usage graph" of section 4 is the same work
  - [ ] Per cluster access: a `power_user` sees the metrics of their clusters only
  - [ ] Scale check with the fake agent (2000 VMs, 50 hosts): samples per second, memory of the series, the cost to the LiveViews
- [x] Show networks and storage pools configured in KVM host
- [x] Show network interfaces and virtual disks configured inside the VM
- [ ] VM list filter by name and state; state labels *(spec: `vm.md` §5.3)*
- [x] Host PCI devices and host network interfaces (host page, REST API; USB devices not yet) *(spec: `vm.md` §9.4, `network.md` §1.5)*
- [x] Guest IP discovery from agent, DHCP lease and ARP (VM page, REST API) *(spec: `network.md` §4.2)*
- [x] Capabilities for VM disks (disk kinds, controller models, bus types, image formats) and shared directories (driver types, shared memory, virtiofsd), reported by the agent and shown on the host page; the shared directories gate now follows them

## 4. Networking & Storage Management

- [x] Virtual networks: list, create, activate, deactivate, delete, autostart *(spec: `network.md` §1)*
- [~] Static DHCP host entries: shown (network detail); adding and removing them is not done *(spec: `network.md` §1.7)*
- [x] Homogeneous clusters: `Svmm.ClusterCompat` compares architecture, hypervisor, CPU vendor, machine type, UEFI/TPM/graphics, disk buses, image formats, tools (errors) and CPU model, versions (warnings); a host that would make a cluster inhomogeneous is refused (UI and REST 409) (§21.25)
- [x] Importing a host into a cluster adopts its safe VMs; doubtful ones are held with reasons (passthrough, local storage, missing network, duplicate identity, unsettled, host not reported); release with *Stop managing* (§21.26)
- [ ] Retry the held VMs when the host reports, and warn when another tool manages a VM (not detectable today)
- [ ] Cluster baseline CPU model (`virConnectBaselineCPU`) so hosts of different CPU generations can share VMs and migrate; the scheduler skips hosts with an error finding (the Default cluster is already excluded from automatic placement)
- [x] **Cluster network check** (cluster page `/clusters/:id`, REST `GET /clusters/:id/checks`; `Svmm.ClusterCheck`; mocks only): compare the virtual networks and bridges of the hosts of a cluster (same names, mode, subnet, bridge; host bridge up with its uplink; MTU) and say which hosts a VM could not start or migrate to because its network is missing there. The host interface data is reported now, this is the check on top *(goal 3 of the wiki)*
- [x] NIC source picker: the add/edit form suggests the host's virtual networks and bridges (`Svmm.NicSources`), and the UI and REST refuse a network or bridge the host reported it does not have (nothing is refused for a host that has not reported)
- [~] DHCP leases, range, domain, IPv6 and static hosts of a virtual network are shown (network detail, REST); editing a network is not done (DHCP range, domain, autostart, forward mode) *(spec: `network.md` §1)*
- [ ] NIC options: MTU, VLAN tag, bandwidth limit, multiqueue, macvtap (`direct`) and Open vSwitch sources *(spec: `network.md` §3)*
- [ ] IPv6 and routed/isolated networks in the create form; NAT port forwarding
- [~] Use the discovered IPs: the VM search finds a VM by IP or MAC (UI `q` and REST `GET /vms?q=`), and the cluster checks warn about a duplicate MAC or IP; showing the IPs in the VM list and on the host page is not done
- [x] VM NICs: add, edit, remove, plug/unplug, live and in the saved definition (VM page and REST API; mocks only, not tried against a real libvirt). User-mode port forwards are not done *(spec: `network.md` §3, §4)*
- [ ] Out-of-band management network: server and agent traffic (gRPC commands and events, heartbeats, Erlang distribution and replication) bind to and connect over their own interface and address, separate from (1) the API and UI network, (2) VM-to-VM traffic and (3) user-to-VM traffic. Needs a separate listen address for gRPC and for distribution, the agent connecting through it, and the console tunnel choosing its network; document the firewall layout
- [x] Storage pools: list, create (dir and NFS), start, stop, delete (refused while a VM has a disk in it, optionally with its volumes), autostart, refresh (host page and REST API; mocks only). Other pool types (LVM, iSCSI, ...) are not done *(spec: `storage.md` §2)*
- [~] Volumes: list, delete, create, resize (grow) and clone with format conversion (host page and REST; mocks only); usage graph not yet *(spec: `storage.md` §3)*
- [x] VM disks: add (new volume, existing volume, path), edit, detach with optional image delete (VM page and REST; mocks only) *(spec: `storage.md` §4)*
- [~] Disk options in the add/edit form: bus, cache, discard (TRIM), io mode, read-only and shareable are done; controller model and iothread are not; offer only what the host reports (`disk_devices`, `disk_models`, `disk_bus_types`)
- [x] Volumes: create (`raw`, `qcow2`, backing file), resize (online with `virDomainBlockResize`), clone, convert format; the forms offer only the host's `image_formats` (qcow2 and raw), and the UI and REST refuse another one
- [~] Upload an ISO or image to a pool, and download one from a URL on the host. Done 2026-12-15; tried on the lab 2026-12-16 (REST, NFS pool on a Synology): good download, bad checksum, http, loopback and private address refused, a VM on the pool booted the ISO, the qemu-img gate checked with a real qemu-img (not through a hostile https server: the agent only fetches from public addresses). The web form was not clicked: download from a URL (`change_volume` op `download`, `POST …/volumes/:name/download`, admin only, proto v0.5.0), with the security rules of architecture §21.30 (https only, no private addresses, SHA-256 required, size and pool-room limit, `qemu-img info` gate: declared format, no backing or data file). Web UI: host page, storage pools card, "Download an ISO or an image" (admin only; the pool is picked from the active pools that keep files, each shown as local or shared with its free space; the pools table has a Where column, local or shared; SVMM does not label what a pool is for, libvirt does not enforce it). Not done: the streamed upload, the same gate for path-based attach and images placed in a pool by hand (clone has it now)
  - Design (2026-12-10): the file goes browser, server, agent through a `Transfer` tunnel like `ConsoleTunnel` (nothing stored on the server, so it need not run on a compute node), written with `virStorageVolUpload`; download from a URL first; only file pools (`dir`, `fs`, `netfs`) take files; `qemu-img info` check, no qcow2 with a backing file; needs proto v0.3.0 (also NFS owner/group/mode in `create_pool`)
  - [ ] Default volume format by pool type (raw for LVM and iSCSI), timeouts on pool operations so a hung NFS mount cannot block the agent
  - [ ] iSCSI pools (`create_pool` type, block disks, exclusive use of a LUN); test NFS and iSCSI on real storage
  - [x] Shared storage safety: `Svmm.Storage` finds the VMs of other hosts that use a volume on a shared pool (same type and source); the scheduler refuses deleting it or attaching a writable disk next to another user (UI and REST); `zfs` is no longer counted as shared
- [x] **Cluster storage check** (same page; pools identical on every host, inactive, nearly full): a pool that should be shared (NFS, iSCSI, Ceph) is defined the same on every host of the cluster (name, source, target, mounted, free space), so a VM can migrate; flag a pool that differs or is nearly full
- [x] Cluster networks and storage views: `/clusters/:id` lists every network and pool of the cluster with what each host has (`Svmm.ClusterResources`, REST `GET /clusters/:id/resources`)
- [~] Pool capacity alerts (host page and cluster checks) and over-commit warning for thin images (volumes already listed add up to more than the pool; a pool nobody opened is not judged); per-VM disk I/O in the usage report is not done
- [x] NFS version and owner, group and mode of the target in `create_pool` (REST, form; proto v0.6.0). Found on a Synology NAS 2026-12-16: NFSv4 refused chown (id mapping), v3 fine; the share ACL refused the QEMU user until *Map all users to admin*; then a qcow2 VM on the share ran. Pool permissions not tried on the lab (libvirt refuses a second pool on the same export). Next: volume default permissions, an iSCSI pool with CHAP (libvirt secret, never in XML) and block disks
- [ ] **iSCSI is pending** (tried by hand on a Synology NAS 2026-12-16, SVMM cannot do it yet): (1) create an iSCSI pool (`type iscsi`: portal, target IQN, CHAP user and a libvirt secret for the password, target `/dev/disk/by-path`; the password is never stored in XML or in the topology; the pool form and `create_pool` need the type, the portal and a secret step); (2) block disks: the disk code assumes image files, so a LUN as `<disk type='block'>` has to be offered in the create form and the disk form and checked by the shared-storage rules (§21.29); (3) show the LUN volumes (read-only, no create or upload), and refuse a download into an iSCSI pool (done); (4) SendTargets discovery to offer the targets of a portal; iSNS is not needed. What worked by hand: discovery without CHAP, a CHAP pool through a libvirt secret, one 100 GiB LUN listed as a block volume, SVMM listing the pool and its volume, and a VM with the LUN as a virtio block disk booting the installer (VNC); the install itself and the SVMM create form were not tried
- [ ] More pool types: LVM, iSCSI, Ceph RBD, ZFS, disk; pool `build`
- [x] VM snapshots: take (internal or external, memory, quiesce), revert and delete (internal only) on the VM page and REST, with early checks and the capability gates (§21.28); tried on the real lab host (session connection, 2026-12-10): an external and an internal snapshot were taken; revert and delete were not tried there. It found that libvirt refuses an internal snapshot of a running VM without memory, now refused early by the server too. External revert and delete are done in the agent with mocks only (needs proto v0.8.0)
- [ ] VM backup (part of item 11 of Up next, architecture §24.9): full and incremental through the libvirt backup API (`virDomainBackupBegin`, dirty bitmaps on qcow2), to a pool or a target outside the host; schedules and retention; restore to the same or another host; a consistent copy with the guest agent's freeze; a VM with external snapshots needs its chain handled
- [x] CD-ROM insert and eject (`change_media`, VM page; not tried against a real libvirt) *(spec: `storage.md` §4.5)*
- [ ] Host device passthrough add/remove *(spec: `vm.md` §9.5)*
- [x] Shared directories (virtiofs): add and remove a share on a shut-off VM (VM page and REST; mocks only) (`<filesystem>` plus shared memory backing, `<memoryBacking><source type="memfd"/><access mode="shared"/>`), the gate and capabilities are done *(spec: `vm.md` §9.6)*

## 5. Consoles & Logs

- [x] VNC console in the browser through a server proxy (the graphical console; RDP dropped, SPICE not offered) *(spec: `vm.md` §9.1)*. Built for **system** connections. Tested by hand against a real libvirt host and a browser, inline and in its own window
  - [x] Add a `ConsoleTunnel` stream to `svmm-proto` (raw bytes, session id; see architecture §22.6)
  - [x] Server: single-use console session tokens (`Svmm.Console`), owner check, WebSocket bridge (`SvmmWeb.ConsoleSocket`)
  - [x] Agent: `open_console` command, VNC endpoint from the domain XML (unix socket or loopback only), relay
  - [x] UI: noVNC (vendored 1.5.0) in a LiveView hook; Console button on the VM page
  - [x] VNC console inline, with the option to open it in a window of its own (`/vms/:agent_id/:uuid/console`, "Open in a new window"), which closes the inline one, so it can be resized; the picture scales with the window
  - [ ] Serial console in its own window too
  - [x] Tried by hand with a real browser and libvirt: the inline console and the detached window both work (the automated tests still use a WebSocket client and a fake VNC server, not noVNC)
  - [ ] Console on *session* connections (they often use a TCP port on localhost; refused for now)
  - [ ] Backpressure on the relay (a slow browser lets bytes queue in the process mailbox)
  - [ ] Prompt for the VNC password without `window.prompt`
  - [x] Session limits per user (5) and per agent (20); close on disconnect either way
- [x] Serial console (xterm.js, vendored; any connection type; the VM needs a `<console type="pty">`, adding one is not done yet) *(spec: `vm.md` §9.2)*
- [ ] Desktop viewer file download *(spec: `vm.md` §9.1)*
- [ ] Log viewer: QEMU log, serial log, libvirt journal, event history *(new; spec: `vm.md` §9.8)*

## 6. Clustering & High Availability (Primary / Replica)

- [ ] Fencing key apart from `secret_key_base` (`FENCING_KEY`, not on the replicas; migration of stored passwords; "cannot decrypt" state instead of a crash), architecture §10.4 step 1
- [ ] Allowlist of replica nodes on the primary (`REPLICA_NODES`), disconnect and audit others (§10.4 step 2)
- [ ] TLS with client certificates for Erlang distribution, node certificates from the private CA, so the cookie alone cannot join a node (§10.4 step 3; this is the "TLS configuration for primary / replica communication" below)
- [ ] Approval of a new replica in the UI before it receives data (§10.4 step 4, needs the TLS step)
- [x] Document what a replica can read and the cookie as root credential (wiki, Primary and replicas)
- [ ] TLS configuration for primary / replica communication
- [~] Primary / Replica state synchronization & catch-up protocol: EKV does it (delta sync and anti-entropy). Not done: telling whether a replica is fully synced (`svmm replica-status`, section 11, architecture §24.4)
- [~] Floating IP configuration for server failover (`FLOATING_IP`; active/passive, moved by the operator as part of promotion, §10.1). Built 2026-12-18: the setting and its checks (`Svmm.Config.floating_ip/1`, `problems/1`), the start guard `Svmm.FloatingIp` (the address must be local; `arping -D` duplicate check when available), `scripts/svmm-promote` (release, take, replica, status; dry run and fake-command tests), wiki section; mocks and fakes only. Erlang accepts `primary@<address not on this machine>` as a node name (tried on macOS). To try on the lab with a second node and a real address: `take`, `release`, the arping check, agents reconnecting through the address, a replica following it
- [ ] *(Only with the 3-node cluster, §10.2)* Automatic migration of the primary and the floating IP; not for active/passive
- [ ] Test primary / replica failover (TLS + floating IP verification)

### Desired state and workload placement (design in SVMM_ARCHITECTURE.md §23)

- [x] Refactor `Placement` into filters and scoring; reserve memory for in-flight creates (PR #6, `SvmmScheduler.Reservations`)
- [x] A replica runs nothing of the scheduler or of the gRPC transport; only clustering and the EKV observer (2026-12-18, architecture §10)
- [ ] Workloads (desired state) in topology and a reconciler: replicas, `spread` required/preferred/none
- [ ] Placement mode per workload: pinned (libvirt autostart, toggle) or cluster-managed (agent waits for the scheduler after reconnect)
- [x] `goodbye` event (reboot, poweroff, maintenance, agent_restart) shown as the host badge; `autostart` and `persistent` reported per VM
- [x] `set_autostart` and `undefine_vm` actions (VM page toggle and *Advanced*, REST); undefine removes the definition only (§21.28)
- [~] Cluster management modes (unmanaged, reactive, full) and VM origin: **step 1 done** (origin label, Adopt, built-in Default cluster for new hosts); the workload store with `cluster-persistent` and the reactive reconciler, then full mode with quarantine, preview and a circuit breaker, are not (design: architecture §23.9)
- [ ] Cluster-managed restart: start on the same host when it returns, relocate after `restart_grace` if tagged, stop stale copies by generation
- [ ] Host cordon and drain
- [ ] **Live migration (vMotion):** `migrate_vm` on the source agent (peer-to-peer, live, persistent or temporary), one command with `CommandProgress` (data transferred, remaining, downtime) and an abort; options for bandwidth, auto-converge, post-copy and a maximum downtime; the VM seen by two agents during the move is not `:ambiguous_vm`; the scheduler picks the target by the placement filters. Needs the host compatibility checks first: CPU model (the cluster baseline, section 4), networks, pools and storage (shared, or copied, see section 2), libvirt connectivity host to host (a `qemu+tls` or `qemu+ssh` URI and the certificates or keys, which SVMM does not manage yet), a system connection, and a VM with no host-device passthrough or pinning to CPUs the target lacks (SAP VMs are pinned: refuse, or ask for a target with the same layout). Proto: `MigrateVmCommand` (additive). Not built (§23.5)
- [ ] Host compatibility checks for migration as a report before it: CPU model and generation, networks, pools, storage, huge pages and pinning, libvirt version; shown on the VM page ("can move to: host A, B; not C because ...")
- [~] Fencing: per-host BMC settings (Redfish through Req, IPMI through `ipmitool` when installed), power state, on, hard off, hard reset and cycle, admin only, audited, password stored encrypted (host page and REST `/hosts/:uuid/fencing`; mocks only). Using it automatically for failover is not done
- [x] Host topology report: sockets, cores, threads, NUMA cells with CPUs, memory, free memory, distances and huge pages (host page and REST `topology`)
- [x] Host PCI devices with IOMMU group, driver and NUMA node, and the host's own network interfaces (physical, bridge, bond, VLAN) in `host_resources`; shown on the host page
- [x] VM IP discovery from the guest agent, DHCP leases and the ARP table (`vm_addresses`), shown on the VM page and in the REST API
- [x] A PCI device the host uses is reported not assignable, with the reason (`assignable`, host page and REST)
- [x] Host identity for placement: CPU generation (`HostHardware.cpu_generation`), OS release (`OperatingSystem.id`, `version_id`) and the active TuneD profile (`HostCapabilities.tuned_profile`) are reported and shown on the host page
- [ ] Use them: refuse a live migration to an older CPU generation, and gate the SAP profile on a TuneD profile such as `sap-hana` or `virtual-host`
- [~] Capability gates: **huge pages configured is done** (`Svmm.HugePages`, a `hugepages` filter in `Placement`: the reserved total of the size asked must cover the VM's memory; unknown topology passes; 409 with the count; unit tests only, to try against the lab's real report); IOMMU enabled and VFIO available wait for passthrough; none of passthrough or privileged pinning on session-only hosts
- [~] VM spec and XML builder: CPU pinning (`vcpupin`, `emulatorpin`, `iothreadpin`), vCPU topology, NUMA (guest cells, strict binding to host nodes), huge pages (2 MiB, 1 GiB), locked memory, no balloon, cache passthrough: done in the agent (`internal/domainxml/tuning.go`, `VmSpec.Tuning` in the proto, checked against the host topology and refused on session connections; XML validated against libvirt's schema). `host-passthrough` was already the KVM default. The server, REST and create form pass `tuning` (2026-12-15); proto v0.3.0 is released
- [ ] VM spec and XML builder: PCI and GPU passthrough (`hostdev`, VFIO, SR-IOV), IOMMU group aware; by PCI address when pinned, by device class and count when cluster-managed
- [ ] Exclusive CPU and device accounting in the scheduler; CPU pinning and NUMA force a pinned workload (SAP), passthrough works in both modes but excludes the VM from live migration
- [ ] UI: pinning and passthrough in Create VM; held CPUs and devices on the VM and host pages
- [~] SAP host monitoring with `vhostmd` (mandatory for SAP). SAP's rule for the libvirt XML: the domain XML builder must configure a communication channel into the guest, preferably a **virtio-serial UNIX channel** (`<channel type='unix'><target type='virtio' name='org.github.vhostmd.1'/></channel>`), or else a **read-only shared-memory virtual disk**
  - [x] Domain XML builder: `VmSpec.Tuning.vhostmd` adds the virtio-serial unix channel `org.github.vhostmd.1` (libvirt chooses the socket path); `domainxml.HasVhostmd` tells whether a definition has it. The read-only shared-memory disk alternative is not built
  - [x] The agent reports whether `vhostmd` is installed, running, has the virtio transport on and looks where libvirt makes the sockets (proto v0.4.0, `HostCapabilities.vhostmd`); host page, REST and the cluster check show it. Tried on the lab (Leap 16.1) against the real package and service; no guest read the metrics yet
  - [x] A VM that asks for it is not placed on a host known to lack a working `vhostmd` (an agent that does not report it is allowed)
  - [ ] The VM page shows that the channel is attached
  - [ ] `define_vm` with raw XML: tell the operator when an SAP workload's XML lacks the channel or the disk
  - [x] SVMM does not install or configure `vhostmd`; the host setup, the operating systems that have it and the traps (virtio transport off by default, `channel_path` differs by libvirt version) are documented in the wiki page SAP-workloads
- [ ] A "SAP" VM profile that sets what SAP needs in one choice: pinned workload, CPU pinning and NUMA, huge pages, `host-passthrough`, vhostmd metrics (shown only on hosts that can do all of it)
- [ ] Hide, not disable, options a host cannot do (UEFI and PXE are shown disabled today); offer them under "Automatic" only if a host of the cluster can
- [ ] PXE by network attachment, not connection type: attach a VM to a host bridge (agent reports bridges, `qemu-bridge-helper` and iPXE ROMs), network first in boot order; gate PXE on that

## 7. Security, Users & Access Control

- [x] HTTPS of the web UI served by the server itself (`WEB_TLS=true|proxy|false`, `HTTPS_PORT`, `WEB_TLS_CERT`/`KEY`); plain HTTP redirects to it; documented with the way to run without TLS (architecture §21.23)
  - [ ] Reload the web certificate without a restart; ACME
- [~] mTLS for the server / agent gRPC channel (architecture §22.6, §21.17); works with hand-made certificates (`scripts/dev-pki.sh`)
  - [x] `svmm_grpc`: require and verify client certificates; bind the CloudEvent `source` to the certificate identity
  - [x] Agent: client certificate, CA pinning, TLS 1.3 minimum
  - [x] `--insecure` / `GRPC_TLS=false` development only: explicit on both ends, warning at startup and reconnect, documented as never for production
  - [ ] Bind `ConsoleTunnel` to the certificate identity too
  - [ ] `svmm pki` command (init CA, issue server cert, enrolment token, sign CSR, rotate, revoke)
  - [ ] `svmm-agent enroll` (token with CA fingerprint; offline CSR fallback)
  - [ ] Certificate renewal (systemd timer) and revocation list in EKV
  - [ ] Document the threat model and the limitation that agent identity is self-declared until mTLS lands
  - [ ] *(Later)* TPM-bound agent keys, FDO enrolment, WebAuthn for operator login
  - [ ] *(Future)* Operator pairing with a 5 digit short authentication string: pending hosts (heartbeat only) approved in the UI and added to a cluster, replacing manual token enrolment for interactive installs (architecture §22.6)
- [x] User management: create, change role and clusters, set password, revoke tokens, delete; change your own password
- [x] GUI for user management (`/admin/users`, admins only)
- [x] User permissions: viewer, power_user, admin enforced in the REST API and in the web UI (pages, events and cluster scope)
- [ ] Never persist secrets (cloud-init passwords, console credentials) in domain XML or topology

## 8. APIs & Integrations

- [x] Everything the web UI does is available in the REST API, except consoles (`GET /server` added; audit of 2026-12-09). Missing for integrations: webhooks or an event stream, pagination, API versioning policy, own-password change
- [~] CLI client: `svmmctl` (`../svmmctl`): first contributions under review (2026-12-18): PR #2 (skeleton: config, token, client, exit codes) and PR #3 (`vm` and `command` commands, `-wait`); review fixes pushed to both. CI does not run on them yet (fork workflows may need approval)
- [ ] Event stream or webhooks for integrations (VM and host changes, command results), with the same role and cluster checks as the REST API
- [ ] MCP server for LLM tool integration

## 9. Packaging & Distribution

- [x] The release checks its own settings at boot (`Svmm.Config.problems/1`, with `SERVER_IP`, long names, cookie, data dir, TLS files) and `rel/env.sh.eex` gives it its long name and cookie; `scripts/svmm_server.sh` is the development helper (`dev`, `build`, `sbom`)
- [x] SBOM: generated via `syft` or `mix_sbom` escript (`scripts/svmm_server.sh sbom` and `build` write `bom.cdx.json`) without embedding `sbom`/`hex_core` into mix.exs dependencies
- [ ] CI publishes `bom.cdx.json` with the release
- [x] Ship the release under systemd (`svmm.service` in the package)
- [~] Packages for SLES and Leap 16.0 and 16.1, x86_64 and aarch64, on OBS (`home:socon:svmm`: `svmm`, `svmm-agent`, and `otp28` for Erlang 28.5); systemd units, firewalld services, sysusers, secrets made in `%post`; every GitHub release triggers a build (`.github/workflows/obs.yml`). Installation: wiki Installation guide section 0. Not installed on the lab yet. Still open:
  - [ ] Server package: on first install create the CA and server certificate in `/etc/svmm/pki` (key `0600`, SELinux labels)
  - [ ] Agent package: generate the agent key locally; no enrolment in the scriptlet; make libvirt VNC listen on a unix socket / localhost only
  - [ ] Never ship a CA key or a shared key in any package
  - [ ] Delete the leftover `probe` package on OBS
- [ ] Agent packages for Ubuntu and Raspberry Pi OS (Debian packages; needs a Go new enough to build it)
- [ ] Packages for Mac OS X (brew formula for agent/CLI)
- [ ] Containerized deployment artifacts (Containerfile / Compose)

## 10. CI & Release

CI runs on all three repos (2026-12-10). Actions are on the current majors (checkout v7, setup-go v7, cache v6).

- [x] Tagged `svmm-proto` v0.1.0 and pinned the agent (`go.mod`) and the server (`apps/svmm_grpc/mix.exs`) to it; next tags are cut when the contract changes. (Original note: tag `svmm-proto` (for example `v0.1.0`, after pushing the commits with the new events) and pin both consumers to it: in `svmm-agent` run `go mod edit -dropreplace github.com/virtmm/svmm-proto` and `go get github.com/virtmm/svmm-proto@v0.1.0`; in `apps/svmm_grpc/mix.exs` replace the `path:` dependency with the git tag. The `replace => ../svmm-proto` line fails in CI because only one repo is checked out. Local development of both side by side then uses an uncommitted `go.work`
- [x] `svmm-agent` workflow: install `libvirt-dev` and `pkg-config` before `make lint` / `make test` (the agent builds with CGO against libvirt)
- [x] `svmm-proto` workflow: pin the protoc version (`arduino/setup-protoc` `version:`) to the one that wrote the committed files (`libprotoc 36.2`, now 37.0 since 2026-12-15, recorded in the generated headers), or `make check` fails on the header line
- [x] CI workflow for `SVMM` (`mix format --check-formatted`, `mix precommit`, Elixir 1.20.5 / OTP 28.5): added; the cluster test (a second BEAM node) needed `epmd` running on the runner, now started by the workflow and the test helper; remove the "Diagnose Erlang distribution" step from the workflow once the run is green
- [x] Dependencies of 2026-12-15: `ekv` 0.4.10, `durable_server` 0.1.9, `bandit`, `gettext`, `libcluster`, `phoenix`, `phoenix_live_view` 1.2.18, `plug`, `cowboy`, and grpc-go 1.86.0 in the agent and the proto (`mix precommit` and the agent tests pass; `hex_core` 0.22.0 resolved CVE via override in root mix.exs). `gun` 2.9 is not allowed by the `grpc` requirement


## 11. Operations: upgrades, versions, backup, monitoring (architecture §24)

- [ ] **Upgrades between versions (high priority, §24.1):** data version key `topology/meta/data_version`; numbered idempotent migrations run by the primary at boot, before the endpoint and the gRPC listener start (`migrate_default_cluster/0` becomes migration 1); a node refuses data newer than its code (so an old replica is not promoted onto new data); the package `%post` only restarts; downgrade is a restore of the backup taken before; a CI test boots the data of every released version; the upgrade order documented in the wiki
- [ ] **Agent version strategy (§24.2):** `proto_version` in `Registration` (additive proto release); the host page shows agent and proto versions; a table of the first proto version of each command and field (`clone_vm` v0.7.0, `remove_snapshot_files` v0.8.0, `change_vm_settings` v0.9.0, `tuning` v0.10.0, ...); `SvmmScheduler` refuses an action an agent is too old for with a clear reason and the UI hides it; supported skew: server minor n with agents n and n-1 (tested in CI), older agents connect but are unsupported, newer agents with a warning; "agent too old" badge; upgrade servers first, then agents host by host
- [ ] **Patch releases of an older line (§24.2):** branches `release-X.Y`, and an OBS package or subproject per older line (`home:socon:svmm:0.4`), because the release workflow points the one `svmm-agent` (or `svmm`) package at whatever release it is given
- [ ] **Backup of the control plane (§24.3):** `svmm backup DIR` through `EKV.backup/2` (online, member or observer), with a manifest (SVMM version, data version, node, time); run on a replica when there is one; systemd timer (off by default) and retention; restore documented and tested in CI; `scripts/BACKUP.sh` (stopped node) stays for now
- [ ] **Disaster recovery (§24.9):** a written plan per failure (a VM, a host, a pool, the primary, the whole site) with the recovery point (RPO) and recovery time (RTO) each backup gives; what must be kept outside the site (the `EKV` backup, `/etc/svmm` with the CA, `secret_key_base` and the fencing key, the VM backups); recovery of the control plane on new hardware from a backup alone (restore, the agents reconnect, hosts are re-adopted); restoring VMs from their backups on any host of a cluster; a drill that runs these steps in CI against the fake agent and by hand on the lab, with the time it took recorded
- [ ] **Replica sync status (§24.4):** `svmm replica-status`: per shard, the replica's applied progress for the primary's origin against the primary's last sequence; "synced as of T" or N writes behind; `svmm backup --wait-sync`; replica lag on the primary's Server page. Reads EKV shard state (as `EKV.info/1` does), so propose a public sync status to EKV upstream and pin it with a test
- [ ] **Monitoring (§24.5):** `GET /healthz`; Prometheus metrics (agents, commands by status and latency, placement refusals, EKV latency, replica lag, audit failures); example alert rules; nothing extra on a replica
- [ ] **Real libvirt in CI (§24.6):** a scheduled job against nested KVM or a lab VM running create, start, settings, tuning, snapshots, clone and delete; today these are tried by hand and recorded here
- [ ] **Scale tests (§24.6):** the fake agent with many hosts and VMs (for example 50 and 2000) to measure the inventory, PubSub and the LiveViews
- [ ] **Releases across the repositories (§24.6):** changelogs, release notes with the supported server, agent and proto versions, a support policy
- [ ] **Quotas (§24.7):** VMs, memory and vCPUs per cluster and per user, enforced as a placement filter
- [ ] **Agent hardening:** the agent runs as root; limit what it can touch (systemd sandboxing, a dedicated user in the `libvirt` group where the connection allows it), and refuse existing-disk paths outside the host's pools unless an admin allows them

## UI follow-ups (design only)

- [x] Volumes of a pool on demand: command plus a dedicated reply message, short server-side cache, stale value shown with its age, timeout, refresh button, limit/paging
- [x] Network detail from the agent: DHCP range, domain, static host entries, leases, IPv6 (additive proto fields)
- [ ] Cluster-level networks and storage, derived from the hosts (not before clusters can be compared)
- [ ] Header status indicator for hosts that need attention
- [x] VNC console toolbar: full screen, scaling, quality, special keys (Ctrl+Alt+Del and others); clipboard sync still open
- [x] REST API `/api/v1` with bearer tokens, role and per-cluster authorization, audit trail (see §21.16)
- [x] Enforce roles and cluster scope in the web UI, audit UI actions, admin page for users and cluster access
- [ ] Capabilities for every guest architecture and machine type (done in the agent: `guests` and `guest_machines`); the UI does not use them yet to offer other architectures when creating a VM
- [x] REST API for virtual networks (create, start, stop, delete, autostart)
- [ ] A way to check that networks and pools match across a cluster
- [x] Cluster page lists its hosts (state, VMs, CPUs, memory, vhostmd) with links to the VM list filtered by cluster and by host; an admin moves a host to Default after a confirmation. List filters live in the URL (`SvmmWeb.ListFilters`, one builder for every link, a removable chip per cluster or host). The old link `?filters[cluster]=` from the cluster page never filtered (the lists read `?cluster=`); fixed.
- [ ] Try to fix configuration errors from the cluster page (not built, design only): make a network or storage pool the same on every host (define the missing network, start the inactive one, create the pool), as a preview of what will be done and then commands through the scheduler; also bring a host back to health. Findings that cannot be fixed by SVMM stay as advice.
- [ ] Rate-limit failed token authentication; JWT/OIDC to replace API tokens; token scopes narrower than a role

## Found on the real libvirt host (see architecture §21.21)

- [ ] Connection picker in the create-VM form (system or session connection of the host); today only the REST `agent_id` does it
- [x] Use libvirt lifecycle events instead of, or as well as, the 5 s VM poll (`hypervisor.ChangeNotifier`, `internal/libvirt/events.go`); pool and network events are not used yet
- [ ] Poll or listen for pool, network and volume changes made outside SVMM (the resources report is every 30 s, volumes only on request)
- [ ] Proto comment of `HostHardware.uuid`: it is a hash of the machine id, not the id itself (needs `make generate`)
- [ ] Offer virtio-scsi as the controller model of new SCSI disks in the form, and a stable boot order when a disk is added
