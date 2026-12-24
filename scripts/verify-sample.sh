#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
COMPOSE_FILE="${REPO_ROOT}/compose.yml"
UPDATE_SCRIPT="${SCRIPT_DIR}/update-now.sh"
CHECK_SCRIPT="${SCRIPT_DIR}/check-freshness.sh"

usage() {
	cat <<'EOF'
Usage: scripts/verify-sample.sh [OPTIONS]

Runs a real end-to-end verification of osm-de-srv against a small Geofabrik
sample extract in an isolated Docker Compose project:

  a) validates compose.yml with docker compose config
  b) selects a dated Geofabrik extract older than the upstream state.txt
  c) starts an isolated container with OVERPASS_DIFF_URL="" and waits for it
  d) runs known Overpass QL queries over HTTP POST and GET
  e) restarts the container, checks persistence and unchanged timestamp
  f) applies Geofabrik diffs via scripts/update-now.sh and checks T1 > T0
  g) runs scripts/check-freshness.sh and requires exit code 0

Options:
  --region bremen|monaco   Sample region (default: bremen)
  --port PORT              Host port for the test instance (default: 18089)
  --project NAME           Isolated Compose project name
                           (default: osm-de-srv-sample-test)
  --planet-url URL         Explicit planet/extract URL (skips auto-selection)
  --diff-url URL           Explicit replication base URL
  --keep                   Do not remove containers/volumes on exit
  -h, --help               Show this help and exit

The test always uses an isolated Compose project and its own named volumes. It
never touches the default osm-de-srv deployment or alkis-de-srv.
EOF
}

REGION="bremen"
PORT="18089"
PROJECT="osm-de-srv-sample-test"
PLANET_URL_OVERRIDE=""
DIFF_URL_OVERRIDE=""
KEEP=0

while [[ $# -gt 0 ]]; do
	case "$1" in
	--region)
		[[ $# -ge 2 ]] || {
			echo "error: --region requires a value" >&2
			exit 2
		}
		REGION="$2"
		shift 2
		;;
	--region=*)
		REGION="${1#*=}"
		shift
		;;
	--port)
		[[ $# -ge 2 ]] || {
			echo "error: --port requires a value" >&2
			exit 2
		}
		PORT="$2"
		shift 2
		;;
	--port=*)
		PORT="${1#*=}"
		shift
		;;
	--project)
		[[ $# -ge 2 ]] || {
			echo "error: --project requires a value" >&2
			exit 2
		}
		PROJECT="$2"
		shift 2
		;;
	--project=*)
		PROJECT="${1#*=}"
		shift
		;;
	--planet-url)
		[[ $# -ge 2 ]] || {
			echo "error: --planet-url requires a value" >&2
			exit 2
		}
		PLANET_URL_OVERRIDE="$2"
		shift 2
		;;
	--planet-url=*)
		PLANET_URL_OVERRIDE="${1#*=}"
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
	--keep)
		KEEP=1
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

die() {
	printf 'error: %s\n' "$1" >&2
	exit 1
}

stage() {
	printf '\n--- %s ---\n' "$1"
}

# Validate arguments
if [[ -z "$PROJECT" || "$PROJECT" == "osm-de-srv" || "$PROJECT" == *alkis* ]]; then
	echo "error: refusing to use reserved or empty project name '${PROJECT}'" >&2
	exit 2
fi
if ! [[ "$PORT" =~ ^[0-9]+$ ]] || ((PORT < 1 || PORT > 65535)); then
	echo "error: invalid --port '${PORT}' (expected 1-65535)" >&2
	exit 2
fi

case "$REGION" in
bremen)
	GEOFABRIK_PAGE="https://download.geofabrik.de/europe/germany/bremen.html"
	REGION_UPDATES_URL="https://download.geofabrik.de/europe/germany/bremen-updates/"
	REGION_EXTRACT_BASE="https://download.geofabrik.de/europe/germany/bremen"
	SAMPLE_QUERY='[out:json][timeout:25];node["place"="city"]["name"="Bremen"];out body;'
	EXPECT_NAME="Bremen"
	;;
monaco)
	GEOFABRIK_PAGE="https://download.geofabrik.de/europe/monaco.html"
	REGION_UPDATES_URL="https://download.geofabrik.de/europe/monaco-updates/"
	REGION_EXTRACT_BASE="https://download.geofabrik.de/europe/monaco"
	SAMPLE_QUERY='[out:json][timeout:25];node["place"="city"]["name"="Monaco"];out body;'
	EXPECT_NAME="Monaco"
	;;
*)
	echo "error: unsupported --region '${REGION}' (supported: bremen, monaco)" >&2
	exit 2
	;;
esac

for tool in docker curl jq; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		die "required tool not found in PATH: ${tool}"
	fi
done
if ! docker compose version >/dev/null 2>&1; then
	die "docker compose plugin is not available"
fi
if [[ ! -f "$COMPOSE_FILE" ]]; then
	die "compose file not found: ${COMPOSE_FILE}"
fi
if [[ ! -x "$UPDATE_SCRIPT" || ! -x "$CHECK_SCRIPT" ]]; then
	die "helper scripts are missing or not executable in ${SCRIPT_DIR}"
fi

TMP_DIR="$(mktemp -d)"
CLEANUP_ARMED=0
compose_env=()

compose_cmd() {
	env "${compose_env[@]}" docker compose --env-file /dev/null -f "$COMPOSE_FILE" -p "$PROJECT" "$@"
}

# shellcheck disable=SC2329 # invoked via trap
cleanup() {
	local rc=$?
	trap - EXIT INT TERM
	if [[ "$CLEANUP_ARMED" -eq 1 ]]; then
		if [[ "$KEEP" -eq 1 ]]; then
			printf '\nKeeping isolated test project %s (--keep).\n' "$PROJECT"
			printf 'Access: http://127.0.0.1:%s\n' "$PORT"
			printf 'Remove with: docker compose -f %q -p %q down -v --remove-orphans\n' "$COMPOSE_FILE" "$PROJECT"
		else
			printf '\nCleaning up isolated test project %s (containers and volumes)...\n' "$PROJECT"
			compose_cmd down -v --remove-orphans >/dev/null 2>&1 || true
		fi
	fi
	rm -rf "$TMP_DIR"
	exit "$rc"
}
trap cleanup EXIT INT TERM

parse_state_file() {
	local file="$1"
	PARSED_STATE_TS="$(sed -n 's/^timestamp=//p' "$file" | head -n 1 | tr -d '\r' | sed 's/\\:/:/g')"
	PARSED_STATE_SEQ="$(sed -n 's/^sequenceNumber=//p' "$file" | head -n 1 | tr -d '\r')"
}

select_dated_extract() {
	local diff_url="$1"
	local state_url="${diff_url}/state.txt"
	local state_file="$TMP_DIR/state.txt"
	local page_file="$TMP_DIR/region.html"
	local upstream_date href fname date_code date_iso
	local -a extracts=() eligible=()

	if ! curl -fsSL --max-time 30 -o "$state_file" "$state_url"; then
		die "could not fetch upstream state ${state_url}"
	fi
	parse_state_file "$state_file"
	if [[ -z "$PARSED_STATE_TS" ]]; then
		die "upstream state ${state_url} has no timestamp line"
	fi
	upstream_date="${PARSED_STATE_TS%%T*}"
	if ! [[ "$upstream_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
		die "unexpected upstream state timestamp format: '${PARSED_STATE_TS}'"
	fi
	if ! curl -fsSL --max-time 30 -o "$page_file" "$GEOFABRIK_PAGE"; then
		die "could not fetch region index ${GEOFABRIK_PAGE}"
	fi

	mapfile -t extracts < <(
		grep -oE 'href="[^"]*-[0-9]{6}\.osm\.pbf"' "$page_file" |
			sed -E 's/^href="(.*)"$/\1/' |
			grep -E "/?${REGION}-[0-9]{6}\.osm\.pbf$" |
			sort -u
	)

	for href in "${extracts[@]}"; do
		fname="${href##*/}"
		date_code="${fname#"${REGION}"-}"
		date_code="${date_code%.osm.pbf}"
		date_iso="20${date_code:0:2}-${date_code:2:2}-${date_code:4:2}"
		if [[ "$date_iso" < "$upstream_date" ]]; then
			case "$href" in
			http*) eligible+=("$href") ;;
			/*) eligible+=("https://download.geofabrik.de${href}") ;;
			*) eligible+=("${REGION_EXTRACT_BASE}/${href}") ;;
			esac
		fi
	done

	if [[ ${#eligible[@]} -eq 0 ]]; then
		die "no dated extract for '${REGION}' older than upstream state ${PARSED_STATE_TS} on ${GEOFABRIK_PAGE}; pass --planet-url explicitly"
	fi
	if [[ ${#eligible[@]} -ge 2 ]]; then
		PLANET_URL="${eligible[${#eligible[@]}-2]}"
	else
		PLANET_URL="${eligible[0]}"
	fi
}

# Resolve sample URLs first so compose validation sees the real environment.
EFFECTIVE_DIFF_URL="${DIFF_URL_OVERRIDE:-$REGION_UPDATES_URL}"
EFFECTIVE_DIFF_URL="${EFFECTIVE_DIFF_URL%/}"

stage "b) Selecting sample extract for region '${REGION}'"
if [[ -n "$PLANET_URL_OVERRIDE" ]]; then
	PLANET_URL="$PLANET_URL_OVERRIDE"
	printf 'Using planet URL override: %s\n' "$PLANET_URL"
else
	select_dated_extract "$EFFECTIVE_DIFF_URL"
	printf 'Upstream state: %s (sequence %s)\n' "$PARSED_STATE_TS" "${PARSED_STATE_SEQ:-n/a}"
	printf 'Selected dated extract: %s\n' "$PLANET_URL"
fi
printf 'Replication URL: %s\n' "$EFFECTIVE_DIFF_URL"

compose_env=(
	"COMPOSE_PROJECT_NAME=${PROJECT}"
	"OVERPASS_BIND_HOST=127.0.0.1"
	"OVERPASS_PORT=${PORT}"
	"OVERPASS_PLANET_URL=${PLANET_URL}"
	"OVERPASS_DIFF_URL="
	"OVERPASS_USE_AREAS=true"
	"OVERPASS_UPDATE_SLEEP=3600"
	"OVERPASS_STOP_AFTER_INIT=false"
	"OVERPASS_ALLOW_DUPLICATE_QUERIES=yes"
	"OVERPASS_META=yes"
	"OVERPASS_RULES_LOAD=10"
	"OVERPASS_MODE=init"
)
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE="overpass"

stage "a) Validating Compose configuration (${COMPOSE_FILE})"
if ! compose_cmd config -q; then
	die "docker compose config validation failed"
fi
printf 'Compose configuration is valid (project %s).\n' "$PROJECT"

wait_ready() { # max_seconds
	local max_seconds="$1"
	local start now deadline last_report code_s code_q cid state
	start="$(date +%s)"
	deadline=$((start + max_seconds))
	last_report="$start"
	while true; do
		cid="$(compose_cmd ps -a -q "$SERVICE" 2>/dev/null | head -n 1 || true)"
		if [[ -n "$cid" ]]; then
			state="$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || true)"
			if [[ "$state" == "exited" || "$state" == "dead" ]]; then
				printf 'error: container %s stopped unexpectedly (state=%s)\n' "$cid" "$state" >&2
				compose_cmd logs --tail=40 "$SERVICE" >&2 || true
				return 1
			fi
		fi
		code_s="$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "${BASE_URL}/api/status" 2>/dev/null || true)"
		code_q="$(curl -sS --max-time 10 -o "$TMP_DIR/ready_interp.json" -w '%{http_code}' -X POST \
			--data-urlencode 'data=[out:json][timeout:10];node(1);out ids;' \
			"${BASE_URL}/api/interpreter" 2>/dev/null || true)"
		[[ -n "$code_s" ]] || code_s="000"
		[[ -n "$code_q" ]] || code_q="000"
		if [[ "$code_s" == "200" && "$code_q" == "200" ]] &&
			jq -e '.generator | type == "string" and contains("Overpass")' "$TMP_DIR/ready_interp.json" >/dev/null 2>&1; then
			printf 'Service ready after %ss.\n' "$(( $(date +%s) - start ))"
			return 0
		fi
		now="$(date +%s)"
		if ((now >= deadline)); then
			printf 'error: timed out after %ss waiting for %s (status=%s, interpreter=%s)\n' \
				"$max_seconds" "$BASE_URL" "$code_s" "$code_q" >&2
			compose_cmd logs --tail=40 "$SERVICE" >&2 || true
			return 1
		fi
		if ((now - last_report >= 10)); then
			printf '  waiting for Overpass... %ss elapsed (status=%s, interpreter=%s)\n' \
				"$((now - start))" "$code_s" "$code_q"
			last_report="$now"
		fi
		sleep 2
	done
}

check_query() { # method label
	local method="$1" label="$2"
	local out="$TMP_DIR/query_${method}.json"
	local code
	if [[ "$method" == "POST" ]]; then
		code="$(curl -sS --max-time 60 -o "$out" -w '%{http_code}' -X POST \
			--data-urlencode "data=${SAMPLE_QUERY}" \
			"${BASE_URL}/api/interpreter" 2>/dev/null || true)"
	else
		code="$(curl -sS --max-time 60 -o "$out" -w '%{http_code}' -G \
			--data-urlencode "data=${SAMPLE_QUERY}" \
			"${BASE_URL}/api/interpreter" 2>/dev/null || true)"
	fi
	[[ -n "$code" ]] || code="000"
	if [[ "$code" != "200" ]]; then
		die "${label} query (${method}) returned HTTP ${code}"
	fi
	if ! jq -e --arg name "$EXPECT_NAME" '
		(.generator | type == "string" and contains("Overpass"))
		and ([.elements[]? | select(.tags.name == $name and .tags.place == "city")] | length > 0)
	' "$out" >/dev/null 2>&1; then
		die "${label} query (${method}) response lacked Overpass generator or matching ${EXPECT_NAME} city node"
	fi
	QUERY_TS="$(jq -r '.osm3s.timestamp_osm_base // empty' "$out")"
	if [[ -z "$QUERY_TS" ]]; then
		die "${label} query (${method}) response is missing .osm3s.timestamp_osm_base"
	fi
	QUERY_MATCHES="$(jq -r '.elements | length' "$out")"
	QUERY_GENERATOR="$(jq -r '.generator' "$out")"
	printf '  %s [%s]: HTTP 200, matches=%s, generator=%s, timestamp_osm_base=%s\n' \
		"$label" "$method" "$QUERY_MATCHES" "$QUERY_GENERATOR" "$QUERY_TS"
}

poll_update_timestamp() { # t0_epoch max_seconds
	local t0_epoch="$1" max_seconds="$2"
	local deadline now code ts ts_epoch api_raw api_epoch
	deadline=$(( $(date +%s) + max_seconds ))
	while true; do
		code="$(curl -sS --max-time 10 -o "$TMP_DIR/update_meta.json" -w '%{http_code}' -X POST \
			--data-urlencode 'data=[out:json][timeout:10];node(1);out ids;' \
			"${BASE_URL}/api/interpreter" 2>/dev/null || true)"
		[[ -n "$code" ]] || code="000"
		api_raw="$(curl -sS --max-time 10 "${BASE_URL}/api/timestamp" 2>/dev/null | tr -d '\r\n' || true)"
		ts=""
		if [[ "$code" == "200" ]]; then
			ts="$(jq -r '.osm3s.timestamp_osm_base // empty' "$TMP_DIR/update_meta.json" 2>/dev/null || true)"
		fi
		if [[ -n "$ts" ]] && ts_epoch="$(date -u -d "$ts" +%s 2>/dev/null)" &&
			[[ "$ts_epoch" -gt "$t0_epoch" ]]; then
			if [[ -n "$api_raw" ]] && api_epoch="$(date -u -d "$api_raw" +%s 2>/dev/null)" &&
				[[ "$api_epoch" -gt "$t0_epoch" ]]; then
				T1_TS="$ts"
				T1_API_TS="$api_raw"
				return 0
			fi
		fi
		now="$(date +%s)"
		if ((now >= deadline)); then
			printf 'error: timestamp did not advance past T0 within %ss (interpreter=%s, /api/timestamp=%s)\n' \
				"$max_seconds" "${ts:-none}" "${api_raw:-none}" >&2
			return 1
		fi
		sleep 2
	done
}

CLEANUP_ARMED=1

stage "c) Starting isolated Overpass container (project ${PROJECT}, port ${PORT})"
if ! compose_cmd up -d; then
	die "docker compose up failed"
fi
printf 'Container started; waiting for status and interpreter endpoints...\n'
wait_ready 600 || die "Overpass did not become healthy"
if ! compose_cmd exec -T -u overpass "$SERVICE" sh -c 'test -f /db/init_done'; then
	die "/db/init_done missing after initial import"
fi
printf '/db/init_done present (initial import complete).\n'

stage "d) Running Overpass QL sample queries (Bremen/Monaco landmark)"
check_query POST "Sample query"
T0="$QUERY_TS"
T0_EPOCH="$(date -u -d "$T0" +%s)"
check_query GET "Sample query"
if [[ "$QUERY_TS" != "$T0" ]]; then
	die "GET and POST returned different timestamps (${QUERY_TS} vs ${T0})"
fi
printf 'T0 = %s (POST and GET agree).\n' "$T0"

stage "e) Restarting container and verifying persistent state"
restart_start="$(date +%s)"
compose_cmd restart "$SERVICE" || die "docker compose restart failed"
wait_ready 180 || die "Overpass did not become healthy after restart"
printf 'Restart ready after %ss.\n' "$(( $(date +%s) - restart_start ))"
if ! compose_cmd exec -T -u overpass "$SERVICE" sh -c 'test -f /db/init_done'; then
	die "/db/init_done missing after restart"
fi
printf '/db/init_done still present (no re-import).\n'
check_query POST "Sample query after restart"
if [[ "$QUERY_TS" != "$T0" ]]; then
	die "timestamp changed across restart: ${QUERY_TS} != ${T0}"
fi
printf 'Timestamp unchanged across restart (T0 = %s).\n' "$T0"

stage "f) Applying Geofabrik diffs via update-now.sh"
if ! "$UPDATE_SCRIPT" --project "$PROJECT" --compose-file "$COMPOSE_FILE" --diff-url "$EFFECTIVE_DIFF_URL"; then
	die "update-now.sh failed"
fi
if ! compose_cmd exec -T -u overpass "$SERVICE" sh -c 'test -s /db/replicate_id'; then
	die "/db/replicate_id missing or empty after update"
fi
rid_after="$(compose_cmd exec -T -u overpass "$SERVICE" cat /db/replicate_id | tr -d '\r\n')"
printf '/db/replicate_id=%s\n' "$rid_after"
printf 'Waiting for /api/interpreter and /api/timestamp to advance past T0=%s...\n' "$T0"
poll_update_timestamp "$T0_EPOCH" 60 || die "timestamp did not advance after applying diffs"
T1="$T1_TS"
printf 'T1 = %s (/api/timestamp: %s), strictly newer than T0 = %s.\n' "$T1" "$T1_API_TS" "$T0"
check_query POST "Sample query after update"
T1_QUERY_EPOCH="$(date -u -d "$QUERY_TS" +%s)"
if ((T1_QUERY_EPOCH <= T0_EPOCH)); then
	die "sample query timestamp after update (${QUERY_TS}) is not newer than T0 (${T0})"
fi

stage "g) Running check-freshness.sh"
if ! "$CHECK_SCRIPT" --url "$BASE_URL" --diff-url "$EFFECTIVE_DIFF_URL"; then
	die "check-freshness.sh reported stale or unhealthy service"
fi

printf '\nAll verification stages passed for region %s (T0=%s -> T1=%s).\n' "$REGION" "$T0" "$T1"
exit 0
