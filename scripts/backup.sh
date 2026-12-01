#!/bin/bash
set -euo pipefail

##### INSTRUCTION
#
# Sauvegarde de la stack vers son depot borgwarehouse.
# Lance par :  make backup  (sudo), et par le cron root pose par make init.
#
#   avant_sauvegarde -> dump coherent de la base dans scripts/dump/ ->
#   UNE archive borg de TOUT le dossier de la stack -> apres_sauvegarde ->
#   prune -> compact
#
# L'archive contient donc le dump, les donnees, le .env et le compose : tout
# pour remonter la stack de zero, coherent au meme instant.
#
# Exclusions communes :
#   $DB_DIR        fichiers bruts de la base (le dump les remplace)
#   .git           deja sur la forge
#   scripts/.ssh   la cle du depot : on ne met pas la cle du coffre dans le coffre
#   verrous
# Exclusions propres : EXCLUDES dans scripts/stack.sh.
#
# Verdict ecrit dans le journal systeme (tag stack-backup) : il part en
# supervision avec le reste.
#####

TAG=backup
. "$(dirname -- "$0")/commun.sh"

racine_requise
borg_requis
PROJET="$(nom_projet)"

# Une seule sauvegarde a la fois : sinon deux executions partagent scripts/dump,
# la premiere a finir le vide pendant que l'autre archive encore -> archive SANS
# dump, silencieusement.
exec 9>"$SCRIPTS_DIR/.backup.lock"
flock -n 9 || erreur "une sauvegarde est deja en cours."

HOOK_ACTIF=0
fin() {
  local rc=$?
  if [ "$HOOK_ACTIF" = 1 ]; then
    apres_sauvegarde || avert "apres_sauvegarde a echoue : a verifier a la main !"
  fi
  rm -rf "$DUMP_DIR"
  if [ "$rc" -eq 0 ]; then
    journal stack-backup "projet=$PROJET verdict=ok"
  else
    journal stack-backup "projet=$PROJET verdict=ko code=$rc"
  fi
}
trap fin EXIT

ARCHIVE="$BORG_PREFIX-$(date +%Y-%m-%dT%H%M)"
dire "$(date '+%F %T') sauvegarde $ARCHIVE"

avant_sauvegarde
HOOK_ACTIF=1

rm -rf "$DUMP_DIR"
mkdir -p "$DUMP_DIR"
chmod 700 "$DUMP_DIR"
"dump_$DB_ENGINE"

args=(--exclude-caches
      --exclude "$STACK_DIR/$DB_DIR"
      --exclude "$STACK_DIR/.git"
      --exclude "$SCRIPTS_DIR/.ssh"
      --exclude "$SCRIPTS_DIR/.backup.lock")
for x in "${EXCLUDES[@]}"; do args+=(--exclude "$STACK_DIR/$x"); done

# Le commentaire garde le chemin d'origine : make secours en deduit combien de
# composants retirer a l'extraction, quel que soit le serveur.
borg_tolerant borg create --stats --compression lz4 \
  --comment "stack_dir=$STACK_DIR" \
  "${args[@]}" \
  "$BORG_REPO::$ARCHIVE" "$STACK_DIR"

# Sortie du hook des que l'archive est faite : prune et compact n'en ont pas besoin.
HOOK_ACTIF=0
apres_sauvegarde

# --glob-archives : ne touche QUE les archives de cette stack. Retention :
# 7 jours glissants, 30 quotidiennes, 12 hebdomadaires, puis TOUTES les
# mensuelles et annuelles (decision assumee : le depot grossit lentement).
borg_tolerant borg prune --list --glob-archives "$BORG_PREFIX-*" \
  --keep-within=7d --keep-daily=30 --keep-weekly=12 --keep-monthly=-1 --keep-yearly=-1 \
  "$BORG_REPO"

# Depuis borg 1.2, prune ne libere rien sans compact (borg >= 1.2 des deux
# cotes, depot non append-only).
borg_tolerant borg compact "$BORG_REPO"

dire "$(date '+%F %T') termine"
