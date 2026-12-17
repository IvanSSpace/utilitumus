#!/bin/bash
# Проверяем именно shell-блок workflow. Все запросы gh заменены фикстурами.
set -euo pipefail
cd "$(dirname "$0")/.."
script=$(sed -n '/^        run: |$/,$p' .github/workflows/ci-retry.yml | tail -n +2)
export GITHUB_REPOSITORY=test/repo RUN_ID=42
run="repos/$GITHUB_REPOSITORY/actions/runs/$RUN_ID"
gh() {
  case "$*" in
    "api $run/attempts/$ATTEMPT/jobs")
      echo '{"total_count":1,"jobs":[{"id":99,"name":"build","labels":["macos-15"],"conclusion":"cancelled","runner_name":"","steps":[]}]}' |
        jq "$jobs_filter" ;;
    "api repos/test/repo/check-runs/99/annotations")
      jq -n --arg message "$message" '[{annotation_level:"failure",message:$message}]' ;;
    "api $run")
      echo '{"status":"completed","conclusion":"failure","event":"push","path":".github/workflows/ci.yml"}' |
        jq --argjson attempt "$ATTEMPT" ".run_attempt = \$attempt | $run_filter" ;;
    "api --method POST $run/rerun") echo POST ;;
    *) echo "Unexpected: $*" >&2; return 1 ;;
  esac
}
check() {
  local ATTEMPT=$1 expected=$2 jobs_filter=$3 run_filter=$4
  local message="${5-The job was not acquired by Runner of type hosted even after multiple attempts}"
  local output
  output=$(eval "$script")
  if [[ $(grep -cx POST <<< "$output" || true) != "$expected" ]]; then
    echo "FAIL $*: $output" >&2
    exit 1
  fi
}
check 1 1 . .
check 2 1 . .
check 3 0 . .
check 1 0 . '.run_attempt=2'
check 1 0 . '.conclusion="cancelled"'
check 1 1 . '.event="pull_request"'
check 1 1 . '.event="workflow_dispatch"'
check 1 0 . '.event="schedule"'
check 1 0 '.jobs[0].conclusion="failure"' .
check 1 0 '.jobs[0].steps=[{"name":"Сборка"}]' .
check 1 0 '.jobs[0].runner_name="Mac"' .
check 1 0 . . "Cancelled by user"
echo "CI retry checks passed"
