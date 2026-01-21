#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STACK_NAME="${STACK_NAME:-counter}"
PORT="${PORT:-80}"
URL_BASE="http://localhost:${PORT}"

N="${N:-5000}"
C="${C:-100}"
WARMUP="${WARMUP:-50}"

APP_IMAGE="${APP_IMAGE:-counter-app:local}"
APP_DOCKERFILE="${APP_DOCKERFILE:-${ROOT_DIR}/Dockerfile}"

OUT_DIR="${OUT_DIR:-${ROOT_DIR}/bench}"
TS="$(date +%Y%m%d-%H%M%S)"
RUN_DIR="${OUT_DIR}/${TS}"
mkdir -p "${RUN_DIR}"

POST_FILE="${RUN_DIR}/post.json"
printf '{}' > "${POST_FILE}"

ab_cmd() {
  if command -v ab >/dev/null 2>&1; then
    ab "$@"
    return 0
  fi
  docker run --rm --network host -v "${RUN_DIR}:${RUN_DIR}" httpd:2.4-alpine ab "$@"
}

wait_http_ready() {
  local url="$1"
  local timeout="${2:-120}"
  local start
  start="$(date +%s)"
  while true; do
    if curl -fsS "${url}" >/dev/null 2>&1; then
      return 0
    fi
    if (( $(date +%s) - start > timeout )); then
      echo "Timeout waiting for ${url}" >&2
      return 1
    fi
    sleep 1
  done
}

swarm_ensure() {
  if docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -qE 'active|pending'; then
    return 0
  fi
  docker swarm init >/dev/null
}

stack_rm_wait() {
  docker stack rm "${STACK_NAME}" >/dev/null 2>&1 || true
  local timeout="${1:-60}"
  local start
  start="$(date +%s)"
  while docker stack services "${STACK_NAME}" >/dev/null 2>&1; do
    if (( $(date +%s) - start > timeout )); then
      break
    fi
    sleep 1
  done
}

deploy_and_bench() {
  local scenario="$1"
  local stack_file="$2"
  local out_file="${RUN_DIR}/${scenario}.ab.txt"
  local url_counter="${URL_BASE}/api/counter"
  local url_inc="${URL_BASE}/api/counter/increment"
  local url_reset="${URL_BASE}/api/counter/reset"

  stack_rm_wait 90
  docker stack deploy -c "${stack_file}" "${STACK_NAME}" >/dev/null
  wait_http_ready "${url_counter}" 180

  curl -fsS -X POST "${url_reset}" >/dev/null 2>&1 || true
  ab_cmd -l -n "${WARMUP}" -c "${C}" -p "${POST_FILE}" -T application/json "${url_inc}" >/dev/null 2>&1 || true
  ab_cmd -l -n "${N}" -c "${C}" -p "${POST_FILE}" -T application/json "${url_inc}" | tee "${out_file}"
}

extract_metric() {
  local file="$1"
  local key="$2"
  grep -E "^${key}:" "${file}" | awk -F': *' '{print $2}' | head -n1
}

main() {
  echo "Run dir: ${RUN_DIR}"
  swarm_ensure

  docker build -t "${APP_IMAGE}" -f "${APP_DOCKERFILE}" "${ROOT_DIR}"

  deploy_and_bench "1app-1redis" "${ROOT_DIR}/deploy/swarm-1app-1redis.yml"
  deploy_and_bench "4app-1redis" "${ROOT_DIR}/deploy/swarm-4app-1redis.yml"
  deploy_and_bench "4app-2redis" "${ROOT_DIR}/deploy/swarm-4app-2redis.yml"

  local summary="${RUN_DIR}/summary.tsv"
  {
    printf "scenario\treq_per_sec\ttime_per_req_ms_mean\n"
    for f in "${RUN_DIR}"/*.ab.txt; do
      local sc
      sc="$(basename "${f}" .ab.txt)"
      local rps
      rps="$(extract_metric "${f}" "Requests per second" | awk '{print $1}')"
      local tpr
      tpr="$(grep -E "^Time per request:" "${f}" | head -n1 | awk '{print $4}')"
      printf "%s\t%s\t%s\n" "${sc}" "${rps:-}" "${tpr:-}"
    done
  } | tee "${summary}"

  stack_rm_wait 90
}

main "$@"

