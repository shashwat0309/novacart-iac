# NovaCart Infrastructure

Production AWS infrastructure for NovaCart, managed with Terragrunt and Terraform.

## Architecture Overview

```
Internet → ALB (public subnets) → ECS Fargate (private subnets) → RDS PostgreSQL (private subnets)
```

The infrastructure runs in AWS `us-east-1` inside a `/16` VPC spanning three availability zones. Traffic enters through an internet-facing Application Load Balancer with host-based routing and TLS termination, then routes to ECS Fargate tasks running in private subnets. The data layer is a PostgreSQL 16.4 RDS instance, also in private subnets with no public access. A single NAT gateway provides outbound internet access for private resources.

See [docs/architecture.mermaid](docs/architecture.mermaid) for the full diagram, and [docs/system-design.md](docs/system-design.md) for the reliability analysis.

## Repository Structure

```
.
├── root.hcl                          # Terragrunt root config (provider generation)
├── modules/                          # Reusable module wrappers
│   ├── terraform-aws-modules_vpc.hcl
│   ├── terraform-aws-modules_alb.hcl
│   ├── terraform-aws-modules_ecs.hcl
│   ├── terraform-aws-modules_ecr.hcl
│   ├── terraform-aws-modules_rds.hcl
│   ├── terraform-aws-modules_security-groups.hcl
│   ├── terraform-aws-modules_iam-oidc-provider.hcl
│   ├── terraform-aws-modules_iam-oidc-role.hcl
│   ├── custom-ecs-service.hcl
│   └── ecs-service/                  # Custom ECS service Terraform module
│       ├── main.tf
│       ├── variables.tf
│       └── outputs.tf
├── aws/
│   ├── account.hcl                   # AWS account config
│   └── NovaCart/
│       ├── project.hcl              # Project-level config
│       └── us-east-1/
│           ├── region.hcl           # Region config
│           └── prod/
│               ├── environment.hcl  # Environment config
│               ├── global/
│               │   ├── vpc/         # VPC, subnets, NAT, IGW
│               │   └── iam/         # IAM roles (GitHub OIDC)
│               └── app/
│                   ├── ecr/         # Container registry
│                   ├── alb/         # Application load balancer
│                   ├── ecs_cluster/ # ECS Fargate cluster
│                   ├── ecs_services/novacart-app/  # Application service
│                   ├── security_groups/alb/         # ALB security group
│                   ├── security_groups/ecs_service/ # ECS security group
│                   └── security_groups/rds/         # RDS security group
├── .github/workflows/               # CI/CD pipelines
│   ├── terragrunt-plan.yml          # Plan on pull requests
│   └── terragrunt-apply.yml         # Apply on merge to main
└── docs/
    ├── architecture.mermaid         # Architecture diagram
    └── system-design.md             # Reliability & HA analysis
```

## Configuration Hierarchy

Terragrunt uses a layered configuration model. Each level adds or overrides values:

```
root.hcl          → Provider generation
  account.hcl     → Account name
    project.hcl   → Project name, code
      region.hcl  → AWS region
        environment.hcl → Environment name
          module.hcl (optional) → Module-specific overrides
```

All locals are merged with `merge()`, so deeper configs override shallower ones.

## Deployment Order

Modules have explicit dependencies managed by Terragrunt. The deployment sequence is:

```
1. VPC
2. Security Groups (ALB, ECS, RDS) — depend on VPC
3. ECR — no infrastructure dependencies
4. RDS — depends on VPC + RDS security group
5. ECS Cluster — no infrastructure dependencies
6. ALB — depends on VPC + ALB security group
7. ECS Service (novacart-app) — depends on all of the above
```

To deploy everything:

```bash
cd aws/NovaCart/us-east-1/prod
terragrunt run-all apply
```

To destroy in reverse order:

```bash
cd aws/NovaCart/us-east-1/prod
terragrunt run-all destroy
```

## Key Design Decisions

**Fargate over EC2**: No server management, automatic patching, and pay-per-task pricing. The cluster uses a 50/50 split between FARGATE and FARGATE_SPOT capacity providers for cost optimization.

**Single NAT Gateway**: Reduces cost for a single-environment setup. For production HA, this should be changed to one NAT gateway per AZ.

**Host-based ALB Routing**: A single ALB handles multiple services via host headers, reducing cost compared to one ALB per service.

**Secrets Manager for DB Credentials**: RDS master password is managed by AWS Secrets Manager and injected into ECS tasks via IAM, avoiding hardcoded credentials.

**Private Subnets for Compute and Data**: ECS tasks and RDS are isolated in private subnets. Only the ALB sits in public subnets.

## CI/CD

GitHub Actions pipelines are in `.github/workflows/`:

- **`terragrunt-plan.yml`**: Runs `terragrunt run-all plan` on every pull request and posts the plan output as a PR comment.
- **`terragrunt-apply.yml`**: Runs `terragrunt run-all apply` when a PR is merged to `main`.

Both authenticate via GitHub OIDC (no long-lived credentials). See the workflow files for details.
