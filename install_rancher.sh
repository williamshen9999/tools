#!/bin/bash

# ==============================================================================
# Script: install_rancher.sh
# Description: Automate K3s/RKE2 + Rancher (Prime by default, or Community)
#              with Step-by-Step UI feedback.
# ==============================================================================

set -e 

# ------------------------------------------------------------------------------
# Offline bundle builder (AIRGAP=B). Run it on a CONNECTED Linux amd64 machine; it downloads everything that AIRGAP=Y
# needs into one directory that you copy to the air-gapped VM (AIRGAP_BUNDLE=<dir>).
#   rke2/ (tarball, images, checksums, install.sh)  helm/  charts/ (rancher-<ver>.tgz)  manifests/ (local-path)
#   hauler/ (hauler binary + rancher-airgap.tar.zst with every container image)  uiext/ (optional UI extension chart)
# Settings: AIRGAP_OUT (default ./airgap-bundle), RKE2_VERSION (default: stable channel), RANCHER_IMAGE_TAG (Prime image tag),
#   PRIME_SYSTEM_DEFAULT_REGISTRY, UI_EXT_CHART_URL (optional .tgz URL of the UI extension chart),
#   EXTRA_IMAGES_FILE (one image per line, replaces the built-in list below).
# ------------------------------------------------------------------------------
build_airgap_bundle() {
    local OUT="${AIRGAP_OUT:-$PWD/airgap-bundle}" HELM_BIN CHART REPO URL VF IMGS TAG H RURL f
    PRIME_SYSTEM_DEFAULT_REGISTRY="${PRIME_SYSTEM_DEFAULT_REGISTRY:-stgregistry.suse.com}"
    mkdir -p "$OUT"/{rke2,helm,charts,hauler,manifests,uiext}
    for f in curl zstd tar; do command -v "$f" >/dev/null || { echo "ERROR: missing tool: $f"; exit 1; }; done
    RKE2_VERSION="${RKE2_VERSION:-$(curl -fsS https://update.rke2.io/v1-release/channels/stable -o /dev/null -w '%{url_effective}' -L | sed 's#.*/##')}"

    echo "==> RKE2 ${RKE2_VERSION}"
    RURL="https://github.com/rancher/rke2/releases/download/${RKE2_VERSION//+/%2B}"
    for f in rke2.linux-amd64.tar.gz rke2-images.linux-amd64.tar.zst sha256sum-amd64.txt; do curl -fL --retry 6 --retry-delay 15 --retry-all-errors -o "$OUT/rke2/$f" "$RURL/$f"; done
    curl -fsSL --retry 6 --retry-delay 15 --retry-all-errors -o "$OUT/rke2/install.sh" https://get.rke2.io; chmod +x "$OUT/rke2/install.sh"
    ( cd "$OUT/rke2" && grep -E " (rke2.linux-amd64.tar.gz|rke2-images.linux-amd64.tar.zst)$" sha256sum-amd64.txt | sha256sum -c - )
    echo "$RKE2_VERSION" > "$OUT/rke2/VERSION"

    echo "==> helm"
    local HELM_VER; HELM_VER="$(curl -fsSL --retry 6 --retry-all-errors https://get.helm.sh/helm-latest-version | tr -d '[:space:]')"
    curl -fL --retry 6 --retry-delay 15 --retry-all-errors -o "$OUT/helm/helm-${HELM_VER}-linux-amd64.tar.gz" "https://get.helm.sh/helm-${HELM_VER}-linux-amd64.tar.gz"
    if command -v helm >/dev/null; then HELM_BIN=helm; else tar -xzf "$OUT/helm/helm-${HELM_VER}-linux-amd64.tar.gz" -C /tmp linux-amd64/helm; HELM_BIN=/tmp/linux-amd64/helm; fi

    echo "==> Rancher chart"
    if [ "$RANCHER_EDITION" = prime ]; then REPO=rancher-prime; URL=https://charts.rancher.com/server-charts/prime
    elif [ "$RANCHER_CHANNEL" = stable ]; then REPO=rancher-latest; URL=https://releases.rancher.com/server-charts/latest
    else REPO=rancher-alpha; URL=https://releases.rancher.com/server-charts/alpha; fi
    "$HELM_BIN" repo add "$REPO" "$URL" >/dev/null; "$HELM_BIN" repo update >/dev/null
    VF=""; [ -n "${VERSION:-}" ] && VF="--version $VERSION"; [ "$RANCHER_CHANNEL" = alpha ] && VF="$VF --devel"
    "$HELM_BIN" pull "$REPO/rancher" $VF -d "$OUT/charts"
    CHART="$(ls "$OUT"/charts/rancher-*.tgz | head -1)"; echo "    $CHART"

    echo "==> local-path StorageClass manifest"
    curl -fsSL --retry 6 --retry-delay 15 --retry-all-errors -o "$OUT/manifests/local-path-storage.yaml" https://raw.githubusercontent.com/rancher/local-path-provisioner/master/deploy/local-path-storage.yaml

    echo "==> image list"
    IMGS="$(mktemp)"
    TAG="${RANCHER_IMAGE_TAG:-$("$HELM_BIN" show chart "$CHART" | awk '/^appVersion:/{print $2}')}"
    echo "${PRIME_SYSTEM_DEFAULT_REGISTRY}/rancher/rancher-server:${TAG}" >> "$IMGS"
    if [ -n "${EXTRA_IMAGES_FILE:-}" ]; then grep -vE '^\s*(#|$)' "$EXTRA_IMAGES_FILE" >> "$IMGS"; else cat >> "$IMGS" <<'IMAGES'
stgregistry.suse.com/rancher/rancher-assets:v2.16-20261216T0118Z
stgregistry.suse.com/rancher/rancher-webhook:v0.12.3
stgregistry.suse.com/rancher/fleet:v0.17.1
stgregistry.suse.com/rancher/fleet-agent:v0.17.1
stgregistry.suse.com/rancher/shell:v0.9.2
stgregistry.suse.com/rancher/system-upgrade-controller:v0.21.1
stgregistry.suse.com/rancher/scc-operator:v0.5.5
stgregistry.suse.com/rancher/turtles:v0.28.1
stgregistry.suse.com/rancher/cluster-api-controller:v1.14.4_turtles.3
docker.io/rancher/local-path-provisioner:v0.0.39
docker.io/library/busybox:latest
IMAGES
    fi
    sort -u "$IMGS" -o "$IMGS"; sed 's/^/    /' "$IMGS"

    echo "==> hauler store (all images into one archive)"
    # same installer the upstream air-gap workflow uses (installs /usr/local/bin/hauler, needs sudo)
    command -v hauler >/dev/null || { curl -fsSL --retry 6 --retry-delay 20 --retry-all-errors -o /tmp/get-hauler.sh https://get.hauler.dev && sudo bash /tmp/get-hauler.sh; }
    cp "$(command -v hauler)" "$OUT/hauler/hauler"; hauler version
    H="$OUT/hauler/hauler"; export HAULER_STORE_DIR="$OUT/hauler/store"; rm -rf "$HAULER_STORE_DIR"
    while read -r f; do echo "    add $f"; "$H" store add image "$f" --platform linux/amd64; done < "$IMGS"
    ( cd "$OUT/hauler" && "$H" store save --filename rancher-airgap.tar.zst )
    rm -rf "$HAULER_STORE_DIR"

    if [ -n "${UI_EXT_CHART_URL:-}" ]; then echo "==> UI extension chart"; curl -fL --retry 5 --retry-delay 10 --retry-all-errors -o "$OUT/uiext/$(basename "$UI_EXT_CHART_URL")" "$UI_EXT_CHART_URL"; fi
    du -sh "$OUT"; echo "Bundle ready: $OUT -> copy it to the air-gapped VM, then run: AIRGAP=Y AIRGAP_BUNDLE=<dir> ./install_rancher.sh"
}

# --- [STEP 0] Initial Setup Questions ---
echo "=================================================="
echo " [STEP 0] Initial Setup Questions"
echo "=================================================="

# Every question below can be preset through an environment variable, which makes
# unattended runs possible, e.g.:
#   EDITION=prime PLATFORM=rke2 CHANNEL_INPUT=a VERSION= RUN_PREINSTALL=Y INSTALL_CERT_MANAGER=N ./install_rancher.sh
# A variable that is set (even to an empty string) is not asked again.

# Q0: Choose Rancher edition (Prime is the default)
while true; do
    if [ -z "${EDITION:-}" ]; then
        read -p ">> Rancher edition? (p for Prime / c for Community) [default: p]: " EDITION
        EDITION="${EDITION:-p}"
    fi
    case "$EDITION" in
        [Pp]* ) RANCHER_EDITION="prime"; break;;
        [Cc]* ) RANCHER_EDITION="community"; break;;
        * ) echo "Please answer 'p' (Prime) or 'c' (Community)."; EDITION="";;
    esac
done

# Q1: Choose Platform
if [ -z "${PLATFORM+x}" ]; then
    read -p ">> Do you want to install rke2 or k3s? (or 'existing' to reuse the cluster of KUBE_CONTEXT) [default: rke2]: " PLATFORM
fi
PLATFORM="${PLATFORM:-rke2}"

# Q2: Choose Rancher Channel
#   Community: stable = releases.rancher.com/.../latest, alpha = .../alpha
#   Prime:     there is a single chart repo; "a" adds --devel so pre-releases (rc/alpha) are allowed
while true; do
    if [ -z "${CHANNEL_INPUT:-}" ]; then
        read -p ">> Rancher version type? (s for stable / a for alpha, i.e. pre-releases) [default: s]: " CHANNEL_INPUT
        CHANNEL_INPUT="${CHANNEL_INPUT:-s}"
    fi
    case "$CHANNEL_INPUT" in
        [Ss]* ) RANCHER_CHANNEL="stable"; break;;
        [Aa]* ) RANCHER_CHANNEL="alpha"; break;;
        * ) echo "Please answer 's' or 'a'."; CHANNEL_INPUT="";;
    esac
done

# Q1b: Air-gapped install from the very first step (default: N = normal, online install)
#   Y = the machine has NO internet from now on: RKE2, Helm, Rancher and every container image come from a bundle that
#       AIRGAP=B created on a connected machine (AIRGAP_BUNDLE=<dir>). A private registry (hauler) is
#       started on the node and containerd mirrors are written before RKE2 starts. Needs PLATFORM=rke2, Prime edition.
if [ -z "${AIRGAP+x}" ]; then
    read -p ">> Air-gapped install (no internet; everything comes from an offline bundle)? (Y/N, or B = only BUILD the offline bundle on this connected machine) [default: N]: " AIRGAP
fi
AIRGAP="${AIRGAP:-N}"
if [[ "$AIRGAP" =~ ^[Bb] ]]; then
    AIRGAP=build
elif [[ "$AIRGAP" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]; then
    AIRGAP=true
    if [ "$PLATFORM" != "rke2" ]; then echo "ERROR: AIRGAP=Y supports PLATFORM=rke2 only (got '$PLATFORM')."; exit 1; fi
    if [[ "$RANCHER_EDITION" != "prime" ]]; then echo "ERROR: AIRGAP=Y supports the Prime edition only."; exit 1; fi
    if [ -z "${AIRGAP_BUNDLE:-}" ]; then read -p ">> Path of the offline bundle directory (from build_airgap_bundle.sh): " AIRGAP_BUNDLE; fi
    AIRGAP_BUNDLE="$(cd "$AIRGAP_BUNDLE" 2>/dev/null && pwd)" || { echo "ERROR: AIRGAP_BUNDLE directory not found."; exit 1; }
    for f in rke2/rke2.linux-amd64.tar.gz rke2/rke2-images.linux-amd64.tar.zst rke2/install.sh hauler/hauler hauler/rancher-airgap.tar.zst manifests/local-path-storage.yaml; do
        [ -e "$AIRGAP_BUNDLE/$f" ] || { echo "ERROR: bundle is incomplete, missing $f"; exit 1; }
    done
    ls "$AIRGAP_BUNDLE"/charts/rancher-*.tgz >/dev/null 2>&1 || { echo "ERROR: bundle has no charts/rancher-*.tgz"; exit 1; }
    AIRGAP_REGISTRY_PORT="${AIRGAP_REGISTRY_PORT:-5000}"
    # The VM is cut off from the internet by iptables (default). Only this one IP may still reach the VM (ssh, Rancher UI):
    # by default the address you are connected from (SSH_CONNECTION). AIRGAP_ISOLATE=N leaves the network alone.
    AIRGAP_ISOLATE="${AIRGAP_ISOLATE:-Y}"
    if [[ "$AIRGAP_ISOLATE" =~ ^[Yy] ]]; then
        AIRGAP_ALLOW_IP="${AIRGAP_ALLOW_IP:-${SSH_CONNECTION%% *}}"
        if [ -z "$AIRGAP_ALLOW_IP" ]; then read -p ">> The ONLY IP that may still connect to this VM (e.g. your workstation): " AIRGAP_ALLOW_IP; fi
        [ -n "$AIRGAP_ALLOW_IP" ] || { echo "ERROR: AIRGAP_ALLOW_IP is needed to isolate the VM."; exit 1; }
    fi
    # Nothing can be built or published without internet; a UI extension chart in the bundle is installed in STEP 8.
    [[ "${BUILD_UI_EXT:-N}" =~ ^[Yy]$ ]] && echo "--> AIRGAP=Y: building/publishing the UI extension needs internet; will install uiext/*.tgz from the bundle instead."
    BUILD_UI_EXT=N
else
    AIRGAP=false
fi

# Q3: Choose Version
if [ -z "${VERSION+x}" ]; then
    read -p ">> Enter Rancher version (blank for latest ${RANCHER_CHANNEL}): " VERSION
fi

if [ "$AIRGAP" = "build" ]; then
    [[ "$RANCHER_EDITION" == "prime" ]] || { echo "ERROR: the offline bundle supports the Prime edition only."; exit 1; }
    build_airgap_bundle
    exit 0
fi

# Q4: SBOM Scanner Pre-install
if [ -z "${RUN_PREINSTALL+x}" ]; then
    read -p ">> Enable SBOMScanner pre-install (StorageClass)? (Y/N) [default: Y]: " RUN_PREINSTALL
fi
RUN_PREINSTALL="${RUN_PREINSTALL:-Y}"

# Q4b: cert-manager (Rancher needs it only for its default generated certificate; the SBOMScanner install wizard installs
# its own cert-manager, so by default we do NOT install one and give Rancher a self-signed certificate instead)
if [ -z "${INSTALL_CERT_MANAGER+x}" ]; then
    read -p ">> Install cert-manager now? (Y/Yes or N) [default: N]: " INSTALL_CERT_MANAGER
fi
INSTALL_CERT_MANAGER="${INSTALL_CERT_MANAGER:-N}"
if [[ "$INSTALL_CERT_MANAGER" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]; then WITH_CERT_MANAGER=true; else WITH_CERT_MANAGER=false; fi

# Q5: Build and install the SBOMScanner UI extension
if [ -z "${BUILD_UI_EXT+x}" ]; then
    read -p ">> Also build and install the latest SBOMScanner UI extension? (Y/N) [default: N]: " BUILD_UI_EXT
fi
BUILD_UI_EXT="${BUILD_UI_EXT:-N}"

# Q6: How to install it (only asked when the UI extension is built)
#   R = publish it to your own public GitHub fork and add that fork to Rancher as a Repository (default)
#   D = Developer load: build here and serve it yourself (needs an SSH tunnel / local server)
if [[ "$BUILD_UI_EXT" =~ ^[Yy]$ ]] && [ -z "${UI_EXT_METHOD+x}" ]; then
    read -p ">> UI extension install method: [R] publish to your GitHub fork + add it to Rancher as a Repository, [D] Developer load (R/D) [default: R]: " UI_EXT_METHOD
fi
UI_EXT_METHOD="${UI_EXT_METHOD:-R}"

# Q7 (method D): create the UIPlugin for the developer build
if [[ "$BUILD_UI_EXT" =~ ^[Yy]$ ]] && [[ "$UI_EXT_METHOD" =~ ^[Dd] ]] && [ -z "${UI_EXT_PLUGIN+x}" ]; then
    read -p ">> Also create the UIPlugin so Rancher loads it (no Developer Load needed; you still serve the build)? (Y/N) [default: N]: " UI_EXT_PLUGIN
fi
UI_EXT_PLUGIN="${UI_EXT_PLUGIN:-N}"

# Q7 (method R): the fork to publish to and a token that can push to it
if [[ "$BUILD_UI_EXT" =~ ^[Yy]$ ]] && [[ ! "$UI_EXT_METHOD" =~ ^[Dd] ]]; then
    if [ -z "${UI_EXT_FORK:-}" ]; then
        read -p ">> Your PUBLIC GitHub fork of rancher/security-ui-exts, as <user>/<repo> (e.g. myuser/security-ui-exts): " UI_EXT_FORK
    fi
    if [ -z "$UI_EXT_FORK" ]; then echo "ERROR: a GitHub fork (<user>/<repo>) is needed to publish the UI extension."; exit 1; fi
    if [ -z "${GITHUB_TOKEN:-}" ]; then
        read -r -s -p ">> GitHub token with push access to ${UI_EXT_FORK} (input is hidden): " GITHUB_TOKEN; echo
    fi
    if [ -z "$GITHUB_TOKEN" ]; then echo "ERROR: a GitHub token is needed to push the published UI extension to ${UI_EXT_FORK}."; exit 1; fi
fi

echo -e "\nStarting deployment of $PLATFORM with Rancher $RANCHER_EDITION ($RANCHER_CHANNEL)...\n"

# --- [STEP 1] Install K3s or RKE2 ---
echo "=================================================="
echo " [STEP 1] Installing $PLATFORM Infrastructure"
echo "=================================================="
if [ "$AIRGAP" = "true" ] && [[ "$AIRGAP_ISOLATE" =~ ^[Yy] ]]; then
    echo "--> AIRGAP: cutting this VM off from the network. Only ${AIRGAP_ALLOW_IP} (and the node/pod networks) stay allowed."
    AG_NODE="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP '(?<=src\s)\d+(\.\d+){3}' | head -1)"
    [ -n "$AG_NODE" ] || AG_NODE="$(ip -4 addr show scope global | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n 1)"
    sudo tee /usr/local/sbin/airgap-firewall.sh >/dev/null <<'FWEOF'
#!/bin/bash
# usage: airgap-firewall.sh on <ALLOWED_IP> <NODE_IP> | off      (rules are not persistent: a reboot also removes them)
off(){ iptables -D INPUT -j AIRGAP-IN 2>/dev/null; iptables -D OUTPUT -j AIRGAP-OUT 2>/dev/null; iptables -D FORWARD -j AIRGAP-FWD 2>/dev/null
 for c in IN OUT FWD; do iptables -F AIRGAP-$c 2>/dev/null; iptables -X AIRGAP-$c 2>/dev/null; done; echo OFF; }
if [ "$1" = off ]; then off; exit 0; fi
ALLOW=$2; NODE=$3; off >/dev/null
for c in IN OUT FWD; do iptables -N AIRGAP-$c; done
A(){ iptables -A "$@"; }
A AIRGAP-IN -i lo -j ACCEPT; A AIRGAP-IN -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
A AIRGAP-IN -s $ALLOW -j ACCEPT; A AIRGAP-IN -s $NODE -j ACCEPT; A AIRGAP-IN -s 10.42.0.0/16 -j ACCEPT; A AIRGAP-IN -s 10.43.0.0/16 -j ACCEPT; A AIRGAP-IN -j DROP
A AIRGAP-OUT -o lo -j ACCEPT; A AIRGAP-OUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
A AIRGAP-OUT -d $ALLOW -j ACCEPT; A AIRGAP-OUT -d $NODE -j ACCEPT; A AIRGAP-OUT -d 10.42.0.0/16 -j ACCEPT; A AIRGAP-OUT -d 10.43.0.0/16 -j ACCEPT; A AIRGAP-OUT -j REJECT
A AIRGAP-FWD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
A AIRGAP-FWD -s $ALLOW -j ACCEPT; A AIRGAP-FWD -s $NODE -j ACCEPT
A AIRGAP-FWD -s 10.42.0.0/16 -d 10.42.0.0/16 -j ACCEPT; A AIRGAP-FWD -s 10.42.0.0/16 -d 10.43.0.0/16 -j ACCEPT
A AIRGAP-FWD -s 10.42.0.0/16 -d $NODE -j ACCEPT; A AIRGAP-FWD -s 10.42.0.0/16 -d $ALLOW -j ACCEPT; A AIRGAP-FWD -j REJECT
iptables -I INPUT 1 -j AIRGAP-IN; iptables -I OUTPUT 1 -j AIRGAP-OUT; iptables -I FORWARD 1 -j AIRGAP-FWD
echo ON
FWEOF
    sudo chmod 755 /usr/local/sbin/airgap-firewall.sh
    sudo /usr/local/sbin/airgap-firewall.sh on "$AIRGAP_ALLOW_IP" "$AG_NODE"
    if curl -s -m 8 -o /dev/null https://github.com; then echo "ERROR: the VM can still reach the internet; air-gap isolation failed."; exit 1; fi
    echo "--> Isolated (github.com unreachable). Remove with: sudo /usr/local/sbin/airgap-firewall.sh off   (or reboot the VM)"
fi

if [[ "$PLATFORM" == "existing" ]]; then
    # Reuse a cluster that is already running (e.g. Rancher Desktop). Nothing is installed here.
    # Use a throw-away kubeconfig so the user's global current-context is never changed.
    : "${KUBE_CONTEXT:?PLATFORM=existing needs KUBE_CONTEXT, e.g. KUBE_CONTEXT=rancher-desktop}"
    EXISTING_KUBECONFIG="$(mktemp)"
    kubectl config view --minify --flatten --context "$KUBE_CONTEXT" > "$EXISTING_KUBECONFIG"
    export KUBECONFIG="$EXISTING_KUBECONFIG"
    echo "--> Using existing cluster from context '$KUBE_CONTEXT':"
    kubectl get nodes -o wide
elif [[ "$PLATFORM" == "k3s" ]]; then
    SERVICE_NAME="k3s"
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        echo "--> Running K3s installation script..."
        curl -sfL https://get.k3s.io | sudo sh -
    else
        echo "--> K3s is already running. Skipping install."
    fi
else
    SERVICE_NAME="rke2-server"
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        if [ "$AIRGAP" = "true" ]; then
            echo "--> AIRGAP: installing RKE2 from the bundle and starting the private registry first..."
            # 1) hauler binary + registry (all images of the bundle), as a systemd service
            sudo install -m 755 "$AIRGAP_BUNDLE/hauler/hauler" /usr/local/bin/hauler
            sudo mkdir -p /var/lib/rancher-airgap/store
            sudo /usr/local/bin/hauler store load --filename "$AIRGAP_BUNDLE/hauler/rancher-airgap.tar.zst" --store /var/lib/rancher-airgap/store
            sudo tee /etc/systemd/system/hauler-registry.service >/dev/null <<UNIT
[Unit]
Description=Hauler air-gap registry
After=network.target
[Service]
ExecStart=/usr/local/bin/hauler store serve registry --store /var/lib/rancher-airgap/store --port ${AIRGAP_REGISTRY_PORT}
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
            sudo systemctl daemon-reload; sudo systemctl enable --now hauler-registry
            for i in $(seq 1 30); do curl -sf "http://127.0.0.1:${AIRGAP_REGISTRY_PORT}/v2/" >/dev/null && break; sleep 2; done
            curl -sf "http://127.0.0.1:${AIRGAP_REGISTRY_PORT}/v2/" >/dev/null || { echo "ERROR: private registry did not start"; exit 1; }
            # 2) containerd mirrors; hauler stores images without the registry host name, so the paths match as they are
            sudo mkdir -p /etc/rancher/rke2 /var/lib/rancher/rke2/agent/images
            sudo tee /etc/rancher/rke2/registries.yaml >/dev/null <<REG
mirrors:
  docker.io:
    endpoint: ["http://127.0.0.1:${AIRGAP_REGISTRY_PORT}"]
  ${PRIME_SYSTEM_DEFAULT_REGISTRY:-stgregistry.suse.com}:
    endpoint: ["http://127.0.0.1:${AIRGAP_REGISTRY_PORT}"]
REG
            # 3) RKE2 itself, with its own images, from files
            sudo cp "$AIRGAP_BUNDLE/rke2/rke2-images.linux-amd64.tar.zst" /var/lib/rancher/rke2/agent/images/
            sudo env INSTALL_RKE2_ARTIFACT_PATH="$AIRGAP_BUNDLE/rke2" INSTALL_RKE2_VERSION="$(cat "$AIRGAP_BUNDLE/rke2/VERSION" 2>/dev/null)" \
                sh "$AIRGAP_BUNDLE/rke2/install.sh"
        else
            echo "--> Running RKE2 installation script..."
            curl -sfL https://get.rke2.io | sudo sh -
        fi
        # let the non-root user that runs this script read the kubeconfig (helm/kubectl below run as that user)
        sudo mkdir -p /etc/rancher/rke2
        grep -qs write-kubeconfig-mode /etc/rancher/rke2/config.yaml || echo 'write-kubeconfig-mode: "0644"' | sudo tee -a /etc/rancher/rke2/config.yaml >/dev/null
        echo "--> Enabling and starting RKE2 service..."
        sudo systemctl enable --now "$SERVICE_NAME"
    else
        echo "--> RKE2 is already running. Skipping install."
    fi
fi

if [[ "$PLATFORM" != "existing" ]]; then
    echo "--> Waiting for ${SERVICE_NAME} to become active..."
    until sudo systemctl is-active --quiet "${SERVICE_NAME}"; do sleep 5; done
    echo "--> SUCCESS: ${SERVICE_NAME} is active."
    if [ "$AIRGAP" = "true" ] && [[ "$AIRGAP_ISOLATE" =~ ^[Yy] ]]; then sudo /usr/local/sbin/airgap-firewall.sh on "$AIRGAP_ALLOW_IP" "$AG_NODE"; fi
fi

# --- [STEP 2] Configure Shell Environment ---
echo -e "\n=================================================="
echo " [STEP 2] Configuring Shell Environment (~/.bashrc)"
echo "=================================================="
if [[ "$PLATFORM" == "existing" ]]; then
    echo "--> PLATFORM=existing: leaving ~/.bashrc and the shell environment untouched."
else
    BASHRC="$HOME/.bashrc"
    if [[ "$PLATFORM" == "rke2" ]]; then
        EXPORT_KUBE="export KUBECONFIG=/etc/rancher/rke2/rke2.yaml"
        EXPORT_PATH="export PATH=\$PATH:/var/lib/rancher/rke2/bin"
    else
        EXPORT_KUBE="export KUBECONFIG=/etc/rancher/k3s/k3s.yaml"
        EXPORT_PATH="export PATH=\$PATH:/usr/local/bin"
    fi

    if ! grep -q "KUBECONFIG" "$BASHRC"; then
        echo "--> Adding exports and alias 'k' to $BASHRC"
        echo "$EXPORT_KUBE" >> "$BASHRC"
        echo "$EXPORT_PATH" >> "$BASHRC"
        echo "alias k='kubectl'" >> "$BASHRC"
        echo "source <(kubectl completion bash)" >> "$BASHRC"
        echo "complete -o default -F __start_kubectl k" >> "$BASHRC"
    else
        echo "--> Environment already configured. Skipping."
    fi

    eval "$EXPORT_KUBE"
    eval "$EXPORT_PATH"
    alias k='kubectl'
    echo "--> Current session environment updated."
fi

# --- [STEP 3] Install Helm ---
echo -e "\n=================================================="
echo " [STEP 3] Installing Helm Binary"
echo "=================================================="
if ! command -v helm &> /dev/null && [ "$AIRGAP" = "true" ]; then
    echo "--> AIRGAP: installing Helm from the bundle..."
    HELM_TMP="$(mktemp -d)"; tar -xzf "$AIRGAP_BUNDLE"/helm/helm-*-linux-amd64.tar.gz -C "$HELM_TMP"
    sudo install -m 755 "$HELM_TMP/linux-amd64/helm" /usr/local/bin/helm; rm -rf "$HELM_TMP"
elif ! command -v helm &> /dev/null; then
    echo "--> Downloading and installing Helm..."
    curl -fsSL -o get_helm.sh https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3
    chmod 700 get_helm.sh && ./get_helm.sh && rm get_helm.sh
else
    echo "--> Helm is already installed: $(helm version --short)"
fi

# --- [STEP 4] Install Cert-Manager (optional, default: skipped) ---
echo -e "\n=================================================="
echo " [STEP 4] Deploying Cert-Manager"
echo "=================================================="
if [ "$WITH_CERT_MANAGER" != "true" ]; then
    echo "--> Skipped (INSTALL_CERT_MANAGER=${INSTALL_CERT_MANAGER}); Rancher will use a self-signed certificate. The SBOMScanner wizard installs cert-manager itself."
elif ! helm list -n cert-manager | grep -q "cert-manager"; then
    echo "--> Adding Jetstack repo and installing cert-manager..."
    helm repo add jetstack https://charts.jetstack.io
    helm repo update
    helm install cert-manager jetstack/cert-manager --namespace cert-manager --create-namespace --set crds.enabled=true --wait
else
    echo "--> Cert-manager already exists. Skipping."
fi

# --- [STEP 5] Install Rancher Manager ---
echo -e "\n=================================================="
echo " [STEP 5] Deploying Rancher Manager ($RANCHER_EDITION / $RANCHER_CHANNEL)"
echo "=================================================="
EXTRA_HELM_SET=""
if [[ "$RANCHER_EDITION" == "prime" ]]; then
    REPO_NAME="rancher-prime"
    REPO_URL="https://charts.rancher.com/server-charts/prime"
    HOSTNAME="rancher.example-prime.com"
    # Rancher Prime must be deployed with this system default registry
    PRIME_SYSTEM_DEFAULT_REGISTRY="${PRIME_SYSTEM_DEFAULT_REGISTRY:-stgregistry.suse.com}"
    EXTRA_HELM_SET="--set systemDefaultRegistry=${PRIME_SYSTEM_DEFAULT_REGISTRY}"
    # That registry does not carry the plain release tags (e.g. v2.16.1). Set RANCHER_IMAGE_TAG
    # (e.g. v2.16.1-rc1) to pick one that exists there. The image has to set RANCHER_VERSION_TYPE=prime;
    # otherwise Rancher reports RancherPrime=false and shows the Community branding.
    if [ -n "${RANCHER_IMAGE_TAG:-}" ]; then
        EXTRA_HELM_SET="${EXTRA_HELM_SET} --set image.tag=${RANCHER_IMAGE_TAG}"
    fi
elif [[ "$RANCHER_CHANNEL" == "stable" ]]; then
    REPO_NAME="rancher-latest"
    REPO_URL="https://releases.rancher.com/server-charts/latest"
    HOSTNAME="rancher.example-stable.com"
else
    REPO_NAME="rancher-alpha"
    REPO_URL="https://releases.rancher.com/server-charts/alpha"
    HOSTNAME="rancher.example-test.com"
fi

# Optional override, e.g. RANCHER_HOSTNAME=rancher.<node-ip>.sslip.io
HOSTNAME="${RANCHER_HOSTNAME:-$HOSTNAME}"

if ! helm list -n cattle-system | grep -q "rancher"; then
    VERSION_FLAG=""; [ -n "$VERSION" ] && VERSION_FLAG="--version $VERSION"
    DEVEL_FLAG=""; [ "$RANCHER_CHANNEL" == "alpha" ] && DEVEL_FLAG="--devel"
    RANCHER_CHART="${REPO_NAME}/rancher"
    if [ "$AIRGAP" = "true" ]; then
        # chart from the bundle; the system charts are bundled in the image (no GitHub), images come from the mirror
        RANCHER_CHART="$(ls "$AIRGAP_BUNDLE"/charts/rancher-*.tgz | head -1)"
        VERSION_FLAG=""; DEVEL_FLAG=""
        EXTRA_HELM_SET="${EXTRA_HELM_SET} --set useBundledSystemChart=true"
        echo "--> AIRGAP: using chart $RANCHER_CHART"
    else
        echo "--> Adding Rancher $RANCHER_EDITION ($RANCHER_CHANNEL) repo: $REPO_URL"
        helm repo add "$REPO_NAME" "$REPO_URL"
        helm repo update
    fi

    echo "--> Creating cattle-system namespace..."
    kubectl create namespace cattle-system --dry-run=client -o yaml | kubectl apply -f -

    TLS_SET=""
    if [ "$WITH_CERT_MANAGER" != "true" ]; then
        echo "--> No cert-manager: creating a self-signed CA + certificate for ${HOSTNAME}"
        TLS_DIR="$(mktemp -d)"
        openssl req -x509 -newkey rsa:2048 -nodes -days 825 -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" -subj "/CN=rancher-selfsigned-ca" 2>/dev/null
        printf "[req]\ndistinguished_name=dn\nreq_extensions=v3\nprompt=no\n[dn]\nCN=%s\n[v3]\nsubjectAltName=DNS:%s\n" "$HOSTNAME" "$HOSTNAME" > "$TLS_DIR/san.cnf"
        openssl req -newkey rsa:2048 -nodes -keyout "$TLS_DIR/tls.key" -out "$TLS_DIR/tls.csr" -config "$TLS_DIR/san.cnf" 2>/dev/null
        openssl x509 -req -in "$TLS_DIR/tls.csr" -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" -CAcreateserial -out "$TLS_DIR/tls.crt" -days 825 -extensions v3 -extfile "$TLS_DIR/san.cnf" 2>/dev/null
        kubectl -n cattle-system create secret tls tls-rancher-ingress --cert="$TLS_DIR/tls.crt" --key="$TLS_DIR/tls.key" --dry-run=client -o yaml | kubectl apply -f -
        kubectl -n cattle-system create secret generic tls-ca --from-file=cacerts.pem="$TLS_DIR/ca.crt" --dry-run=client -o yaml | kubectl apply -f -
        rm -rf "$TLS_DIR"
        TLS_SET="--set ingress.tls.source=secret --set privateCA=true"
    fi

    echo "--> Sleep 30s for ingress to activate"
    sleep 30
    
    echo "--> Starting Rancher Helm installation..."
    helm install rancher "$RANCHER_CHART" \
      --namespace cattle-system \
      --set hostname="$HOSTNAME" \
      --set bootstrapPassword="admin" \
      --set replicas=1 \
      $TLS_SET $EXTRA_HELM_SET ${RANCHER_HELM_ARGS:-} \
      $VERSION_FLAG $DEVEL_FLAG

    echo "--> Waiting for Rancher pods to be Ready (this may take 2-5 mins)..."
    kubectl wait --namespace cattle-system --for=condition=Ready pod --all --timeout=300s

else
    echo "--> Rancher is already installed in cattle-system."
fi

# --- [STEP 6] NodePort Patch & IP Discovery ---
echo -e "\n=================================================="
echo " [STEP 6] Networking & Access Configuration"
echo "=================================================="
if [[ "$PLATFORM" == "existing" ]]; then
    echo "--> PLATFORM=existing: keeping the ingress, no NodePort patch."
    NODE_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}')
    NODE_IP="${NODE_IP:-$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')}"
    ACCESS_URL="https://${HOSTNAME}"
else
    echo "--> Patching Rancher service to NodePort..."
    kubectl patch svc rancher -n cattle-system -p '{"spec": {"type": "NodePort", "ports": [{"name": "http", "port": 80, "nodePort": 32232}, {"name": "https", "port": 443, "nodePort": 32047}]}}'

    echo "--> Discovering Node IP address..."
    NODE_IP=$(ip -4 addr show scope global | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n 1)
    ACCESS_URL="https://${NODE_IP}:32047"
fi

# --- [STEP 7] SBOMScanner Pre-install ---
echo -e "\n=================================================="
echo " [STEP 7] SBOMScanner Pre-install (Storage)"
echo "=================================================="
if [[ "$RUN_PREINSTALL" =~ ^[Yy]$ ]]; then
    if ! kubectl get sc | grep -q "local-path"; then
        echo "--> Applying Local Path Provisioner..."
        if [ "$AIRGAP" = "true" ]; then kubectl apply -f "$AIRGAP_BUNDLE/manifests/local-path-storage.yaml"
        else kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/master/deploy/local-path-storage.yaml; fi
        echo "--> Setting local-path as Default StorageClass..."
        kubectl annotate sc local-path storageclass.kubernetes.io/is-default-class="true" --overwrite
    else
        echo "--> StorageClass 'local-path' already exists."
    fi
else
    echo "--> Pre-install skipped by user."
fi

# --- [STEP 8] Build and install the SBOMScanner UI extension (optional) ---
# Method R (default): publish the extension to YOUR public GitHub fork of rancher/security-ui-exts (a generated
#   branch holding a Helm repository), add that branch to Rancher as a Repository and install the extension from it.
#   The browser then loads the extension from GitHub, so no tunnel or local server is needed.
# Method D: developer build; it is served by `yarn serve-pkgs` and you use Extensions -> Developer Load
#   (or let the script create the UIPlugin).
# Common settings:
#   UI_EXT_PKG      default vulnerability-scanner (the package under pkg/)
#   UI_EXT_BRANCH   source branch to build, default main (method R first syncs it with upstream rancher/security-ui-exts)
#   UI_EXT_VERSION  default <package.json version>-<YYYYMMDD>, e.g. 0.9.1-20261223
#                   (a bare date such as 20261223 is not valid semver and the build rejects it)
# Method R settings:
#   UI_EXT_FORK     <user>/<repo> of your PUBLIC fork (asked when empty)
#   GITHUB_TOKEN    token with push access to the fork (asked when empty; only used for `git push`, never stored)
#   UI_EXT_PUBLISH_BRANCH  generated branch that is force-pushed in the fork, default ui-ext-build
#   UI_EXT_REPO_NAME       name of the Rancher Repository, default security-ui-exts-fork
#   UI_EXT_DIR      default $HOME/security-ui-exts-publish
# Method D settings:
#   UI_EXT_REPO     default https://github.com/rancher/security-ui-exts.git
#   UI_EXT_DIR      default $HOME/security-ui-exts
#   UI_EXT_PLUGIN   Y = also create the UIPlugin for the build (kubectl access to the cluster running Rancher needed)
#   UI_EXT_ENDPOINT_BASE  where the build is served from, default http://127.0.0.1:4500 (what `yarn serve-pkgs` serves)
# In method D the UIPlugin is named after the package and carries the same name and version as the bundle. The
# Developer Load dialog cannot do that (it always names the resource <name>-developer-load), which leaves two cards
# on the Extensions page and a "reload required" banner that never goes away.
if [[ "$BUILD_UI_EXT" =~ ^[Yy]$ ]]; then
    echo -e "\n=================================================="
    if [[ "$UI_EXT_METHOD" =~ ^[Dd] ]]; then
        echo " [STEP 8] Building the SBOMScanner UI extension (developer build)"
    else
        echo " [STEP 8] Publishing the SBOMScanner UI extension to ${UI_EXT_FORK} and installing it"
    fi
    echo "=================================================="
    UI_EXT_BRANCH="${UI_EXT_BRANCH:-main}"
    UI_EXT_PKG="${UI_EXT_PKG:-vulnerability-scanner}"
    UI_EXT_LOG="${TMPDIR:-/tmp}/ui-ext-build-pkg.log"
    if [[ "$UI_EXT_METHOD" =~ ^[Dd] ]]; then
        UI_EXT_REPO="${UI_EXT_REPO:-https://github.com/rancher/security-ui-exts.git}"
        UI_EXT_DIR="${UI_EXT_DIR:-$HOME/security-ui-exts}"
    else
        UI_EXT_REPO="https://github.com/${UI_EXT_FORK}.git"
        UI_EXT_DIR="${UI_EXT_DIR:-$HOME/security-ui-exts-publish}"
    fi

    # Node 24 (required by the extension repo) through nvm, plus yarn
    export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
    if [ ! -s "$NVM_DIR/nvm.sh" ]; then
        echo "--> Installing nvm..."
        curl -fsSo- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
    fi
    set +e
    # shellcheck disable=SC1091
    . "$NVM_DIR/nvm.sh"
    nvm install 24 > /dev/null 2>&1
    nvm use 24 > /dev/null 2>&1
    set -e
    if [ "$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null)" -lt 24 ] 2>/dev/null; then
        echo "ERROR: Node 24 or newer is required for the UI extension build (found $(node -v 2>/dev/null))."; exit 1
    fi
    command -v yarn > /dev/null 2>&1 || npm install --global yarn > /dev/null 2>&1
    echo "--> node $(node -v), yarn $(yarn --version)"

    if [[ ! "$UI_EXT_METHOD" =~ ^[Dd] ]]; then
        # Bring the fork's source branch up to date with the upstream repository before building, so the published
        # extension is not built from stale code. GitHub fast-forwards the branch; it never overwrites commits of yours.
        echo "--> Syncing ${UI_EXT_FORK}:${UI_EXT_BRANCH} with its upstream repository..."
        SYNC_CODE=$(curl -sS -o "$UI_EXT_LOG.sync" -w '%{http_code}' -X POST \
            -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${UI_EXT_FORK}/merge-upstream" -d "{\"branch\":\"${UI_EXT_BRANCH}\"}" || echo 000)
        SYNC_MSG=$(sed -n 's/.*"message": *"\([^"]*\)".*/\1/p' "$UI_EXT_LOG.sync" | head -1)
        case "$SYNC_CODE" in
            200) echo "    ${SYNC_MSG:-synced}" ;;
            409) echo "ERROR: ${UI_EXT_FORK}:${UI_EXT_BRANCH} has commits that conflict with upstream (${SYNC_MSG}). Sync it by hand and run again."; exit 1 ;;
            *)   echo "WARNING: could not sync with upstream (HTTP ${SYNC_CODE}: ${SYNC_MSG}). Building the fork's ${UI_EXT_BRANCH} as it is." ;;
        esac
    fi

    if [ -d "$UI_EXT_DIR/.git" ]; then
        echo "--> Updating $UI_EXT_DIR ($UI_EXT_BRANCH)..."
        git -C "$UI_EXT_DIR" fetch -q --depth 1 origin "$UI_EXT_BRANCH"
        git -C "$UI_EXT_DIR" checkout -q -f FETCH_HEAD
    else
        echo "--> Cloning $UI_EXT_REPO ($UI_EXT_BRANCH) into $UI_EXT_DIR..."
        git clone -q --depth 1 --branch "$UI_EXT_BRANCH" "$UI_EXT_REPO" "$UI_EXT_DIR"
    fi

    if [[ "$UI_EXT_METHOD" =~ ^[Dd] ]]; then
        # ---------- Method D: developer build ----------
        (
            cd "$UI_EXT_DIR"
            echo "--> Source: $(git log -1 --format='%h %cd %s' --date=short)"
            PKG_JSON="pkg/$UI_EXT_PKG/package.json"
            BASE_VER=$(node -p "require('./$PKG_JSON').version")
            UI_EXT_VERSION="${UI_EXT_VERSION:-$BASE_VER-$(date +%Y%m%d)}"
            echo "--> Installing dependencies (yarn install)..."
            yarn install --frozen-lockfile > /dev/null
            # The version is written into package.json for the build only and restored afterwards, so the bundle name,
            # the package metadata and a UIPlugin created for it all carry the same name and version.
            cp "$PKG_JSON" "$PKG_JSON.bak"
            trap 'mv -f "'"$PKG_JSON"'.bak" "'"$PKG_JSON"'"' EXIT
            node -e "const f='$PKG_JSON',p=require('./'+f);p.version='$UI_EXT_VERSION';require('fs').writeFileSync(f,JSON.stringify(p,null,2)+'\n')"
            echo "--> Building $UI_EXT_PKG $UI_EXT_VERSION..."
            VERSION="$UI_EXT_VERSION" yarn build-pkg "$UI_EXT_PKG" > "$UI_EXT_LOG" 2>&1 || {
                echo "ERROR: build failed, see $UI_EXT_LOG"; tail -15 "$UI_EXT_LOG"; exit 1; }
            echo "$UI_EXT_VERSION" > "$UI_EXT_LOG.version"
        )
        UI_EXT_BUILT_VERSION=$(cat "$UI_EXT_LOG.version")
        echo "--> Built: $UI_EXT_DIR/dist-pkg/${UI_EXT_PKG}-${UI_EXT_BUILT_VERSION}"

        if [[ "$UI_EXT_PLUGIN" =~ ^[Yy]$ ]]; then
            UI_EXT_ENDPOINT="${UI_EXT_ENDPOINT_BASE:-http://127.0.0.1:4500}/${UI_EXT_PKG}-${UI_EXT_BUILT_VERSION}/${UI_EXT_PKG}-${UI_EXT_BUILT_VERSION}.umd.min.js"
            if ! kubectl get namespace cattle-ui-plugin-system > /dev/null 2>&1; then
                echo "WARNING: namespace cattle-ui-plugin-system not found (is Rancher up and kubectl pointing at it?). UIPlugin not created."
                UI_EXT_PLUGIN="N"
            else
                echo "--> Creating UIPlugin ${UI_EXT_PKG} ${UI_EXT_BUILT_VERSION} -> ${UI_EXT_ENDPOINT}"
                if ! kubectl apply -f - <<EOF
apiVersion: catalog.cattle.io/v1
kind: UIPlugin
metadata:
  name: ${UI_EXT_PKG}
  namespace: cattle-ui-plugin-system
spec:
  plugin:
    name: ${UI_EXT_PKG}
    version: ${UI_EXT_BUILT_VERSION}
    endpoint: ${UI_EXT_ENDPOINT}
    noCache: true
    noAuth: true
    metadata:
      catalog.cattle.io/ui-extensions-version: '>= 3'
      developer: "true"
      direct: "true"
EOF
                then
                    echo "WARNING: could not create the UIPlugin."
                    UI_EXT_PLUGIN="N"
                fi
            fi
        fi
    else
        # ---------- Method R: publish to the fork, add it to Rancher, install from it ----------
        UI_EXT_PUBLISH_BRANCH="${UI_EXT_PUBLISH_BRANCH:-ui-ext-build}"
        UI_EXT_REPO_NAME="${UI_EXT_REPO_NAME:-security-ui-exts-fork}"

        # publish-pkgs needs jq, yq, helm and git
        SUDO=""; [ "$(id -u)" -ne 0 ] && command -v sudo > /dev/null 2>&1 && SUDO="sudo"
        if ! command -v jq > /dev/null 2>&1; then
            echo "--> Installing jq..."
            if command -v apt-get > /dev/null 2>&1; then $SUDO apt-get install -y -qq jq > /dev/null
            elif command -v dnf > /dev/null 2>&1; then $SUDO dnf install -y -q jq > /dev/null
            elif command -v zypper > /dev/null 2>&1; then $SUDO zypper -n -q install jq > /dev/null
            elif command -v brew > /dev/null 2>&1; then brew install jq > /dev/null
            else echo "ERROR: please install jq and run again."; exit 1; fi
        fi
        if ! command -v yq > /dev/null 2>&1; then
            echo "--> Installing yq..."
            YQ_OS=$(uname -s | tr '[:upper:]' '[:lower:]'); YQ_ARCH=$(uname -m)
            case "$YQ_ARCH" in x86_64) YQ_ARCH=amd64 ;; aarch64|arm64) YQ_ARCH=arm64 ;; esac
            YQ_DIR=/usr/local/bin; [ -w "$YQ_DIR" ] || YQ_DIR="$HOME/.local/bin"; mkdir -p "$YQ_DIR"
            curl -fsSL -o "$YQ_DIR/yq" "https://github.com/mikefarah/yq/releases/latest/download/yq_${YQ_OS}_${YQ_ARCH}"
            chmod +x "$YQ_DIR/yq"; export PATH="$YQ_DIR:$PATH"
        fi
        command -v helm > /dev/null 2>&1 || { echo "ERROR: helm is required."; exit 1; }

        (
            cd "$UI_EXT_DIR"
            echo "--> Source: $(git log -1 --format='%h %cd %s' --date=short)"
            PKG_JSON="pkg/$UI_EXT_PKG/package.json"
            BASE_VER=$(node -p "require('./$PKG_JSON').version")
            UI_EXT_VERSION="${UI_EXT_VERSION:-$BASE_VER-$(date +%Y%m%d)}"
            echo "--> Installing dependencies (yarn install)..."
            yarn install --frozen-lockfile > /dev/null
            node -e "const f='$PKG_JSON',p=require('./'+f);p.version='$UI_EXT_VERSION';require('fs').writeFileSync(f,JSON.stringify(p,null,2)+'\n')"
            # publish-pkgs builds the package and writes the Helm repository (assets/, charts/, extensions/, index.yaml);
            # -b must be the branch you push to, because the chart's endpoint points at that branch on GitHub.
            git checkout -q -B "$UI_EXT_PUBLISH_BRANCH"
            echo "--> Publishing $UI_EXT_PKG $UI_EXT_VERSION (yarn publish-pkgs) ..."
            yarn publish-pkgs -n -s "$UI_EXT_FORK" -b "$UI_EXT_PUBLISH_BRANCH" "$UI_EXT_PKG" > "$UI_EXT_LOG" 2>&1 || {
                echo "ERROR: publish failed, see $UI_EXT_LOG"; tail -15 "$UI_EXT_LOG"; exit 1; }
            git add assets charts extensions index.yaml
            git -c user.name="ui-ext-build" -c user.email="ui-ext-build@users.noreply.github.com" \
                commit -q -m "Publish $UI_EXT_PKG $UI_EXT_VERSION"
            echo "--> Pushing branch $UI_EXT_PUBLISH_BRANCH to $UI_EXT_FORK ..."
            GIT_AUTH=$(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')
            git -c http.extraheader="AUTHORIZATION: basic $GIT_AUTH" push -q -f origin "$UI_EXT_PUBLISH_BRANCH" || {
                echo "ERROR: git push to $UI_EXT_FORK failed (does the token have push access to it?)"; exit 1; }
            echo "$UI_EXT_VERSION" > "$UI_EXT_LOG.version"
            git rev-parse HEAD > "$UI_EXT_LOG.sha"
        )
        UI_EXT_BUILT_VERSION=$(cat "$UI_EXT_LOG.version")
        UI_EXT_SHA=$(cat "$UI_EXT_LOG.sha")
        echo "--> Published ${UI_EXT_PKG} ${UI_EXT_BUILT_VERSION} to https://github.com/${UI_EXT_FORK}/tree/${UI_EXT_PUBLISH_BRANCH}"

        if ! kubectl get namespace cattle-ui-plugin-system > /dev/null 2>&1; then
            echo "WARNING: namespace cattle-ui-plugin-system not found (is Rancher up and kubectl pointing at it?)."
            echo "         Add the repository by hand: Rancher -> Extensions -> Manage Repositories -> Create,"
            echo "         Git repo https://github.com/${UI_EXT_FORK}, branch ${UI_EXT_PUBLISH_BRANCH}; then install ${UI_EXT_PKG}."
            UI_EXT_INSTALLED="N"
        else
            echo "--> Adding Repository '${UI_EXT_REPO_NAME}' to Rancher..."
            kubectl apply -f - <<EOF
apiVersion: catalog.cattle.io/v1
kind: ClusterRepo
metadata:
  name: ${UI_EXT_REPO_NAME}
spec:
  gitRepo: https://github.com/${UI_EXT_FORK}
  gitBranch: ${UI_EXT_PUBLISH_BRANCH}
  forceUpdate: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
EOF
            echo "--> Waiting for Rancher to download the repository..."
            for _ in $(seq 1 60); do
                [ "$(kubectl get clusterrepo "$UI_EXT_REPO_NAME" -o jsonpath='{.status.commit}' 2>/dev/null)" = "$UI_EXT_SHA" ] && break
                sleep 5
            done
            # A UIPlugin left over from a developer build would block the chart install
            if kubectl get uiplugin "$UI_EXT_PKG" -n cattle-ui-plugin-system > /dev/null 2>&1 \
               && [ "$(kubectl get uiplugin "$UI_EXT_PKG" -n cattle-ui-plugin-system -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" != "Helm" ]; then
                echo "--> Removing the existing (developer-load) UIPlugin '${UI_EXT_PKG}' so the chart can replace it"
                kubectl delete uiplugin "$UI_EXT_PKG" -n cattle-ui-plugin-system
            fi
            echo "--> Installing ${UI_EXT_PKG} ${UI_EXT_BUILT_VERSION} from the repository..."
            # raw.githubusercontent.com can answer 503 for a while right after the push: retry
            UI_EXT_INSTALLED="N"
            for attempt in 1 2 3 4 5 6; do
                if helm upgrade --install "$UI_EXT_PKG" \
                    "https://raw.githubusercontent.com/${UI_EXT_FORK}/${UI_EXT_PUBLISH_BRANCH}/assets/${UI_EXT_PKG}/${UI_EXT_PKG}-${UI_EXT_BUILT_VERSION}.tgz" \
                    --namespace cattle-ui-plugin-system --create-namespace --wait --timeout 5m; then
                    UI_EXT_INSTALLED="Y"; break
                fi
                echo "--> Install attempt ${attempt} failed, retrying in 30s..."; sleep 30
            done
            [ "$UI_EXT_INSTALLED" = "Y" ] || echo "!! Could not install ${UI_EXT_PKG} after 6 attempts; run the helm upgrade --install command above manually."
        fi
    fi
fi

# --- [AIRGAP] put the isolation rules back on top ---
# kube-proxy inserts its own jumps (KUBE-FORWARD accepts DNATed NodePort traffic) at the top of INPUT/FORWARD after the
# rules above were created; re-applying them makes sure only ${AIRGAP_ALLOW_IP} can reach the VM and the NodePorts.
if [ "$AIRGAP" = "true" ] && [[ "$AIRGAP_ISOLATE" =~ ^[Yy] ]]; then
    sudo /usr/local/sbin/airgap-firewall.sh on "$AIRGAP_ALLOW_IP" "$AG_NODE"
fi

# --- [STEP 8 / AIRGAP] UI extension chart from the bundle (if the bundle has one) ---
if [ "$AIRGAP" = "true" ] && ls "$AIRGAP_BUNDLE"/uiext/*.tgz >/dev/null 2>&1; then
    echo -e "\n=================================================="
    echo " [STEP 8] Installing the SBOMScanner UI extension from the bundle"
    echo "=================================================="
    UI_EXT_TGZ="$(ls "$AIRGAP_BUNDLE"/uiext/*.tgz | head -1)"
    UI_EXT_NAME="$(basename "$UI_EXT_TGZ" | sed -E 's/-[0-9]+\.[0-9]+\.[0-9]+.*\.tgz$//')"
    helm upgrade --install "$UI_EXT_NAME" "$UI_EXT_TGZ" --namespace cattle-ui-plugin-system --create-namespace --wait --timeout 5m \
        || echo "!! UI extension install failed; check the pod in cattle-ui-plugin-system."
fi

echo -e "\n=================================================="
echo " FINISHED SUCCESSFULLY!"
echo "=================================================="
echo " Edition: ${RANCHER_EDITION} (${RANCHER_CHANNEL})"
echo " Access URL: ${ACCESS_URL}"
[[ "$PLATFORM" == "existing" ]] && echo " (hostname must resolve to ${NODE_IP}; sslip.io names do this automatically)"
echo " Bootstrap Password: admin"
if [[ "$PLATFORM" != "existing" ]]; then
    echo -e " IMPORTANT: Run the following command now:\n"
    echo "      source ~/.bashrc"
fi
if [[ "$BUILD_UI_EXT" =~ ^[Yy]$ ]]; then
    echo "--------------------------------------------------"
    if [[ "$UI_EXT_METHOD" =~ ^[Dd] ]]; then
        echo " SBOMScanner UI extension built: ${UI_EXT_PKG} ${UI_EXT_BUILT_VERSION}"
        echo "   Serve it (keep this running while you use the extension):  cd $UI_EXT_DIR && yarn serve-pkgs"
        if [[ "$UI_EXT_PLUGIN" =~ ^[Yy]$ ]]; then
            echo "   UIPlugin '${UI_EXT_PKG}' created; reload the Rancher page. No Developer Load needed."
        else
            echo "   Developer Load URL: http://127.0.0.1:4500/${UI_EXT_PKG}-${UI_EXT_BUILT_VERSION}/${UI_EXT_PKG}-${UI_EXT_BUILT_VERSION}.umd.min.js"
            echo "   (Rancher -> Preferences: enable 'Enable Extension developer features', then Extensions -> Developer Load)"
        fi
    else
        echo " SBOMScanner UI extension published: ${UI_EXT_PKG} ${UI_EXT_BUILT_VERSION}"
        echo "   Repository: https://github.com/${UI_EXT_FORK}/tree/${UI_EXT_PUBLISH_BRANCH} (Rancher repository '${UI_EXT_REPO_NAME}')"
        if [ "${UI_EXT_INSTALLED:-N}" = "Y" ]; then
            echo "   Installed from that repository; reload the Rancher page. No tunnel or local server is needed."
        fi
    fi
fi
echo "=================================================="
