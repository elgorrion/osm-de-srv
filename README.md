# osm-de-srv

Self-hosted Overpass API (`wiktorn/overpass-api:v0.7.62.11`) for OpenStreetMap data across Germany, deployed with Docker Compose.
QGIS users and other HTTP clients can run Overpass QL queries against a local endpoint with its own persistent storage and daily Geofabrik update loop.

## Independence from `alkis-de-srv`

This stack shares no containers, volumes, networks, databases, or ports with `alkis-de-srv`:

- Default endpoint: `http://127.0.0.1:8081` (`alkis-de-srv` keeps port `8080` and PostgreSQL port `5432`).
- Persistent volume: `overpass_db` mounted at `/db`.
- Dedicated Docker bridge network with configurable `DOCKER_NETWORK_MTU` (default `1500`).
- Initial scope excludes PostGIS imports and shared gateway management.

## Quick start (Germany)

1. Copy `.env.example` to `.env` and review sizing and limits:
   ```bash
   cp .env.example .env
   ```
2. Validate the resolved Compose configuration:
   ```bash
   docker compose config
   ```
3. Start the service:
   ```bash
   docker compose up -d
   ```
4. Follow initialization progress:
   ```bash
   docker compose logs -f overpass
   ```

Plan for a ~4.9 GB Geofabrik PBF download (`https://download.geofabrik.de/europe/germany-latest.osm.pbf`), **40–60 GB+ free disk space** (temporary `.osm.bz2`, indexed Overpass database, and areas), and a **multi-hour initial import**. Container health remains `starting`/`unhealthy` until `/db/init_done` is written and `supervisord` starts nginx and the Overpass dispatchers. See [docs/operations.md](docs/operations.md) for sizing, optional host-side PBF→BZ2 preconversion, and troubleshooting.

## Sample verification vs. full deployment

To test the Compose stack, import pipeline, queries, restart persistence, and incremental updates quickly without downloading all of Germany, run the isolated sample verifier:

```bash
scripts/verify-sample.sh
```

The sample verifier uses a small dated Geofabrik extract and cleans up its temporary resources afterward. It validates functional wiring only; it does not import or replace the nationwide Germany database.

## Updates and freshness

Automatic updates poll `https://download.geofabrik.de/europe/germany-updates/` (daily Geofabrik diffs) every `OVERPASS_UPDATE_SLEEP` seconds (default `3600`).

- Check availability, local timestamps, and lag against upstream `state.txt`:
  ```bash
  scripts/check-freshness.sh
  ```
- Trigger an immediate incremental update:
  ```bash
  scripts/update-now.sh
  ```
- Direct inspection endpoints: `http://127.0.0.1:8081/api/timestamp`, `http://127.0.0.1:8081/api/status`, and `http://127.0.0.1:8081/api/kill_my_queries`.

## Connecting QGIS and HTTP clients

- **QuickOSM plugin panel** (`Parameters -> Overpass API`, or `custom_config.json`): use the base URL **with a trailing slash and no `/interpreter`**:
  ```text
  http://127.0.0.1:8081/api/
  ```
- **QGIS Processing Toolbox Overpass algorithms**: use the full interpreter URL:
  ```text
  http://127.0.0.1:8081/api/interpreter
  ```
- **Direct Overpass QL via `curl`**:
  ```bash
  # GET
  curl -G "http://127.0.0.1:8081/api/interpreter" \
    --data-urlencode 'data=[out:json][timeout:25];node(1);out;'

  # POST
  curl -X POST "http://127.0.0.1:8081/api/interpreter" \
    --data-urlencode 'data=[out:json][timeout:25];area["name"="Berlin"]["boundary"="administrative"]->.a;node(area.a)["amenity"="townhall"];out center;'
  ```

`OVERPASS_ALLOW_DUPLICATE_QUERIES=yes` is enabled by default so repeated QGIS/QuickOSM queries and deterministic healthchecks do not fail.

## Attribution

Data served by this instance comes from OpenStreetMap and Geofabrik regional extracts:

- `© OpenStreetMap contributors`, available under the Open Database License (ODbL 1.0): <https://www.openstreetmap.org/copyright>
- Germany extract and daily diffs provided by Geofabrik GmbH: <https://download.geofabrik.de/europe/germany.html>

## Documentation

Full operational procedures, configuration reference, and recovery notes live in [docs/operations.md](docs/operations.md).
