#!/usr/bin/env bash
set -eo pipefail
##################################################################
# Author: Rene Oegema
# Date: 20-02-2026
# Version: 0.1
# Description: Script to setup a kind cluster with additional k8s actions
# Used by course on https://www.udemy.com/course/from-devops-to-platform-engineering-master-backstage-idps/
##################################################################

#-----------------------------------------------------------------
# GLOBAL VARIABLES
#-----------------------------------------------------------------
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
PARENT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SHARED_FILE="${PARENT_DIR}/shared.sh"
SECRETS_FILE="${PARENT_DIR}/secrets.sh"
source "${SHARED_FILE}"
source "${SECRETS_FILE}"

CLUSTER_NAME="backstage"
KIND_CLUSTER="kind-${CLUSTER_NAME}"
GITHUB_APP_REPO="https://github.com/${GITHUB_USER}/python-app.git"
DEBUG_ON="yes"

NS_ARGOCD="argocd"
NS_PYTHON="python"
NS_NGINX="ingress-nginx"
NS_ARS="actions-runner-system"
NS_CM="cert-manager"

#-----------------------------------------------------------------
# FUNCTIONS
#-----------------------------------------------------------------
# Stop all other kind clusters except the one in $CLUSTER_NAME
function stop_other_kind_clusters() {
  SetHeading "Stopping all other kind clusters"
  local clusters cluster nodes node

  # Ensure CLUSTER_NAME is set
  if [[ -z "${CLUSTER_NAME:-}" ]]; then
    SetError "CLUSTER_NAME is not set. Cannot continue."
    return 1
  fi

  if ! clusters=$(kind get clusters); then
    SetError "Could not list kind clusters."
    return 1
  fi
  while IFS= read -r cluster; do
    [[ -n "${cluster}" && "${cluster}" != "${CLUSTER_NAME}" ]] || continue
    SetInfo "Stopping Kind cluster: ${cluster}"
    if ! nodes=$(kind get nodes --name "${cluster}"); then
      SetError "Could not list nodes for cluster '${cluster}'."
      return 1
    fi
    while IFS= read -r node; do
      [[ -n "${node}" ]] || continue
      SetComment "Stopping node container: ${node}"
      if ! docker stop "${node}" >/dev/null; then
        SetError "Could not stop node '${node}'."
        return 1
      fi
    done <<< "${nodes}"
  done <<< "${clusters}"
}

function create_kind_cluster() {
  SetHeading "Create cluster"
  SetInfo "Check existence cluster"
  local clusters nodes node attempt
  if ! clusters=$(kind get clusters); then
    SetError "Could not list kind clusters."
    return 1
  fi
  if grep -Fxq -- "${CLUSTER_NAME}" <<< "${clusters}"; then
    SetComment "Cluster '${CLUSTER_NAME}' already exists. Starting its nodes."
    if ! nodes=$(docker ps -aq --filter "label=io.x-k8s.kind.cluster=${CLUSTER_NAME}"); then
      SetError "Could not list nodes for cluster '${CLUSTER_NAME}'."
      return 1
    fi
    if [[ -z "${nodes}" ]]; then
      SetError "No nodes found for cluster '${CLUSTER_NAME}'."
      return 1
    fi
    while IFS= read -r node; do
      [[ -n "${node}" ]] || continue
      if ! docker start "${node}" >/dev/null; then
        SetError "Could not start node '${node}'."
        return 1
      fi
    done <<< "${nodes}"
  else
    SetComment "Cluster '${CLUSTER_NAME}' does not exist. Creating..."
    if ! kind create cluster --name "${CLUSTER_NAME}" --config=- <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
    extraPortMappings:
      - containerPort: 80
        hostPort: 80
        protocol: TCP
      - containerPort: 443
        hostPort: 443
        protocol: TCP
  - role: worker
EOF
    then
      SetError "Could not create cluster '${CLUSTER_NAME}'."
      return 1
    fi
  fi

  if ! kind export kubeconfig --name "${CLUSTER_NAME}"; then
    SetError "Could not update kubeconfig for cluster '${CLUSTER_NAME}'."
    return 1
  fi
  if ! kubectl config use-context "${KIND_CLUSTER}"; then
    SetError "Could not select Kubernetes context '${KIND_CLUSTER}'."
    return 1
  fi

  SetInfo "Waiting for the Kubernetes API to become ready..."
  for ((attempt = 1; attempt <= 36; attempt++)); do
    if kubectl --context "${KIND_CLUSTER}" --request-timeout=5s get --raw=/readyz >/dev/null 2>&1; then
      SetComment "Kubernetes API is ready."
      return 0
    fi
    if ((attempt < 36)); then
      sleep 5
    fi
  done
  SetError "Kubernetes API for '${KIND_CLUSTER}' did not become ready."
  return 1
}

function install_nginx_controller() {
  SetHeading "Install nginx controller"
  # Check if the ingress-nginx controller is already installed.
  # If the Deployment exists, we assume installation is complete.
  if kubectl -n ${NS_NGINX} get deploy ingress-nginx-controller >/dev/null 2>&1; then
    SetComment "Ingress-nginx controller already installed. Skipping installation."
    kubectl -n ${NS_NGINX} get all
    return 0
  fi

  SetComment "Ingress-nginx controller not found. Installing..."

  # Apply the official manifest for kind
  kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml

  SetComment "Waiting for the ingress-nginx namespace to be created..."
  kubectl wait \
    --for=condition=Established \
    --timeout=60s \
    crd/ingressclasses.networking.k8s.io

  SetComment "Waiting for the controller Deployment to become ready..."
  kubectl rollout status \
    deployment/ingress-nginx-controller \
    --namespace ${NS_NGINX} \
    --timeout=180s

  SetComment "Waiting for controller Pods to become Ready..."
  kubectl wait \
    --namespace ${NS_NGINX} \
    --for=condition=Ready pod \
    --selector=app.kubernetes.io/component=controller \
    --timeout=180s

  SetInfo "Ingress-nginx controller successfully installed:"
  kubectl -n ${NS_NGINX} get all
}

function deploy_actions_runner_controller() {
  SetHeading "Deploy actions-runners-controller"
  # ------------------------------------------
  # Install cert-manager idempotently
  # ------------------------------------------
  SetInfo "Checking cert-manager installation"
  if ! kubectl get namespace ${NS_CM} >/dev/null 2>&1; then
    SetComment "Installing cert-manager..."
    kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.19.2/cert-manager.yaml
  else
    SetComment "cert-manager already installed. Skipping."
  fi
  # ------------------------------------------
  # WAIT for cert-manager pods to be READY
  # ------------------------------------------
  SetInfo "Waiting for cert-manager pods to become Ready..."
  # 180s timeout = 36 cycles x 5 seconds
  for i in {1..36}; do
    NOT_READY=$(kubectl get pods -n ${NS_CM} --no-headers \
      | awk '$2 !~ /1\/1/ || $3 != "Running"')

    if [[ -z "$NOT_READY" ]]; then
      SetComment "cert-manager pods are Ready."
      break
    fi
    SetComment "cert-manager not ready yet... waiting 5s"
    sleep 5
  done
  # Final check
  NOT_READY=$(kubectl get pods -n ${NS_CM} --no-headers \
      | awk '$2 !~ /1\/1/ || $3 != "Running"')

  if [[ -n "$NOT_READY" ]]; then
    SetError "cert-manager did not become ready within timeout."
    kubectl get pods -n ${NS_CM}
    return 1
  fi
  # ------------------------------------------
  # Validate GITHUB_TOKEN exists
  # ------------------------------------------
  if [[ -z "${GITHUB_TOKEN:-}" ]]; then
    SetError "GITHUB_TOKEN environment variable not set!"
    echo "Export it first: export GITHUB_TOKEN=xxxx"
    return 1
  fi
  # ------------------------------------------
  # Create namespace for ARC if needed
  # ------------------------------------------
  SetInfo "Create namespace if needed"
  if ! kubectl get namespace ${NS_ARS} >/dev/null 2>&1; then
    SetComment "Creating namespace ${NS_ARS}..."
    kubectl create namespace ${NS_ARS}
  else
    SetComment "Namespace ${NS_ARS} already exists. Skipping."
  fi
  # ------------------------------------------
  # Add helm repo idempotently
  # ------------------------------------------
  SetInfo "Adding Helm repo for ARC"
  helm repo add actions-runner-controller https://actions-runner-controller.github.io/actions-runner-controller
  helm repo update
  # ------------------------------------------
  # Deploy / upgrade ARC idempotently
  # ------------------------------------------
  SetInfo "Deploying / upgrading Actions Runner Controller"
  helm upgrade --install actions-runner-controller \
    actions-runner-controller/actions-runner-controller \
    --namespace ${NS_ARS} \
    --set=authSecret.create=true \
    --set=authSecret.github_token="${GITHUB_TOKEN}" \
    --wait
  SetComment "Actions Runner Controller deployment complete."
}

function deploy_self_hosted_runners() {
  SetHeading "Deploy self-hosted-runners"
  cat << EOF | kubectl apply -n ${NS_ARS} -f -
apiVersion: actions.summerwind.dev/v1alpha1
kind: RunnerDeployment
metadata:
  name: self-hosted-runners
spec:
  replicas: 1
  template:
    spec:
      repository: ${GITHUB_USER}/python-app
      image: ${GITHUB_USER}/actions-runner-custom:latest
EOF
  SetInfo "Show pods in namespace '${NS_ARS}'"
  kubectl get pods -n ${NS_ARS}
}

function install_argocd() {
  # https://github.com/argoproj/argo-helm/tree/main/charts/argo-cd
  SetHeading "Install ArgoCD"
  # ------------------------------------------
  # 1. Add Helm repo (idempotent)
  # ------------------------------------------
  SetInfo "Adding Helm repository for ArgoCD..."
  if ! helm repo add argo https://argoproj.github.io/argo-helm; then
    SetError "Could not add the Argo Helm repository."
    return 1
  fi
  if ! helm repo update; then
    SetError "Could not update Helm repositories."
    return 1
  fi
  # ------------------------------------------
  # 2. Install/upgrade ArgoCD via Helm
  # ------------------------------------------
  SetInfo "Installing ArgoCD via Helm (idempotent)..."
  if ! helm upgrade --install argocd argo/argo-cd \
    --kube-context "${KIND_CLUSTER}" \
    --namespace "${NS_ARGOCD}" \
    --create-namespace \
    --wait \
    -f "${SCRIPT_DIR}/charts/argocd/values-argo.yaml"; then
    SetError "ArgoCD Helm deployment failed."
    return 1
  fi
  SetComment "ArgoCD Helm deployment completed."
  # ------------------------------------------
  # 3. Wait until ArgoCD pods are all Ready
  # ------------------------------------------
  SetInfo "Waiting for the ArgoCD server to become ready..."
  if ! kubectl --context "${KIND_CLUSTER}" -n "${NS_ARGOCD}" rollout status \
    deployment/argocd-server --timeout=180s; then
    SetError "ArgoCD server did not become ready."
    return 1
  fi
  # ------------------------------------------
  # 4. Retrieve ArgoCD admin password
  # ------------------------------------------
  SetInfo "Retrieving ArgoCD admin password..."
  local encoded_password
  if ! encoded_password=$(kubectl --context "${KIND_CLUSTER}" -n "${NS_ARGOCD}" \
    get secret argocd-initial-admin-secret -o jsonpath='{.data.password}'); then
    SetError "Could not retrieve the ArgoCD initial admin secret."
    return 1
  fi
  if [[ -z "${encoded_password}" ]]; then
    SetError "The ArgoCD initial admin secret does not contain a password."
    return 1
  fi
  if [[ ! "${encoded_password}" =~ ^([A-Za-z0-9+/]{4})*([A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$ ]]; then
    SetError "Could not decode the ArgoCD initial admin password."
    return 1
  fi
  if ! ADMIN_PASSWORD=$(printf '%s' "${encoded_password}" | base64 -d) || [[ -z "${ADMIN_PASSWORD}" ]]; then
    SetError "Could not decode the ArgoCD initial admin password."
    return 1
  fi
  SetComment "Admin password retrieved."
  SetComment "Don't forget to change the secret in Github (https://github.com/${GITHUB_USER}/python-app/settings/secrets/actions)"
  # ------------------------------------------
  # 5. Write admin user and password to the secrets file
  # ------------------------------------------
  if ! {
    printf '\n# Auto-generated ArgoCD admin password (cluster %s)\n' "${KIND_CLUSTER}"
    printf 'ARGOCD_USER=%q\n' "admin"
    printf 'ARGOCD_PASSWORD=%q\n' "${ADMIN_PASSWORD}"
  } >> "${SECRETS_FILE}"; then
    SetError "Could not write the ArgoCD admin password to '${SECRETS_FILE}'."
    return 1
  fi
  SetInfo "Admin password written to: ${SECRETS_FILE}"
  if ! source "${SECRETS_FILE}"; then
    SetError "Could not load '${SECRETS_FILE}'."
    return 1
  fi
}

function argocd_bootstrap_completed() {
  kubectl get configmap argocd-bootstrap -n ${NS_ARGOCD} >/dev/null 2>&1
}

function create_app_in_argocd() {
  SetHeading "Create python-app in ArgoCD"
  SetInfo "ArgoCD bootstrap completed and assuming the ArgoCD admin secret in GitHub has been updated."
  SetInfo "Register python-app git repo"
  argocd login argocd.test.com --insecure --grpc-web --username ${ARGOCD_USER} --password ${ARGOCD_PASSWORD}
  SetComment "Git repo: ${GITHUB_APP_REPO}"
  argocd repo add ${GITHUB_APP_REPO}
  SetInfo "Create application"
  SetInfo "Create namespace '${NS_PYTHON}'..."
  cat <<EOF |kubectl apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: ${NS_PYTHON}
EOF

  cat << EOF | kubectl apply -f -
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: python-app
  namespace: argocd
spec:
  project: default
  source:
    repoURL: ${GITHUB_APP_REPO}
    path: charts/python-app
    targetRevision: main
  destination:
    server: https://kubernetes.default.svc
    namespace: ${NS_PYTHON}
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
EOF
}

#-----------------------------------------------------------------
# MAIN
#-----------------------------------------------------------------
clear
SetTopHeading "Setup kind cluster '${CLUSTER_NAME}'"
cd "${SCRIPT_DIR}"

if ! stop_other_kind_clusters; then
  exit 1
fi

if ! create_kind_cluster; then
  exit 1
fi

install_nginx_controller

deploy_actions_runner_controller

deploy_self_hosted_runners

if argocd_bootstrap_completed; then
  create_app_in_argocd
else
  if ! install_argocd; then
    exit 1
  fi
  SetWarning "ArgoCD installed, but bootstrap not completed yet."
  SetWarning "➡ Add admin password to GitHub first"
  SetWarning "➡ Then run:"
  echo "   kubectl create configmap argocd-bootstrap -n ${NS_ARGOCD} --from-literal=status=completed"
fi
