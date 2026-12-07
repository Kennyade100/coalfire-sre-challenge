#!/usr/bin/env bash
# List the in-service app instances (ID, AZ, private IP, health) so you can SSH
# to one through the management host:
#   ssh -J ec2-user@<MGMT_PUBLIC_IP> ec2-user@<APP_PRIVATE_IP>
set -euo pipefail

TF_DIR="$(cd "$(dirname "$0")/../terraform" && pwd)"
ASG_NAME="$(terraform -chdir="$TF_DIR" output -raw asg_name)"

INSTANCE_IDS=$(aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names "$ASG_NAME" \
  --query 'AutoScalingGroups[0].Instances[].InstanceId' --output text)

if [[ -z "$INSTANCE_IDS" ]]; then
  echo "No instances in $ASG_NAME" >&2
  exit 1
fi

# shellcheck disable=SC2086
aws ec2 describe-instances --instance-ids $INSTANCE_IDS \
  --query 'Reservations[].Instances[].{Id:InstanceId,AZ:Placement.AvailabilityZone,PrivateIp:PrivateIpAddress,PublicIp:PublicIpAddress,State:State.Name}' \
  --output table

aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
  --query 'AutoScalingGroups[0].Instances[].{Id:InstanceId,Lifecycle:LifecycleState,Health:HealthStatus}' \
  --output table
