# aks-monitoring

Alerting preset for AKS clusters: automated maintenance (patch-channel auto-upgrades, weekly node image updates) and general cluster health, delivered to webhook receivers (e.g. All Quiet) through a shared action group using the common alert schema.

Wraps [`vshn/terraform-azure-monitor`](https://github.com/vshn/terraform-azure-monitor) (v1.1.0 or later) and carries the alert definitions once, so they cannot drift between clusters.

## Usage

```hcl
module "monitoring" {
  source = "git::https://github.com/vshn/terraform-azure-aks-monitoring.git?ref=v1.0.0"

  cluster_resource_id = module.cluster.resource_id
  resource_group_name = azurerm_resource_group.rg_cluster.name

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
| `managedcluster-write-failed` | Activity log, failed `Microsoft.ContainerService/managedClusters/write` | `vega-maintenance` tag → maintenance team (in maintenance window), general team otherwise | — | yes |
| `agentpools-write-failed` | Activity log, failed `Microsoft.ContainerService/managedClusters/agentPools/write` (pool scale/update operations) | same as above | — | yes |
| `agentpools-upgrade-node-image-failed` | Activity log, failed `Microsoft.ContainerService/managedClusters/agentPools/upgradeNodeImageVersion/action` (node image update - manual and weekly auto-update) | same as above | — | yes |
| `cluster-resource-health` | Activity log, ResourceHealth `Degraded`/`Unavailable` | fallback → general team | — | yes |
| `nodes-not-ready` | Metric `kube_node_status_condition`, Ready=false for ~30 min within the last hour (Total aggregation, 1-hour window) | fallback → general team | Warning | yes |
| `node-disk-usage` | Metric `node_disk_usage_percentage` > 85% | fallback → general team | Minor | no |
| `node-memory-pressure` | Metric `node_memory_working_set_percentage` > 90% | fallback → general team | Minor | no |

Notes:

- **Missing/dead nodes**: `nodes-not-ready` measures `kube_node_status_condition` with `condition = Ready`, excluding the `status` values `true` and `unknown` (lowercase - that is how the metric adapter stores them). Nodes that stopped reporting (`unknown`) are not covered - the exclusion deliberately trades dead-node coverage for less upgrade churn noise. **Important metric semantics**: Azure does not record zero-valued dimension combinations, so the `status = false` series only exists while a node is actually NotReady. Windowed averages are therefore computed over the recorded samples only and stay at ~1 no matter how large the window is - an average-based rule fires within minutes of any reimage cycle (verified twice on vega-aks-test01, with 15-minute and 1-hour windows). The preset uses Total aggregation instead, which counts the recorded samples: threshold 30 means roughly 30 minutes of NotReady within the rolling hour before it fires, which routine node image update cycles (drain + reimage + boot, empirically well under 30 minutes) do not reach. Calibrate the threshold against real maintenance cycles before rolling out to other clusters.
- **No auto-resolve for activity log alerts**: failed-operation incidents stay open until closed by hand in All Quiet.
- The maintenance window routing (maintenance team on Tuesdays 23:00-03:00 Europe/Zurich) and the `vega-maintenance` tag matching live in the allquiet-terraform repository; the `maintenance_window` of the cluster (see vshn/terraform-azure-aks) must stay in sync with it.
- Disks/memory pressure are never paged, even with `oncall = true`.

## Inputs

| Name | Type | Default | Description |
|------|------|---------|-------------|
| `cluster_resource_id` | `string` | — | Resource ID of the AKS cluster to monitor, e.g. the `resource_id` output of vshn/terraform-azure-aks. |
| `resource_group_name` | `string` | — | Resource group for the action group and alert rules. |
| `action_group_name` | `string` | `<cluster-name>-alerts` | Name of the Azure Monitor action group. |
| `action_group_short_name` | `string` | `alerts` | Short name of the action group (max 12 characters). |
| `webhook_receivers` | `map(string)` | — | Webhook receivers, keyed by receiver name. Every alert is sent to all of them. Sensitive. At least one required. |
| `oncall` | `bool` | `false` | Page oncall for availability- and maintenance-related alerts (guaranteed-availability SLA clusters only). |
| `maintenance_tag` | `string` | `vega-maintenance` | Webhook tag that All Quiet routing matches for the maintenance team. Keep in sync with allquiet-terraform. |
| `extra_alerts` | `map(any)` | `{}` | Additional/overruling metric alerts (same shape as `alerts` of vshn/terraform-azure-monitor), merged over the presets. |
| `extra_activity_log_alerts` | `map(any)` | `{}` | Additional/overruling activity log alerts, merged over the presets. |

## Outputs

| Name | Description |
|------|-------------|
| `action_group_id` | The ID of the action group, for attaching additional alerts outside this module. |
