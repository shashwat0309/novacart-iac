# System Design & Reliability Analysis

## Problem Statement

The NovaCart application is experiencing intermittent downtime during traffic spikes. This document identifies single points of failure in the current architecture and proposes improvements for high availability and fault tolerance.

## Current Architecture Summary

```mermaid
graph TB
    subgraph Internet
        Users["Users / Clients"]
    end

    subgraph AWS["AWS Cloud - us-east-1"]
        subgraph VPC["VPC 192.168.0.0/16"]

            subgraph PublicSubnets["Public Subnets"]
                direction LR
                PubA["Public Subnet A<br/>192.168.0.0/24<br/>us-east-2a"]
                PubB["Public Subnet B<br/>192.168.1.0/24<br/>us-east-2b"]
                PubC["Public Subnet C<br/>192.168.2.0/24<br/>us-east-2c"]
            end

            IGW["Internet Gateway"]
            NAT["NAT Gateway<br/>(Single)"]
            ALB["Application Load Balancer<br/>HTTP :80 / HTTPS :443<br/>Host-based Routing"]
            ALB_SG["ALB Security Group<br/>Inbound: 80, 443 from 0.0.0.0/0"]

            subgraph PrivateSubnets["Private Subnets"]
                direction LR
                PrivA["Private Subnet A<br/>192.168.3.0/24<br/>us-east-2a"]
                PrivB["Private Subnet B<br/>192.168.4.0/24<br/>us-east-2b"]
                PrivC["Private Subnet C<br/>192.168.5.0/24<br/>us-east-2c"]
            end

            subgraph ECS["ECS Fargate Cluster"]
                ECS_SG["ECS Security Group<br/>Inbound: 80 from ALB SG"]
                Task1["ECS Task 1<br/>novacart-app<br/>nginx:alpine<br/>0.5 vCPU / 1GB"]
                Task2["ECS Task 2<br/>novacart-app<br/>nginx:alpine<br/>0.5 vCPU / 1GB"]
            end

            subgraph Data["Data Layer"]
                RDS_SG["RDS Security Group<br/>Inbound: 5432 from ECS SG"]
                RDS["PostgreSQL 16.4<br/>db.t3.micro<br/>Single-AZ<br/>Encrypted / 20-50GB"]
            end
        end

        ECR["ECR Repository<br/>novachart-prod-image-repository"]
        SM["AWS Secrets Manager<br/>DB Credentials"]
        CW["CloudWatch Logs<br/>/ecs/northwind-payment-api"]
        ACM["ACM Certificate<br/>TLS 1.3"]
    end

    subgraph CICD["CI/CD"]
        GH["GitHub Actions"]
        OIDC["GitHub OIDC Provider"]
    end

    Users -->|HTTP/HTTPS| IGW
    IGW --> ALB
    ALB --> ALB_SG
    ALB_SG -->|Port 80| ECS_SG
    ECS_SG --> Task1
    ECS_SG --> Task2
    Task1 -->|Port 5432| RDS_SG
    Task2 -->|Port 5432| RDS_SG
    RDS_SG --> RDS
    Task1 -.->|Pull Image| ECR
    Task2 -.->|Pull Image| ECR
    Task1 -.->|Secrets| SM
    Task2 -.->|Secrets| SM
    Task1 -.->|Logs| CW
    Task2 -.->|Logs| CW
    ALB -.->|TLS| ACM
    NAT --> IGW
    PrivA --> NAT
    PrivB --> NAT
    PrivC --> NAT
    GH -->|OIDC Auth| OIDC
    OIDC -.->|Deploy| ECS

    classDef subnet fill:#e8f4fd,stroke:#1a73e8,color:#000
    classDef security fill:#fce8e6,stroke:#d93025,color:#000
    classDef compute fill:#e6f4ea,stroke:#137333,color:#000
    classDef data fill:#fef7e0,stroke:#e37400,color:#000
    classDef service fill:#f3e8fd,stroke:#7627bb,color:#000

    class PubA,PubB,PubC,PrivA,PrivB,PrivC subnet
    class ALB_SG,ECS_SG,RDS_SG security
    class Task1,Task2,ECS compute
    class RDS,ECR data
    class SM,CW,ACM,OIDC service
```

| Component | Configuration | HA Status |
|---|---|---|
| VPC | 3 AZs, public + private subnets | Multi-AZ |
| NAT Gateway | Single, shared across all AZs | Single point of failure |
| ALB | Spans public subnets across AZs | Multi-AZ |
| ECS Cluster | Fargate, 50/50 On-Demand/Spot | Multi-AZ capable |
| ECS Service | 2 tasks, AZ rebalancing enabled | Multi-AZ |
| RDS PostgreSQL | Single-AZ, db.t3.micro | Single point of failure |
| Security Groups | Layered (ALB → ECS → RDS) | N/A |

## Identified Single Points of Failure

### 1. Single NAT Gateway

**Risk**: All private subnet egress traffic flows through one NAT gateway in a single AZ. If that AZ goes down, ECS tasks in other AZs lose outbound internet access, breaking image pulls, secrets retrieval, and any external API calls.

**Impact**: Complete application outage for tasks that depend on outbound connectivity.

**Fix**: Deploy one NAT gateway per availability zone.

```hcl
# In vpc/terragrunt.hcl, change:
single_nat_gateway     = false
one_nat_gateway_per_az = true
```

**Trade-off**: Cost increases from one NAT gateway ($32/month) to three ($96/month), but eliminates the most critical single point of failure.

### 2. Single-AZ RDS Instance

**Risk**: The PostgreSQL database runs in a single availability zone with `multi_az = false`. An AZ failure takes down the database entirely. Even with automated backups, restoring from snapshot takes 15-30 minutes of downtime.

**Impact**: Complete data layer outage during AZ failure; potential data loss up to the last backup window.

**Fix**: Enable Multi-AZ deployment for automatic failover.

```hcl
# In rds/terragrunt.hcl, change:
multi_az = true
```

With Multi-AZ, RDS maintains a synchronous standby in a different AZ. Failover is automatic and typically completes in 60-120 seconds. The application connection string does not change because it uses the RDS endpoint DNS.

**Additional improvement**: Add a read replica for read-heavy workloads and as an additional failover target.

```hcl
# Add read replica configuration
create_db_instance_read_replica = true
```

### 3. Fixed ECS Task Count (No Auto Scaling)

**Risk**: The service runs exactly 2 tasks (`desired_count = 2`). During traffic spikes, these two tasks must absorb all traffic. If load exceeds their capacity, requests queue up and eventually time out, causing the intermittent downtime described in the scenario.

**Impact**: Degraded performance and timeouts during traffic spikes.

**Fix**: Add ECS Service Auto Scaling with target tracking.

```hcl
# Add to ecs_services/novacart-app/terragrunt.hcl
enable_autoscaling = true
autoscaling_min_capacity = 2
autoscaling_max_capacity = 10

autoscaling_policies = {
  cpu = {
    policy_type = "TargetTrackingScaling"
    target_tracking_scaling_policy_configuration = {
      predefined_metric_specification = {
        predefined_metric_type = "ECSServiceAverageCPUUtilization"
      }
      target_value       = 70
      scale_in_cooldown  = 300
      scale_out_cooldown = 60
    }
  }
  request_count = {
    policy_type = "TargetTrackingScaling"
    target_tracking_scaling_policy_configuration = {
      predefined_metric_specification = {
        predefined_metric_type = "ALBRequestCountPerTarget"
        resource_label         = "app/novacart-alb/xxx/targetgroup/novacart-app-production/yyy"
      }
      target_value       = 1000
      scale_in_cooldown  = 300
      scale_out_cooldown = 60
    }
  }
}
```

This scales out quickly (60s cooldown) when CPU exceeds 70% or request count per target exceeds 1000, and scales in conservatively (300s cooldown) to avoid flapping.

### 4. Fargate Spot Termination Risk

**Risk**: The cluster uses 50% FARGATE_SPOT capacity. Spot tasks can be interrupted with 2 minutes notice during capacity shortages, which often coincide with traffic spikes (since everyone needs more compute at the same time).

**Impact**: Task terminations during peak traffic, compounding the spike problem.

**Fix**: Shift the weight toward on-demand for production workloads.

```hcl
# In ecs_cluster/terragrunt.hcl, change capacity provider strategy:
fargate_capacity_providers = {
  FARGATE = {
    default_capacity_provider_strategy = {
      weight = 80
      base   = 2  # Guarantee at least 2 on-demand tasks
    }
  }
  FARGATE_SPOT = {
    default_capacity_provider_strategy = {
      weight = 20  # Use spot only for overflow
    }
  }
}
```

The `base = 2` ensures the minimum healthy tasks always run on-demand, with spot only for scaling headroom.

### 5. No Connection Pooling or Circuit Breaking

**Risk**: Under traffic spikes, each ECS task opens direct connections to RDS. A db.t3.micro supports roughly 40-60 concurrent connections. With auto scaling adding tasks, the database can quickly hit its connection limit, causing cascading failures.

**Impact**: Database connection exhaustion leading to 500 errors across all tasks.

**Fix**: Deploy RDS Proxy for connection pooling.

```hcl
# Add RDS Proxy resource
resource "aws_db_proxy" "novacart" {
  name                   = "novacart-rds-proxy"
  engine_family          = "POSTGRESQL"
  role_arn               = aws_iam_role.rds_proxy.arn
  vpc_subnet_ids         = var.private_subnet_ids
  vpc_security_group_ids = [var.rds_security_group_id]

  auth {
    auth_scheme = "SECRETS"
    secret_arn  = var.db_secret_arn
    iam_auth    = "REQUIRED"
  }
}
```

RDS Proxy multiplexes hundreds of application connections into a small pool of database connections, preventing exhaustion. It also improves failover time for Multi-AZ RDS from ~120s to ~1s.

## Health Checks and Failover Strategy

### Current State

The ALB health check is configured with:
- 5 healthy/unhealthy thresholds, 30s interval, 10s timeout
- Matcher: 200-399
- Deregistration delay: 10s

### Improvements

**Tighten health check timing** for faster failover:

```hcl
health_check = {
  enabled             = true
  healthy_threshold   = 2     # Faster recovery detection (was 5)
  unhealthy_threshold = 3     # Faster failure detection (was 5)
  interval            = 15    # Check more frequently (was 30)
  timeout             = 5     # Fail faster on unresponsive tasks (was 10)
  path                = "/health"  # Dedicated health endpoint (was /)
  matcher             = "200"      # Strict match (was 200-399)
}
```

**Add a dedicated `/health` endpoint** that checks downstream dependencies (database connectivity, required services) rather than just returning 200 from the root path. This catches scenarios where the web server is running but the application is broken.

**Add ECS container health checks** as a second layer:

```hcl
health_check = {
  command     = ["CMD-SHELL", "curl -f http://localhost:80/health || exit 1"]
  interval    = 30
  timeout     = 5
  retries     = 3
  startPeriod = 60
}
```

## Summary of Recommended Changes

| Change | Fixes | Cost Impact | Priority |
|---|---|---|---|
| ECS Auto Scaling (2-10 tasks) | Traffic spike downtime | Variable (pay per task) | Critical |
| Multi-AZ RDS | Database AZ failure | ~2x RDS cost | Critical |
| NAT Gateway per AZ | Private subnet AZ failure | ~3x NAT cost ($96/mo) | High |
| Shift to 80/20 On-Demand/Spot | Spot interruptions during spikes | ~30% more compute cost | High |
| RDS Proxy | Connection exhaustion | ~$20/month | High |
| Tighter health checks | Slow failover detection | None | Medium |
| Dedicated health endpoint | False-positive health checks | None | Medium |
| Read replica | Read-heavy load on primary | ~2x RDS cost | Medium |

## Improved Architecture

After applying all changes:

```
Internet
    ↓
ALB (3 AZs, health checks every 15s)
    ↓
ECS Fargate (2-10 tasks, auto scaling on CPU + request count)
  ├── 80% On-Demand (base: 2 guaranteed)
  └── 20% Spot (overflow only)
    ↓
RDS Proxy (connection pooling, ~1s failover)
    ↓
RDS PostgreSQL Multi-AZ (auto failover, read replica)
    ↓
NAT Gateway per AZ (independent outbound per zone)
```

This architecture eliminates all identified single points of failure and handles traffic spikes through auto scaling rather than fixed capacity.
