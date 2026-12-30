# aks-monitoring

Alerting preset for AKS clusters: automated maintenance (Kubernetes auto-upgrades, node image updates; failed, cancelled or overdue) and general cluster health, delivered to webhook receivers (e.g. All Quiet) through a shared action group using the common alert schema.

Wraps [`vshn/terraform-azure-monitor`](https://github.com/vshn/terraform-azure-monitor) (v1.1.0 or later) and carries the alert definitions once, so they cannot drift between clusters.

## Usage

```hcl
module "monitoring" {
  source = "git::https://github.com/vshn/terraform-azure-aks-monitoring.git?ref=v1.0.0"

  cluster_resource_id = module.cluster.resource_id
  resource_group_name = azurerm_resource_group.rg_cluster.name
  location            = azurerm_resource_group.rg_cluster.location

  webhook_receivers = {
    "VSHN All Quiet" = var.monitoring_allquiet_webhook_url
  }

  # Only for clusters with a guaranteed-availability SLA:
  # oncall = true
}
```

## Alert presets

| Alert | Type | All Quiet routing | Severity | Pages oncall (when `oncall = true`) |
|-------|------|-------------------|----------|------------------------------------|
| `managedcluster-write-failed` | Activity log, failed `Microsoft.ContainerService/managedClusters/write` (Kubernetes auto-upgrade or any other cluster change) | `vega-maintenance` tag → maintenance team (in maintenance window), general team otherwise | — | yes |
| `agentpools-write-failed` | Activity log, failed `Microsoft.ContainerService/managedClusters/agentPools/write` (automatic upgrades by AKS, pool scale/update operations) | same as above | — | yes |
| `agentpools-upgrade-node-image-failed` | Activity log, failed `Microsoft.ContainerService/managedClusters/agentPools/upgradeNodeImageVersion/action` (explicitly requested node image update) | same as above | — | yes |
| `kubernetes-auto-upgrade-event` | Log search, AKS maintenance event `Failed`/`Canceled` for a Kubernetes version upgrade | same as above | Minor | no |
| `node-os-auto-upgrade-event` | Log search, AKS maintenance event `Failed`/`Canceled` for a node OS upgrade | same as above | Minor | no |
| `kubernetes-version-end-of-support` | Log search, AKS end-of-support notice for the cluster's Kubernetes version | same as above | Minor | no |
| `maintenance-overdue` | Log search, node image older than `node_image_max_age_days` or age unknown | same as above | Minor | no |
| `cluster-resource-health` | Activity log, ResourceHealth `Degraded`/`Unavailable` | fallback → general team | — | yes |
| `nodes-not-ready` | Metric `kube_node_status_condition`, Ready=false for ~30 min within the last hour (Total aggregation, 1-hour window) | fallback → general team | Warning | yes |
| `node-disk-usage` | Metric `node_disk_usage_percentage` > 85% | fallback → general team | Minor | no |
| `node-memory-pressure` | Metric `node_memory_working_set_percentage` > 90% | fallback → general team | Minor | no |

Notes:

- **Missing/dead nodes**: `nodes-not-ready` measures `kube_node_status_condition` with `condition = Ready`, excluding the `status` values `true` and `unknown` (lowercase - that is how the metric adapter stores them). Nodes that stopped reporting (`unknown`) are not covered - the exclusion deliberately trades dead-node coverage for less upgrade churn noise. **Important metric semantics**: Azure does not record zero-valued dimension combinations, so the `status = false` series only exists while a node is actually NotReady. Windowed averages are therefore computed over the recorded samples only and stay at ~1 no matter how large the window is - an average-based rule fires within minutes of any reimage cycle (verified twice on vega-aks-test01, with 15-minute and 1-hour windows). The preset uses Total aggregation instead, which counts the recorded samples: threshold 30 means roughly 30 minutes of NotReady within the rolling hour before it fires, which routine node image update cycles (drain + reimage + boot, empirically well under 30 minutes) do not reach. Calibrate the threshold against real maintenance cycles before rolling out to other clusters.
- **Overdue maintenance**: `maintenance-overdue` is the only alert that notices maintenance which never ran. It reads the release date from the node image version of every Linux node pool and resolves itself once all images are recent again. It also fires if the date cannot be determined, e.g. because the managed identity lacks permissions. It does not check how far the Kubernetes patch version is behind; `kubernetes-version-end-of-support` only reports versions that run out of support.
- **Permissions**: the log search alerts query Azure Resource Graph with a user-assigned managed identity that gets `Reader` on the cluster's subscription (see `maintenance_reader_scope`). Whoever applies the module needs permission to create that role assignment.
- **Duplicate alerts**: a failed automatic upgrade can raise both an activity log alert and an `*-auto-upgrade-event` alert. Only the activity log alert pages oncall.
- **No auto-resolve for activity log and maintenance event alerts**: these incidents stay open until closed by hand in All Quiet.
- The maintenance window routing (maintenance team on Tuesdays 23:00-03:00 Europe/Zurich) and the `vega-maintenance` tag matching live in the allquiet-terraform repository; the `maintenance_window` of the cluster (see vshn/terraform-azure-aks) must stay in sync with it. The default window of that module has a fixed UTC offset of +01:00, so during daylight saving time it runs 00:00-04:00 Europe/Zurich. Upgrades can also continue after the window has closed.
- Disks/memory pressure are never paged, even with `oncall = true`.

## Inputs

| Name | Type | Default | Description |
|------|------|---------|-------------|
| `cluster_resource_id` | `string` | — | Resource ID of the AKS cluster to monitor, e.g. the `resource_id` output of vshn/terraform-azure-aks. |
| `resource_group_name` | `string` | — | Resource group for the action group and alert rules. |
| `location` | `string` | — | Azure region of the AKS cluster, for the log search alert rules and their managed identity. |
| `action_group_name` | `string` | `<cluster-name>-alerts` | Name of the Azure Monitor action group. |
| `action_group_short_name` | `string` | `alerts` | Short name of the action group (max 12 characters). |
| `webhook_receivers` | `map(string)` | — | Webhook receivers, keyed by receiver name. Every alert is sent to all of them. Sensitive. At least one required. |
| `oncall` | `bool` | `false` | Page oncall for availability- and maintenance-related alerts (guaranteed-availability SLA clusters only). |
| `maintenance_tag` | `string` | `vega-maintenance` | Webhook tag that All Quiet routing matches for the maintenance team. Keep in sync with allquiet-terraform. |
| `node_image_max_age_days` | `number` | `35` | Node image age in days after which `maintenance-overdue` fires. |
| `maintenance_reader_scope` | `string` | cluster's subscription | Scope of the `Reader` role for the managed identity of the log search alerts. |
| `extra_alerts` | `map(any)` | `{}` | Additional/overruling metric alerts (same shape as `alerts` of vshn/terraform-azure-monitor), merged over the presets. |
| `extra_activity_log_alerts` | `map(any)` | `{}` | Additional/overruling activity log alerts, merged over the presets. |

## Outputs

| Name | Description |
|------|-------------|
| `action_group_id` | The ID of the action group, for attaching additional alerts outside this module. |
