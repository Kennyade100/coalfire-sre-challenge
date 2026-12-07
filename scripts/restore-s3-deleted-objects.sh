#!/usr/bin/env bash
# Undelete objects in a VERSIONED bucket by removing their delete markers.
# The previous version becomes current again. Use it after an accidental
# `aws s3 rm --recursive` or a bad lifecycle change.
#
#   ./scripts/restore-s3-deleted-objects.sh <bucket> [prefix] [--apply]
#
# Without --apply it is a dry run that only lists the markers it would remove.
# This does NOT help if the bucket itself was deleted. See the runbook in
# README.md for that scenario.
set -euo pipefail

BUCKET="${1:?usage: $0 <bucket> [prefix] [--apply]}"
PREFIX="${2:-}"
APPLY="${3:-}"
[[ "$PREFIX" == "--apply" ]] && { APPLY="--apply"; PREFIX=""; }

MARKERS=$(aws s3api list-object-versions --bucket "$BUCKET" --prefix "$PREFIX" \
  --query 'DeleteMarkers[?IsLatest==`true`].[Key,VersionId]' --output text)

if [[ -z "$MARKERS" || "$MARKERS" == "None" ]]; then
  echo "No current delete markers under s3://$BUCKET/$PREFIX. Nothing to restore."
  exit 0
fi

COUNT=$(echo "$MARKERS" | wc -l | tr -d ' ')
echo "Found $COUNT deleted object(s) under s3://$BUCKET/$PREFIX"

if [[ "$APPLY" != "--apply" ]]; then
  echo "$MARKERS" | head -20
  echo "(dry run; re-run with --apply to restore)"
  exit 0
fi

while IFS=$'\t' read -r key version; do
  aws s3api delete-object --bucket "$BUCKET" --key "$key" --version-id "$version" >/dev/null
  echo "restored: $key"
done <<< "$MARKERS"
