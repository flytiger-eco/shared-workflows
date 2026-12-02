#!/usr/bin/env bash

# DEADLINE=0 means that no worker has been scheduled; API requests and cancellation
# remain bounded independently of the workload budget.
budget_expired() {
  [ "${DEADLINE:-0}" -gt 0 ] && [ "$(date +%s)" -ge "$DEADLINE" ]
}

budget_remaining() {
  local limit=$1 remaining=$1
  if [ "$DEADLINE" -gt 0 ]; then
    remaining=$((DEADLINE - $(date +%s)))
    [ "$remaining" -le "$limit" ] || remaining=$limit
  fi
  printf '%s\n' "$remaining"
}

budget_start_from_pods() {
  [ "${INPUT_TIMEOUT_SCOPE:-overall}" = execution ] && [ "$DEADLINE" -eq 0 ] || return 0
  local scheduled
  scheduled=$(printf '%s' "$POD_SNAPSHOT" | jq -r '
    [.items[].status.conditions[]? | select(.type == "PodScheduled" and .status == "True") |
     .lastTransitionTime // empty] | min // empty')
  [ -n "$scheduled" ] || return 0
  DEADLINE=$(( $(date -d "$scheduled" +%s) + INPUT_TIMEOUT_MINUTES * 60 ))
  set_output deadline "$DEADLINE"
  echo "Execution budget: ${INPUT_TIMEOUT_MINUTES}min from first worker allocation ${scheduled}; queue time excluded"
}
