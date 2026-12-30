locals {
  cluster_id           = trimsuffix(var.cluster_resource_id, "/")
  subscription_id      = split("/", local.cluster_id)[2]
  cluster_name         = basename(local.cluster_id)
  aks_metric_namespace = "Microsoft.ContainerService/managedClusters"

  oncall_tag       = var.oncall ? "OnCall" : ""
  maintenance_tags = var.oncall ? "OnCall,${var.maintenance_tag}" : var.maintenance_tag

  maintenance_event_alerts = {
    "kubernetes-auto-upgrade-event" = {
      description = "Automatic Kubernetes version upgrade failed or was cancelled"
      filter      = <<-KQL
        | where properties has "K8sVersionUpgrade"
        | where status in~ ("Failed", "Canceled", "Cancelled")
      KQL
    }
    "node-os-auto-upgrade-event" = {
      description = "Automatic node OS upgrade failed or was cancelled"
      filter      = <<-KQL
        | where properties has "NodeOSUpgrade"
        | where status in~ ("Failed", "Canceled", "Cancelled")
      KQL
    }
    "kubernetes-version-end-of-support" = {
      description = "Kubernetes version of the cluster is about to run or already is out of support. AKS stops automatic upgrades for unsupported versions"
      filter      = <<-KQL
        | where properties has "EOLNotification"
      KQL
    }
  }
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

# Log search alerts on Azure Resource Graph
resource "azurerm_user_assigned_identity" "maintenance" {
  name                = "${local.cluster_name}-maintenance-alerts"
  resource_group_name = var.resource_group_name
  location            = var.location
}

resource "azurerm_role_assignment" "maintenance_reader" {
  scope                = coalesce(var.maintenance_reader_scope, "/subscriptions/${local.subscription_id}")
  role_definition_name = "Reader"
  principal_id         = azurerm_user_assigned_identity.maintenance.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "maintenance_event" {
  for_each = local.maintenance_event_alerts

  name                = each.key
  resource_group_name = var.resource_group_name
  location            = var.location
  description         = each.value.description
  scopes              = [local.cluster_id]
  severity            = 2

  evaluation_frequency              = "PT30M"
  window_duration                   = "PT30M"
  mute_actions_after_alert_duration = "PT2H"
  auto_mitigation_enabled           = false

  criteria {
    query                   = <<-KQL
      arg("").containerserviceeventresources
      | where type =~ "microsoft.containerservice/managedclusters/scheduledevents"
      | where id contains "${local.cluster_id}/"
      | extend event = parse_json(tostring(properties))
      | extend status = tostring(event.eventStatus)
      | extend eventTime = todatetime(tostring(event.lastUpdateTime))
      | where eventTime >= ago(2h)
      ${trimspace(each.value.filter)}
      | project eventTime, status, name, properties
    KQL
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0

    dimension {
      name     = "status"
      operator = "Include"
      values   = ["*"]
    }
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.maintenance.id]
  }

  action {
    action_groups = [module.monitoring.action_group_id]
    custom_properties = {
      tags = var.maintenance_tag
    }
  }

  depends_on = [azurerm_role_assignment.maintenance_reader]
}

# Detects maintenance that never ran
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "maintenance_overdue" {
  name                = "maintenance-overdue"
  resource_group_name = var.resource_group_name
  location            = var.location
  description         = "Node image maintenance is overdue: a node pool runs an image older than ${var.node_image_max_age_days} days, or the image age could not be determined"
  scopes              = [local.cluster_id]
  severity            = 2

  evaluation_frequency    = "PT6H"
  window_duration         = "PT6H"
  auto_mitigation_enabled = true

  criteria {
    # Image versions look like AKSUbuntu-2204gen2containerd-202410.27.0, with
    # the SecurityPatch channel followed by the patch date (-2024.12.01).
    query                   = <<-KQL
      arg("").resources
      | where type =~ "microsoft.containerservice/managedclusters"
      | where id =~ "${local.cluster_id}"
      | extend stopped = tostring(properties.powerState.code) =~ "Stopped"
      | mv-expand pool = properties.agentPoolProfiles
      | where tostring(pool.osType) !~ "Windows"
      | extend image = tostring(pool.nodeImageVersion)
      | extend releaseDate = todatetime(strcat(extract(@"-(\d{4})(\d{2})\.(\d{2})\.\d+", 1, image), "-", extract(@"-(\d{4})(\d{2})\.(\d{2})\.\d+", 2, image), "-", extract(@"-(\d{4})(\d{2})\.(\d{2})\.\d+", 3, image)))
      | extend patchDate = todatetime(strcat(extract(@"-(\d{4})\.(\d{2})\.(\d{2})$", 1, image), "-", extract(@"-(\d{4})\.(\d{2})\.(\d{2})$", 2, image), "-", extract(@"-(\d{4})\.(\d{2})\.(\d{2})$", 3, image)))
      | extend imageDate = iff(isnotnull(patchDate), patchDate, releaseDate)
      | extend overdue = iff(stopped or (isnotnull(imageDate) and imageDate >= now(-${var.node_image_max_age_days}d)), 0, 1)
      | summarize overduePools = sum(overdue) by id
      | where overduePools == 0
    KQL
    time_aggregation_method = "Count"
    operator                = "LessThan"
    threshold               = 1
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.maintenance.id]
  }

  action {
    action_groups = [module.monitoring.action_group_id]
    custom_properties = {
      tags = var.maintenance_tag
    }
  }

  depends_on = [azurerm_role_assignment.maintenance_reader]
}
