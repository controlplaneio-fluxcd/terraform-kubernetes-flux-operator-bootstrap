#!/usr/bin/env bash
# Proves the bootstrap Job can pull a chart from an authenticated OCI registry
# using the Docker config mounted through job.registry_credentials_secret.
set -euo pipefail

cluster_name="flux-operator-bootstrap-e2e-registry"
namespace="flux-operator-bootstrap"
registry="registry.registry.svc:5000"
chart_name="registry-auth"
chart_version="0.0.${GITHUB_RUN_ID:-$(date +%s)}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image_repository="terraform-kubernetes-flux-operator-bootstrap-test"
image="${image_repository}:dev"
work_dir="$(mktemp -d)"
tf_dir="${work_dir}/terraform"
registry_config="${work_dir}/registry-config.json"
port_forward_pid=""

kubectl() { command kubectl --context "kind-${cluster_name}" "$@"; }
cleanup() {
  [ -n "${port_forward_pid}" ] && kill "${port_forward_pid}" >/dev/null 2>&1 || true
  terraform -chdir="${tf_dir}" destroy -no-color -auto-approve >/dev/null 2>&1 || true
  kind delete cluster --name "${cluster_name}" >/dev/null 2>&1 || true
  rm -rf "${work_dir}"
}
trap cleanup EXIT

section() { printf '\n==> %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

section "Building the test chart"
mkdir -p "${work_dir}/chart/templates" "${work_dir}/dist"
cat > "${work_dir}/chart/Chart.yaml" <<EOF
apiVersion: v2
name: ${chart_name}
version: ${chart_version}
EOF
cat > "${work_dir}/chart/templates/configmap.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: registry-auth
data:
  pulled: "true"
EOF
helm package "${work_dir}/chart" -d "${work_dir}/dist" >/dev/null

section "Writing the Terraform root"
mkdir -p "${tf_dir}"
cat > "${tf_dir}/flux-instance.yaml" <<'EOF'
apiVersion: fluxcd.controlplane.io/v1
kind: FluxInstance
metadata:
  name: flux
  namespace: flux-system
spec:
  distribution:
    version: 2.x
    registry: ghcr.io/fluxcd
  components:
    - source-controller
EOF

cat > "${tf_dir}/main.tf" <<EOF
terraform {
  required_version = ">= 1.11.0"
  required_providers {
    helm = { source = "hashicorp/helm", version = ">= 3.0.0" }
    kubernetes = { source = "hashicorp/kubernetes", version = ">= 3.0.0" }
  }
}

module "kind_cluster" {
  source = "${repo_root}/test/kind-cluster"
  name   = "${cluster_name}"
}

provider "helm" {
  kubernetes = {
    host                   = module.kind_cluster.host
    client_certificate     = module.kind_cluster.client_certificate
    client_key             = module.kind_cluster.client_key
    cluster_ca_certificate = module.kind_cluster.cluster_ca_certificate
  }
}

provider "kubernetes" {
  host                   = module.kind_cluster.host
  client_certificate     = module.kind_cluster.client_certificate
  client_key             = module.kind_cluster.client_key
  cluster_ca_certificate = module.kind_cluster.cluster_ca_certificate
}

resource "terraform_data" "kind_load_image" {
  depends_on = [module.kind_cluster]
  input      = "${image}"
  provisioner "local-exec" {
    command = "kind load docker-image \${self.input} --name ${cluster_name}"
  }
}

module "bootstrap" {
  depends_on = [terraform_data.kind_load_image]
  source     = "${repo_root}"

  bootstrap_namespace        = "${namespace}"
  create_bootstrap_namespace = false
  revision                   = 1

  job = {
    image = { repository = "${image_repository}" }
    registry_credentials_secret = {
      name = "registry-pull"
      key  = ".dockerconfigjson"
    }
  }

  gitops_resources = {
    instance_yaml = file("\${path.root}/flux-instance.yaml")
    prerequisites = {
      charts = [{
        name             = "${chart_name}"
        repository       = "${registry}/charts/${chart_name}"
        version          = "${chart_version}"
        namespace        = "registry-auth"
        create_namespace = true
        plain_http       = true
      }]
    }
  }
}
EOF

section "Creating the cluster"
terraform -chdir="${tf_dir}" init -no-color -backend=false >/dev/null
terraform -chdir="${tf_dir}" apply -no-color -auto-approve -target=module.kind_cluster >/dev/null

section "Deploying an authenticated local registry"
htpasswd="$(docker run --rm httpd:2.4-alpine htpasswd -nbB testuser testpass)"
kubectl create namespace registry --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n registry create secret generic registry-htpasswd \
  --from-literal=htpasswd="${htpasswd}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f - >/dev/null <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: registry
  namespace: registry
spec:
  replicas: 1
  selector:
    matchLabels:
      app: registry
  template:
    metadata:
      labels:
        app: registry
    spec:
      containers:
        - name: registry
          image: registry:2
          env:
            - name: REGISTRY_AUTH
              value: htpasswd
            - name: REGISTRY_AUTH_HTPASSWD_REALM
              value: registry
            - name: REGISTRY_AUTH_HTPASSWD_PATH
              value: /auth/htpasswd
          ports:
            - name: http
              containerPort: 5000
          volumeMounts:
            - name: auth
              mountPath: /auth
              readOnly: true
      volumes:
        - name: auth
          secret:
            secretName: registry-htpasswd
---
apiVersion: v1
kind: Service
metadata:
  name: registry
  namespace: registry
spec:
  selector:
    app: registry
  ports:
    - name: http
      port: 5000
      targetPort: http
EOF
kubectl -n registry rollout status deploy/registry --timeout=2m

section "Pushing the chart to the authenticated registry"
kubectl -n registry port-forward svc/registry 5050:5000 >/dev/null 2>&1 &
port_forward_pid=$!
for _ in $(seq 1 30); do
  curl -fsS -o /dev/null "http://127.0.0.1:5050/v2/" 2>/dev/null && break
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:5050/v2/" 2>/dev/null || true)"
  [ "${code}" = "401" ] && break
  sleep 1
done
auth="$(printf 'testuser:testpass' | base64 -w0)"
printf '{"auths":{"127.0.0.1:5050":{"auth":"%s"}}}\n' "${auth}" > "${registry_config}"
HELM_REGISTRY_CONFIG="${registry_config}" helm push --plain-http \
  "${work_dir}/dist/${chart_name}-${chart_version}.tgz" "oci://127.0.0.1:5050/charts" >/dev/null

section "Verifying the chart requires authentication"
empty_config="$(mktemp)"
if HELM_REGISTRY_CONFIG="${empty_config}" helm pull --plain-http \
  "oci://127.0.0.1:5050/charts/${chart_name}" --version "${chart_version}" >/dev/null 2>&1; then
  fail "test chart is accessible without credentials"
fi
rm -f "${empty_config}"

section "Creating the bootstrap namespace and pull secret"
kubectl create namespace "${namespace}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "${namespace}" create secret docker-registry registry-pull \
  --docker-server="${registry}" \
  --docker-username=testuser \
  --docker-password=testpass \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

section "Running the bootstrap with the private chart"
terraform -chdir="${tf_dir}" apply -no-color -auto-approve

section "Asserting the private chart was installed"
for _ in $(seq 1 60); do
  if kubectl -n registry-auth get configmap/registry-auth >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
kubectl -n registry-auth get configmap/registry-auth >/dev/null \
  || fail "private chart was not installed"
[[ "$(kubectl -n registry-auth get configmap/registry-auth -o jsonpath='{.data.pulled}')" == "true" ]] \
  || fail "private chart ConfigMap has unexpected content"

section "PASS: bootstrap pulled the authenticated chart with the mounted Docker config"
