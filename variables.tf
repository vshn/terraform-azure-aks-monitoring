variable "cluster_resource_id" {
  type        = string
  description = "The resource ID of the AKS cluster to monitor, e.g. the `resource_id` output of the cluster module (vshn/terraform-azure-aks)."
}

variable "resource_group_name" {
  type        = string
  description = "The resource group for the action group and the alert rules, typically the cluster's resource group."
}

variable "location" {
  type        = string
  description = "The Azure region of the AKS cluster. Used for the log search alert rules and their managed identity."
}

variable "action_group_name" {
  type        = string
  default     = null
  description = "The name of the Azure Monitor action group. Defaults to `<cluster-name>-alerts`."
}

variable "action_group_short_name" {
  type        = string
  default     = null
  description = "The short name of the action group (max 12 characters). Defaults to `alerts`."
}

variable "webhook_receivers" {
  type        = map(string)
  description = "Webhook receivers of the action group, keyed by receiver name (e.g. `{ \"VSHN All Quiet\" = var.monitoring_allquiet_webhook_url }`). Every alert is sent to all of them. Sensitive. At least one receiver is required."
  sensitive   = true

  validation {
    condition     = length(var.webhook_receivers) > 0
    error_message = "At least one webhook receiver is required."
  }
}

variable "oncall" {
  type        = bool
  default     = false
  description = "Whether alerts of this cluster should page oncall (only for clusters with a guaranteed-availability SLA). Adds an `OnCall` tag to node NotReady, resource health and failed maintenance operation alerts, which All Quiet maps to Critical severity and oncall notification. Never affects the node disk/memory pressure alerts."
}

variable "maintenance_tag" {
  type        = string
  default     = "vega-maintenance"
  description = "The webhook tag value that All Quiet routing matches to send failed AKS maintenance operations to the maintenance team. Must stay in sync with the routing rules in the allquiet-terraform repository."
}

variable "node_image_max_age_days" {
  type        = number
  default     = 35
  description = "Age in days of a node pool's node image after which the `maintenance-overdue` alert fires. AKS releases Linux images weekly and takes up to two weeks to roll them out to all regions, so values below 28 are likely to cause false alerts."

  validation {
    condition     = var.node_image_max_age_days >= 1 && floor(var.node_image_max_age_days) == var.node_image_max_age_days
    error_message = "node_image_max_age_days must be a positive whole number."
  }
}

variable "maintenance_reader_scope" {
  type        = string
  default     = null
  description = "Scope on which the managed identity of the log search alerts gets the `Reader` role. Defaults to the subscription of the cluster, as documented by Microsoft for AKS maintenance events."
}

variable "extra_alerts" {
  type        = map(any)
  default     = {}
  description = "Additional (or overruling) metric alerts, shaped like the `alerts` of vshn/terraform-azure-monitor. Merged over the module's preset alerts - an entry with the same key overrides the preset."
}

variable "extra_activity_log_alerts" {
  type        = map(any)
  default     = {}
  description = "Additional (or overruling) activity log alerts, shaped like the `activity_log_alerts` of vshn/terraform-azure-monitor. Merged over the module's preset alerts - an entry with the same key overrides the preset."
}
