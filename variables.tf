variable "gitops_resources" {
  description = "Resources that will be reconciled by Flux after bootstrap. These are applied with create-if-missing semantics so that Flux can take ownership of them for steady-state reconciliation."
  type = object({
    instance_yaml = string
    prerequisites = optional(object({
      yamls = optional(list(string), [])
      charts = optional(list(object({
        name             = string
        repository       = string
        namespace        = string
        version          = optional(string)
        create_namespace = optional(bool, true)
        plain_http       = optional(bool, false)
        values_yaml      = optional(string, "")
        flux_adoption_check = optional(object({
          resource  = string
          api_group = optional(string, "")
          name      = string
          namespace = string
        }))
      })), [])
    }), {})
    operator_chart = optional(object({
      repository  = optional(string, "ghcr.io/controlplaneio-fluxcd/charts/flux-operator")
      version     = optional(string)
      values_yaml = optional(string, "")
    }), {})
  })
  nullable = false

  validation {
    condition = (
      can(yamldecode(var.gitops_resources.instance_yaml)) &&
      try(yamldecode(var.gitops_resources.instance_yaml).apiVersion, "") == "fluxcd.controlplane.io/v1" &&
      try(yamldecode(var.gitops_resources.instance_yaml).kind, "") == "FluxInstance" &&
      try(length(yamldecode(var.gitops_resources.instance_yaml).metadata.name) > 0, false) &&
      try(length(yamldecode(var.gitops_resources.instance_yaml).metadata.namespace) > 0, false)
    )
    error_message = "gitops_resources.instance_yaml must be a valid FluxInstance manifest with metadata.name and metadata.namespace."
  }
}

variable "managed_resources" {
  description = "Resources that are applied and reconciled by Terraform on every apply. Unlike gitops_resources, these remain under Terraform's ownership and will be updated to match the desired state on each run."
  type = object({
    secrets_yaml = optional(string, "")
    runtime_info = optional(object({
      data        = map(string)
      labels      = optional(map(string), {})
      annotations = optional(map(string), {})
    }))
  })
  sensitive = true
  default   = {}
  nullable  = false
}

variable "bootstrap_namespace" {
  description = "Namespace where the Terraform-managed bootstrap transport resources are created."
  type        = string
  default     = "flux-operator-bootstrap"
  nullable    = false
}

variable "create_bootstrap_namespace" {
  description = "When true, the module creates and manages the bootstrap namespace (including common_metadata). Set to false to use a namespace managed outside the module, for example one created by another system that adds annotations the module would otherwise remove on every plan. The namespace must already exist."
  type        = bool
  default     = true
  nullable    = false
}

variable "common_metadata" {
  description = "Labels and annotations applied to the bootstrap Job and to the namespaces the module creates: the bootstrap namespace (when create_bootstrap_namespace = true), the FluxInstance target namespace, and any prerequisite chart namespace created with create_namespace = true. The metadata is written into each namespace at creation time (so admission policies that require it accept the namespace) and reconciled on later runs, until Flux adopts the namespace (kustomize-controller, helm-controller, FluxInstance, or ResourceSet ownership labels), after which the bootstrap hands off and stops modifying it. Because the flux-operator owns the FluxInstance target namespace once Flux is installed, set that namespace's steady-state metadata via the FluxInstance's .spec.commonMetadata to match."
  type = object({
    labels      = optional(map(string), {})
    annotations = optional(map(string), {})
  })
  default  = {}
  nullable = false
}

variable "job" {
  description = "Bootstrap job settings."
  type = object({
    image = optional(object({
      repository  = optional(string, "ghcr.io/controlplaneio-fluxcd/flux-operator-bootstrap")
      pull_policy = optional(string, "IfNotPresent")
    }), {})
    affinity = optional(any, {
      nodeAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = {
          nodeSelectorTerms = [{
            matchExpressions = [{
              key      = "kubernetes.io/os"
              operator = "In"
              values   = ["linux"]
            }]
          }]
        }
      }
    })
    tolerations  = optional(list(any), [])
    host_network = optional(bool, false)
    env          = optional(map(string), {})
    pod_security_context = optional(any, {
      runAsNonRoot = true
      runAsUser    = 65532
      runAsGroup   = 65532
      fsGroup      = 65532
      seccompProfile = {
        type = "RuntimeDefault"
      }
    })
    security_context = optional(any, {
      allowPrivilegeEscalation = false
      readOnlyRootFilesystem   = true
      capabilities = {
        drop = ["ALL"]
      }
    })
    registry_credentials_secret = optional(object({
      name = string
      key  = optional(string, ".dockerconfigjson")
    }))
  })
  default  = {}
  nullable = false
}

variable "revision" {
  description = "Revision number that controls when the bootstrap job runs and managed secrets are reconciled. Bump this value to trigger a new bootstrap run."
  type        = number
  nullable    = false
}

variable "timeout" {
  description = "Shared timeout for FluxInstance readiness waiting and the Helm release timeout."
  type        = string
  default     = "10m"
}

variable "disable_openapi_validation" {
  description = "When true, Helm skips validating the bootstrap chart's rendered manifests against the cluster's OpenAPI schema. Validation downloads the whole schema with client-go's fixed 32s discovery timeout, which can fail on slow or high-latency links to the API server. The chart contains only the module's own bootstrap resources."
  type        = bool
  default     = false
  nullable    = false
}

variable "debug_on_failure" {
  description = "When true, creates a terraform_data resource that polls the bootstrap Job and relays its logs via kubectl on failure so the failure cause surfaces in Terraform output. Requires kubectl to be available and configured (via KUBECONFIG or default kubeconfig) in the Terraform execution environment, with credentials for the target cluster. The relay only runs when the helm_release is being installed or upgraded — i.e. on inputs change or revision bump — and only prints when the bootstrap Job fails or never reaches a terminal state."
  type        = bool
  default     = false
  nullable    = false
}

variable "debug_fault_injection_message" {
  description = "Testing-only fault injection message. When non-empty, the bootstrap Job prints it and exits non-zero."
  type        = string
  default     = ""
  nullable    = false
}

variable "debug_flux_operator_image_tag" {
  description = "Testing-only override for the flux-operator chart image tag. When non-empty, forces a short timeout on the flux-operator install."
  type        = string
  default     = ""
  nullable    = false
}
