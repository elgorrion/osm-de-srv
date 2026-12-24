# osm-de-srv

The goal is to host an Overpass API for OpenStreetMap data across Germany.
QGIS users and other clients can use Overpass QL to select objects by location and tags.

The service will run alongside `alkis-de-srv` with independent storage, imports and updates.
The first version targets Docker Compose. OSM data in PostGIS is outside the initial scope.
