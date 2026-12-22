#
# spec file for package svmm
#
# Copyright (c) 2026 the SVMM authors
# Licensed under the Apache License, Version 2.0.
#

# The release carries its own Erlang runtime (ERTS), so the installed Erlang is not needed.
%global debug_package %{nil}
%global __os_install_post %{nil}
%global _firewalld_dir %{_prefix}/lib/firewalld/services
# UsrEtc: the defaults of the package are in /usr/etc, the administrator's settings in /etc.
%{!?_distconfdir:%global _distconfdir %{_prefix}/etc}

Name:           svmm
Version:        0.5.4
Release:        0
Summary:        Simple Virtual Machine Manager: control plane for libvirt hosts
License:        Apache-2.0
URL:            https://github.com/virtmm/SVMM
Source0:        %{name}-%{version}.tar.gz
# The Hex and Git dependencies and the compiled web assets, made by the GitHub workflow
# (.github/workflows/obs.yml) and fetched by the download_url service: OBS builds have no network.
Source1:        svmm-bundle.tar.gz
BuildRequires:  elixir >= 1.20
BuildRequires:  elixir-hex
BuildRequires:  erlang >= 28
BuildRequires:  erlang-rebar3
BuildRequires:  gcc
BuildRequires:  git-core
BuildRequires:  make
BuildRequires:  systemd-rpm-macros
# Makes the svmm user and group from packaging/svmm.sysusers, and the user(svmm) and group(svmm)
# provides that rpm asks for because files are owned by the svmm group.
BuildRequires:  sysuser-tools
%sysusers_requires
%{?systemd_requires}
Requires:       iproute2
Requires:       openssl
Recommends:     firewalld
Recommends:     iputils
Recommends:     vhostmd
Suggests:       svmm-agent

%description
SVMM manages virtual machines on libvirt hosts. This is the control plane: the web UI and
REST API, the scheduler and the topology store, and the gRPC channel the SVMM agents
(package svmm-agent) connect to. It is one Elixir release that includes its Erlang
runtime. A primary and its replicas run the same package; failover is manual.

After installing: set SERVER_IP in /etc/svmm/svmm.conf (it overrides the defaults of
/usr/etc/svmm/svmm.conf, which is not edited), make the certificates with
svmm-pki, then start the service with: systemctl enable --now svmm

%prep
%autosetup -p1
tar xzf %{SOURCE1}
test -d deps && test -d apps/svmm_web/priv/static/assets

%build
export MIX_ENV=prod
# Mix finds Hex only as an archive; the elixir-hex package ships it as an Elixir library.
export MIX_HOME=$PWD/.mix
mkdir -p "$MIX_HOME/archives/hex"
ln -sfn %{_prefix}/lib/elixir/lib/hex "$MIX_HOME/archives/hex/hex"
export HEX_OFFLINE=1
export MIX_REBAR3=%{_bindir}/rebar3
export EKV_BUILD=1
export SVMM_VERSION=%{version}
export LANG=C.UTF-8
mix release svmm --path release --overwrite
%sysusers_generate_pre packaging/svmm.sysusers svmm svmm.conf

%check
# The release and every app carry the package version (SVMM_VERSION), and the release runs.
test "$(cut -d' ' -f2 release/releases/start_erl.data)" = "%{version}"
for app in svmm svmm_topology svmm_scheduler svmm_grpc svmm_web; do
  test -f release/lib/$app-%{version}/ebin/$app.app
done
test "$(release/bin/svmm version)" = "svmm %{version}"

%install
install -d %{buildroot}%{_prefix}/lib/svmm
cp -a release/. %{buildroot}%{_prefix}/lib/svmm/
# A cookie made at build time would be the same on every installation: %%post makes one.
rm -f %{buildroot}%{_prefix}/lib/svmm/releases/COOKIE
install -d %{buildroot}%{_bindir}
cat > %{buildroot}%{_bindir}/svmm <<'WRAP'
#!/bin/sh
# From /: the Erlang VM does not boot in a folder its user cannot read (sudo -u svmm from a home
# folder), and the release scripts would read a ./svmm.conf of the current folder.
cd / || exit 1
exec /usr/lib/svmm/bin/svmm "$@"
WRAP
chmod 0755 %{buildroot}%{_bindir}/svmm
install -m 0755 scripts/svmm-promote %{buildroot}%{_bindir}/svmm-promote
install -m 0755 scripts/dev-pki.sh %{buildroot}%{_bindir}/svmm-pki
install -D -m 0644 packaging/svmm.service %{buildroot}%{_unitdir}/svmm.service
install -D -m 0644 packaging/svmm.sysusers %{buildroot}%{_sysusersdir}/svmm.conf
install -D -m 0644 packaging/svmm.conf %{buildroot}%{_distconfdir}/svmm/svmm.conf
install -d -m 0750 %{buildroot}%{_sysconfdir}/svmm
install -d -m 0750 %{buildroot}%{_sysconfdir}/svmm/pki
install -D -m 0644 packaging/svmm.firewalld.xml %{buildroot}%{_firewalld_dir}/svmm.xml
install -D -m 0644 packaging/svmm-agent.firewalld.xml %{buildroot}%{_firewalld_dir}/svmm-agent.xml
install -D -m 0644 packaging/svmm-cluster.firewalld.xml %{buildroot}%{_firewalld_dir}/svmm-cluster.xml

%pre -f svmm.pre
%service_add_pre svmm.service

%post
%service_add_post svmm.service
conf=%{_sysconfdir}/svmm/svmm.conf
# The defaults are in /usr/etc/svmm/svmm.conf and are never edited. /etc/svmm/svmm.conf holds the
# administrator's settings and the secrets: made on the first install, with only what is local,
# and never replaced afterwards (an upgrade from 0.5.3 or earlier keeps its complete file).
if [ "$1" -eq 1 ]; then
  umask 077
  if [ ! -f "$conf" ]; then
    cat > "$conf" <<'CONF'
# Settings of this SVMM server. They override the defaults of /usr/etc/svmm/svmm.conf (read that
# file for every setting and its explanation; it is replaced on update and can be read-only, so it
# is not edited). Put here only what you change, for example SERVER_IP (required). Values are read
# literally: no quotes. This file holds secrets: keep it private, and use the same ERLANG_COOKIE on
# every node of the cluster.
CONF
  fi
  if ! grep -q '^SECRET_KEY_BASE=' "$conf"; then
    key=$(head -c 64 /dev/urandom | base64 | tr -d '\n=' | tr '+/' '-_')
    [ -n "$key" ] && printf 'SECRET_KEY_BASE=%%s\n' "$key" >> "$conf"
  fi
  if ! grep -q '^ERLANG_COOKIE=' "$conf"; then
    cookie=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
    [ -n "$cookie" ] && printf 'ERLANG_COOKIE=%%s\n' "$cookie" >> "$conf"
  fi
  chown root:svmm "$conf"; chmod 0640 "$conf"
fi
# Web UI and agent channel are opened in the default zone of a running firewalld. The cluster
# service (svmm-cluster, for a replica) is only defined: the operator opens it, for the other
# node only. Nothing else about the firewall is changed.
if [ "$1" -eq 1 ] && command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --reload >/dev/null 2>&1 || :
  for s in svmm svmm-agent; do
    firewall-cmd --permanent --add-service=$s >/dev/null 2>&1 || :
    firewall-cmd --add-service=$s >/dev/null 2>&1 || :
  done
fi

%preun
%service_del_preun svmm.service
# On removal, while the service definitions still exist: take them out of the running firewall
# and of the permanent configuration (in %%postun the running firewall kept them until a reload).
if [ "$1" -eq 0 ] && command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  for s in svmm svmm-agent svmm-cluster; do
    firewall-cmd --remove-service=$s >/dev/null 2>&1 || :
    firewall-cmd --permanent --remove-service=$s >/dev/null 2>&1 || :
  done
fi

%postun
%service_del_postun svmm.service

%files
%license LICENSE
%doc README.md
%{_bindir}/svmm
%{_bindir}/svmm-promote
%{_bindir}/svmm-pki
%{_prefix}/lib/svmm
%{_unitdir}/svmm.service
%{_sysusersdir}/svmm.conf
%dir %{_prefix}/lib/firewalld
%dir %{_firewalld_dir}
%{_firewalld_dir}/svmm.xml
%{_firewalld_dir}/svmm-agent.xml
%{_firewalld_dir}/svmm-cluster.xml
%dir %attr(0750,root,svmm) %{_sysconfdir}/svmm
%dir %{_distconfdir}/svmm
%{_distconfdir}/svmm/svmm.conf
%ghost %config(noreplace) %attr(0640,root,svmm) %{_sysconfdir}/svmm/svmm.conf
%dir %attr(0750,root,svmm) %{_sysconfdir}/svmm/pki

%changelog
