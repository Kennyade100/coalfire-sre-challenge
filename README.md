# Coalfire SRE AWS Technical Challenge

A proof-of-concept AWS environment, built with Terraform from community modules. It hosts an Apache web
tier behind an Application Load Balancer, in a segmented three-tier VPC. The second half of this README
is an operational analysis of the environment, written as if I were the SRE running it.

![terraform-ci](../../actions/workflows/terraform-ci.yml/badge.svg)

> **Deployment status: deployed and verified** in `us-east-1` on 2026-12-07. Screenshots and logs in
> [Evidence](#evidence) show the 6-subnet VPC, 2 healthy Apache instances across 2 AZs behind the ALB,
> SSH from the operator to the management host and from there to each app instance, and alarms in `OK`.
> The live smoke test passed 8/8, and a follow-up `terraform plan` reported *No changes*, so the
> deployed infrastructure matches the code exactly. The code also passes `terraform validate`, `tflint` and a mocked
> `terraform test` suite that runs without an AWS account.

## Contents

1. [Solution overview](#solution-overview)
2. [Architecture diagram](#architecture-diagram)
3. [Requirements traceability](#requirements-traceability)
4. [Repository layout](#repository-layout)
5. [Deployment](#deployment)
6. [Design decisions and tradeoffs](#design-decisions-and-tradeoffs)
7. [Assumptions](#assumptions)
8. [Part two: operational analysis](#part-two-operational-analysis)
9. [Improvement plan](#improvement-plan)
10. [Runbook](#runbook)
11. [Evidence](#evidence)
12. [Challenges and notes](#challenges-and-notes)
13. [References](#references)

---

## Solution overview

| Layer | What is deployed | How |
|---|---|---|
| Network | VPC `10.1.0.0/16`; 3 tiers x 2 AZs = 6 `/24` subnets; IGW; 1 NAT gateway; VPC flow logs | `terraform-aws-modules/vpc` 6.9.0 |
| Management | 1 x `t2.micro` Amazon Linux 2023 instance with a public IP, SSH from one CIDR only | `terraform-aws-modules/ec2-instance` 6.4.1 |
| Application | ASG of `t2.micro` AL2023 instances (min 2 / max 6) in the private application subnets, with Apache installed by user data | `terraform-aws-modules/autoscaling` 9.3.2 |
| Load balancing | Internet-facing ALB, HTTP :80, forwarding to the ASG target group with a `/health` check | `terraform-aws-modules/alb` 10.5.1 |
| Logging | S3 bucket for ALB access logs: versioned, encrypted, TLS-only, public access blocked | `terraform-aws-modules/s3-bucket` 5.18.0 |
| Security groups | 3 SGs whose rules reference each other: Internet to ALB to App, Operator to Management to App | native resources (`security.tf`) |
| Monitoring | 7 CloudWatch alarms, an SNS topic, auto-recovery for the management host, CPU target-tracking scaling | native resources (`monitoring.tf`) |

**Traffic paths**

```
Web:  Internet --80--> ALB (management subnets) --80--> ASG instances (application subnets)
SSH:  Operator /32 --22--> Management host --22--> ASG instances
Out:  ASG instances --443--> NAT gateway --> Internet (package installs, SSM)
      Backend subnets: no route out of the VPC
```

## Architecture diagram

Source: [`diagrams/architecture.mmd`](diagrams/architecture.mmd). GitHub renders it inline.

```mermaid
flowchart TB
  user(["Internet users"])
  operator(["Operator<br/>(single trusted IP)"])

  subgraph aws["AWS region (us-east-1)"]
    subgraph vpc["VPC 10.1.0.0/16"]
      igw["Internet Gateway"]

      subgraph azA["AZ a"]
        mgmtA["Management subnet<br/>10.1.0.0/24 (public)"]
        appA["Application subnet<br/>10.1.10.0/24 (private)"]
        beA["Backend subnet<br/>10.1.20.0/24 (isolated)"]
      end

      subgraph azB["AZ b"]
        mgmtB["Management subnet<br/>10.1.1.0/24 (public)"]
        appB["Application subnet<br/>10.1.11.0/24 (private)"]
        beB["Backend subnet<br/>10.1.21.0/24 (isolated)"]
      end

      alb{{"Application Load Balancer<br/>HTTP :80<br/>nodes in management subnets"}}
      nat["NAT Gateway<br/>(mgmt subnet AZ a)"]
      bastion["Management EC2<br/>t2.micro, AL2023<br/>public IP"]
      asg[["Auto Scaling Group<br/>t2.micro x 2-6, AL2023 + Apache<br/>spans both application subnets"]]
    end

    s3[("S3: ALB access logs<br/>versioned, encrypted, TLS-only")]
    cw["CloudWatch alarms<br/>+ VPC flow logs"]
    sns["SNS alarm topic"]
  end

  user -- "HTTP :80" --> igw --> alb
  alb -- "HTTP :80<br/>(SG: from ALB SG only)" --> asg
  operator -- "SSH :22<br/>(SG: from operator /32 only)" --> igw --> bastion
  bastion -- "SSH :22<br/>(SG: from mgmt SG only)" --> asg
  asg -. "egress HTTPS<br/>(dnf, SSM)" .-> nat --> igw

  bastion --- mgmtA
  asg --- appA
  asg --- appB
  alb --- mgmtA
  alb --- mgmtB

  alb -. "access logs" .-> s3
  alb -. metrics .-> cw
  asg -. metrics .-> cw
  cw -- alarms --> sns
  cw -. "auto-recover / reboot" .-> bastion
```

**Subnet plan.** Each tier starts at a different third octet, so you can tell the tier from an IP address alone:

| Tier | AZ a | AZ b | Route table | Internet reachable? |
|---|---|---|---|---|
| Management | `10.1.0.0/24` | `10.1.1.0/24` | `0.0.0.0/0` to IGW | Yes (inbound via SG to the management host and the ALB) |
| Application | `10.1.10.0/24` | `10.1.11.0/24` | `0.0.0.0/0` to NAT | No (egress only) |
| Backend | `10.1.20.0/24` | `10.1.21.0/24` | local only | No (no route out at all) |

## Requirements traceability

| Requirement | Implementation | Verified by |
|---|---|---|
| 1 VPC, 10.1.0.0/16 | `network.tf`, `var.vpc_cidr` | test `network_layout` |
| 3 subnets (Application, Management, Backend), /24, across 2 AZs | 3 tiers x 2 AZs, `cidrsubnet(…, 8, n)` in `locals.tf` | test `network_layout` |
| Management reachable from the internet | public subnets + IGW route; management host has a public IP | test `network_layout`, `compute` |
| Other subnets not reachable from the internet | application = private (NAT egress only), backend = intra (no route out); `map_public_ip_on_launch = false` | test `network_layout`; smoke test "App instances have no public IPs" |
| ASG of Linux EC2 in the application subnet | `module.app_asg`, `vpc_zone_identifier = private_subnets` | test `compute` |
| App SG: SSH from management only, web from ALB only, no other ingress | `aws_security_group.app` + 2 ingress rules that reference SGs | test `security_groups` |
| Apache installed by script | `templates/app_user_data.sh.tftpl` | test `compute`; smoke test "Response served by Apache" |
| ASG min 2, max 6 | `asg_min_size` / `asg_max_size` (validated) | test `compute`, `rejects_max_below_min`, `rejects_desired_outside_bounds` |
| t2.micro | `var.instance_type` | test `compute` |
| 1 management EC2, Linux, in the management subnet | `module.management` in `public_subnets[0]` | test `compute` |
| Management SG: SSH from a single IP/network only | `var.management_ingress_cidr` (required; `0.0.0.0/0` is rejected) | test `security_groups`, `rejects_ssh_open_to_world` |
| Can SSH from management to the ASG | mgmt SG egress 22 to app SG; app SG ingress 22 from mgmt SG | test `security_groups`; smoke test "SSH management -> app" |
| One ALB sending traffic to the ASG | `module.alb` + `traffic_source_attachments` on the ASG | test `alb_storage_monitoring` |
| At least 2 improvements implemented in code | 7 implemented; see [Implemented improvements](#implemented-improvements) | tests + code |

## Repository layout

```
.
├── README.md                       # this document
├── diagrams/architecture.mmd       # diagram source (rendered above)
├── terraform/
│   ├── versions.tf                 # Terraform/provider constraints, backend notes
│   ├── providers.tf                # AWS provider, default tags
│   ├── variables.tf                # inputs, with validation guardrails
│   ├── locals.tf                   # naming, AZ selection, subnet math, AMI lookup
│   ├── network.tf                  # VPC module
│   ├── security.tf                 # security groups + rules, SSH key pair
│   ├── compute.tf                  # management EC2 module, application ASG module
│   ├── alb.tf                      # ALB module
│   ├── storage.tf                  # S3 log bucket module
│   ├── monitoring.tf               # SNS + CloudWatch alarms
│   ├── outputs.tf
│   ├── templates/app_user_data.sh.tftpl
│   ├── tests/requirements.tftest.hcl   # mocked requirement tests
│   ├── terraform.tfvars.example
│   └── .tflint.hcl
├── scripts/
│   ├── validate.sh                 # fmt, validate, tflint, test (no AWS needed)
│   ├── smoke-test.sh               # live post-deploy checks -> evidence/
│   ├── list-app-instances.sh       # find app instance IPs for SSH
│   └── restore-s3-deleted-objects.sh
├── evidence/                       # deployment screenshots, smoke test, plan/validate logs
└── .github/workflows/terraform-ci.yml
```

Files are split by concern (network, security, compute and so on) rather than kept in one `main.tf`, so a
reviewer can look at one area, such as every security group rule, in one place.

## Deployment

### Prerequisites

| Tool | Version | Notes |
|---|---|---|
| Terraform | >= 1.9 | `terraform test` with mock providers |
| AWS CLI v2 | any recent | for the smoke test and runbook commands |
| AWS credentials | | IAM permissions for VPC, EC2, ELB, Auto Scaling, IAM (roles/instance profiles), S3, CloudWatch, Logs, SNS, SSM (read the public AMI parameter) |
| SSH key pair | | only the **public** key is given to Terraform |
| tflint (optional) | >= 0.50 | linting |

### 1. Validate (no AWS account needed)

```bash
./scripts/validate.sh            # fmt, init, validate, tflint, terraform test
```

### 2. Configure

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars

curl -s https://checkip.amazonaws.com          # your public IP: use it as "<ip>/32"
cat ~/.ssh/id_ed25519.pub                      # your SSH public key (create one with ssh-keygen -t ed25519 if needed)
```

Put both values into `terraform.tfvars` (`management_ingress_cidr` and `ssh_public_key`).
`terraform.tfvars` is git-ignored.

**First deploy in a brand-new AWS account:** create the Auto Scaling service-linked role up front, so the
ASG's first launch doesn't race IAM propagation (see [Challenges](#challenges-and-notes)). If the role
already exists, the command returns an error, which is safe to ignore.

```bash
aws iam create-service-linked-role --aws-service-name autoscaling.amazonaws.com
```

### 3. Deploy

```bash
export AWS_PROFILE=<your-profile>      # or other credential source
terraform init
terraform plan -out tfplan
terraform apply tfplan 2>&1 | tee ../evidence/terraform-apply.log
```

A first apply takes about 5 minutes. The NAT gateway and ALB are the slow resources. After that, the app
instances need another 2–3 minutes to install Apache and pass health checks.

### 4. Verify

```bash
terraform output                       # ALB URL, management IP, SSH commands
curl "$(terraform output -raw alb_url)"
ssh-add ~/.ssh/id_ed25519              # the smoke test's SSH check uses your agent
../scripts/smoke-test.sh               # writes evidence/smoke-test.log
```

SSH access:

```bash
ssh ec2-user@$(terraform output -raw management_public_ip)
../scripts/list-app-instances.sh                       # app private IPs
ssh -J ec2-user@<MGMT_IP> ec2-user@<APP_PRIVATE_IP>    # SSH from management to app
```

`-J` (ProxyJump) opens the SSH connection to the app instance **from the management host**, so the app SG
only ever sees connections from the management SG. The private key stays on your laptop and is never
copied to the management host.

### 5. Tear down

```bash
terraform destroy
```

## Design decisions and tradeoffs

| # | Decision | Why | Tradeoff / alternative |
|---|---|---|---|
| D1 | **3 tiers x 2 AZs = 6 subnets.** | The brief says "3 subnets, spread evenly across two AZs". Three subnets cannot be split evenly across two AZs, and an ALB needs subnets in at least two AZs. One subnet per tier per AZ is the only layout that satisfies every requirement. | More subnets than the literal count; documented as an assumption (A1). |
| D2 | **ALB nodes live in the management (public) subnets.** | An internet-facing ALB needs subnets with an IGW route, and management is the only tier the brief allows to be internet-reachable. The *targets* stay private. | Mixes the bastion's subnet with public web ingress. SGs keep them separate (the ALB SG only allows 80 and the management SG only allows 22 from one IP), but production should add a dedicated public/edge tier for the ALB and NAT and leave management for admin access only. See improvement P2-3. |
| D3 | **Single NAT gateway.** | App instances need outbound internet to `dnf install httpd` and to reach SSM. One NAT costs about $33/month; one per AZ doubles that. | If AZ a fails, AZ b's app instances lose egress. They keep **serving traffic** (ingress comes through the ALB), but can't fetch packages, so a scale-out during an AZ outage would fail to bootstrap. See improvement P1-2. |
| D4 | **Community `terraform-aws-modules`** instead of Coalfire modules. | The challenge allows any open-source modules. When I checked, the Coalfire-CF GitHub org listed no public `terraform-aws-*` repositories. These modules are widely used, actively maintained, and pinned to exact versions here. | Pinned versions need deliberate upgrades (Dependabot/Renovate can raise PRs). |
| D5 | **Security groups defined at the root, not inside each module.** | The rules reference each other (ALB to app to management). Defining all three SGs in `security.tf` avoids circular dependencies and puts the whole traffic policy in one file. Each rule is its own `aws_vpc_security_group_*_rule` resource, as the current provider recommends. | Slightly more code than letting each module create its own SG. |
| D6 | **SSH via ProxyJump, with the public key supplied by the operator.** | Satisfies "SSH from management to the ASG" without storing a private key on the bastion or generating one in Terraform, where it would sit in plaintext in state. | Every operator needs the key. SSM Session Manager (already enabled through the instance roles) is the path to dropping SSH entirely (P1-1). |
| D7 | **Amazon Linux 2023 from the public SSM parameter.** | Always the latest patched AMI, no region-specific IDs, `dnf` + systemd, and SSM agent preinstalled. | The ASG picks up a new AMI on the next apply, which triggers a rolling instance refresh (min 50% healthy). The management host ignores AMI changes (`ignore_ami_changes`), so it isn't replaced unexpectedly. |
| D8 | **ASG health check type `ELB`, with a dedicated `/health` page.** | Replaces instances where Apache is down even though the VM is up. The health page is separate from content, so changing the content can't fail health checks. | A broken deploy could make the ASG cycle instances; the 300 s grace period and instance-refresh settings limit the impact. |
| D9 | **`ignore_desired_capacity_changes = true`** | Otherwise every `terraform apply` would reset a scaled-out ASG back to 2 instances, possibly in the middle of a traffic spike. | Desired capacity in code is only the starting value. |
| D10 | **HTTP only, no TLS.** | There is no domain or certificate in the brief, and ACM needs a domain to validate. | Traffic is in cleartext. HTTPS is the top security item in the improvement plan (P0-1). |
| D11 | **Local state.** | Lets a reviewer deploy with nothing but credentials. | Not suitable for a team. The S3 backend block (with native locking) is ready in `versions.tf`. |
| D12 | **Input validation as guardrails.** | `management_ingress_cidr` rejects `0.0.0.0/0`; ASG bounds, the VPC size and the key format are validated. Mistakes fail at `plan`, not in production. | None worth noting. |

## Assumptions

- **A1.** "3 subnets spread evenly across two AZs" means three tiers, each with a /24 in both AZs (see D1).
- **A2.** "Management should be accessible from the internet" means the subnet routes to an IGW. Inbound access is still limited by SGs: only SSH from one trusted CIDR reaches the management host.
- **A3.** The backend tier has no workload yet. It exists for a future database or cache, and has no route out of the VPC.
- **A4.** The web server only needs to serve a static page over HTTP. The page shows the instance ID and AZ so load balancing can be seen.
- **A5.** The S3 bucket in the runbook questions isn't part of the stated infrastructure. I added one for ALB access logs so the scenario applies to something real.
- **A6.** Region `us-east-1`, which can be changed with `aws_region`. Any region with two AZs that offer `t2.micro` works.
- **A7.** The "single specific IP" is supplied at deploy time; there is deliberately no default.
- **A8.** This is a proof of concept, so the environment can be torn down cleanly: ALB deletion protection is off (`alb.tf`), and the log bucket allows `force_destroy` (variable `logs_bucket_force_destroy`). Turn both on for anything long-lived.

---

## Part two: operational analysis

This is an honest review of the environment as built, with the implemented improvements counted.

### Security gaps

| # | Gap | Risk | Severity |
|---|---|---|---|
| S1 | **No TLS.** The ALB listens on HTTP :80 only. | Traffic can be read or altered in transit; the content can't safely carry credentials or session cookies. | High |
| S2 | **No WAF** in front of a public ALB. | Exposure to common web attacks (OWASP Top 10, bad bots, L7 floods) and no rate limiting. | Medium |
| S3 | **SSH is the admin path**, using a shared key that is never rotated, and the management host has a public IP. | Key theft gives access to the bastion and then every app instance. The operator's IP has to stay current. | Medium |
| S4 | **Broad egress.** App and management SGs allow 443 to `0.0.0.0/0`. | A compromised instance can send data to any HTTPS endpoint. | Medium |
| S5 | **The ALB shares subnets with the management host** (D2). | No network-layer separation between web ingress and admin ingress; it relies on SGs alone. | Low–Medium |
| S6 | **No audit or threat detection** in the stack: CloudTrail, GuardDuty, Config, Security Hub and Inspector are not enabled. | Malicious API activity, compromised instances or drifted configuration may go unnoticed. These are usually enabled account-wide, so they are out of scope for this stack, but they are still gaps. | Medium |
| S7 | **Encryption uses AWS-managed keys** (EBS default key, SSE-S3). The SNS topic is unencrypted, because CloudWatch can't publish to a topic using the AWS-managed SNS key. | There is no key-level access control or separate audit of key usage. | Low |
| S8 | **Instance patching depends on AMI refresh.** Nothing patches running instances. | Long-lived instances, especially the bastion, fall behind on CVEs. | Medium |
| S9 | **Local Terraform state** holds resource details (IPs, ARNs). | If a laptop is lost, the state goes with it, and there is no locking. | Low (PoC) |

Already mitigated in code: IMDSv2 required, encrypted root volumes, default SG stripped of all rules,
app instances have no public IPs, SG rules reference SGs rather than CIDRs, SSH CIDR validated,
`drop_invalid_header_fields` on the ALB, S3 public access blocked with a TLS-only policy, VPC flow logs.

### Availability issues

| # | Issue | Impact |
|---|---|---|
| A-1 | **Single NAT gateway** (D3). | If AZ a fails, app instances in AZ b can't reach the internet, so new instances can't install Apache and a scale-out or replacement during the outage fails. Existing instances keep serving. |
| A-2 | **Apache is installed at boot from the internet.** | Booting depends on the package repos and the NAT. A repo outage means the ASG can't replace instances. Boot is also slow (about 2–3 minutes), which slows scale-out. A pre-baked AMI removes both problems. |
| A-3 | **Single management host** in one AZ. | An AZ outage loses admin SSH access. Auto-recovery only covers hardware failure, not loss of the AZ. SSM still reaches app instances, though, because it doesn't depend on the bastion. |
| A-4 | **Only 2 AZs.** | When one AZ fails, the surviving AZ carries all the load until the ASG catches up, at 50% capacity in the meantime. |
| A-5 | **t2.micro uses CPU credits.** | Sustained load drains the credits and the CPU is throttled to its 10% baseline. That looks like an outage even though the instances are "healthy". |
| A-6 | **No deployment safety** for content changes: no blue/green or canary. | A bad user-data change rolls out to all instances through the instance refresh, although auto-rollback isn't configured. |

### Cost optimization opportunities

Estimated running cost in us-east-1 at baseline (2 app instances), at on-demand list prices:

| Item | ~ $/month | Notes |
|---|---|---|
| NAT gateway (1) | 33 | + $0.045/GB processed. **The biggest line item.** |
| ALB | 17 | + LCU usage |
| EC2 t2.micro x 3 | 25 | 1 management + 2 app |
| Public IPv4 addresses (~4) | 15 | ALB (one per AZ), NAT EIP, management host: $0.005/h each |
| EBS gp3 3 x 8 GB, CloudWatch alarms, flow logs, S3 | 5 | flow log ingestion scales with traffic |
| **Total** | **~95** | about $3/day; the account free tier offsets some of it |

| # | Opportunity | Saving |
|---|---|---|
| C1 | **Replace the NAT gateway with VPC endpoints plus a pre-baked AMI.** With Apache in the AMI and SSM/S3 reached through endpoints, the app tier needs no internet egress at all. | Removes about $33/month plus data charges, and improves security too (S4). Interface endpoints cost about $7/month each per AZ, so this is worth it at 2–3 endpoints. |
| C2 | **Move t2.micro to t3.micro or t4g.micro** (Graviton, which needs an arm64 AMI). | t3 costs about 10% less with better performance; t4g about 25% less. t2 is a previous generation. |
| C3 | **Stop or remove the bastion** and use SSM Session Manager. | Saves the instance and its public IPv4: about $12/month. |
| C4 | **Scheduled scaling** for a non-production environment (scale to 0 out of hours), or tear down when idle. | About 65% of EC2 cost for business-hours-only use. |
| C5 | **Savings Plans or Reserved Instances** once the baseline is stable. | 30–60% on steady compute. |
| C6 | **Tune flow logs**: log only `REJECT`, or send to S3 instead of CloudWatch. | CloudWatch ingestion ($0.50/GB) is the expensive part at volume. |

### Operational shortcomings

| # | Shortcoming |
|---|---|
| O1 | **No centralised logs.** Apache access and error logs and `/var/log/user-data.log` stay on instances that the ASG may terminate. There is no CloudWatch agent. |
| O2 | **No dashboards and no memory or disk metrics**, since the default EC2 metrics don't include them. |
| O3 | **No backups**, though there is nothing stateful to back up yet. The log bucket is versioned but not replicated, so deleting the bucket loses the data (see runbook). |
| O4 | **Alerts go to an optional email.** There is no on-call routing (PagerDuty/Opsgenie) and no runbook links in the alarms. |
| O5 | **No remote state or CI/CD deployment pipeline.** CI validates and tests but doesn't plan or apply. |
| O6 | **No synthetic monitoring** of the public URL from outside AWS. The ALB metrics only see traffic that reaches it. |
| O7 | **No tested disaster recovery.** Recovery relies on re-running Terraform, which hasn't been rehearsed in another region. |

## Improvement plan

Prioritised by **risk reduction per unit of effort**. Anything that exposes users or data comes first,
then things that would turn a small failure into an outage, then cost, then polish.

### Implemented improvements

These are already in the code. The challenge asks for at least two.

| # | Improvement | Where | Addresses |
|---|---|---|---|
| I1 | **CloudWatch alarms + SNS**: healthy hosts below the ASG minimum, unhealthy hosts, ALB 5xx, target 5xx, ASG at max capacity | `monitoring.tf` | O2/O4, detection of A-1 to A-5 |
| I2 | **Self-healing management host**: EC2 auto-recovery on a system check failure, reboot on an instance check failure | `monitoring.tf` | A-3 (in part) |
| I3 | **CPU target-tracking scaling** (50%) plus ELB health checks and rolling instance refresh | `compute.tf` | A-4, A-5, A-6 |
| I4 | **Hardened S3 log bucket**: versioning, encryption, public access block, TLS-only + TLS 1.2 bucket policy, lifecycle expiry; plus ALB access logs | `storage.tf`, `alb.tf` | auditability, the restore runbook |
| I5 | **Instance hardening**: IMDSv2 required, encrypted gp3 root volumes, SSM Session Manager role, Apache version hidden | `compute.tf`, user data | S3, S8 (in part) |
| I6 | **Network hardening**: default SG locked down, VPC flow logs, no auto-assigned public IPs, SG-to-SG rules only | `network.tf`, `security.tf` | S4, S5 (in part) |
| I7 | **Guardrails and tests**: input validation (rejects SSH from 0.0.0.0/0, invalid ASG bounds, a private key passed as the public key), mocked `terraform test`, CI with tflint and checkov | `variables.tf`, `tests/`, `.github/` | O5, change safety |

### Next changes, in priority order

| Priority | Change | Why this order | Effort |
|---|---|---|---|
| **P0-1** | **HTTPS**: an ACM certificate on a Route 53 domain, a 443 listener with `ELBSecurityPolicy-TLS13-1-2-2021-06`, and an HTTP→HTTPS redirect on 80. | The only gap that directly exposes user data in transit. Cheap (ACM is free) and quick. | S |
| **P0-2** | **Account-level detective controls**: CloudTrail (organization trail), GuardDuty, AWS Config with conformance packs, Security Hub. | Without these, a compromise or a manual console change goes unseen. Usually owned at the org or Control Tower level. | S–M |
| **P0-3** | **Remote state**: S3 backend with `use_lockfile`, versioning, and encryption with a KMS key; state access restricted by IAM. | Needed before a second person touches the environment, to avoid lost or corrupted state. | S |
| **P1-1** | **Remove SSH; use SSM Session Manager only.** Delete the bastion and port 22 rules, use SSM port-forwarding when needed, and log sessions to S3/CloudWatch. | Removes the largest attack surface (S3), the shared key, the public IP and the bastion's cost (C3) all at once. The IAM roles are already in place. *Kept for now only because the brief requires SSH.* | S |
| **P1-2** | **Pre-baked AMI (Packer or EC2 Image Builder) + VPC endpoints (SSM, S3, CloudWatch Logs), then remove the NAT.** | Fixes A-1 and A-2 (boot no longer depends on the internet), makes scale-out fast, enables C1, and closes egress (S4). If egress is still needed: one NAT per AZ. | M |
| **P1-3** | **CloudWatch agent**: ship Apache and system logs, collect memory and disk metrics, add a dashboard. | Logs are lost on every scale-in today (O1, O2). | S |
| **P1-4** | **AWS WAF** on the ALB with the AWS managed core rule set, known-bad inputs and a rate limit. | Closes S2 cheaply. Run it in count mode first to avoid false positives. | S |
| **P1-5** | **Patch management**: SSM Patch Manager baseline and maintenance window for the bastion, plus scheduled AMI refreshes for the ASG. | Fixes S8. | S |
| **P2-1** | **Move to t3/t4g instances**, or t3 with `unlimited` credits, and load-test to tune the scaling target. | Fixes A-5 (credit throttling) and saves money (C2). | S |
| **P2-2** | **Paging and runbook links**: route SNS to an on-call tool, put runbook URLs in alarm descriptions, add synthetic canaries (CloudWatch Synthetics) on the public URL. | Fixes O4 and O6. | S |
| **P2-3** | **A dedicated public tier** for the ALB and NAT, leaving the management tier for admin access only, plus NACLs as a second layer. | Fixes S5. Lower priority because the SGs already enforce separation. | M |
| **P2-4** | **S3 protection**: Cross-Region Replication or AWS Backup for S3, MFA delete or Object Lock for audit logs, a bucket policy that denies `DeleteBucket` except to a break-glass role. | Protects logs against bucket deletion (see the runbook), which versioning alone can't. | S |
| **P3-1** | **Refactor into a reusable root module + environment folders** (`envs/dev`, `envs/prod`), with Renovate for module bumps and `terraform plan` in CI against a sandbox account using OIDC. | Maintainability as the environment count grows. | M |
| **P3-2** | **Customer-managed KMS keys** for EBS, S3 (where supported), SNS and logs. | Fixes S7. Gives key-level access control and an audit trail. | S |
| **P3-3** | **Cost controls**: AWS Budgets alerts, scheduled scale-down for non-production (C4), Savings Plans (C5). | Worth doing once usage is real. | S |

## Runbook

### Deploy and operate

- **Deploy or update:** follow [Deployment](#deployment). Always `plan` and review before `apply`. All changes go through Terraform; changes made in the console become drift.
- **Check the environment's health:**
  - `./scripts/smoke-test.sh` runs end-to-end checks.
  - `aws elbv2 describe-target-health --target-group-arn <arn>` shows per-instance health.
  - The CloudWatch alarms console: filter by the `coalfire-sre-poc-` prefix.
- **Scale manually** (for example before a known event):
  `aws autoscaling set-desired-capacity --auto-scaling-group-name $(terraform output -raw asg_name) --desired-capacity 4`.
  Terraform won't revert this (D9).
- **Change the web content or bootstrap:** edit `templates/app_user_data.sh.tftpl` and apply. The launch template gets a new version and an instance refresh replaces instances in rolling batches, keeping at least 50% healthy.
  Watch progress with `aws autoscaling describe-instance-refreshes --auto-scaling-group-name <asg>`.
- **Patch:** app instances are patched by replacing them. A new AL2023 AMI is picked up on the next apply, or run `aws autoscaling start-instance-refresh` to rebuild with fresh packages. For the bastion, run `sudo dnf upgrade --releasever=latest -y` (or use SSM Patch Manager).
- **Change the operator IP:** update `management_ingress_cidr` and apply. Only the SG rule changes.
- **Emergency access without SSH:** `aws ssm start-session --target <instance-id>` works for any instance, including app instances, even if the bastion is down or your IP changed.

### Incident: an EC2 instance outage

**1. Triage: which instance, and how much of the service is affected?**

| Signal | Likely meaning |
|---|---|
| `unhealthy-hosts` alarm, `healthy-hosts-below-min` OK | One app instance is unhealthy. The service is degraded but still up; the ASG should replace it. |
| `healthy-hosts-below-min` + `alb-5xx` alarms | Capacity loss that users may notice. **Treat as a major incident.** |
| `management-*-check-failed` | Bastion problem only. No user impact. |

```bash
TG=$(aws elbv2 describe-target-groups --names coalfire-sre-poc-app --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query 'TargetHealthDescriptions[].{Id:Target.Id,State:TargetHealth.State,Reason:TargetHealth.Reason}' --output table
aws autoscaling describe-scaling-activities --auto-scaling-group-name <asg> --max-items 10   # recent launches and failures
curl -s -o /dev/null -w '%{http_code}\n' "$(terraform output -raw alb_url)"                 # user view
```

**2. Mitigate first, diagnose later.**

- **One app instance unhealthy.** Normally no action is needed: ELB health checks mark it unhealthy, the
  ASG terminates it and launches a replacement within about 5 minutes. If you need it gone faster:
  `aws autoscaling set-instance-health --instance-id <id> --health-status Unhealthy`.
  If you want to investigate it first, detach it rather than terminating it, so the ASG replaces it and the evidence is kept:
  `aws autoscaling detach-instances --instance-ids <id> --auto-scaling-group-name <asg> --no-should-decrement-desired-capacity`
- **Several or all app instances unhealthy.** Look for a common cause:
  - *A recent change?* Check `describe-instance-refreshes` and recent applies. Roll back by reverting the commit and applying, or `aws autoscaling cancel-instance-refresh` + `rollback-instance-refresh`.
  - *New instances never become healthy?* Read their boot log: `aws ec2 get-console-output --instance-id <id> --latest`, or `/var/log/user-data.log` over SSM. The usual causes are a failing `dnf install` (repo or NAT problem: check the NAT gateway state in the VPC console) or a bad user-data change.
  - *AZ problem?* If every bad instance is in one AZ, check the AWS Health Dashboard. The ASG will rebalance into the healthy AZ; raise desired capacity to keep enough capacity there.
  - *Load?* If CPU is high (or the `asg-at-max` alarm fired) and CPU credits are exhausted, raise `max_size` and the instance type temporarily.
- **Management host down.** Auto-recovery (system check) and auto-reboot (instance check) act on their
  own. If it is still down: `aws ec2 reboot-instances`, then stop/start (which moves it to new hardware; note
  that this **changes the public IP** unless it has an EIP). Last resort: `terraform apply -replace=module.management.aws_instance.this[0]`.
  **Meanwhile, use SSM Session Manager** to reach the app instances; the bastion is never needed to restore the service.

**3. Confirm recovery.** All targets are `healthy`, the alarms are back in `OK`, and the smoke test passes.

**4. Follow up.** Write a blameless post-incident review covering the timeline, root cause, and which
alarm fired (or should have). File action items against the improvement plan.

### Incident: the S3 bucket was deleted

The log bucket is versioned, which protects against **object** deletion. It does **not** protect against
**bucket** deletion: deleting a bucket requires emptying it first (including every version), so once the
bucket is gone, its data is gone. The steps depend on what was deleted.

**Case 1: objects deleted, bucket still exists** (for example `aws s3 rm --recursive`). Recoverable. The delete only
added delete markers; removing them restores the previous versions:

```bash
./scripts/restore-s3-deleted-objects.sh <bucket> alb/            # dry run
./scripts/restore-s3-deleted-objects.sh <bucket> alb/ --apply    # restore
```

To recover a single overwritten object, copy the earlier version back over it:
`aws s3api copy-object --bucket <b> --key <k> --copy-source "<b>/<k>?versionId=<v>"`.

**Case 2: the bucket itself was deleted.**

1. **Stop the bleeding and find out who did it.** Look up the `DeleteBucket` event in CloudTrail:
   `aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=DeleteBucket`.
   Check who did it and whether it was malicious. If it was, revoke the credentials first.
2. **Recreate the infrastructure.** `terraform plan` shows the bucket and its configuration as missing;
   `terraform apply` recreates it with the same encryption, policies, versioning and lifecycle. Bucket names
   are global, so this stack uses `bucket_prefix`. Terraform will try to create the same name again,
   which works unless someone else has taken the name in the meantime. If it fails, run
   `terraform state rm` on the bucket resources and apply to get a new name; the ALB picks it up automatically.
   ALB log delivery resumes as soon as the bucket and its policy exist.
3. **Restore the data**, from whichever of these exists:
   - **Cross-Region Replication target or AWS Backup recovery point.** Restore with AWS Backup
     (`start-restore-job`) or `aws s3 sync s3://<replica> s3://<new-bucket>`. *This stack doesn't have
     either yet; that is improvement P2-4, and the reason it is on the list.*
   - **No copy exists:** the logs from before the deletion are lost. For ALB access logs that is a loss of
     audit history, not of service. Record the gap in the incident review, and use other sources (ALB
     CloudWatch metrics, VPC flow logs) for the missing period if they are needed.
4. **Prevent it happening again:** a bucket policy that denies `s3:DeleteBucket` to everyone except a
   break-glass role, Object Lock or MFA delete for audit data, CRR or AWS Backup, and an SCP that blocks deleting
   log buckets organization-wide.

## Evidence

### Live deployment (us-east-1)

| # | What it shows | Requirement |
|---|---|---|
| 01 | Deploying identity (IAM user, not root) and tool versions | — |
| 02 | Recovery plan after the interrupted first apply: replaces the tainted ASG (see [Challenges](#challenges-and-notes)) | — |
| 03 | `terraform output`: VPC, the three tiers' subnet CIDRs, SG IDs, ALB URL | Network |
| 04 | `curl` to the ALB URL returns the page served by Apache from a private app instance | ALB → ASG, Apache scripted |
| 05 | ASG instances: one per AZ, private IPs in the application subnets, **no public IPs**, InService/Healthy | ASG, app tier not internet-reachable |
| 06 | SSH from the operator's IP to the management host (`10.1.0.55`, management subnet) | Management SSH from a single IP |
| 07, 08 | SSH **from the management host** to each app instance (ProxyJump) in us-east-1a and us-east-1b | Management can SSH to the ASG |
| 09 | `httpd` active on an app instance, and the page served locally | Apache installed by script |
| 10 | VPC resource map: 6 subnets (3 tiers × 2 AZs), per-tier route tables, IGW + NAT | 1 VPC, 3 tiers across 2 AZs |
| 11 | Route tables: one per tier, each associated with 2 subnets | Segmentation |
| 12 | Target group `coalfire-sre-poc-app` (HTTP :80, instance targets) attached to the ALB | One ALB to the ASG |
| 13 | ASG capacity: desired 2, limits **2–6**, **t2.micro**, AL2023 AMI | ASG 2–6, t2.micro |
| 14 | CloudWatch alarms: the 4 user-facing alarms visible are `OK`. The `TargetTracking-…-AlarmLow` alarm being *In alarm* is expected: it's the scale-in alarm that the target-tracking policy creates, and it stays in alarm while CPU is low and the group is already at its minimum. | Improvement I1/I3 |
| 15 | ALB access-log bucket (versioned, encrypted, private) | Improvement I4 |

<details>
<summary><strong>Show screenshots</strong></summary>

#### 01 Identity and tool versions
![01](evidence/screenshots/01-aws-identity-and-terraform-version.jpeg)

#### 02 Recovery plan after the interrupted first apply
![02](evidence/screenshots/02-terraform-plan-recovery.jpeg)

#### 03 Terraform outputs
![03](evidence/screenshots/03-terraform-outputs.jpeg)

#### 04 ALB serving the Apache page
![04](evidence/screenshots/04-curl-alb-served-by-apache.jpeg)

#### 05 ASG instances: private IPs only, healthy
![05](evidence/screenshots/05-asg-instances-private-ips-no-public-ip.jpeg)

#### 06 SSH: operator to management host
![06](evidence/screenshots/06-ssh-operator-to-management-host.jpeg)

#### 07 SSH: management host to app instance (us-east-1a)
![07](evidence/screenshots/07-ssh-management-to-app-us-east-1a.jpeg)

#### 08 SSH: management host to app instance (us-east-1b)
![08](evidence/screenshots/08-ssh-management-to-app-us-east-1b.jpeg)

#### 09 Apache running on an app instance
![09](evidence/screenshots/09-app-instance-httpd-running.jpeg)

#### 10 VPC resource map
![10](evidence/screenshots/10-vpc-resource-map-6-subnets.jpeg)

#### 11 Route tables
![11](evidence/screenshots/11-route-tables.jpeg)

#### 12 Target group
![12](evidence/screenshots/12-target-group.jpeg)

#### 13 ASG capacity and launch template
![13](evidence/screenshots/13-asg-capacity-2-6-t2-micro.jpeg)

#### 14 CloudWatch alarms
![14](evidence/screenshots/14-cloudwatch-alarms.jpeg)

#### 15 S3 ALB access-log bucket
![15](evidence/screenshots/15-s3-alb-logs-bucket.jpeg)

</details>

### Logs

| Evidence | Location |
|---|---|
| **Live smoke test: 8/8 passed** (VPC CIDR, 6 subnets, ASG 2–6, no public IPs on app instances, HTTP 200 through the ALB, served by Apache, load split 5/5 across both instances, SSH management → app) | [`evidence/smoke-test.log`](evidence/smoke-test.log) |
| **Post-deploy `terraform plan`: "No changes"**, so the live infrastructure matches the code (91 resources in state) | [`evidence/terraform-plan-no-drift.log`](evidence/terraform-plan-no-drift.log) |
| Initial `terraform plan` (70 resources) | [`evidence/terraform-plan.log`](evidence/terraform-plan.log) |
| First `terraform apply`, which was interrupted and hit the ASG IAM-propagation race; kept as a record of the [challenge](#challenges-and-notes) | [`evidence/terraform-apply-first-attempt-interrupted.log`](evidence/terraform-apply-first-attempt-interrupted.log) |
| `fmt`, `validate`, `tflint`, `terraform test` (mocked) | [`evidence/validate.log`](evidence/validate.log) |
| CI (the same checks, plus checkov) | GitHub Actions tab |

### Mocked tests (no AWS account needed)

`terraform/tests/requirements.tftest.hcl` uses Terraform's `mock_provider` to evaluate the whole
configuration, including all five modules, and simulate an apply without an AWS account. It checks 26 assertions and 4
negative cases that map directly to the requirements (CIDRs, subnet counts, SG rule sources, ASG bounds,
Apache user data, alarms) and confirms that the guardrails reject unsafe inputs. I confirmed the suite catches
regressions: pointing the app SG's HTTP rule at the management SG instead of the ALB SG fails the
`security_groups` run. Mocks can't catch AWS-side problems (quotas, IAM propagation, instance-type
availability). The live deployment did hit two of those, both covered below.

## Challenges and notes

- **Reading the subnet requirement.** "3 subnets spread evenly across two AZs" can't be done literally (3 doesn't split evenly in 2), and an ALB needs 2 AZs anyway. I read it as 3 tiers in both AZs (D1).
- **Where to put the ALB.** The brief makes only one tier public. Adding a fourth "public" tier would contradict it, so the ALB went into the management subnets, and I recorded the separation tradeoff and the production fix (D2, P2-3).
- **Coalfire modules.** I intended to use the Coalfire-CF modules, since they were encouraged, but the GitHub org showed no public `terraform-aws-*` repositories when I checked, so I used `terraform-aws-modules` pinned to exact versions. Before writing code, I read each module's `variables.tf` at the pinned tag, because several of these modules changed their interfaces in recent major versions (for example `traffic_source_attachments` in autoscaling v9, map-based SG rules in alb v10).
- **SNS encryption gotcha.** Encrypting the alarm topic with the AWS-managed `alias/aws/sns` key looks like a free improvement, but it silently breaks alarm delivery: CloudWatch can't use that key. I left the topic unencrypted and listed a customer-managed key under P3-2.
- **S3 lifecycle gotcha.** Moving ALB logs to Standard-IA at 30 days looks like a cost saving, but IA bills each object as at least 128 KB, and ALB log files are small. Expiry alone is cheaper.
- **Tags on ASG instances.** Provider `default_tags` don't reach instances launched by an ASG, so the launch template sets `tag_specifications` explicitly. Otherwise the app instances would be the only untagged resources, which breaks cost allocation.
- **First-deploy race on a new account: `Authentication Failure. Launching EC2 instance failed.`** AWS creates the `AWSServiceRoleForAutoScaling` service-linked role the first time Auto Scaling is used. On the first apply in a brand-new account, the ASG tried to launch instances about a minute after that role was created, before IAM had propagated it. The ASG create failed and Terraform marked it tainted. A second apply replaced it and both instances came up healthy. Fix for repeatable first deploys: create the role up front (`aws iam create-service-linked-role --aws-service-name autoscaling.amazonaws.com`), or manage it in a bootstrap stack.
- **Interrupted apply left the ALB out of state.** That same first apply was interrupted while the ALB was still being created. AWS finished creating it, but Terraform never recorded it, so the next apply failed with `ELBv2 Load Balancer ... already exists`. I compared the state with `aws elbv2 describe-load-balancers`, confirmed the ALB was in this stack's VPC, and adopted it with `terraform import` rather than deleting and recreating it. This is why production applies should run in CI with remote state and locking (P0-3, P3-1), not from a laptop session that can be interrupted.
- **Account vCPU quota.** New accounts start with a quota of 5 vCPUs for On-Demand Standard instances. That covers the baseline (1 management + 2 app t2.micro = 3 vCPUs), but caps the ASG at 4 instances instead of 6. Reaching the full maximum needs a Service Quotas increase (`L-1216C47A`). The `asg-at-max` alarm wouldn't catch this, because the group would stop at 4; failed launches would appear in the ASG activity history instead.
- **No private keys in state.** Generating an SSH key with the `tls` provider is common, but it writes the private key into state in plaintext. Taking only a public key plus ProxyJump avoids that.

## References

- Coalfire-CF GitHub org (checked for public Terraform modules): https://github.com/orgs/Coalfire-CF/repositories
- terraform-aws-modules: [vpc](https://registry.terraform.io/modules/terraform-aws-modules/vpc/aws/6.9.0), [alb](https://registry.terraform.io/modules/terraform-aws-modules/alb/aws/10.5.1), [autoscaling](https://registry.terraform.io/modules/terraform-aws-modules/autoscaling/aws/9.3.2), [ec2-instance](https://registry.terraform.io/modules/terraform-aws-modules/ec2-instance/aws/6.4.1), [s3-bucket](https://registry.terraform.io/modules/terraform-aws-modules/s3-bucket/aws/5.18.0)
- Terraform tests and mock providers: https://developer.hashicorp.com/terraform/language/tests/mocking
- AWS provider: security group rule resources (`aws_vpc_security_group_ingress_rule`): https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_ingress_rule
- Amazon Linux 2023 AMI SSM parameters: https://docs.aws.amazon.com/linux/al2023/ug/ec2.html#launch-from-ssm
- ALB access logs and bucket permissions: https://docs.aws.amazon.com/elasticloadbalancing/latest/application/enable-access-logging.html
- ALB health checks: https://docs.aws.amazon.com/elasticloadbalancing/latest/application/target-group-health-checks.html
- EC2 Auto Scaling target tracking: https://docs.aws.amazon.com/autoscaling/ec2/userguide/as-scaling-target-tracking.html
- EC2 Auto Scaling instance refresh: https://docs.aws.amazon.com/autoscaling/ec2/userguide/asg-instance-refresh.html
- EC2 auto-recovery with CloudWatch alarm actions: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/UsingAlarmActions.html
- IMDSv2: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-service.html
- CloudWatch alarms and encrypted SNS topics (customer-managed key requirement): https://repost.aws/knowledge-center/cloudwatch-receive-sns-for-alarm-trigger
- S3 versioning and restoring deleted objects: https://docs.aws.amazon.com/AmazonS3/latest/userguide/RestoringPreviousVersions.html
- S3 storage classes, Standard-IA minimum billable object size: https://aws.amazon.com/s3/storage-classes/
- SSH ProxyJump: https://man.openbsd.org/ssh#J
- NAT gateway and public IPv4 pricing: https://aws.amazon.com/vpc/pricing/
- AWS Well-Architected, Reliability and Security pillars: https://docs.aws.amazon.com/wellarchitected/latest/framework/welcome.html
