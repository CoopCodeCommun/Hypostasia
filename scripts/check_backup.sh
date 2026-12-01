#!/bin/bash
set -euo pipefail

##### INSTRUCTION
#
# La derniere sauvegarde est-elle REELLEMENT restaurable ? Sans rien restaurer.
# Lance par :  make check  (sudo), et par le cron juste apres la sauvegarde.
#
#   1. Fraicheur : une archive de moins de AGE_MAX_HEURES (sinon le cron est mort)
#   2. Contenu   : FICHIERS_ATTENDUS presents, $DB_DIR absent (l'exclusion marche)
#   3. Dump      : deroule en entier selon le moteur (un dump tronque a une
#                  taille credible et ne se restaure pas)
#   4. Supervision : l'agent de l'hote envoie bien (s'il existe), horloge NTP
#
# Sort en code non nul si quelque chose cloche, et ecrit son verdict dans le
# journal systeme (tag stack-check) : la supervision alerte sur un KO ou sur
# l'absence de verdict.
#
# Limite assumee : il utilise la passphrase du .env, pas celle du coffre.
# Verifier une fois, depuis une autre machine, que le coffre ouvre le depot.
#####

TAG=check
. "$(dirname -- "$0")/commun.sh"

ERREURS=0
ok() { echo "  [ok]   $*"; }
ko() { echo "  [KO]   $*" >&2; ERREURS=$((ERREURS + 1)); }
info() { echo "  [--]   $*"; }

racine_requise
borg_requis
PROJET="$(nom_projet)"
AGE_MAX_HEURES="$(valeur_env AGE_MAX_HEURES)"; AGE_MAX_HEURES="${AGE_MAX_HEURES:-25}"

# shellcheck disable=SC2154
trap 'rc=$?; journal stack-check "projet=$PROJET verdict=$([ $rc -eq 0 ] && echo ok || echo ko) erreurs=$ERREURS$([ $rc -ne 0 ] && [ $ERREURS -eq 0 ] && echo " arret=inattendu code=$rc")"' EXIT

echo "[check] $PROJET : depot $BORG_REPO (archives $BORG_PREFIX-*)"


echo; echo "1. Fraicheur"
LIGNE="$(borg list --glob-archives "$BORG_PREFIX-*" --last 1 \
  --format '{archive}{TAB}{time:%Y-%m-%d %H:%M:%S}{NL}' "$BORG_REPO")"
[ -n "$LIGNE" ] || { ko "aucune archive $BORG_PREFIX-* : la sauvegarde n'a jamais tourne."; exit 1; }
ARCHIVE="${LIGNE%%	*}"
AGE=$(( ( $(date +%s) - $(date -d "${LIGNE#*	}" +%s) ) / 3600 ))
if [ "$AGE" -le "$AGE_MAX_HEURES" ]; then
  ok "derniere archive : $ARCHIVE (il y a ${AGE} h)"
else
  ko "derniere archive : $ARCHIVE, il y a ${AGE} h (> ${AGE_MAX_HEURES} h) : le cron ne tourne plus ? sudo crontab -l"
fi


echo; echo "2. Contenu"
# Les fichiers sont cherches sous le dossier de la stack AU MOMENT DE LA
# SAUVEGARDE, lu dans l'archive : lance depuis un autre serveur (exercice,
# demenagement), le dossier local n'a pas le meme chemin. Le dossier local ne
# sert que pour une archive hors modele, sans commentaire stack_dir=.
lire_archive
RACINE="${ORIGINE:-$STACK_DIR}"
RACINE="${RACINE#/}"   # chemins tels que borg les stocke
# {size} vaut 0 pour les dossiers : seuls les vrais fichiers comptent.
CONTENU="$(borg list --format '{size}{TAB}{path}{NL}' "$BORG_REPO::$ARCHIVE")"
for f in "${FICHIERS_ATTENDUS[@]}"; do
  cible="$RACINE/${f%/}"
  if [ "${f%/}" != "$f" ]; then
    n="$(awk -F'\t' -v p="$cible/" '$1 > 0 && index($2, p) == 1' <<<"$CONTENU" | wc -l)"
    [ "$n" -gt 0 ] && ok "$f : $n fichier(s)" || ko "$f absent ou vide dans l'archive."
  else
    awk -F'\t' -v p="$cible" '$2 == p {t = 1} END {exit !t}' <<<"$CONTENU" \
      && ok "$f present" || ko "$f absent de l'archive."
  fi
done
if [ "$DB_ENGINE" != none ] && awk -F'\t' -v p="$RACINE/$DB_DIR/" 'index($2, p) == 1 {t = 1} END {exit !t}' <<<"$CONTENU"; then
  ko "$DB_DIR/ (fichiers bruts de la base) est dans l'archive : l'exclusion ne marche pas."
fi


echo; echo "3. Dump ($DB_ENGINE)"
if [ "$DB_ENGINE" = none ]; then info "pas de base"; else "verifier_dump_$DB_ENGINE" "$ARCHIVE"; fi


echo; echo "4. Supervision"
# L'agent de l'hote (Vector, stack-service/hote/) expose ses compteurs en local,
# sans identifiant. Les compteurs repartent a zero a chaque redemarrage : on ne
# juge donc pas une valeur, mais sa PROGRESSION autour d'un log temoin.
METRICS_URL="${COLLECTEUR_METRICS_URL:-http://127.0.0.1:9598/metrics}"
compteur() {  # compteur <metrique> -> somme pour le puits oo_systeme
  curl -fsS --max-time 3 "$METRICS_URL" 2>/dev/null \
    | awk -v m="$1" 'index($0, m) == 1 && /component_id="oo_systeme"/ { s += $2 } END { printf "%d\n", s }'
}
if curl -fsS --max-time 3 -o /dev/null "$METRICS_URL" 2>/dev/null; then
  avant="$(compteur vector_component_sent_events_total)"
  err_avant="$(compteur vector_component_errors_total)"
  journal stack-check "temoin projet=$PROJET"
  apres="$avant"
  for _ in $(seq 1 20); do
    apres="$(compteur vector_component_sent_events_total)"
    [ "$apres" -gt "$avant" ] && break
    sleep 1
  done
  err_apres="$(compteur vector_component_errors_total)"
  if [ "$apres" -gt "$avant" ]; then ok "agent : le journal part bien en supervision (+$((apres - avant)) evenement(s))"
  else ko "agent : le log temoin n'est pas parti en 20 s (supervision injoignable ? token revoque ?)"; fi
  [ "$err_apres" -le "$err_avant" ] || ko "agent : $((err_apres - err_avant)) erreur(s) d'envoi pendant le test"
elif [ "$(valeur_env SUPERVISION_REQUISE)" = 1 ]; then
  ko "agent de supervision injoignable sur $METRICS_URL"
else
  info "pas d'agent de supervision sur cet hote"
fi
# Horodatage faux = logs classes au mauvais moment, et alertes d'absence fausses.
if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ]; then ok "horloge synchronisee (NTP)"
else ko "horloge NON synchronisee (timedatectl)"; fi

echo
if [ "$ERREURS" -eq 0 ]; then
  echo "[check] La derniere sauvegarde est restaurable."
  exit 0
fi
echo "[check] $ERREURS probleme(s) : cette sauvegarde n'est pas fiable." >&2
exit 1
