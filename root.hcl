locals {
  account_locals     = try(read_terragrunt_config(find_in_parent_folders("account.hcl")).locals, {})
  region_locals      = try(read_terragrunt_config(find_in_parent_folders("region.hcl")).locals, {})
  environment_locals = try(read_terragrunt_config(find_in_parent_folders("environment.hcl")).locals, {})
  project_locals     = try(read_terragrunt_config(find_in_parent_folders("project.hcl")).locals, {})
}

generate "provider" {
  path      = "provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
provider "aws" {
  region = "${local.region_locals.aws_region}"
}
EOF
}

remote_state {
  backend = "s3"
  config = {
    bucket  = "amzn-mugglepay-candidate-bucket"
    key     = "${path_relative_to_include()}/terraform.tfstate"
    region  = "us-east-2"
    encrypt = true
  }
  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }
}
