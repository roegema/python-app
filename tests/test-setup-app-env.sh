#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "${TEST_DIR}/.." && pwd)"
FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/setup-app-env-test.XXXXXX")"

cleanup() {
  rm -f "${FIXTURE}/bin/docker" "${FIXTURE}/bin/kind" "${FIXTURE}/bin/kubectl" \
    "${FIXTURE}/bin/helm" "${FIXTURE}/bin/sleep" "${FIXTURE}/bin/clear" \
    "${FIXTURE}/project/python-app/setup-app-env.sh" \
    "${FIXTURE}/project/python-app/charts/argocd/values-argo.yaml" \
    "${FIXTURE}/project/shared.sh" "${FIXTURE}/project/secrets.sh" \
    "${FIXTURE}/log" "${FIXTURE}/out" "${FIXTURE}/err" "${FIXTURE}/attempts"
  rmdir "${FIXTURE}/bin" "${FIXTURE}/project/python-app/charts/argocd" \
    "${FIXTURE}/project/python-app/charts" "${FIXTURE}/project/python-app" \
    "${FIXTURE}/project" "${FIXTURE}"
}
trap cleanup EXIT

mkdir -p "${FIXTURE}/bin" "${FIXTURE}/project/python-app/charts/argocd"
cp "${APP_DIR}/setup-app-env.sh" "${FIXTURE}/project/python-app/"
cp "${APP_DIR}/../shared.sh" "${FIXTURE}/project/shared.sh"
printf 'GITHUB_USER=test-user\nGITHUB_TOKEN=test-token\n' > "${FIXTURE}/project/secrets.sh"
printf 'test: true\n' > "${FIXTURE}/project/python-app/charts/argocd/values-argo.yaml"
export TEST_LOG="${FIXTURE}/log" TEST_ATTEMPTS="${FIXTURE}/attempts"
export PATH="${FIXTURE}/bin:/usr/bin:/bin" TERM=dumb

cat > "${FIXTURE}/bin/kind" <<'EOF'
#!/usr/bin/env bash
printf 'kind %s\n' "$*" >> "${TEST_LOG}"
case "$*" in
  'get clusters')
    if [[ "${NEW_CLUSTER:-0}" == 1 ]]; then
      printf 'other\n'
    else
      printf 'backstage\nother\n'
    fi
    ;;
  'get nodes --name other') printf 'other-control-plane\n' ;;
  'create cluster --name backstage --config=-') cat >/dev/null ;;
  'export kubeconfig --name backstage') [[ "${FAIL_EXPORT:-0}" != 1 ]] ;;
  *) echo "Unexpected kind command: $*" >&2; exit 1 ;;
esac
EOF
cat > "${FIXTURE}/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "${TEST_LOG}"
case "$*" in
  'stop other-control-plane') ;;
  'ps -aq --filter label=io.x-k8s.kind.cluster=backstage') printf 'backstage-control-plane\nbackstage-worker\n' ;;
  'start backstage-control-plane'|'start backstage-worker') [[ "${FAIL_START:-0}" != 1 ]] ;;
  *) echo "Unexpected docker command: $*" >&2; exit 1 ;;
esac
EOF
cat > "${FIXTURE}/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "${TEST_LOG}"
case "$*" in
  'config use-context kind-backstage') ;;
  '--context kind-backstage --request-timeout=5s get --raw=/readyz')
    attempts=0
    if [[ -f "${TEST_ATTEMPTS}" ]]; then read -r attempts < "${TEST_ATTEMPTS}"; fi
    attempts=$((attempts + 1))
    printf '%s\n' "${attempts}" > "${TEST_ATTEMPTS}"
    [[ "${API_DOWN:-0}" != 1 && "${attempts}" -ge 3 ]]
    ;;
  '-n ingress-nginx get deploy ingress-nginx-controller') [[ "${FAIL_NGINX:-0}" != 1 ]] ;;
  '-n ingress-nginx get all') ;;
  'apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml')
    echo "Ingress installation failed" >&2
    exit 1
    ;;
  'get namespace cert-manager'|'get namespace actions-runner-system') ;;
  'get pods -n cert-manager --no-headers') printf 'cert-manager 1/1 Running\n' ;;
  'apply -n actions-runner-system -f -') cat >/dev/null ;;
  'get pods -n actions-runner-system') ;;
  'get configmap argocd-bootstrap -n argocd') exit 1 ;;
  '--context kind-backstage -n argocd rollout status deployment/argocd-server --timeout=180s') ;;
  "--context kind-backstage -n argocd get secret argocd-initial-admin-secret -o jsonpath={.data.password}")
    if [[ "${FAIL_SECRET:-0}" == 1 ]]; then exit 1; fi
    if [[ "${INVALID_SECRET:-0}" == 1 ]]; then printf '%s' 'not-base64!'; exit 0; fi
    printf '%s' 'cCIkYg=='
    ;;
  *) echo "Unexpected kubectl command: $*" >&2; exit 1 ;;
esac
EOF
cat > "${FIXTURE}/bin/helm" <<'EOF'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "${TEST_LOG}"
if [[ "$*" == 'upgrade --install argocd '* ]]; then
  if [[ "${FAIL_HELM:-0}" == 1 ]]; then exit 1; fi
  [[ "$*" == *"--kube-context kind-backstage"* ]]
  [[ -f "${PWD}/charts/argocd/values-argo.yaml" ]]
  [[ "$*" == *"-f ${PWD}/charts/argocd/values-argo.yaml"* ]]
fi
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "${FIXTURE}/bin/sleep"
printf '#!/usr/bin/env bash\nexit 0\n' > "${FIXTURE}/bin/clear"
chmod +x "${FIXTURE}/bin/docker" "${FIXTURE}/bin/kind" "${FIXTURE}/bin/kubectl" \
  "${FIXTURE}/bin/helm" "${FIXTURE}/bin/sleep" "${FIXTURE}/bin/clear"

run_script() {
  : > "${TEST_LOG}"
  rm -f "${TEST_ATTEMPTS}"
  bash "${FIXTURE}/project/python-app/setup-app-env.sh" > "${FIXTURE}/out" 2> "${FIXTURE}/err"
}

if ! run_script; then
  cat "${FIXTURE}/out" "${FIXTURE}/err" >&2
  exit 1
fi
grep -Fxq 'docker start backstage-control-plane' "${TEST_LOG}"
grep -Fxq 'docker start backstage-worker' "${TEST_LOG}"
grep -Fxq 'kind export kubeconfig --name backstage' "${TEST_LOG}"
[[ "$(cat "${TEST_ATTEMPTS}")" == 3 ]]
grep -Fq 'ArgoCD installed, but bootstrap not completed yet.' "${FIXTURE}/out"
(
  source "${FIXTURE}/project/secrets.sh"
  [[ "${ARGOCD_PASSWORD}" == 'p"$b' ]]
)
echo "PASS stopped nodes restart, API retries, and password is saved safely"

NEW_CLUSTER=1 run_script
grep -Fxq 'kind create cluster --name backstage --config=-' "${TEST_LOG}"
! grep -q '^docker start ' "${TEST_LOG}"
echo "PASS missing cluster is created before setup"

if API_DOWN=1 run_script; then
  echo "Expected API readiness failure" >&2
  exit 1
fi
grep -Fq 'Kubernetes API for' "${FIXTURE}/out"
! grep -q '^helm ' "${TEST_LOG}"
! grep -Fq 'bootstrap not completed' "${FIXTURE}/out"
echo "PASS unreachable API aborts before installation"

for failure in FAIL_START FAIL_EXPORT; do
  if env "${failure}=1" bash "${FIXTURE}/project/python-app/setup-app-env.sh" > "${FIXTURE}/out" 2> "${FIXTURE}/err"; then
    echo "Expected cluster startup failure: ${failure}" >&2
    exit 1
  fi
  grep -Fq '[ERROR]' "${FIXTURE}/out"
  ! grep -Fq 'bootstrap not completed' "${FIXTURE}/out"
done
echo "PASS node startup and kubeconfig failures abort"

if FAIL_NGINX=1 run_script; then
  echo "Expected ingress installation failure" >&2
  exit 1
fi
! grep -q '^helm ' "${TEST_LOG}"
! grep -Fq 'Ingress-nginx controller successfully installed' "${FIXTURE}/out"
echo "PASS failed ingress installation aborts before Helm"

if FAIL_HELM=1 run_script; then
  echo "Expected Helm failure" >&2
  exit 1
fi
grep -Fq 'ArgoCD Helm deployment failed' "${FIXTURE}/out"
! grep -Fq 'ArgoCD Helm deployment completed' "${FIXTURE}/out"
! grep -Fq 'bootstrap not completed' "${FIXTURE}/out"
! grep -q 'get secret argocd-initial-admin-secret' "${TEST_LOG}"
echo "PASS failed Helm installation aborts without false success"

if FAIL_SECRET=1 run_script; then
  echo "Expected secret retrieval failure" >&2
  exit 1
fi
grep -Fq 'Could not retrieve the ArgoCD initial admin secret' "${FIXTURE}/out"
! grep -Fq 'bootstrap not completed' "${FIXTURE}/out"
echo "PASS missing initial secret is reported without bootstrap success"

if INVALID_SECRET=1 run_script; then
  echo "Expected password decoding failure" >&2
  exit 1
fi
grep -Fq 'Could not decode the ArgoCD initial admin password' "${FIXTURE}/out"
! grep -Fq 'bootstrap not completed' "${FIXTURE}/out"
echo "PASS invalid password encoding is reported"
