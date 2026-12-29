output "action_group_id" {
  description = "The ID of the action group. Useful for attaching additional alerts outside this module."
  value       = module.monitoring.action_group_id
}
