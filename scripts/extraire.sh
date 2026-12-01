#!/bin/bash
set -euo pipefail

##### INSTRUCTION
#
# Sortir une archive borg dans un dossier, SANS rien demarrer ni remplacer.
# Usage type : recuperer la base de prod pour l'examiner ou la charger en dev.
#
#   make extraire                      derniere archive, tout, dans ../<archive>/
#   make extraire QUOI=base            seulement le dump de la base -> ../<archive>-base/
#   make extraire QUOI=data/uploads    un chemin de la stack (relatif a la stack)
#   make extraire ARCHIVE=<nom> DEST=/chemin/neuf
#
# Variables :
#   ARCHIVE   defaut : la derniere archive de la stack (BORG_PREFIX-*)
#   QUOI      tout (defaut) | base | <chemin relatif a la stack>
#   DEST      dossier NEUF (defaut : a cote de la stack, jamais dedans : la
#             sauvegarde suivante l'emporterait, .env compris)
#   UIDS      garder : laisse les uid des conteneurs (utile pour remonter la
#             stack a la main). Defaut : tout est donne a l'utilisateur qui a
#             lance sudo, pour s'en servir directement.
#   DEPOT     autre acces au depot que BORG_REPO du .env, par exemple le
#             dossier du depot sur la machine BorgWarehouse (pas de cle SSH
#             necessaire). La passphrase reste OBLIGATOIRE : le depot est
#             chiffre (repokey), root sur BWH ne lit pas les donnees sans elle.
#   PREFIXE   hors stack seulement : prefixe des archives (BORG_PREFIX).
#
# Hors stack (pas de .env a cote, ex. sur la machine BorgWarehouse, depuis un
# clone de stack-service) : DEPOT obligatoire, passphrase demandee sans echo.
#   sudo env DEPOT=/srv/borgwarehouse/repos/<nom> PREFIXE=lespass QUOI=base \
#     bash skill/assets/template/scripts/extraire.sh
#
# Le resultat contient des donnees de prod (personnelles) : dossier en 700,
# a effacer des que possible.
#####

TAG=extraire
. "$(dirname -- "$0")/commun.sh"

racine_requise
command -v borg >/dev/null || erreur "borg introuvable (apt install borgbackup)."
QUOI="${QUOI:-tout}"
DEPOT="${DEPOT:-}"
UIDS="${UIDS:-}"


#### Acces au depot ####
DANS_STACK=0
if [ -f "$STACK_ENV" ]; then
  DANS_STACK=1
  borg_env
fi
[ -z "${PREFIXE:-}" ] || BORG_PREFIX="$PREFIXE"
BORG_PREFIX="${BORG_PREFIX:-}"
export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes

DEPOT_LOCAL=""
if [ -n "$DEPOT" ]; then
  BORG_REPO="$DEPOT"
  case "$DEPOT" in
    /*)
      [ -f "$DEPOT/config" ] || erreur "$DEPOT n'est pas un depot borg (pas de fichier config)."
      DEPOT_LOCAL="$(cd "$DEPOT" && pwd -P)"
      # Acces direct au dossier : pas de SSH.
      unset BORG_RSH
      ;;
  esac
fi
BORG_REPO="${BORG_REPO:-}"
[ -n "$BORG_REPO" ] || erreur "depot inconnu : pas de .env ici, donner DEPOT=<dossier du depot ou ssh://...>."
export BORG_REPO

BORG_PASSPHRASE="${BORG_PASSPHRASE:-}"
if [ -z "$BORG_PASSPHRASE" ]; then
  [ -t 0 ] || erreur "passphrase du depot requise (lancer depuis un terminal)."
  read -r -s -p "[$TAG] passphrase du depot (rien ne s'affiche) : " BORG_PASSPHRASE
  echo
fi
export BORG_PASSPHRASE

# Depot lu en root directement sur le disque : borg y pose un verrou au nom
# de root. S'il restait (interruption), BorgWarehouse (son propre uid) ne
# pourrait plus ecrire et les sauvegardes suivantes echoueraient. On rend
# tout ce qui n'appartient pas au proprietaire du depot, meme en cas d'echec.
if [ -n "$DEPOT_LOCAL" ]; then
  PROPRIO="$(stat -c '%u:%g' "$DEPOT_LOCAL")"
  rendre_depot() {
    find "$DEPOT_LOCAL" -xdev ! -user "${PROPRIO%%:*}" -exec chown -h "$PROPRIO" {} + 2>/dev/null \
      || avert "proprietaire du depot a verifier : find $DEPOT_LOCAL ! -user ${PROPRIO%%:*}"
  }
  trap rendre_depot EXIT
fi


#### Archive ####
if [ -z "${ARCHIVE:-}" ]; then
  if [ -n "$BORG_PREFIX" ]; then
    ARCHIVE="$(derniere_archive)"
  else
    avert "pas de prefixe : derniere archive du depot, toutes stacks confondues (PREFIXE=<prefixe> pour choisir)."
    ARCHIVE="$(borg list --last 1 --format '{archive}{NL}' "$BORG_REPO")"
  fi
fi
[ -n "$ARCHIVE" ] || erreur "aucune archive ${BORG_PREFIX:+$BORG_PREFIX-* }dans le depot."
lire_archive


#### Ce qu'on extrait ####
# CHEMIN : chemin dans l'archive (borg retire le / initial). Vide = tout.
CHEMIN="" STRIP="$N" NOM="$ARCHIVE"
case "$QUOI" in
  tout) ;;
  base)
    [ "$DANS_STACK" = 0 ] || [ "$DB_ENGINE" != none ] || erreur "cette stack n'a pas de base (DB_ENGINE=none)."
    [ -n "$ORIGINE" ] || erreur "archive hors modele : donner le chemin, QUOI=<chemin dans l'archive>."
    # Le dump arrive directement dans DEST (base.dump, base.sql ou les .db).
    CHEMIN="${ORIGINE#/}/scripts/dump"
    STRIP=$((N + 2))
    NOM="$ARCHIVE-base"
    ;;
  *)
    if [ -n "$ORIGINE" ]; then CHEMIN="${ORIGINE#/}/${QUOI#/}"; else CHEMIN="${QUOI#/}"; fi
    CHEMIN="${CHEMIN%/}"
    ;;
esac

if [ -n "$CHEMIN" ]; then
  # Taille et presence de la selection (awk lit tout : pas de SIGPIPE).
  SEL="$(borg list --format '{size}{NL}' "$BORG_REPO::$ARCHIVE" "$CHEMIN" | awk '{ s += $1; n++ } END { print s + 0, n + 0 }')"
  [ "${SEL#* }" -gt 0 ] || erreur "rien sous $CHEMIN dans $ARCHIVE${ORIGINE:+ (origine $ORIGINE)}."
  TAILLE="${SEL%% *}"
fi


#### Destination ####
if [ -z "${DEST:-}" ]; then
  if [ "$DANS_STACK" = 1 ]; then DEST="$(dirname -- "$STACK_DIR")/$NOM"; else DEST="$PWD/$NOM"; fi
fi
case "$DEST" in /*) ;; *) DEST="$PWD/$DEST" ;; esac
DEST_REEL="$(realpath -m -- "$DEST")"
if [ "$DANS_STACK" = 1 ]; then
  case "$DEST_REEL/" in
    "$(cd "$STACK_DIR" && pwd -P)/"*) erreur "$DEST est DANS la stack : la prochaine sauvegarde l'emporterait. Choisir DEST hors de $STACK_DIR." ;;
  esac
fi
if [ -n "$DEPOT_LOCAL" ]; then
  case "$DEST_REEL/" in "$DEPOT_LOCAL/"*) erreur "$DEST est dans le depot : refus." ;; esac
fi

dire "archive $ARCHIVE${ORIGINE:+ (origine $ORIGINE)}"
dire "extraction de $QUOI ($(numfmt --to=iec "$TAILLE")) dans $DEST ..."
# 700 : le dossier et ses parents crees ici ne sont lisibles que par leur
# proprietaire (les modes des fichiers viennent de l'archive).
umask 077
if [ -n "$CHEMIN" ]; then
  extraire_archive "$DEST" "$STRIP" "$TAILLE" "$CHEMIN"
else
  extraire_archive "$DEST" "$STRIP" "$TAILLE"
fi
chmod 700 "$DEST"

if [ "$UIDS" != garder ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  chown -R "$SUDO_USER:" "$DEST"
  dire "fichiers donnes a $SUDO_USER (UIDS=garder pour conserver les uid des conteneurs)."
fi


#### Mode d'emploi ####
echo
dire "extrait : $DEST"
if [ "$QUOI" = base ]; then
  if [ -f "$DEST/base.dump" ]; then
    dire "PostgreSQL (format custom, pg_restore de meme version majeure ou plus recent) :"
    dire "  pg_restore --no-owner --no-acl -d <base> $DEST/base.dump"
    dire "  ou dans un conteneur : docker compose exec -T ${DB_SERVICE:-db} pg_restore -U <user> -d <base> --no-owner < $DEST/base.dump"
  elif [ -f "$DEST/base.sql" ]; then
    dire "MySQL / MariaDB : mariadb -u root -p <base> < $DEST/base.sql"
  else
    dire "SQLite : fichiers prets a l'emploi :"
    (cd "$DEST" && find . -type f | sed "s|^\.|[$TAG]   $DEST|")
  fi
fi
[ "$QUOI" != tout ] || avert "contient le .env de prod (secrets, passphrase borg) : ne pas le copier ailleurs."
avert "donnees de prod (personnelles) : effacer des que possible : rm -rf $DEST"
