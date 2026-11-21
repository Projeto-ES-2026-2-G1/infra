#!/usr/bin/env bash
# Bootstrap do cluster K3s (idempotente). Roda como root numa VM Ubuntu/Debian com systemd.
set -euo pipefail

K3S_VERSION="v1.37.2+k3s1"
K3S_CONFIG_DIR="/etc/rancher/k3s"
K3S_CONFIG="$K3S_CONFIG_DIR/config.yaml"
KUBECONFIG_FILE="/etc/rancher/k3s/k3s.yaml"

log() { printf '[bootstrap] %s\n' "$*"; }
die() { printf '[bootstrap] erro: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "rode como root (sudo $0)"
command -v systemctl >/dev/null 2>&1 || die "systemd é obrigatório"
command -v curl >/dev/null 2>&1 || die "curl é obrigatório"

mkdir -p "$K3S_CONFIG_DIR"
want_config='write-kubeconfig-mode: "0644"'
if [ -f "$K3S_CONFIG" ]; then
  grep -qxF "$want_config" "$K3S_CONFIG" || printf '%s\n' "$want_config" >> "$K3S_CONFIG"
else
  printf '%s\n' "$want_config" > "$K3S_CONFIG"
fi

installed_version=""
if command -v k3s >/dev/null 2>&1; then
  installed_version="$(k3s --version | awk 'NR==1{print $3}')"
fi
if [ "$installed_version" = "$K3S_VERSION" ] && systemctl is-active --quiet k3s; then
  log "K3s $K3S_VERSION já instalado e ativo — pulando instalação"
else
  if [ -n "$installed_version" ]; then
    log "versão instalada ($installed_version) difere do pin ($K3S_VERSION) — reinstalando"
  fi
  log "instalando K3s $K3S_VERSION"
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="$K3S_VERSION" sh -s -
fi

export KUBECONFIG="$KUBECONFIG_FILE"
log "aguardando nó Ready"
k3s kubectl wait --for=condition=Ready node --all --timeout=180s

log "cluster operante:"
k3s kubectl get nodes
k3s kubectl get storageclass
k3s kubectl get ingressclass
