#!/usr/bin/env bash
# Post-deploy checks against the live environment, mapped to the challenge
# requirements. Output is saved to evidence/smoke-test.log.
#
# Requires: aws CLI with credentials, terraform state from a completed apply.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF_DIR="$ROOT/terraform"
LOG="$ROOT/evidence/smoke-test.log"
mkdir -p "$ROOT/evidence"

PASS=0
FAIL=0
check() { # check "<description>" <command...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    echo "PASS  $desc"; PASS=$((PASS + 1))
  else
    echo "FAIL  $desc"; FAIL=$((FAIL + 1))
  fi
}

tfout() { terraform -chdir="$TF_DIR" output -raw "$1"; }

{
  echo "Smoke test: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  ALB_URL="$(tfout alb_url)"
  MGMT_IP="$(tfout management_public_ip)"
  ASG_NAME="$(tfout asg_name)"
  VPC_ID="$(tfout vpc_id)"
  echo "ALB:        $ALB_URL"
  echo "Management: $MGMT_IP"
  echo "ASG:        $ASG_NAME"
  echo

  echo "--- Network"
  aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text
  aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'sort_by(Subnets,&CidrBlock)[].{Name:Tags[?Key==`Name`]|[0].Value,CIDR:CidrBlock,AZ:AvailabilityZone,Tier:Tags[?Key==`Tier`]|[0].Value}' \
    --output table
  check "VPC CIDR is 10.1.0.0/16" \
    test "$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text)" = "10.1.0.0/16"
  check "6 subnets (3 tiers x 2 AZs)" \
    test "$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" --query 'length(Subnets)')" = "6"

  echo
  echo "--- ASG"
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query 'AutoScalingGroups[0].{Min:MinSize,Max:MaxSize,Desired:DesiredCapacity,HealthCheck:HealthCheckType}' --output table
  "$ROOT/scripts/list-app-instances.sh"
  check "ASG min=2 max=6" test "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query 'AutoScalingGroups[0].[MinSize,MaxSize]' --output text | tr -s '\t' ' ')" = "2 6"

  APP_PUBLIC_IPS=$(aws ec2 describe-instances \
    --filters "Name=tag:aws:autoscaling:groupName,Values=$ASG_NAME" "Name=instance-state-name,Values=running" \
    --query 'Reservations[].Instances[].PublicIpAddress' --output text)
  check "App instances have no public IPs" test -z "$APP_PUBLIC_IPS"

  echo
  echo "--- ALB / Apache"
  for _ in $(seq 1 10); do
    curl -s --max-time 5 "$ALB_URL" | grep -o 'i-[0-9a-f]*' | head -1
  done | sort | uniq -c
  check "ALB returns HTTP 200" test "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$ALB_URL")" = "200"
  check "Response served by Apache" sh -c "curl -sI --max-time 5 '$ALB_URL' | grep -qi '^server: apache'"

  echo
  echo "--- Exposure"
  check "Management SSH port reachable from this IP" nc -z -w 5 "$MGMT_IP" 22
  FIRST_APP_IP=$(aws ec2 describe-instances \
    --filters "Name=tag:aws:autoscaling:groupName,Values=$ASG_NAME" "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)
  check "SSH management -> app instance ($FIRST_APP_IP)" \
    ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
      -J "ec2-user@$MGMT_IP" "ec2-user@$FIRST_APP_IP" 'systemctl is-active httpd'

  echo
  echo "Result: $PASS passed, $FAIL failed"
} 2>&1 | tee "$LOG"

grep -q "Result: .* 0 failed" "$LOG"
