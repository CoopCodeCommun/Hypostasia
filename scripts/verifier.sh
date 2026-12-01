#!/bin/bash
set -euo pipefail

##### INSTRUCTION
#
# Garde-fous avant de demarrer, sans rien modifier. Lance par :  make verifier
# (et automatiquement avant make up / make update).
#
#   - reseau docker frontend present (stack TraefikV3)
#   - COMPOSE_PROJECT_NAME rempli, valide, et pas deja celui d'un autre dossier
#   - ports non-HTTP (PORTS_PUBLIES) libres
#   - PostgreSQL : POSTGRES_TAG = version des donnees de $DB_DIR
#####

TAG=verifier
. "$(dirname -- "$0")/commun.sh"

[ -f "$STACK_ENV" ] || erreur ".env absent : make env."
verifier_tout || erreur "garde-fous non satisfaits : rien n'a ete demarre."
compose config -q
dire "OK ($(nom_projet))"
