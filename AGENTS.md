# osm-de-srv

Self-hosted Overpass API for Germany using Docker Compose, independent of `alkis-de-srv`.

## Stack

- Runtime: Docker Compose (`compose.yml`, no obsolete `version:` key)
- Service: `overpass`
- Pinned image: `wiktorn/overpass-api:v0.7.62.11` (Overpass API `0.7.62.11`, nginx `1.31-otel`, `osmium` `1.18.0`, `pyosmium-get-changes`, `jq`, `curl`)
- Default bind: `127.0.0.1:8081` -> container port `80`
- Storage: named volume `overpass_db` mounted at `/db`
- Network: dedicated bridge network with optional `DOCKER_NETWORK_MTU` (default `1500`)
- Default data sources (Geofabrik):
  - Extract: `https://download.geofabrik.de/europe/germany-latest.osm.pbf`
  - Updates: `https://download.geofabrik.de/europe/germany-updates/` (daily diffs)

## Repository layout

- `compose.yml` — Compose service, volume, network, and healthcheck definition
- `.env.example` — documented configuration defaults (copy to `.env`; `.env` is ignored)
- `.gitignore` — ignores `.env`, local extracts (`*.osm`, `*.osm.pbf`, `*.osm.bz2`, `*.osc`, `*.osc.gz`), `data/`, `db/`, `extracts/`, and temp files
- `README.md` — overview, quick start, client URLs, and attribution
- `docs/operations.md` — sizing, init flow, healthcheck behavior, configuration reference, updates, troubleshooting
- `scripts/check-freshness.sh` — endpoint health, local `osm_base`/`areas` timestamps, and upstream lag check (`--url`, `--diff-url`, `--max-lag-hours`, `--json`)
- `scripts/update-now.sh` — immediate incremental update inside the running `overpass` container (`--diff-url`, `--with-areas`, `-p`/`--project`)
- `scripts/verify-sample.sh` — isolated sample end-to-end verification (does not import Germany)

## Commands

```bash
docker compose config
OVERPASS_PORT=18089 OVERPASS_DIFF_URL="" docker compose config
docker compose up -d
docker compose logs -f overpass
scripts/check-freshness.sh
scripts/update-now.sh
scripts/verify-sample.sh
```

## Invariants

- Do not conflict with `alkis-de-srv` (ports `8080` and `5432`, separate volumes and networks).
- Keep `OVERPASS_ALLOW_DUPLICATE_QUERIES=yes` by default for repeated QGIS/QuickOSM queries and deterministic healthchecks.
- Use `${VAR-default}` (unset-only) for `OVERPASS_DIFF_URL` and `OVERPASS_PLANET_PREPROCESS` in `compose.yml` so empty overrides disable updates/preprocessing instead of falling back.
- Keep optional tuning vars (especially `OVERPASS_SOCKET_DIR`) unset (`null`) in `compose.yml` and commented out in `.env.example`: setting `OVERPASS_SOCKET_DIR=""` breaks Overpass `0.7.62.11` CGI/dispatcher socket discovery.
- QuickOSM uses `http://127.0.0.1:8081/api/` (trailing slash, no `/interpreter`); QGIS Processing Toolbox uses `http://127.0.0.1:8081/api/interpreter`.
- Container health stays `starting`/`unhealthy` during the multi-hour Germany initial import until `/db/init_done` exists and `supervisord` starts.
- Never commit `.env`, OSM extracts, or local DB data.

## Non-goals

The first version excludes a PostGIS import and shared gateway management.
