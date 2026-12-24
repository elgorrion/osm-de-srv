#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
	cat <<'EOF'
Usage: scripts/check-freshness.sh [OPTIONS]

Checks that a running Overpass API instance is healthy and that its OSM data
base is fresh.

Options:
  --url URL             Overpass base URL
                        (default: http://${OVERPASS_BIND_HOST:-127.0.0.1}:${OVERPASS_PORT:-8081})
  --diff-url URL        Upstream replication base URL containing state.txt
                        (default: OVERPASS_DIFF_URL from environment/.env)
  --max-lag-hours N     Maximum allowed lag in hours (default: 48)
  --json                Print a machine-readable JSON report
  -h, --help            Show this help and exit

Exit status:
  0  healthy and within the lag threshold
  1  unreachable, missing timestamp, invalid upstream state, or lag exceeded
  2  invalid command line arguments

Variables from the repository .env file are used as defaults when not already
set in the environment. Command line flags override both.
EOF
}

# Load KEY=VALUE lines from .env as defaults without executing shell code.
load_env_defaults() {
	local env_file="$1" line key val
	[[ -f "$env_file" ]] || return 0
	while IFS= read -r line || [[ -n "$line" ]]; do
		line="${line%$'\r'}"
		[[ "$line" =~ ^[[:space:]]*$ ]] && continue
		[[ "$line" =~ ^[[:space:]]*# ]] && continue
		[[ "$line" == *=* ]] || continue
		key="${line%%=*}"
		val="${line#*=}"
		key="${key#"${key%%[![:space:]]*}"}"
		key="${key%"${key##*[![:space:]]}"}"
		[[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
		if [[ ${#val} -ge 2 ]]; then
			if [[ "$val" == \"*\" && "$val" == *\" ]] || [[ "$val" == \'*\' && "$val" == *\' ]]; then
				val="${val:1:${#val}-2}"
			fi
		fi
		if [[ -z "${!key:-}" ]]; then
			export "${key}=${val}"
		fi
	done <"$env_file"
}

load_env_defaults "${REPO_ROOT}/.env"

URL="http://${OVERPASS_BIND_HOST:-127.0.0.1}:${OVERPASS_PORT:-8081}"
DIFF_URL="${OVERPASS_DIFF_URL:-}"
MAX_LAG_HOURS="48"
JSON=0

while [[ $# -gt 0 ]]; do
	case "$1" in
	--url)
		[[ $# -ge 2 ]] || {
			echo "error: --url requires a value" >&2
			exit 2
		}
		URL="$2"
		shift 2
		;;
	--url=*)
		URL="${1#*=}"
		shift
		;;
	--diff-url)
		[[ $# -ge 2 ]] || {
			echo "error: --diff-url requires a value" >&2
			exit 2
		}
		DIFF_URL="$2"
		shift 2
		;;
	--diff-url=*)
		DIFF_URL="${1#*=}"
		shift
		;;
	--max-lag-hours)
		[[ $# -ge 2 ]] || {
			echo "error: --max-lag-hours requires a value" >&2
			exit 2
		}
		MAX_LAG_HOURS="$2"
		shift 2
		;;
	--max-lag-hours=*)
		MAX_LAG_HOURS="${1#*=}"
		shift
		;;
	--json)
		JSON=1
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

if [[ -z "$URL" ]]; then
	echo "error: --url must not be empty" >&2
	exit 2
fi
if ! [[ "$MAX_LAG_HOURS" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
	echo "error: --max-lag-hours must be a non-negative number, got '${MAX_LAG_HOURS}'" >&2
	exit 2
fi

URL="${URL%/}"
DIFF_URL="${DIFF_URL%/}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
	local msg="$1"
	if [[ "$JSON" -eq 1 ]]; then
		jq -n --arg url "$URL" --arg error "$msg" '{ok: false, url: $url, errors: [$error]}'
	else
		printf 'Freshness check FAILED: %s\n' "$msg" >&2
	fi
	exit 1
}

fetch() { # url outfile -> HTTP status code
	local url="$1" out="$2" code
	code="$(curl -sSL --max-time 20 -o "$out" -w '%{http_code}' "$url" 2>"${TMP_DIR}/curl.err")" || true
	if [[ -z "$code" ]]; then
		code="000"
	fi
	printf '%s' "$code"
}

curl_error_detail() {
	if [[ -s "${TMP_DIR}/curl.err" ]]; then
		tr '\n' ' ' <"${TMP_DIR}/curl.err"
	fi
}

to_epoch() { # isoTimestamp -> seconds since epoch
	date -u -d "$1" +%s 2>/dev/null
}

exceeds_threshold() { # value threshold -> exit 0 when value > threshold
	awk -v v="$1" -v m="$2" 'BEGIN { exit !(v > m) }'
}

# 1. Health endpoint
status_code="$(fetch "${URL}/api/status" "${TMP_DIR}/status.txt")"
if [[ "$status_code" != "200" || ! -s "${TMP_DIR}/status.txt" ]]; then
	fail "status endpoint ${URL}/api/status returned HTTP ${status_code} ($(curl_error_detail))"
fi

# 2. API timestamp endpoint
timestamp_code="$(fetch "${URL}/api/timestamp" "${TMP_DIR}/timestamp.txt")"
if [[ "$timestamp_code" != "200" ]]; then
	fail "timestamp endpoint ${URL}/api/timestamp returned HTTP ${timestamp_code} ($(curl_error_detail))"
fi
api_timestamp="$(tr -d '\r\n' <"${TMP_DIR}/timestamp.txt")"
if [[ -z "$api_timestamp" ]]; then
	fail "timestamp endpoint ${URL}/api/timestamp returned an empty body"
fi
if ! to_epoch "$api_timestamp" >/dev/null; then
	fail "timestamp endpoint returned an invalid timestamp: '${api_timestamp}'"
fi

# 3. Interpreter metadata (data base and areas timestamps)
meta_query='[out:json][timeout:10];node(1);out ids;'
interp_code="$(curl -sS --max-time 30 -o "${TMP_DIR}/interpreter.json" -w '%{http_code}' \
	-X POST --data-urlencode "data=${meta_query}" "${URL}/api/interpreter" 2>"${TMP_DIR}/curl.err")" || true
if [[ -z "$interp_code" ]]; then
	interp_code="000"
fi
if [[ "$interp_code" != "200" ]]; then
	fail "interpreter endpoint ${URL}/api/interpreter returned HTTP ${interp_code} ($(curl_error_detail))"
fi
if ! jq -e . "${TMP_DIR}/interpreter.json" >/dev/null 2>&1; then
	fail "interpreter endpoint returned invalid JSON"
fi

ts_base="$(jq -r '.osm3s.timestamp_osm_base // empty' "${TMP_DIR}/interpreter.json")"
ts_areas="$(jq -r '.osm3s.timestamp_areas_base // empty' "${TMP_DIR}/interpreter.json")"
if [[ -z "$ts_base" ]]; then
	fail "interpreter response is missing .osm3s.timestamp_osm_base"
fi
if ! base_epoch="$(to_epoch "$ts_base")"; then
	fail "osm3s.timestamp_osm_base is not a valid timestamp: '${ts_base}'"
fi

# 4. Optional upstream state.txt comparison
now_epoch="$(date -u +%s)"
local_age_hours="$(awk -v now="$now_epoch" -v base="$base_epoch" 'BEGIN { printf "%.2f", (now - base) / 3600 }')"
upstream_ts=""
upstream_seq=""
lag_hours=""
upstream_age_hours=""

if [[ -n "$DIFF_URL" ]]; then
	state_url="${DIFF_URL}/state.txt"
	state_code="$(fetch "$state_url" "${TMP_DIR}/state.txt")"
	if [[ "$state_code" != "200" || ! -s "${TMP_DIR}/state.txt" ]]; then
		fail "could not fetch upstream state ${state_url}: HTTP ${state_code} ($(curl_error_detail))"
	fi
	upstream_ts="$(sed -n 's/^timestamp=//p' "${TMP_DIR}/state.txt" | head -n 1 | tr -d '\r' | sed 's/\\:/:/g')"
	upstream_seq="$(sed -n 's/^sequenceNumber=//p' "${TMP_DIR}/state.txt" | head -n 1 | tr -d '\r')"
	if [[ -z "$upstream_ts" ]]; then
		fail "upstream state ${state_url} has no timestamp line"
	fi
	if ! upstream_epoch="$(to_epoch "$upstream_ts")"; then
		fail "upstream state timestamp is not valid: '${upstream_ts}'"
	fi
	lag_hours="$(awk -v up="$upstream_epoch" -v base="$base_epoch" 'BEGIN { printf "%.2f", (up - base) / 3600 }')"
	upstream_age_hours="$(awk -v now="$now_epoch" -v up="$upstream_epoch" 'BEGIN { printf "%.2f", (now - up) / 3600 }')"

	if exceeds_threshold "$lag_hours" "$MAX_LAG_HOURS"; then
		fail "local data lags upstream by ${lag_hours} h (threshold ${MAX_LAG_HOURS} h; local=${ts_base}, upstream=${upstream_ts})"
	fi
else
	if exceeds_threshold "$local_age_hours" "$MAX_LAG_HOURS"; then
		fail "local data is ${local_age_hours} h old (threshold ${MAX_LAG_HOURS} h; local=${ts_base})"
	fi
fi

# 5. Report
if [[ "$JSON" -eq 1 ]]; then
	if [[ -n "$lag_hours" ]]; then
		lag_json="$lag_hours"
		upstream_age_json="$upstream_age_hours"
	else
		lag_json="null"
		upstream_age_json="null"
	fi
	jq -n \
		--arg url "$URL" \
		--arg api_timestamp "$api_timestamp" \
		--arg timestamp_osm_base "$ts_base" \
		--arg timestamp_areas_base "$ts_areas" \
		--arg diff_url "$DIFF_URL" \
		--arg upstream_timestamp "$upstream_ts" \
		--arg upstream_sequence "$upstream_seq" \
		--argjson lag_hours "$lag_json" \
		--argjson local_age_hours "$local_age_hours" \
		--argjson upstream_age_hours "$upstream_age_json" \
		--argjson max_lag_hours "$MAX_LAG_HOURS" \
		'{
			ok: true,
			url: $url,
			status_ok: true,
			api_timestamp: $api_timestamp,
			timestamp_osm_base: $timestamp_osm_base,
			timestamp_areas_base: (if $timestamp_areas_base == "" then null else $timestamp_areas_base end),
			diff_url: (if $diff_url == "" then null else $diff_url end),
			upstream_timestamp: (if $upstream_timestamp == "" then null else $upstream_timestamp end),
			upstream_sequence: (if $upstream_sequence == "" then null else ($upstream_sequence | tonumber? // $upstream_sequence) end),
			lag_hours: $lag_hours,
			local_age_hours: $local_age_hours,
			upstream_age_hours: $upstream_age_hours,
			max_lag_hours: $max_lag_hours
		}'
else
	printf 'Overpass freshness check\n'
	printf '  URL:                     %s\n' "$URL"
	printf '  Status endpoint:         ok (HTTP 200)\n'
	printf '  API timestamp:           %s\n' "$api_timestamp"
	printf '  Data base timestamp:     %s\n' "$ts_base"
	printf '  Areas timestamp:         %s\n' "${ts_areas:-n/a}"
	if [[ -n "$DIFF_URL" ]]; then
		printf '  Upstream diff URL:       %s\n' "$DIFF_URL"
		printf '  Upstream state:          %s (sequence %s)\n' "$upstream_ts" "${upstream_seq:-n/a}"
		printf '  Lag behind upstream:     %s h (threshold %s h)\n' "$lag_hours" "$MAX_LAG_HOURS"
		printf '  Upstream state age:      %s h\n' "$upstream_age_hours"
		printf '  Local data age:          %s h\n' "$local_age_hours"
	else
		printf '  Upstream diff URL:       not configured\n'
		printf '  Local data age:          %s h (threshold %s h)\n' "$local_age_hours" "$MAX_LAG_HOURS"
	fi
	printf 'Result: OK\n'
fi
exit 0
