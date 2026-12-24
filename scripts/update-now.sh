#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
	cat <<'EOF'
Usage: scripts/update-now.sh [OPTIONS]

Runs one Overpass diff update cycle inside a running osm-de-srv container.

Options:
  -p, --project NAME       Docker Compose project name (optional)
  -f, --compose-file FILE  Compose file (default: <repo>/compose.yml)
      --service NAME       Compose service name (default: overpass)
      --diff-url URL       Replication base URL passed to the container as
                           OVERPASS_DIFF_URL for this update run
      --with-areas         Regenerate the Overpass area database afterwards
  -h, --help               Show this help and exit

Exit status:
  0  update command completed
  1  service not running, compose or update command failed
  2  invalid command line arguments
EOF
}

PROJECT=""
COMPOSE_FILE=""
SERVICE="overpass"
DIFF_URL_OVERRIDE=""
WITH_AREAS=0

while [[ $# -gt 0 ]]; do
	case "$1" in
	-p | --project)
		[[ $# -ge 2 ]] || {
			echo "error: $1 requires a value" >&2
			exit 2
		}
		PROJECT="$2"
		shift 2
		;;
	--project=*)
		PROJECT="${1#*=}"
		shift
		;;
	-f | --compose-file)
		[[ $# -ge 2 ]] || {
			echo "error: $1 requires a value" >&2
			exit 2
		}
		COMPOSE_FILE="$2"
		shift 2
		;;
	--compose-file=*)
		COMPOSE_FILE="${1#*=}"
		shift
		;;
	--service)
		[[ $# -ge 2 ]] || {
			echo "error: --service requires a value" >&2
			exit 2
		}
		SERVICE="$2"
		shift 2
		;;
	--service=*)
		SERVICE="${1#*=}"
		shift
		;;
	--diff-url)
		[[ $# -ge 2 ]] || {
			echo "error: --diff-url requires a value" >&2
			exit 2
		}
		DIFF_URL_OVERRIDE="$2"
		shift 2
		;;
	--diff-url=*)
		DIFF_URL_OVERRIDE="${1#*=}"
		shift
		;;
	--with-areas)
		WITH_AREAS=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "error: unknown argument: $1" >&2
		usage >&2
		exit 2
		;;
	esac
done

if [[ -z "$SERVICE" ]]; then
	echo "error: --service must not be empty" >&2
	exit 2
fi
if [[ -n "$DIFF_URL_OVERRIDE" ]]; then
	DIFF_URL_OVERRIDE="${DIFF_URL_OVERRIDE%/}/"
fi

if [[ -n "$COMPOSE_FILE" ]]; then
	if [[ ! -f "$COMPOSE_FILE" ]]; then
		echo "error: compose file not found: ${COMPOSE_FILE}" >&2
		exit 1
	fi
elif [[ -f "${REPO_ROOT}/compose.yml" ]]; then
	COMPOSE_FILE="${REPO_ROOT}/compose.yml"
elif [[ -f "./compose.yml" ]]; then
	COMPOSE_FILE="./compose.yml"
fi

COMPOSE_CMD=(docker compose)
if [[ -n "$COMPOSE_FILE" ]]; then
	COMPOSE_CMD+=(-f "$COMPOSE_FILE")
fi
if [[ -n "$PROJECT" ]]; then
	COMPOSE_CMD+=(-p "$PROJECT")
fi

# Verify the service container is running before touching the database.
cid="$("${COMPOSE_CMD[@]}" ps -q --status running "$SERVICE" 2>/dev/null | head -n 1 || true)"
if [[ -z "$cid" ]]; then
	not_running="service '${SERVICE}' is not running"
	if [[ -n "$PROJECT" ]]; then
		not_running+=" in project '${PROJECT}'"
	fi
	echo "error: ${not_running}" >&2
	exit 1
fi

read_container_file() { # container path -> file content or <absent>/<empty>
	local path="$1" out normalized
	if ! out="$("${COMPOSE_CMD[@]}" exec -T -u overpass "$SERVICE" cat "$path" 2>/dev/null)"; then
		out=""
	fi
	normalized="${out//$'\r'/}"
	normalized="${normalized//$'\n'/}"
	if [[ -z "$normalized" ]]; then
		printf '<absent>'
	else
		printf '%s' "$normalized"
	fi
}

before_rid="$(read_container_file /db/replicate_id)"
before_ver="$(read_container_file /db/db/osm_base_version)"

printf 'Service:                         %s%s\n' "$SERVICE" "${PROJECT:+ (project ${PROJECT})}"
printf 'Before update: /db/replicate_id=%s /db/db/osm_base_version=%s\n' "$before_rid" "$before_ver"

update_cmd=("${COMPOSE_CMD[@]}" exec -T -u overpass)
if [[ -n "$DIFF_URL_OVERRIDE" ]]; then
	update_cmd+=(-e "OVERPASS_DIFF_URL=${DIFF_URL_OVERRIDE}")
fi
update_cmd+=("$SERVICE" /app/bin/update_overpass.sh)

printf 'Running update_overpass.sh%s...\n' "${DIFF_URL_OVERRIDE:+ with OVERPASS_DIFF_URL=${DIFF_URL_OVERRIDE}}"
if ! "${update_cmd[@]}"; then
	echo "error: Overpass update command failed" >&2
	exit 1
fi

if [[ "$WITH_AREAS" -eq 1 ]]; then
	echo "Regenerating areas from /db/db/rules/areas.osm3s..."
	if ! "${COMPOSE_CMD[@]}" exec -T -u overpass "$SERVICE" sh -c \
		'/app/bin/osm3s_query --progress --rules --db-dir=/db/db </db/db/rules/areas.osm3s'; then
		echo "error: Overpass area regeneration failed" >&2
		exit 1
	fi
fi

after_rid="$(read_container_file /db/replicate_id)"
after_ver="$(read_container_file /db/db/osm_base_version)"

printf 'After update:  /db/replicate_id=%s /db/db/osm_base_version=%s\n' "$after_rid" "$after_ver"
if [[ "$before_rid" == "$after_rid" && "$before_ver" == "$after_ver" ]]; then
	echo "No database change detected (already up to date or no new diffs)."
else
	echo "Update applied."
fi
exit 0
