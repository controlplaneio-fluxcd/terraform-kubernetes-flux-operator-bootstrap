#!/usr/bin/env bash
# Proves the bootstrap Job can pull a chart from an OCI registry whose
# certificate is signed by a private CA, using the CA bundle mounted through
# job.registry_ca_secret, while still pulling the Flux Operator chart from
# ghcr.io with the image's public roots.
set -euo pipefail

cluster_name="flux-operator-bootstrap-e2e-registry-ca"
namespace="flux-operator-bootstrap"
registry="registry.registry.svc:5000"
chart_name="registry-ca"
chart_version="0.0.${GITHUB_RUN_ID:-$(date +%s)}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image_repository="terraform-kubernetes-flux-operator-bootstrap-test"
image="${image_repository}:dev"
work_dir="$(mktemp -d)"
tf_dir="${work_dir}/terraform"
pki_dir="${work_dir}/pki"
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

section "Issuing a private CA and a registry certificate"
mkdir -p "${pki_dir}"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=e2e-registry-ca" \
  -keyout "${pki_dir}/ca.key" -out "${pki_dir}/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=registry.registry.svc" \
  -keyout "${pki_dir}/tls.key" -out "${pki_dir}/tls.csr" 2>/dev/null
printf 'subjectAltName=DNS:registry.registry.svc,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' \
  > "${pki_dir}/tls.ext"
openssl x509 -req -days 1 -in "${pki_dir}/tls.csr" \
  -CA "${pki_dir}/ca.crt" -CAkey "${pki_dir}/ca.key" -CAcreateserial \
  -extfile "${pki_dir}/tls.ext" -out "${pki_dir}/tls.crt" 2>/dev/null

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
  name: registry-ca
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
    registry_ca_secret = {
      name = "registry-ca"
    }
  }

  gitops_resources = {
    instance_yaml = file("\${path.root}/flux-instance.yaml")
    prerequisites = {
      charts = [{
        name             = "${chart_name}"
        repository       = "${registry}/charts/${chart_name}"
        version          = "${chart_version}"
        namespace        = "registry-ca"
        create_namespace = true
      }]
    }
  }
}
EOF

section "Creating the cluster"
terraform -chdir="${tf_dir}" init -no-color -backend=false >/dev/null
terraform -chdir="${tf_dir}" apply -no-color -auto-approve -target=module.kind_cluster >/dev/null

section "Deploying a local registry with a privately signed certificate"
kubectl create namespace registry --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n registry create secret tls registry-tls \
  --cert="${pki_dir}/tls.crt" --key="${pki_dir}/tls.key" \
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
            - name: REGISTRY_HTTP_TLS_CERTIFICATE
              value: /tls/tls.crt
            - name: REGISTRY_HTTP_TLS_KEY
              value: /tls/tls.key
          ports:
            - name: https
              containerPort: 5000
          volumeMounts:
            - name: tls
              mountPath: /tls
              readOnly: true
      volumes:
        - name: tls
          secret:
            secretName: registry-tls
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
    - name: https
      port: 5000
      targetPort: https
EOF
kubectl -n registry rollout status deploy/registry --timeout=2m

section "Pushing the chart to the registry"
kubectl -n registry port-forward svc/registry 5050:5000 >/dev/null 2>&1 &
port_forward_pid=$!
for _ in $(seq 1 30); do
  curl -fsS -o /dev/null --cacert "${pki_dir}/ca.crt" "https://127.0.0.1:5050/v2/" 2>/dev/null && break
  sleep 1
done
helm push --ca-file "${pki_dir}/ca.crt" \
  "${work_dir}/dist/${chart_name}-${chart_version}.tgz" "oci://127.0.0.1:5050/charts" >/dev/null

section "Verifying the registry certificate is not publicly trusted"
if helm pull "oci://127.0.0.1:5050/charts/${chart_name}" --version "${chart_version}" \
  -d "${work_dir}" >/dev/null 2>&1; then
  fail "test chart is pullable without the private CA"
fi

section "Creating the bootstrap namespace and CA secret"
kubectl create namespace "${namespace}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "${namespace}" create secret generic registry-ca \
  --from-file=ca.crt="${pki_dir}/ca.crt" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

section "Running the bootstrap with the privately signed registry"
terraform -chdir="${tf_dir}" apply -no-color -auto-approve

section "Asserting the chart was installed"
for _ in $(seq 1 60); do
  if kubectl -n registry-ca get configmap/registry-ca >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
kubectl -n registry-ca get configmap/registry-ca >/dev/null \
  || fail "chart from the privately signed registry was not installed"
[[ "$(kubectl -n registry-ca get configmap/registry-ca -o jsonpath='{.data.pulled}')" == "true" ]] \
  || fail "chart ConfigMap has unexpected content"
kubectl -n flux-system get deploy/flux-operator >/dev/null \
  || fail "Flux Operator chart from ghcr.io was not installed"

section "PASS: bootstrap trusted the private CA and kept the public roots"
