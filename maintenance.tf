# Log search alerts on Azure Resource Graph. They complement the activity log
# alerts in main.tf, which only see operations that started and failed.

locals {
  cluster_id      = trimsuffix(var.cluster_resource_id, "/")
  subscription_id = split("/", local.cluster_id)[2]

  # Never paged: failed operations already page via the activity log alerts,
  # cancelled upgrades and end-of-support notices are not urgent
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

# Resource Graph queries in alert rules require a managed identity with Reader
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

  # The query looks back further than the evaluation frequency so that events
  # arriving late are not missed. Muting for the same time prevents repeated
  # notifications for one event.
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

# Detects maintenance that never ran, whatever the reason. The query returns the
# cluster only if all node images are recent enough, and the alert fires if it
# returns nothing. Missing permissions or an unknown image version format thus
# raise the alert as well instead of silently disabling the check.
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
    # Windows images do not contain a release date in this format.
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
