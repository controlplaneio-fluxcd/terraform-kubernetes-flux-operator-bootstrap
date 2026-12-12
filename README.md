# terraform-kubernetes-flux-operator-bootstrap

Terraform module that bootstraps Flux Operator in a Kubernetes cluster using a
bootstrap `Job`.

This module solves the bootstrap ownership problem: Terraform needs to get Flux
Operator and a `FluxInstance` into the cluster, but those resources should be
continuously reconciled by Flux afterwards, not by Terraform.

The module keeps Terraform ownership limited to ephemeral bootstrap transport
resources (namespace, RBAC, mounted manifests) and a bootstrap `Job`. The `Job`
performs the idempotent bootstrap actions that let Flux and Flux Operator take
over steady-state reconciliation.

- Terraform manages the bootstrap mechanism
- Flux and Flux Operator manage the steady-state GitOps resources afterwards

Migrating from the [fluxcd/flux](https://registry.terraform.io/providers/fluxcd/flux/latest)
Terraform provider? See the
[migration guide](https://github.com/controlplaneio-fluxcd/terraform-kubernetes-flux-operator-bootstrap/blob/main/docs/migration-from-flux-provider.md).

Migrating from the previous
[flux-operator Terraform example](https://github.com/controlplaneio-fluxcd/flux-operator/blob/v0.46.0/config/terraform/main.tf)
(`helm_release` for `flux-operator` + `helm_release` for `flux-instance`)? See the
[migration guide](https://github.com/controlplaneio-fluxcd/terraform-kubernetes-flux-operator-bootstrap/blob/main/docs/migration-from-previous-approach.md).

For a complete working example, see the
[d2-fleet reference repository](https://github.com/controlplaneio-fluxcd/d2-fleet/tree/main/terraform).

## Overview

The module creates a dedicated bootstrap namespace with a `Job` that:

- if `runtime_info` is provided, substitutes `${variable}` references in all
  input manifests (FluxInstance, prerequisites, operator chart values,
  prerequisite chart values) using `flux envsubst`
- applies prerequisite manifests with create-if-missing semantics;
  re-applies if not yet adopted by Flux
- installs prerequisite Helm charts (in list order, after prerequisite
  manifests) if configured; without `flux_adoption_check`, uses
  create-if-missing semantics; with `flux_adoption_check`, uses the full
  unlock/recover/upgrade flow (same as the Flux Operator chart) and skips
  charts already adopted by Flux
- creates the `FluxInstance` target namespace if missing, with the
  [`common_metadata`](#common-metadata-on-created-namespaces) labels/annotations
  applied at creation time
- applies the `common_metadata` labels and annotations at creation time to the
  namespaces it creates (the target namespace and prerequisite chart namespaces
  with `create_namespace = true`), reconciling them on later runs until Flux
  adopts the namespace, then handing off (the bootstrap namespace itself is
  stamped by Terraform)
- reconciles managed resources (secrets and runtime-info `ConfigMap`) into the
  target namespace with server-side apply, correcting drift from manual changes;
  tracks them in an inventory and garbage-collects removed entries
- installs Flux Operator if missing; recovers automatically from failed or
  stuck (pending) Helm releases; upgrades if not yet adopted by Flux
- applies the `FluxInstance` manifest with create-if-missing semantics;
  re-applies if not yet adopted by Flux
- waits for the `FluxInstance` to become ready
- cleans up bootstrap transport resources after completion

The bootstrap `Job` re-runs when any input content changes or when the
`revision` input is bumped. When all inputs are unchanged, `terraform plan`
shows zero diff.

**The module does not require cluster connectivity during planning, so it can be
used in the same Terraform root module that creates the cluster.**

`gitops_resources` are resources meant to be reconciled by Flux after bootstrap,
such as the `FluxInstance` manifest and scheduling prerequisites (e.g. Karpenter
`NodePool`s). These are applied with create-if-missing semantics so that Flux
can take ownership for steady-state reconciliation.

`managed_resources` are resources that remain under Terraform's ownership and
are reconciled on every bootstrap run. `managed_resources.secrets_yaml` is
reconciled into the target namespace with server-side apply.
`managed_resources.runtime_info` is applied as a `ConfigMap` named
`flux-runtime-info` in the target namespace and its data values are substituted
into all input manifests before applying them. For steady-state
variable substitution, use `.spec.kustomize.patches` in the `FluxInstance` to
patch the generated Flux `Kustomization` (from `.spec.sync`) with
`.spec.postBuild.substituteFrom` referencing the same `ConfigMap`.

Callers must configure the HashiCorp Helm and Kubernetes providers for the
module.

## Flux ownership and hand-off

The bootstrap is designed to bring the cluster to a state where Flux can take
over, then get out of the way. The resources it applies use **create-if-missing**
semantics, and once Flux adopts a resource the bootstrap stops touching it on
subsequent runs so it never fights Flux's reconciliation. This hand-off applies
across the module:

- prerequisite manifests — re-applied only until adopted
- prerequisite Helm charts — re-applied/upgraded only until adopted (when a
  `flux_adoption_check` is configured)
- the Flux Operator Helm release — upgraded only until adopted
- the `FluxInstance` manifest — re-applied only until adopted
- the namespaces stamped via [`common_metadata`](#common-metadata-on-created-namespaces)
  — re-stamped only until adopted

A resource or namespace is considered adopted once it carries a Flux ownership
label:

| Ownership label | Applied by |
| --- | --- |
| `kustomize.toolkit.fluxcd.io/name` | Flux kustomize-controller |
| `helm.toolkit.fluxcd.io/name` | Flux helm-controller |
| `fluxcd.controlplane.io/name` | Flux Operator (`FluxInstance`) |
| `resourceset.fluxcd.controlplane.io/name` | Flux Operator (`ResourceSet`) |

The create-if-missing flows for prerequisite manifests, Helm charts, the Flux
Operator release, and the `FluxInstance` check for the two Flux controller labels
(`kustomize.toolkit.fluxcd.io/name` and `helm.toolkit.fluxcd.io/name`). Namespace
metadata managed via `common_metadata` additionally recognizes the two Flux
Operator labels, since a namespace can be owned by a `FluxInstance` or a
`ResourceSet`.

## Usage

### Repository Layout

The Terraform root module and the Flux manifests should live at the repo root as
siblings. `clusters/` stays at the top level so Flux can reconcile it as the fleet
source of truth, and the Terraform directory stays isolated to the bootstrap concern:

```text
repo/
├── terraform/                             # Terraform root module
│   ├── main.tf
│   ├── providers.tf
│   └── variables.tf
└── clusters/
    └── staging/                           # reconciled by Flux via FluxInstance.spec.sync.path
        └── flux-system/
            ├── flux-instance.yaml         # applied by the bootstrap Job
            ├── flux-operator-values.yaml  # shared between Terraform and the Flux-managed HelmRelease
            ├── flux-operator.yaml         # ResourceSet wrapping the Flux Operator HelmRelease
            ├── runtime-info.yaml          # Git-managed fields of flux-runtime-info (optional)
            └── kustomization.yaml         # configMapGenerator for flux-operator-values
```

Because the Terraform root is a subdirectory, reach up with `${path.root}/..` when
loading manifests, and parameterize the cluster name via a `cluster_name` variable so
the same module definition works across different clusters.

Set `FluxInstance.spec.sync.path` to `clusters/${var.cluster_name}` so Flux reconciles
the same directory after bootstrap.

### Example

```hcl
locals {
  ghcr_auth_dockerconfigjson = jsonencode({
    auths = {
      "ghcr.io" = {
        username = "flux"
        password = var.ghcr_token
        auth     = base64encode("flux:${var.ghcr_token}")
      }
    }
  })
}

provider "helm" {
  kubernetes = {
    host                   = var.cluster_endpoint
    cluster_ca_certificate = base64decode(var.cluster_ca_certificate)
    token                  = var.cluster_token
  }
}

provider "kubernetes" {
  host                   = var.cluster_endpoint
  cluster_ca_certificate = base64decode(var.cluster_ca_certificate)
  token                  = var.cluster_token
}

module "flux_operator_bootstrap" {
  source  = "controlplaneio-fluxcd/flux-operator-bootstrap/kubernetes"
  version = "0.11.0"

  revision = var.bootstrap_revision

  gitops_resources = {
    instance_yaml = file("${path.root}/../clusters/${var.cluster_name}/flux-system/flux-instance.yaml")
    prerequisites = {
      yamls = [
        file("${path.root}/../clusters/${var.cluster_name}/flux-system/nodepools.yaml"),
      ]
    }
  }

  managed_resources = {
    secrets_yaml = <<-YAML
      apiVersion: v1
      kind: Secret
      metadata:
        name: ghcr-auth
      type: kubernetes.io/dockerconfigjson
      stringData:
        .dockerconfigjson: '${replace(local.ghcr_auth_dockerconfigjson, "'", "''")}'
    YAML
    runtime_info = {
      labels = {
        "reconcile.fluxcd.io/watch" = "Enabled"
      }
      data = {
        cluster_name   = var.cluster_name
        cluster_region = "eu-west-2"
      }
    }
  }
}
```

### Runtime info and variable substitution

When `managed_resources.runtime_info` is set, the bootstrap job:

1. Creates a `ConfigMap` named `flux-runtime-info` in the `FluxInstance` target
   namespace with the provided data, labels, and annotations
2. Substitutes `${variable}` references in all input manifests (FluxInstance,
   prerequisites, operator chart values, prerequisite chart values) using
   `flux envsubst --strict` before applying them

This allows input manifests to use variable references like
`${cluster_name}` that are resolved at bootstrap time. For steady-state
reconciliation, use `.spec.kustomize.patches` in the `FluxInstance` to
patch the generated Flux `Kustomization` (from `.spec.sync`) with
`.spec.postBuild.substituteFrom` referencing the same `ConfigMap`.

Example:

```yaml
apiVersion: fluxcd.controlplane.io/v1
kind: FluxInstance
metadata:
  name: flux
  namespace: flux-system
spec:
  # ...
  kustomize:
    patches:
      - target:
          kind: Kustomization
          name: flux-system
        patch: |
          - op: add
            path: /spec/postBuild
            value:
              substituteFrom:
                - kind: ConfigMap
                  name: flux-runtime-info
```

### Same-module cluster creation

The module can be used in the same Terraform root module that creates the
cluster, with provider configuration referencing the cluster module's outputs:

```hcl
module "cluster" {
  # Any Kubernetes cluster module (EKS, GKE, AKS, etc.) that exposes
  # the endpoint, CA certificate, and an authentication token or exec
  # credential plugin config as outputs.
  source = "..."
  # ...
}

provider "helm" {
  kubernetes = {
    host                   = module.cluster.endpoint
    cluster_ca_certificate = base64decode(module.cluster.ca_certificate)
    token                  = module.cluster.token
  }
}

module "flux_operator_bootstrap" {
  depends_on = [module.cluster]
  source     = "controlplaneio-fluxcd/flux-operator-bootstrap/kubernetes"
  version    = "0.11.0"
  revision   = 1
  # ...
}
```

When the cloud provider requires a credential plugin instead of a static
token (for example, AWS IAM or GCP IAM), configure the provider's `exec`
block with the corresponding CLI — `aws eks get-token`,
`gke-gcloud-auth-plugin`, `kubelogin` for AKS, etc.

### Node scheduling

If the cluster uses dedicated nodes with taints (e.g. provisioned by Karpenter
`NodePool`s), the node pool manifests can be deployed as prerequisites via
`gitops_resources.prerequisites.yamls` so the target nodes are available before
the bootstrap job runs.

Affinity and tolerations can then be configured at each layer:

**Bootstrap job** — uses `job.affinity` and `job.tolerations`:

```hcl
module "flux_operator_bootstrap" {
  # ...

  job = {
    affinity = {
      nodeAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = {
          nodeSelectorTerms = [{
            matchExpressions = [{
              key      = "kubernetes.io/arch"
              operator = "In"
              values   = ["arm64"]
            }]
          }]
        }
      }
    }
    tolerations = [{
      key      = "node-role.kubernetes.io/control-plane"
      operator = "Exists"
      effect   = "NoSchedule"
    }]
  }
}
```

**Flux Operator** — uses `gitops_resources.operator_chart.values_yaml` to pass
Helm chart values:

```hcl
module "flux_operator_bootstrap" {
  # ...

  gitops_resources = {
    # ...
    operator_chart = {
      values_yaml = yamlencode({
        tolerations = [{
          key      = "node-role.kubernetes.io/control-plane"
          operator = "Exists"
          effect   = "NoSchedule"
        }]
      })
    }
  }
}
```

**Flux components** (source-controller, etc.) — use `.spec.kustomize.patches`
in the `FluxInstance` manifest to patch the generated Deployments:

```yaml
apiVersion: fluxcd.controlplane.io/v1
kind: FluxInstance
metadata:
  name: flux
  namespace: flux-system
spec:
  # ...
  kustomize:
    patches:
      - target:
          kind: Deployment
        patch: |
          - op: add
            path: /spec/template/spec/tolerations
            value:
              - key: node-role.kubernetes.io/control-plane
                operator: Exists
                effect: NoSchedule
```

### Common metadata on created namespaces

Use `common_metadata` to set labels and annotations on the bootstrap `Job` and
on the namespaces the module creates — the bootstrap namespace (when
`create_bootstrap_namespace = true`), the `FluxInstance` target namespace, and
any namespace created for a prerequisite chart with `create_namespace = true`.
This is useful for landing namespaces in the right place (e.g. Rancher
Projects), satisfying cloud-provider or admission policies, and avoiding
drift-detection noise from labels expected on every namespace.

```hcl
module "flux_operator_bootstrap" {
  # ...

  common_metadata = {
    labels = {
      "app.kubernetes.io/managed-by" = "terraform"
    }
    annotations = {
      "field.cattle.io/projectId" = "p-abcde"
    }
  }
}
```

For namespaces, the labels and annotations are written into the `Namespace`
object so they are present **at creation time** — admission policies that require
specific namespace metadata reject namespaces created without it. They are then
reconciled on every bootstrap run with server-side apply, so they stay in sync
and drift is corrected without removing labels or annotations owned by others.
Namespaces with `create_namespace = false` are owned by the user and are never
touched. The same applies to the bootstrap namespace when
`create_bootstrap_namespace = false`: the module neither creates it nor applies
`common_metadata` to it, so an external manager keeps ownership.

Like the rest of the module, `common_metadata` follows the
[Flux ownership and hand-off](#flux-ownership-and-hand-off) rule: it keeps a
namespace stamped on every run — which is what makes it useful for drift
correction (e.g. a cloud provider re-adding a label, or Rancher Project
annotations being stripped) — but stops touching the namespace once Flux adopts
it. After adoption, manage the namespace's metadata from the Flux source that
owns it (e.g. the namespace manifest in your Git/OCI source, or the
`.spec.commonMetadata` of the `FluxInstance` / `ResourceSet` that manages it).

#### The FluxInstance target namespace

The `FluxInstance` target namespace (e.g. `flux-system`) is created with the
`common_metadata` like any other namespace, so it satisfies admission at creation
time. Afterwards it is a special case: once the flux-operator installs Flux it
adopts the namespace (stamping it with the `fluxcd.controlplane.io/name` ownership
label) and reconciles its metadata, pruning anything it does not own. The
bootstrap then hands off on subsequent runs. So `common_metadata` only covers
this namespace at creation; for its steady-state metadata set the `FluxInstance`'s
own `.spec.commonMetadata`, which the operator applies to every resource it
manages, including that namespace:

```yaml
apiVersion: fluxcd.controlplane.io/v1
kind: FluxInstance
metadata:
  name: flux
  namespace: flux-system
spec:
  commonMetadata:
    labels:
      app.kubernetes.io/managed-by: flux
```

### Self-managed bootstrap namespace

By default the module creates the bootstrap namespace and reconciles
`common_metadata` on it. If another system owns that namespace, set
`create_bootstrap_namespace = false` so Terraform stops managing it. This is the
opt-out for controllers that add their own labels or annotations which the
module would otherwise strip on every plan — for example Rancher, which stamps
namespaces with `cattle.io/status` and
`lifecycle.cattle.io/create.namespace-auth` and restores them immediately,
causing perpetual drift.

```hcl
module "flux_operator_bootstrap" {
  # ...
  bootstrap_namespace        = "flux-operator-bootstrap"
  create_bootstrap_namespace = false
}
```

With the flag off the namespace must already exist before `terraform apply`
(the module no longer creates it, and `common_metadata` is not applied to it),
but the bootstrap `Job`, its `Secret`, and the `HelmRelease` are still created
inside it as usual.

> [!WARNING]
> Turning this off on an instance that already manages the namespace makes
> Terraform **destroy the namespace and everything inside it** (the running Flux
> installation, secrets, and the bootstrap `Job`). Terraform sees the resource
> leave the configuration and plans `1 to destroy`. A root-level
> `removed { ... destroy = false }` block does **not** help here, because the
> module still declares the resource (with `count = 0`), and Terraform rejects a
> `removed` block for a resource that is still in configuration.
>
> To hand the namespace off to an external owner **without deleting it**, remove
> it from state first and then set `create_bootstrap_namespace = false`:
>
> ```shell
> # Use the address shown by `terraform state list`; after an upgrade that
> # includes the count change it is `...kubernetes_namespace_v1.this[0]`,
> # on older states it is `...kubernetes_namespace_v1.this`.
> terraform state rm 'module.flux_operator_bootstrap.kubernetes_namespace_v1.this[0]'
> ```
>
> After that, plan reports no changes for the namespace and the external owner
> keeps full control. The same `terraform state rm` step applies if you
> intentionally want Terraform to stop tracking a namespace you are about to
> delete by other means.

### Operator values from a local file

When the Flux Operator `HelmRelease` is managed by Flux after bootstrap, its
Helm values can be maintained in a single YAML file that is shared between
Terraform (for bootstrap) and Flux (for steady-state reconciliation via
`valuesFrom`).

For example, given this file at
`clusters/staging/flux-system/flux-operator-values.yaml`:

```yaml
multitenancy:
  enabled: true
tolerations:
  - effect: NoSchedule
    key: node-role.kubernetes.io/control-plane
    operator: Exists
web:
  httpRoute:
    enabled: true
    hostnames:
      - status.staging.example.com
```

A `kustomization.yaml` in the same directory creates a `ConfigMap` from the file
so that the `HelmRelease` can reference it via `valuesFrom`:

```yaml
# clusters/staging/flux-system/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - flux-instance.yaml
  - flux-operator.yaml
configMapGenerator:
  - name: flux-operator-values
    namespace: flux-system
    files:
      - values.yaml=flux-operator-values.yaml
generatorOptions:
  disableNameSuffixHash: true
  labels:
    reconcile.fluxcd.io/watch: Enabled
```

The `reconcile.fluxcd.io/watch: Enabled` label tells helm-controller to
reconcile the `HelmRelease` whenever the `ConfigMap` content changes.

The `HelmRelease` can be wrapped in a `ResourceSet` that depends on the
`HTTPRoute` CRD, ensuring the operator is only upgraded after the Gateway
API CRDs are available (the initial install is handled during bootstrap):

```yaml
# clusters/staging/flux-system/flux-operator.yaml
apiVersion: fluxcd.controlplane.io/v1
kind: ResourceSet
metadata:
  name: flux-operator
  namespace: flux-system
spec:
  dependsOn:
    - apiVersion: apiextensions.k8s.io/v1
      kind: CustomResourceDefinition
      name: helmreleases.helm.toolkit.fluxcd.io
    - apiVersion: apiextensions.k8s.io/v1
      kind: CustomResourceDefinition
      name: httproutes.gateway.networking.k8s.io
  resources:
    - apiVersion: source.toolkit.fluxcd.io/v1
      kind: OCIRepository
      metadata:
        name: flux-operator
        namespace: flux-system
      spec:
        interval: 10m
        url: oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator
        ref:
          semver: '*'
    - apiVersion: helm.toolkit.fluxcd.io/v2
      kind: HelmRelease
      metadata:
        name: flux-operator
        namespace: flux-system
      spec:
        interval: 30m
        releaseName: flux-operator
        chartRef:
          kind: OCIRepository
          name: flux-operator
        valuesFrom:
          - kind: ConfigMap
            name: flux-operator-values
            valuesKey: values.yaml
```

During bootstrap, load the same file with `file(...)` and pass it directly as
`values_yaml`. To override fields that should differ (for example, to disable
the web UI during bootstrap when the `HTTPRoute` or `Ingress` CRD may not
exist yet), use `yamlencode(merge(...))`:

```hcl
module "flux_operator_bootstrap" {
  # ...

  gitops_resources = {
    # ...
    operator_chart = {
      values_yaml = yamlencode(merge(
        yamldecode(file("${path.root}/../clusters/${var.cluster_name}/flux-system/flux-operator-values.yaml")),
        { web = { enabled = false } },
      ))
    }
  }
}
```

Note that Terraform's `merge()` is shallow — it replaces top-level keys, not
nested ones. This works here because the entire `web` key is being overridden
with a single `enabled = false`, so no other values under `web` are needed.

When no overrides are needed, pass the file directly:

```hcl
    operator_chart = {
      values_yaml = file("${path.root}/../clusters/${var.cluster_name}/flux-system/flux-operator-values.yaml")
    }
```

### Managed secrets from an external secrets store

Secret values can be pulled from any external store (AWS Secrets Manager, GCP
Secret Manager, Azure Key Vault, HashiCorp Vault, etc.) using Terraform `data`
sources and composed into the `managed_resources.secrets_yaml` YAML string, the same
way the usage example above builds a dockerconfig secret from Terraform
variables.

**No secret material is stored in the Terraform state.** The module marks
`managed_resources` as `sensitive` and only persists a SHA-256 hash of the
content to detect changes — the actual YAML never appears in the state file.
This is verified by end-to-end tests.

```hcl
data "vault_generic_secret" "git_credentials" {
  path = "secret/flux/staging/git-credentials"
}

module "flux_operator_bootstrap" {
  # ...

  managed_resources = {
    secrets_yaml = <<-YAML
      apiVersion: v1
      kind: Secret
      metadata:
        name: git-credentials
      type: Opaque
      stringData:
        password: '${data.vault_generic_secret.git_credentials.data["password"]}'
    YAML
  }
}
```

The same pattern works with `aws_secretsmanager_secret_version`,
`google_secret_manager_secret_version`, `azurerm_key_vault_secret`, or any
other `data` source that returns a secret value.

### Private chart registry

Create the bootstrap namespace and Docker config Secret before applying the
module, then point the module at the Secret:

```bash
kubectl create namespace flux-operator-bootstrap
flux mirror secret cpar-pull -n flux-operator-bootstrap -f flux-mirror.yaml
```

```hcl
module "flux_operator_bootstrap" {
  source = "controlplaneio-fluxcd/flux-operator-bootstrap/kubernetes"

  bootstrap_namespace        = "flux-operator-bootstrap"
  create_bootstrap_namespace = false

  job = {
    registry_credentials_secret = {
      name = "cpar-pull"
    }
  }

  gitops_resources = {
    instance_yaml = file("${path.root}/flux-instance.yaml")
    prerequisites = {
      charts = [{
        name       = "spiffe-runtime"
        repository = "cpar.dev/openbao/charts/spiffe-runtime"
        version    = "0.11.0"
        namespace  = "spiffe-system"
      }]
    }
  }
}
```

The Secret must be a `kubernetes.io/dockerconfigjson` Secret in
`bootstrap_namespace`. The module mounts it at
`/bootstrap-registry/config.json` and sets `HELM_REGISTRY_CONFIG`, so the
bootstrap Job can pull prerequisite and operator charts from the registry.

Rotating the registry credential does not change the Terraform inputs. Update
the Secret and bump `revision` to force a new bootstrap Job.

The Secret is only used for chart pulls by the bootstrap Job. Charts that pull
container images still need their own `imagePullSecrets` in their target
namespaces.

### Private chart registry CA

When the registry serves a certificate signed by a private CA, create a Secret
with the CA bundle in the bootstrap namespace and point the module at it:

```bash
kubectl -n flux-operator-bootstrap create secret generic registry-ca \
  --from-file=ca.crt=registry-ca.crt
```

```hcl
module "flux_operator_bootstrap" {
  source = "controlplaneio-fluxcd/flux-operator-bootstrap/kubernetes"

  bootstrap_namespace        = "flux-operator-bootstrap"
  create_bootstrap_namespace = false

  job = {
    registry_credentials_secret = {
      name = "cpar-pull"
    }
    registry_ca_secret = {
      name = "registry-ca"
    }
  }

  # ...
}
```

The module mounts the bundle at `/bootstrap-registry-ca/ca.crt` and sets
`SSL_CERT_DIR` to that directory, so Helm trusts the private CA in addition to
the public roots in the image. The bundle is PEM and may hold more than one
certificate. `registry_ca_secret` works with or without
`registry_credentials_secret`.

## Inputs

- `revision` (`Required`): revision number for manually triggering a bootstrap re-run; the bootstrap job also runs automatically when any input content changes (secrets, runtime info, gitops resources); bump revision to force a re-run without changing content; when all inputs are unchanged, `terraform plan` shows zero diff
- `gitops_resources` (`Required`): resources applied with create-if-missing semantics, meant to be reconciled by Flux after bootstrap
  - `gitops_resources.operator_chart` (`Default: {}`): Flux Operator Helm chart settings
  - `gitops_resources.operator_chart.repository` (`Default: "ghcr.io/controlplaneio-fluxcd/charts/flux-operator"`): OCI Helm chart repository (without the `oci://` prefix)
  - `gitops_resources.operator_chart.version` (`Optional`): Helm chart version constraint
  - `gitops_resources.operator_chart.values_yaml` (`Default: ""`): Helm chart values as a YAML string (use `file(...)` to load from a file); may contain `${variable}` references substituted using `runtime_info` values
  - `gitops_resources.instance_yaml` (`Required`): `FluxInstance` manifest YAML string (use `file(...)` to load from a file); may contain `${variable}` references substituted using `runtime_info` values
  - `gitops_resources.prerequisites` (`Default: {}`): prerequisite resource settings
  - `gitops_resources.prerequisites.yamls` (`Default: []`): ordered list of prerequisite manifest YAML strings (use `file(...)` to load from files); may contain `${variable}` references substituted using `runtime_info` values
  - `gitops_resources.prerequisites.charts` (`Default: []`): list of Helm charts to install before Flux; useful for components that must exist before Flux can bootstrap (e.g. CSI drivers, CNI plugins)
  - `gitops_resources.prerequisites.charts[].name` (`Required`): Helm release name
  - `gitops_resources.prerequisites.charts[].repository` (`Required`): OCI Helm chart repository (without the `oci://` prefix)
  - `gitops_resources.prerequisites.charts[].namespace` (`Required`): namespace to install the chart into
  - `gitops_resources.prerequisites.charts[].version` (`Optional`): Helm chart version constraint
  - `gitops_resources.prerequisites.charts[].create_namespace` (`Default: true`): create the namespace if it doesn't exist
  - `gitops_resources.prerequisites.charts[].plain_http` (`Default: false`): pull the chart over plain HTTP instead of HTTPS; use only for a trusted in-cluster registry
  - `gitops_resources.prerequisites.charts[].values_yaml` (`Default: ""`): Helm chart values as a YAML string; may contain `${variable}` references substituted using `runtime_info` values
  - `gitops_resources.prerequisites.charts[].flux_adoption_check` (`Optional`): when set, the bootstrap job checks the specified resource for Flux ownership labels before touching the release; if adopted, the chart is skipped entirely; if not adopted, the full unlock/recover/upgrade flow is used (like the Flux Operator chart); without this field, charts use create-if-missing semantics
  - `gitops_resources.prerequisites.charts[].flux_adoption_check.resource` (`Required`): Kubernetes resource type to check (e.g. `deployment`)
  - `gitops_resources.prerequisites.charts[].flux_adoption_check.api_group` (`Default: ""`): API group of the resource (e.g. `apps`); omit for core API resources
  - `gitops_resources.prerequisites.charts[].flux_adoption_check.name` (`Required`): resource name to check
  - `gitops_resources.prerequisites.charts[].flux_adoption_check.namespace` (`Required`): resource namespace to check
- `managed_resources` (`Default: {}`): resources reconciled by the bootstrap job on every run
  - `managed_resources.secrets_yaml` (`Default: ""`): multi-document Secret manifest YAML reconciled into the target namespace with server-side apply; all documents must be `Secret` objects and their namespace must be omitted or equal the `FluxInstance` namespace
  - `managed_resources.runtime_info` (`Optional`): when set, creates a `ConfigMap` named `flux-runtime-info` in the target namespace; its data values are substituted into all input manifests via `flux envsubst`; tracked in inventory and garbage-collected when removed
  - `managed_resources.runtime_info.data` (`Required`): key-value pairs for the ConfigMap data
  - `managed_resources.runtime_info.labels` (`Default: {}`): labels to set on the ConfigMap
  - `managed_resources.runtime_info.annotations` (`Default: {}`): annotations to set on the ConfigMap
- `bootstrap_namespace` (`Default: "flux-operator-bootstrap"`): namespace for the bootstrap transport resources
- `create_bootstrap_namespace` (`Default: true`): when true, the module creates and manages the bootstrap namespace. Set to false to use a namespace managed outside the module (e.g. one with annotations added by another controller that the module would otherwise remove); the namespace must already exist
- `common_metadata` (`Default: {}`): labels and annotations applied to the bootstrap `Job` and to the namespaces the module creates — the bootstrap namespace (when `create_bootstrap_namespace = true`), the `FluxInstance` target namespace, and any prerequisite chart namespace created with `create_namespace = true`. The metadata is written into each namespace **at creation time** (so admission policies that require it accept the namespace) and reconciled on later runs, until Flux adopts the namespace (kustomize-controller, helm-controller, `FluxInstance`, or `ResourceSet` ownership labels), after which the bootstrap hands off. Because the flux-operator owns the `FluxInstance` target namespace once Flux is installed, set that namespace's steady-state metadata via the `FluxInstance`'s `.spec.commonMetadata` to match
  - `common_metadata.labels` (`Default: {}`): labels to set on those resources
  - `common_metadata.annotations` (`Default: {}`): annotations to set on those resources
- `job` (`Default: {}`): bootstrap job settings
  - `job.image.repository` (`Default: "ghcr.io/controlplaneio-fluxcd/flux-operator-bootstrap"`): image repository; override for mirrored or air-gapped environments
  - `job.image.pull_policy` (`Default: "IfNotPresent"`): image pull policy
  - `job.affinity` (`Default: linux node affinity`): pod affinity rules for the bootstrap job; defaults to scheduling on Linux nodes only (`kubernetes.io/os=linux`)
  - `job.tolerations` (`Default: []`): pod tolerations for the bootstrap job
  - `job.host_network` (`Default: false`): run the bootstrap job with host networking; required when the job must install a CNI plugin (e.g. Cilium) since pod networking is unavailable until the CNI is running
  - `job.env` (`Default: {}`): additional environment variables to pass to the bootstrap job container, for example to configure proxy settings.
  - `job.registry_credentials_secret` (`Default: null`): mount an existing `kubernetes.io/dockerconfigjson` Secret into the bootstrap job and set `HELM_REGISTRY_CONFIG` to it, so prerequisite and operator charts can be pulled from authenticated OCI registries. `name` is required; `key` defaults to `.dockerconfigjson`. The Secret must be in `bootstrap_namespace`.
  - `job.registry_ca_secret` (`Default: null`): mount a PEM CA bundle from an existing Secret into the bootstrap job and set `SSL_CERT_DIR` to it, so prerequisite and operator charts can be pulled from OCI registries whose certificates are signed by a private CA. The public roots in the image stay trusted. `name` is required; `key` defaults to `ca.crt`. The Secret must be in `bootstrap_namespace`.
- `timeout` (`Default: "10m"`): timeout for `FluxInstance` readiness waiting and the bootstrap job
- `disable_openapi_validation` (`Default: false`): when true, Helm skips validating the bootstrap chart's rendered manifests against the cluster's OpenAPI schema. Validation downloads the whole schema with client-go's fixed 32s discovery timeout, which `timeout` doesn't extend, so on slow or high-latency links to the API server (e.g. through a VPN or a subnet router) the install can fail with `failed to download openapi ... context deadline exceeded`. The chart contains only the module's own bootstrap resources
- `debug_on_failure` (`Default: false`): when true, creates a `terraform_data` resource that polls the bootstrap `Job` and relays its logs to Terraform output when the `Job` fails or never reaches a terminal state. The `terraform_data` resource runs in parallel with `helm_release` and only triggers when `helm_release` will install or upgrade (i.e. on inputs change or `revision` bump). Requirements on the Terraform execution environment:
  - `bash` must be on `PATH` — the `local-exec` provisioner calls `["bash", "-c", …]`. On Linux and macOS this is native `bash`; on Windows, `bash.exe` from [Git for Windows](https://gitforwindows.org/) (Git Bash) satisfies this
  - `kubectl` must be on `PATH`
  - `kubectl` must be configured with credentials for the target cluster (via `KUBECONFIG`, the default `~/.kube/config`, or any mechanism resolvable by `kubectl` in the same environment Terraform runs in)

**Note**: Secrets are not stored in the Terraform state. Managed resources
are reconciled with server-side apply and drift from manual `kubectl` changes
is automatically corrected, following the same approach as Flux's
kustomize-controller.
