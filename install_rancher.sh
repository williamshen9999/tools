#!/bin/bash

# ==============================================================================
# Script: install_rancher.sh
# Description: Automate K3s/RKE2 + Rancher (Prime by default, or Community)
#              with Step-by-Step UI feedback.
# ==============================================================================

set -e 

# --- [STEP 0] Initial Setup Questions ---
echo "=================================================="
echo " [STEP 0] Initial Setup Questions"
echo "=================================================="

# Every question below can be preset through an environment variable, which makes
# unattended runs possible, e.g.:
#   EDITION=prime PLATFORM=rke2 CHANNEL_INPUT=a VERSION= RUN_PREINSTALL=Y ./install_rancher.sh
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

# Q3: Choose Version
if [ -z "${VERSION+x}" ]; then
    read -p ">> Enter Rancher version (blank for latest ${RANCHER_CHANNEL}): " VERSION
fi

# Q4: SBOM Scanner Pre-install
if [ -z "${RUN_PREINSTALL+x}" ]; then
    read -p ">> Enable SBOMScanner pre-install (StorageClass)? (Y/N) [default: Y]: " RUN_PREINSTALL
fi
RUN_PREINSTALL="${RUN_PREINSTALL:-Y}"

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
        echo "--> Running RKE2 installation script..."
        curl -sfL https://get.rke2.io | sudo sh -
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
if ! command -v helm &> /dev/null; then
    echo "--> Downloading and installing Helm..."
    curl -fsSL -o get_helm.sh https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3
    chmod 700 get_helm.sh && ./get_helm.sh && rm get_helm.sh
else
    echo "--> Helm is already installed: $(helm version --short)"
fi

# --- [STEP 4] Install Cert-Manager ---
echo -e "\n=================================================="
echo " [STEP 4] Deploying Cert-Manager"
echo "=================================================="
if ! helm list -n cert-manager | grep -q "cert-manager"; then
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
    echo "--> Adding Rancher $RANCHER_EDITION ($RANCHER_CHANNEL) repo: $REPO_URL"
    helm repo add "$REPO_NAME" "$REPO_URL"
    helm repo update
    
    VERSION_FLAG=""; [ -n "$VERSION" ] && VERSION_FLAG="--version $VERSION"
    DEVEL_FLAG=""; [ "$RANCHER_CHANNEL" == "alpha" ] && DEVEL_FLAG="--devel"

    echo "--> Creating cattle-system namespace..."
    kubectl create namespace cattle-system --dry-run=client -o yaml | kubectl apply -f -

    echo "--> Sleep 30s for ingress to activate"
    sleep 30
    
    echo "--> Starting Rancher Helm installation..."
    helm install rancher "${REPO_NAME}/rancher" \
      --namespace cattle-system \
      --set hostname="$HOSTNAME" \
      --set bootstrapPassword="admin" \
      --set replicas=1 \
      $EXTRA_HELM_SET ${RANCHER_HELM_ARGS:-} \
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
        kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/master/deploy/local-path-storage.yaml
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
            helm upgrade --install "$UI_EXT_PKG" \
                "https://raw.githubusercontent.com/${UI_EXT_FORK}/${UI_EXT_PUBLISH_BRANCH}/assets/${UI_EXT_PKG}/${UI_EXT_PKG}-${UI_EXT_BUILT_VERSION}.tgz" \
                --namespace cattle-ui-plugin-system --create-namespace --wait --timeout 5m
            UI_EXT_INSTALLED="Y"
        fi
    fi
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
