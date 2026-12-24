# Operations guide

This guide covers deployment, monitoring, updates, client configuration, and maintenance for `osm-de-srv`.

## Architecture and isolation from `alkis-de-srv`

`osm-de-srv` runs a single `overpass` service based on `wiktorn/overpass-api:v0.7.62.11` (Overpass API `0.7.62.11`, nginx `1.31-otel`, `osmium` `1.18.0`, `pyosmium-get-changes`, `jq`, and `curl`).

It is isolated from `alkis-de-srv`:

| Aspect | `osm-de-srv` | `alkis-de-srv` |
| --- | --- | --- |
| Default HTTP port | `127.0.0.1:8081` (container port `80`) | `8080` |
| PostgreSQL port | Not used | `5432` |
| Storage | Named Docker volume `overpass_db` mounted at `/db` | Separate volumes |
| Network | Dedicated Compose bridge network (`DOCKER_NETWORK_MTU`, default `1500`) | Separate network |

The initial version excludes PostGIS imports and shared gateway management. If you later expose the service beyond localhost, set `OVERPASS_BIND_HOST` or place it behind an external reverse proxy managed outside this repository.

## Sizing and prerequisites for Germany

The default data sources point to Geofabrik:

- Extract: `https://download.geofabrik.de/europe/germany-latest.osm.pbf` (~4.9 GB; redirects to `europe/germany/germany-latest.osm.pbf`).
- Diff updates: `https://download.geofabrik.de/europe/germany-updates/` (daily diffs with `state.txt`).

Recommended host resources for the initial nationwide Germany import:

- **Disk:** 40–60 GB+ free on the Docker volume filesystem. During `OVERPASS_MODE=init`, the volume temporarily holds the downloaded extract, the converted `.osm.bz2` file, the indexed Overpass database under `/db/db`, and area files (`areas.bin`). The downloaded `/db/planet.osm.bz2` is removed after `/db/init_done` is written.
- **CPU and RAM:** Fast local SSD/NVMe storage matters most for import speed; avoid network filesystems for `overpass_db`.
- **Time:** Expect a multi-hour initial import covering download, PBF→BZ2 conversion, `init_osm3s.sh`, initial catch-up diffs, and area generation (`OVERPASS_USE_AREAS=true`).

## Initial setup

```bash
cp .env.example .env
docker compose config
docker compose up -d
```

What happens on first start when `/db/init_done` does not exist:

1. The entrypoint downloads `OVERPASS_PLANET_URL` to `/db/planet.osm.bz2`. (It also accepts `file:///` URLs for locally prepared extracts and retries HTTP `429` responses every 5 minutes.)
2. If `OVERPASS_PLANET_PREPROCESS` is set, it runs the command before indexing. The default command checks the first three bytes for the bzip2 magic header (`BZh`); if missing (as with `.osm.pbf`), it renames the file to `/db/planet.osm.pbf`, converts it via `osmium cat` to `/db/planet.osm.bz2`, and removes the temporary `.osm.pbf`.
3. `init_osm3s.sh` initializes `/db/db` using `OVERPASS_META`, `OVERPASS_COMPRESSION`, and `OVERPASS_FLUSH_SIZE`, tagged with the extract's `data.timestamp.last`.
4. Rules are copied to `/db/db/rules`, and `/app/bin/update_overpass.sh -D "${VERSION}"` catches up against `OVERPASS_DIFF_URL` (skipped when `OVERPASS_DIFF_URL` is empty).
5. When `OVERPASS_USE_AREAS=true`, `osm3s_query` builds the initial areas database (applying `OVERPASS_SPACE` as `element-limit` if set).
6. `/db/init_done` is created, `/db/planet.osm.bz2` is deleted, and file ownership is set to `overpass:overpass`.
7. When `OVERPASS_STOP_AFTER_INIT=false`, nginx config is rendered and `supervisord` starts `overpass_dispatch`, `nginx`, `fcgiwrap`, `update_overpass`, plus `dispatcher_areas` and `areas_rules` when areas are enabled.

On subsequent container restarts, `/db/init_done` is already present, so the entrypoint skips initialization and starts serving immediately.

### Optional host-side PBF-to-BZ2 preconversion

To keep conversion CPU/I/O outside container startup or to resume cleanly from a pre-staged file, convert on the host before starting:

```bash
mkdir -p extracts
curl -L -o extracts/germany-latest.osm.pbf \
  https://download.geofabrik.de/europe/germany-latest.osm.pbf
osmium cat -o extracts/germany-latest.osm.bz2 extracts/germany-latest.osm.pbf
```

The default `OVERPASS_PLANET_PREPROCESS` check detects the `BZh` header and skips re-conversion automatically. You can also set `OVERPASS_PLANET_PREPROCESS=` (empty) when feeding a `.osm.bz2` file directly. To pass the host-side file into the container during initialization, add a temporary read-only bind mount (for example `./extracts:/extracts:ro` in a Compose override file) and set `OVERPASS_PLANET_URL=file:///extracts/germany-latest.osm.bz2`. `extracts/` and `*.osm.*` are ignored by `.gitignore`.

## Healthcheck behavior

`compose.yml` runs `/app/docker-healthcheck.sh` with `interval: 30s`, `timeout: 15s`, `retries: 5`, and `start_period: 60s`.

- **During the initial Germany import**, nginx and the dispatcher are not running yet, so Docker reports the container as `starting` and then `unhealthy`. This is expected until `/db/init_done` appears and `supervisord` starts. Monitor progress with `docker compose logs -f overpass`.
- **After initialization**, the healthcheck queries `http://localhost/api/interpreter` and verifies the JSON `generator` field contains `Overpass`.
- Because `OVERPASS_ALLOW_DUPLICATE_QUERIES=yes` is the default, the healthcheck deterministically queries `node(1)` rather than picking a random node ID.
- If you override `OVERPASS_HEALTHCHECK`, keep it non-destructive; leaving it commented out in `.env` uses the image's default check.

## Configuration reference

| Variable | Default | Notes |
| --- | --- | --- |
| `OVERPASS_IMAGE` | `wiktorn/overpass-api:v0.7.62.11` | Pinned upstream image |
| `OVERPASS_BIND_HOST` | `127.0.0.1` | Host bind address |
| `OVERPASS_PORT` | `8081` | Host port mapped to container port `80` |
| `DOCKER_NETWORK_MTU` | `1500` | Bridge network MTU (matches `alkis-de-srv`) |
| `OVERPASS_MODE` | `init` | Initializes `/db/db` from `OVERPASS_PLANET_URL` |
| `OVERPASS_META` | `yes` | Stores object metadata (`yes`, `no`, or `attic`) |
| `OVERPASS_PLANET_URL` | `https://download.geofabrik.de/europe/germany-latest.osm.pbf` | Initial extract URL |
| `OVERPASS_DIFF_URL` | `https://download.geofabrik.de/europe/germany-updates/` | Diff source; set empty (`""`) to disable updates |
| `OVERPASS_PLANET_PREPROCESS` | Safe `BZh` check + `osmium cat` | Skips conversion if already bzip2; set empty to disable |
| `OVERPASS_COMPRESSION` | `gz` | Overpass database compression method |
| `OVERPASS_FLUSH_SIZE` | `16` | Flush size passed to init and update tools |
| `OVERPASS_UPDATE_SLEEP` | `3600` | Seconds between automatic update loop checks |
| `OVERPASS_USE_AREAS` | `true` | Generates and maintains area rules for `area[...]` queries |
| `OVERPASS_RULES_LOAD` | `10` | Area rule update load target passed to `rules_loop.sh` |
| `OVERPASS_STOP_AFTER_INIT` | `false` | Keeps the container running after init |
| `OVERPASS_ALLOW_DUPLICATE_QUERIES` | `yes` | Permits repeated QGIS/QuickOSM queries and deterministic healthcheck |
| `OVERPASS_FASTCGI_PROCESSES` | `4` | `fcgiwrap` worker count |
| `OVERPASS_MAX_TIMEOUT` | `1000s` | nginx request timeout limit |
| `OVERPASS_MAX_SIZE` | `1M` | nginx max request body size |
| `OVERPASS_RATE_LIMIT` | *(unset)* | Optional dispatcher `--rate-limit` (commented out in `.env.example`) |
| `OVERPASS_TIME` | *(unset)* | Optional dispatcher `--time` (commented out in `.env.example`) |
| `OVERPASS_SPACE` | *(unset)* | Optional dispatcher `--space` (also sets area `element-limit` during init) |
| `OVERPASS_SOCKET_DIR` | *(unset)* | Optional dispatcher `--socket-dir`; keep unset (do not set `""`, as Overpass `0.7.62.11` treats empty `OVERPASS_SOCKET_DIR` as `/`) |
| `OVERPASS_HEALTHCHECK` | *(unset)* | Optional override for `/app/docker-healthcheck.sh` |
| `OVERPASS_DIFF_PREPROCESS` | *(unset)* | Optional command run before applying diffs |

To verify overrides (for example, an alternate port with updates disabled):

```bash
OVERPASS_PORT=18089 OVERPASS_DIFF_URL="" docker compose config
```

`OVERPASS_DIFF_URL` and `OVERPASS_PLANET_PREPROCESS` use unset-only Compose defaults (`${VAR-default}`), so explicitly setting them to `""` disables updates or preprocessing instead of falling back to the default.

## Updates and freshness monitoring

### Automatic updates

The `update_overpass` supervisor program runs `/app/bin/update_overpass_loop.sh`, which waits for the dispatcher and invokes `/app/bin/update_overpass.sh` whenever `OVERPASS_DIFF_URL` is non-empty, then sleeps for `OVERPASS_UPDATE_SLEEP` seconds (default `3600`).

Because Geofabrik publishes daily diffs for Germany at `https://download.geofabrik.de/europe/germany-updates/`, polling hourly picks up each new daily diff promptly without overloading Geofabrik.

### Manual updates

Trigger an immediate incremental update inside the running `overpass` container:

```bash
scripts/update-now.sh
```

Supported flags: `--diff-url`, `--with-areas`, and `-p`/`--project` (for targeting a non-default Compose project).

### Freshness checks and endpoints

Run the freshness checker to inspect endpoint availability, local `osm_base` and `areas` timestamps, and lag against upstream `OVERPASS_DIFF_URL/state.txt`:

```bash
scripts/check-freshness.sh
```

Supported flags: `--url`, `--diff-url`, `--max-lag-hours`, and `--json`.

HTTP endpoints exposed by nginx on container port `80` (default host `http://127.0.0.1:8081`):

- `/api/interpreter` — Overpass QL execution (GET and POST).
- `/api/timestamp` — Current `osm_base` data timestamp.
- `/api/status` — Dispatcher status, running queries, and timestamps.
- `/api/kill_my_queries` — Terminates active queries from the caller's IP.

## Sample functional verification

`scripts/verify-sample.sh` runs an isolated end-to-end verification using a small dated Geofabrik extract (defaults to `--region bremen`, a German federal state; `--region monaco` is available for a smaller smoke test, along with `--port`, `--project`, and `--keep`):

- Validates `compose.yml`.
- Imports the dated sample extract into a temporary Compose project.
- Executes Overpass QL GET and POST queries.
- Restarts the container and confirms data persistence.
- Applies a matching incremental diff and verifies the database timestamp advances.
- Runs `scripts/check-freshness.sh` and cleans up its temporary resources.

This verifies stack wiring, persistence, and update mechanics without touching or standing in for a full Germany deployment.

## Client configuration

### QGIS QuickOSM plugin

In QuickOSM (`Parameters -> Overpass API`), enter the API **base URL with a trailing slash and without `/interpreter`**:

```text
http://127.0.0.1:8081/api/
```

QuickOSM appends `interpreter` itself. For older QuickOSM versions (`< 2.5.3`) or profile-based provisioning, place `custom_config.json` in your QGIS profile's `QuickOSM` directory:

```json
{
  "overpass_servers": [
    "http://127.0.0.1:8081/api/"
  ]
}
```

### QGIS Processing Toolbox

Overpass algorithms in the QGIS Processing Toolbox expect the **full interpreter URL**:

```text
http://127.0.0.1:8081/api/interpreter
```

### Direct HTTP (`curl`)

```bash
# GET query
curl -G "http://127.0.0.1:8081/api/interpreter" \
  --data-urlencode 'data=[out:json][timeout:25];node(1);out;'

# POST query
curl -X POST "http://127.0.0.1:8081/api/interpreter" \
  --data-urlencode 'data=[out:json][timeout:25];area["name"="Berlin"]["boundary"="administrative"]->.a;node(area.a)["amenity"="townhall"];out center;'
```

## Maintenance and troubleshooting

- **Inspect logs:** `docker compose logs -f overpass`
- **Check supervisor processes:** `docker compose exec overpass supervisorctl status`
- **Check disk usage:** `docker system df -v` and `docker compose exec overpass df -h /db`
- **Interrupted initial import:** If initialization fails before `/db/init_done` is created, inspect logs for download errors, insufficient disk space, or invalid preprocessing output. Once the cause is fixed, remove the incomplete volume (`docker compose down -v`) and run `docker compose up -d` again.
- **Full rebuild with fresh extract:** `docker compose down -v && docker compose up -d` (re-downloads and re-imports from scratch; avoid unless replacing the database intentionally).
- **Port conflict:** If host port `8081` is already occupied, set `OVERPASS_PORT` in `.env` and restart.
- **MTU issues inside corporate/VPN networks:** Set `DOCKER_NETWORK_MTU` (for example `1400`) in `.env` before creating the network.

## Attribution and licensing

Any map output, dataset, or application displaying data queried from this instance must comply with the OpenStreetMap license:

- Attribution text: `© OpenStreetMap contributors`
- License: Open Database License (ODbL 1.0) — <https://www.openstreetmap.org/copyright>
- Regional extract and diff service: Geofabrik GmbH — <https://download.geofabrik.de/europe/germany.html>
