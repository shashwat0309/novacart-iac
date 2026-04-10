terraform {
  source = "${dirname(find_in_parent_folders("root.hcl"))}/modules/ecs-service"
}
