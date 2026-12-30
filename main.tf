locals {
  cluster_name         = basename(trimsuffix(var.cluster_resource_id, "/"))
  aks_metric_namespace = "Microsoft.ContainerService/managedClusters"

  oncall_tag       = var.oncall ? "OnCall" : ""
  maintenance_tags = var.oncall ? "OnCall,${var.maintenance_tag}" : var.maintenance_tag
}

module "monitoring" {
  # TODO: bump to the released tag (v1.1.0) once vshn/terraform-azure-monitor#6 is merged
  source = "git::https://github.com/vshn/terraform-azure-monitor.git?ref=ACK-368/maintenance-monitoring"

  resource_group_name     = var.resource_group_name
  action_group_name       = coalesce(var.action_group_name, "${local.cluster_name}-alerts")
  action_group_short_name = coalesce(var.action_group_short_name, "alerts")

  webhook_receivers = var.webhook_receivers

  activity_log_alerts = merge({
    "managedcluster-write-failed" = {
      # Matches every cluster write, not only maintenance
      description    = "AKS cluster write operation failed (Kubernetes auto-upgrade or any other cluster change, e.g. by Terraform)"
      scopes         = [var.cluster_resource_id]
      category       = "Administrative"
      operation_name = "Microsoft.ContainerService/managedClusters/write"
      statuses       = ["Failed"]
      webhook_properties = {
        tags = local.maintenance_tags
      }
    }
    # Separate operation - not matched by the rule above. Operations started by
    # AKS itself (initiator Microsoft.ContainerService) show up here as well.
    "agentpools-write-failed" = {
      description    = "AKS node pool write operation failed (automatic upgrade by AKS, or a pool scale or update)"
      scopes         = [var.cluster_resource_id]
      category       = "Administrative"
      operation_name = "Microsoft.ContainerService/managedClusters/agentPools/write"
      statuses       = ["Failed"]
      webhook_properties = {
        tags = local.maintenance_tags
      }
    }
    # Explicitly requested node image updates are an action, not a write
    "agentpools-upgrade-node-image-failed" = {
      description    = "AKS node pool node image update failed (e.g. PDB-blocked drain)"
      scopes         = [var.cluster_resource_id]
      category       = "Administrative"
      operation_name = "Microsoft.ContainerService/managedClusters/agentPools/upgradeNodeImageVersion/action"
      statuses       = ["Failed"]
      webhook_properties = {
        tags = local.maintenance_tags
      }
    }
    "cluster-resource-health" = {
      description = "AKS cluster resource health is Degraded or Unavailable"
      scopes      = [var.cluster_resource_id]
      category    = "ResourceHealth"
      resource_health = {
        current = ["Degraded", "Unavailable"]
      }
      webhook_properties = {
        tags = local.oncall_tag
      }
    }
  }, var.extra_activity_log_alerts)

  alerts = merge({
    # Unknown (nodes that stopped reporting) is deliberately excluded to
    # reduce drain noise - dead nodes are not covered. Azure does not record
    # zero-valued dimension combinations, so the status=false series only
    # exists while a node is actually NotReady and a windowed average cannot
    # dilute it (an average-based rule fires within minutes regardless of
    # window size - verified twice on vega-aks-test01). Total aggregation
    # counts the recorded samples instead: threshold 30 means roughly 30
    # minutes NotReady within the last hour, which routine node image update
    # cycles do not reach.
    "nodes-not-ready" = {
      description      = "Node has condition Ready=false for roughly half an hour within the last hour (routine node image update cycles stay below it)"
      scopes           = [var.cluster_resource_id]
      metric_namespace = local.aks_metric_namespace
      metric_name      = "kube_node_status_condition"
      aggregation      = "Total"
      operator         = "GreaterThan"
      threshold        = 30
      window_size      = "PT1H"
      severity         = 1
      dimensions = [
        {
          name     = "condition"
          operator = "Include"
          values   = ["Ready"]
        },
        {
          name     = "status"
          operator = "Exclude"
          values   = ["true", "unknown"]
        },
        {
          name     = "node"
          operator = "Include"
          values   = ["*"]
        },
      ]
      webhook_properties = {
        tags = local.oncall_tag
      }
    }

    # Never paged, even with oncall = true
    "node-disk-usage" = {
      description      = "Node disk usage above 85%"
      scopes           = [var.cluster_resource_id]
      metric_namespace = local.aks_metric_namespace
      metric_name      = "node_disk_usage_percentage"
      aggregation      = "Average"
      operator         = "GreaterThan"
      threshold        = 85
      window_size      = "PT15M"
      severity         = 2
      dimensions = [
        {
          name     = "node"
          operator = "Include"
          values   = ["*"]
        },
      ]
      webhook_properties = {
        tags = ""
      }
    }

    "node-memory-pressure" = {
      description      = "Node memory working set above 90%"
      scopes           = [var.cluster_resource_id]
      metric_namespace = local.aks_metric_namespace
      metric_name      = "node_memory_working_set_percentage"
      aggregation      = "Average"
      operator         = "GreaterThan"
      threshold        = 90
      window_size      = "PT15M"
      severity         = 2
      dimensions = [
        {
          name     = "node"
          operator = "Include"
          values   = ["*"]
        },
      ]
      webhook_properties = {
        tags = ""
      }
    }
  }, var.extra_alerts)
}
