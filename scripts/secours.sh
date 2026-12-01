#!/bin/bash
set -euo pipefail

##### INSTRUCTION
#
# Remonter une archive borg. Trois modes :
#
#   make secours [ARCHIVE=…]   EXERCICE : la copie tourne A COTE de la prod, sous
#                              un autre nom de projet et sur un domaine de secours
#                              (demande a chaque fois, wildcard DNS requis), avec
#                              basic-auth. Prouve que l'archive remonte et repond.
#   make secours-stop          arrete et supprime la copie d'exercice
#   make restore [ARCHIVE=…]   VRAIE restauration a la place de la stack : rollback
#                              apres une mise a jour ratee, ou serveur neuf (clone
#                              du depot + .env avec les BORG_* du coffre + make init)
#
# Toujours en root : les fichiers gardent leurs uid numeriques (--numeric-ids),
# sinon les conteneurs (postgres 999, www-data 33, git 1000) perdent l'acces.
# On n'extrait JAMAIS par-dessus un dossier : borg extract n'efface pas ce qui
# n'est pas dans l'archive.
#
# Variables : ARCHIVE (defaut : la derniere), SECOURS_DOMAIN (sinon demande),
# SECOURS_DIR (defaut /srv/secours).
#####

TAG=secours
. "$(dirname -- "$0")/commun.sh"

MODE="${1:-secours}"
racine_requise
PROJET="$(nom_projet)"
SECOURS_DIR="${SECOURS_DIR:-/srv/secours}"
COPIE="$SECOURS_DIR/$PROJET-secours"


#### Arret de la copie d'exercice ####
if [ "$MODE" = stop ]; then
  [ -d "$COPIE" ] || { dire "pas de copie de secours ($COPIE)."; exit 0; }
  [ "$(cd "$COPIE" && pwd -P)" != "$(cd "$STACK_DIR" && pwd -P)" ] || erreur "la copie est le dossier de la stack : refus."
  # Nom de projet IMPOSE (-p) : si un secours a ete interrompu avant la
  # reecriture de son .env, la copie porte encore le nom de la prod, et un
  # simple « down » arreterait la prod.
  (cd "$COPIE" && docker compose -p "$PROJET-secours" down --remove-orphans) || avert "down a echoue."
  # Volumes : seulement ceux crees par le projet de secours (label pose par
  # compose). Pas de « down -v » : un volume a nom fixe (name:) partage avec
  # la prod serait efface.
  docker volume ls -q --filter "label=com.docker.compose.project=$PROJET-secours" | xargs -r docker volume rm >/dev/null \
    || avert "suppression des volumes de secours incomplete."
  rm -rf -- "$COPIE"
  dire "copie de secours arretee et supprimee."
  exit 0
fi
[ "$MODE" = secours ] || [ "$MODE" = restore ] || erreur "mode inconnu : $MODE"

borg_requis
ARCHIVE="${ARCHIVE:-$(derniere_archive)}"
[ -n "$ARCHIVE" ] || erreur "aucune archive $BORG_PREFIX-* dans le depot."

# Chemin d'origine, nombre de composants, taille : lire_archive (commun.sh).
lire_archive
[ -n "$ORIGINE" ] && [ "$ORIGINE" != / ] || erreur "impossible de retrouver le dossier de la stack dans l'archive."
dire "archive $ARCHIVE (origine $ORIGINE, $(numfmt --to=iec "$TAILLE"))"

extraire() {  # extraire <dossier neuf>
  local x args=() proprietaire
  if [ "$MODE" = secours ]; then
    for x in "${SECOURS_EXCLUDES[@]}"; do args+=(--exclude "pp:${ORIGINE#/}/$x"); done
  fi
  dire "extraction dans $1 ..."
  extraire_archive "$1" "$N" "$TAILLE" "${args[@]}"
  # --strip-components retire de l'extraction l'entree du dossier de la stack
  # lui-meme : le dossier neuf garde le proprietaire de mkdir, root. Une app
  # qui ecrit a la racine de la stack (depot entier monte dans le conteneur)
  # ne demarrerait pas. On lui rend le proprietaire qu'il avait a la
  # sauvegarde. awk lit TOUT le flux : pas de SIGPIPE pour borg (chemin_dump).
  proprietaire="$(borg list --format '{path}{TAB}{uid}:{gid}{NL}' "$BORG_REPO::$ARCHIVE" "${ORIGINE#/}" \
    | awk -F'\t' -v p="${ORIGINE#/}" '$1 == p { print $2 }')"
  if [ -n "$proprietaire" ]; then
    chown "$proprietaire" "$1"
  else
    avert "proprietaire du dossier de la stack introuvable dans l'archive : $1 reste a root."
  fi
}

remonter_base() {  # base seule, vide, puis restauration du dump
  [ "$DB_ENGINE" != none ] || return 0
  DUMP_DIR="$STACK_DIR/scripts/dump"
  if [ -n "$DB_SERVICE" ]; then
    compose up -d "$DB_SERVICE"
    attendre_sante 300 "$DB_SERVICE" || erreur "la base ne demarre pas."
  fi
  dire "restauration du dump ($DB_ENGINE)..."
  "restaurer_$DB_ENGINE"
}


#### VRAIE RESTAURATION ####
if [ "$MODE" = restore ]; then
  echo
  avert "make restore REMPLACE la stack $STACK_DIR par l'archive $ARCHIVE."
  avert "L'actuelle est gardee a cote ; la base est remontee depuis le dump."
  [ "$(demander "Taper le nom du projet ($PROJET) pour confirmer")" = "$PROJET" ] || erreur "abandon."
  verifier_frontend
  QUAND="$(date +%Y%m%d-%H%M)"
  NEUF="$STACK_DIR.restore-$QUAND"
  ANCIEN="$STACK_DIR.avant-$QUAND"
  extraire "$NEUF"
  compose down || true
  mv -- "$STACK_DIR" "$ANCIEN"
  mv -- "$NEUF" "$STACK_DIR"
  # Ce que l'archive ne contient pas, volontairement.
  [ -d "$ANCIEN/.git" ] && mv -- "$ANCIEN/.git" "$STACK_DIR/.git"
  [ -d "$ANCIEN/scripts/.ssh" ] && cp -a -- "$ANCIEN/scripts/.ssh" "$STACK_DIR/scripts/.ssh"
  dire "ancienne version gardee : $ANCIEN"
  remonter_base
  compose up -d
  attendre_sante "$HEALTH_TIMEOUT" || erreur "la stack n'est pas revenue au vert : compose logs."
  rm -rf -- "$STACK_DIR/scripts/dump"
  dire "restauration terminee. Ensuite : make check ; supprimer $ANCIEN une fois rassure."
  exit 0
fi


#### EXERCICE DE SECOURS ####
[ ! -e "$COPIE" ] || erreur "une copie existe deja : make secours-stop d'abord."
DOMAINE="${SECOURS_DOMAIN:-}"
[ -n "$DOMAINE" ] || DOMAINE="$(demander "Domaine de secours (wildcard DNS vers ce serveur, ex. maison.nasjo.fr)")"
[ -n "$DOMAINE" ] || erreur "domaine de secours requis."
mkdir -p "$SECOURS_DIR"
extraire "$COPIE"

# A partir d'ici, toutes les fonctions agissent sur la COPIE.
PROD_ENV="$STACK_ENV"
STACK_DIR="$COPIE"
STACK_ENV="$COPIE/.env"
NOUVEAU="$PROJET-secours"
trap 'echo; avert "secours interrompu : copie laissee en place pour diagnostic. Nettoyer : make secours-stop"' ERR

# 1. .env de la copie.
ecrire_env COMPOSE_PROJECT_NAME "$NOUVEAU"
# Hotes de la copie : TOUJOURS suffixes -secours. Un nom egal a un hote de la
# prod donnerait a Traefik deux routeurs pour le meme nom : une partie du
# trafic de prod (agents compris) tomberait sur la copie.
HOTES=()
PROD_HOTES=" $(for k in $(cles_env '_HOST$' "$PROD_ENV"); do valeur_env "$k" "$PROD_ENV"; done | tr '\n' ' ')"
for k in $(cles_env '_HOST$'); do
  case "$k" in *MAIL*|*SMTP*) continue ;; esac
  nom="$(printf '%s' "${k%_HOST}" | tr 'A-Z_' 'a-z-')"
  if [ "$nom" = app ]; then h="$PROJET-secours.$DOMAINE"; else h="$PROJET-secours-$nom.$DOMAINE"; fi
  case "$PROD_HOTES" in *" $h "*) erreur "l'hote de secours $h est celui de la prod : refus." ;; esac
  ecrire_env "$k" "$h"
  HOTES+=("$h")
done
for k in $(cles_env '(MAIL|SMTP).*HOST'); do ecrire_env "$k" smtp.invalid; done
commenter_env BORG_REPO
commenter_env BORG_PASSPHRASE

# 2. Override de secours : routeurs derriere basic-auth, ports non-HTTP retires.
#    L'override du serveur d'origine est ignore (COMPOSE_FILE), sans etre perdu.
MDP="$(openssl rand -hex 12)"
HASH="$(openssl passwd -apr1 "$MDP" | sed 's/\$/$$/g')"
ROUTEURS="$(cd "$COPIE" && docker compose -f docker-compose.yml config | awk '
  /^services:/ { s = 1; next }
  s && /^[^ ]/ { s = 0 }
  s && /^  [A-Za-z0-9_.-]+:$/ { svc = $1; sub(/:$/, "", svc) }
  s && match($0, /traefik\.http\.routers\.[^.:]+\.rule/) { r = substr($0, RSTART + 21, RLENGTH - 26); print svc, r }')"
[ -n "$ROUTEURS" ] || erreur "aucun routeur Traefik trouve dans le compose."
{
  echo "# Genere par make secours : copie d'exercice, ne pas versionner."
  echo "services:"
  premier=1
  for svc in $(printf '%s\n' "$ROUTEURS" | cut -d' ' -f1 | sort -u); do
    echo "  $svc:"
    for p in "${PORTS_PUBLIES[@]}"; do [ "${p%%:*}" = "$svc" ] && echo "    ports: !reset []"; done
    echo "    labels:"
    if [ "$premier" = 1 ]; then
      echo "      traefik.http.middlewares.$NOUVEAU-auth.basicauth.users: \"secours:$HASH\""
      echo "      traefik.http.middlewares.$NOUVEAU-auth.basicauth.removeheader: \"true\""
      premier=0
    fi
    for r in $(printf '%s\n' "$ROUTEURS" | awk -v s="$svc" '$1 == s { print $2 }'); do
      echo "      traefik.http.routers.$r.middlewares: \"$NOUVEAU-auth@docker\""
    done
  done
  # Ports publies par un service sans routeur.
  for p in "${PORTS_PUBLIES[@]}"; do
    printf '%s\n' "$ROUTEURS" | grep "^${p%%:*} " >/dev/null || printf '  %s:\n    ports: !reset []\n' "${p%%:*}"
  done
} > "$COPIE/compose.secours.yml"
ecrire_env COMPOSE_FILE "docker-compose.yml:compose.secours.yml"
compose config -q || erreur "compose de secours invalide : voir $COPIE/compose.secours.yml"

# 3. Base, hook, demarrage.
remonter_base
dire "apres_restauration (scripts/stack.sh)..."
apres_restauration || erreur "apres_restauration a echoue (ou n'est pas ecrite) : la copie ne demarrera pas sans."
compose up -d
attendre_sante "$HEALTH_TIMEOUT" || erreur "la copie n'est pas passee au vert : (cd $COPIE && docker compose logs)"
verifier_secours || erreur "verifier_secours (preuve metier) a echoue."

# 4. Preuve par HTTP : 2xx ou 3xx exige. Un 401 viendrait de Traefik et ne
#    prouverait rien. --resolve : pas de dependance au DNS ni au NAT.
KO=0
for h in "${HOTES[@]}"; do
  code=000
  for _ in $(seq 1 24); do
    code="$(curl -sk -o /dev/null -w '%{http_code}' -u "secours:$MDP" --resolve "$h:443:127.0.0.1" "https://$h/" || true)"
    case "$code" in 2??|3??) break ;; esac
    sleep 5
  done
  case "$code" in 2??|3??) dire "OK  https://$h/ -> $code" ;; *) avert "KO  https://$h/ -> $code"; KO=1 ;; esac
done
trap - ERR
rm -rf -- "$COPIE/scripts/dump"

echo
# Identifiants affiches AVANT le verdict : en cas de KO, la copie reste en
# place, et c'est en l'ouvrant a la main qu'on comprend ce qui cloche.
dire "Identifiants : secours / $MDP"
[ "$KO" = 0 ] || erreur "la copie tourne mais ne repond pas correctement (voir ci-dessus).
         Copie laissee en place pour diagnostic. Nettoyer : make secours-stop"
dire "La sauvegarde $ARCHIVE remonte et repond."
[ "${#PORTS_PUBLIES[@]}" -eq 0 ] || dire "Non teste : ports non-HTTP (${PORTS_PUBLIES[*]}), retires de la copie."
dire "Arret et suppression : make secours-stop"
