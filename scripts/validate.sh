#!/usr/bin/env bash
# Static checks plus the mocked requirement tests. No AWS account needed.
#   ./scripts/validate.sh            run everything, print to the terminal
#   ./scripts/validate.sh --evidence also save output to evidence/validate.log
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF_DIR="$ROOT/terraform"

run() {
  echo
  echo "==> $*"
  "$@"
}

main() {
  cd "$TF_DIR"
  run terraform version
  run terraform fmt -check -recursive -diff
  run terraform init -backend=false -input=false
  run terraform validate

  if command -v tflint >/dev/null 2>&1; then
    run tflint --init
    run tflint --format compact
  else
    echo "tflint not installed; skipping lint"
  fi

  run terraform test

  echo
  echo "All checks passed."
}

if [[ "${1:-}" == "--evidence" ]]; then
  mkdir -p "$ROOT/evidence"
  main 2>&1 | tee "$ROOT/evidence/validate.log"
else
  main
fi
