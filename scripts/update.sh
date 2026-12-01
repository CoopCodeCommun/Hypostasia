#!/bin/bash
set -euo pipefail

##### INSTRUCTION
#
# Mise a jour de la stack. Lance par :  make update  (sudo)
#
#   sauvegarde -> pull -> garde-fous -> up -d -> attente du retour au vert
#
# La sauvegarde passe AVANT le pull : au premier demarrage d'une nouvelle
# version, beaucoup d'apps jouent des migrations de schema NON reversibles.
# Si l'une se passe mal, la seule issue est make restore de cette archive.
#
# Les images suivent les correctifs de leur majeure (tags du compose / .env) :
# un changement de majeure est une modification explicite, jamais un pull.
#
#   bash scripts/update.sh --no-backup   # sans sauvegarde (a eviter)
#####

TAG=update
. "$(dirname -- "$0")/commun.sh"

racine_requise
if [ "${1:-}" = "--no-backup" ]; then
  avert "sauvegarde IGNOREE (--no-backup)"
else
  etape "sauvegarde"
  bash "$SCRIPTS_DIR/backup.sh"
fi

etape "images"
compose pull
verifier_tout || erreur "garde-fous non satisfaits : images tirees, rien n'a ete redemarre."

etape "redemarrage"
compose up -d --remove-orphans

etape "attente du retour au vert (max ${HEALTH_TIMEOUT}s)"
if attendre_sante "$HEALTH_TIMEOUT"; then
  compose ps
  dire "OK."
  docker image prune -f >/dev/null || true
  exit 0
fi
compose ps >&2
compose logs --tail 50 >&2 || true
avert "Si les logs montrent des migrations en cours : NE PAS redemarrer, attendre (compose logs -f)."
erreur "la stack n'est pas revenue au vert. Retour arriere : make restore (archive d'avant la mise a jour)."
