# shellcheck shell=bash
##### INSTRUCTION
#
# Bibliotheque commune a toutes les stacks (a SOURCER, pas a lancer) :
#   . "$(dirname -- "$0")/commun.sh"
#
# Ce fichier est IDENTIQUE dans toutes les stacks : ne pas le modifier ici.
# Ce qui est propre au service vit dans scripts/stack.sh, source a la fin.
#
# Contenu :
#   - chemins, messages, compose()
#   - lecture / ecriture du .env (sans jamais le sourcer : il est ecrit pour
#     compose, pas pour bash)
#   - borg : environnement, codes de sortie tolerants
#   - garde-fous (projet unique, reseau frontend, ports, version PostgreSQL)
#   - moteurs de base : dump, verification, restauration
#   - attente de sante des conteneurs
#####

# --- Chemins -----------------------------------------------------------------
# pwd -P : chemin reel. La ligne de cron et le verrou sont reperes par ce
# chemin : un lien symbolique ne doit pas les doubler.
SCRIPTS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
STACK_DIR="${STACK_DIR:-$(dirname -- "$SCRIPTS_DIR")}"
STACK_ENV="$STACK_DIR/.env"


# --- Messages ------------------------------------------------------------------
TAG="${TAG:-stack}"
# Arret par set -e : dire OU (sinon le script s'arrete sans un mot). -E : le
# piege vaut aussi dans les fonctions.
set -E
trap 'echo "[$TAG] arret inattendu : ligne $LINENO, code $?" >&2' ERR
dire()   { echo "[$TAG] $*"; }
avert()  { echo "[$TAG] [WARN] $*" >&2; }
erreur() { echo "[$TAG] ERREUR : $*" >&2; exit 1; }
etape()  { echo; echo "[$TAG] ===== $* ====="; }

demander() {  # demander <invite> [defaut] -> reponse sur stdout
  local invite="$1" defaut="${2:-}" reponse=""
  if [ -n "$defaut" ]; then
    read -r -p "$invite [$defaut] : " reponse || true
    printf '%s\n' "${reponse:-$defaut}"
  else
    read -r -p "$invite : " reponse || true
    printf '%s\n' "$reponse"
  fi
}

racine_requise() {
  [ "$(id -u)" -eq 0 ] || erreur "a lancer en root (le Makefile ajoute sudo) : les donnees appartiennent aux uid des conteneurs."
}

# Journal systeme : le verdict part en supervision avec le reste (spec §8).
journal() {  # journal <tag> <message>
  command -v logger >/dev/null && logger -t "$1" -- "$2" || true
}


# --- docker compose ------------------------------------------------------------
# On se place dans le dossier de la stack, exactement comme un humain : compose
# y trouve docker-compose.yml, l'override eventuel, le .env, et COMPOSE_FILE
# s'il est defini dans le .env (copie de secours).
compose() { (cd "$STACK_DIR" && docker compose "$@"); }


# --- .env : lecture et ecriture --------------------------------------------------
# Le .env n'est JAMAIS source : il est ecrit pour compose ($$ dans une regex
# Traefik, valeurs avec espaces...). On lit les cles une a une.

# valeur_env CLE [fichier] : derniere valeur, sans les guillemets ENCADRANTS
# seulement (un secret contenant ' ou " reste intact).
valeur_env() {
  local f="${2:-$STACK_ENV}" v
  [ -f "$f" ] || return 0
  v="$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$f" | tail -n1)"
  v="${v%"${v##*[![:space:]]}"}"
  case "$v" in
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
  esac
  printf '%s\n' "$v"
}

# ecrire_env CLE VALEUR [fichier] : remplace la premiere occurrence (ou ajoute).
# awk + ENVIRON : une passphrase base64 contient / et +, qui casseraient sed.
# `cat >` reecrit en place : proprietaire et chmod 600 conserves.
ecrire_env() {
  local f="${3:-$STACK_ENV}" tmp
  tmp="$(mktemp)"
  CLE="$1" VAL="$2" awk '
    BEGIN { cle = ENVIRON["CLE"]; val = ENVIRON["VAL"]; fait = 0 }
    $0 ~ "^[[:space:]]*" cle "[[:space:]]*=" { if (!fait) print cle "=" val; fait = 1; next }
    { print }
    END { if (!fait) print cle "=" val }' "$f" > "$tmp"
  cat "$tmp" > "$f"
  rm -f "$tmp"
}

# commenter_env CLE [fichier] : neutralise la cle sans perdre sa valeur.
commenter_env() {
  local f="${2:-$STACK_ENV}" tmp
  tmp="$(mktemp)"
  CLE="$1" awk '
    BEGIN { cle = ENVIRON["CLE"] }
    $0 ~ "^[[:space:]]*" cle "[[:space:]]*=" { print "# [secours] " $0; next }
    { print }' "$f" > "$tmp"
  cat "$tmp" > "$f"
  rm -f "$tmp"
}

# cles_env MOTIF [fichier] : noms des cles qui correspondent a une regex.
cles_env() {
  local f="${2:-$STACK_ENV}"
  sed -n 's/^[[:space:]]*\([A-Za-z_][A-Za-z0-9_]*\)[[:space:]]*=.*/\1/p' "$f" | grep -E "$1" | sort -u || true
}

# Nom du projet compose : meme regle que compose (variable du shell, puis .env,
# puis nom du dossier normalise).
nom_projet() {
  local n="${COMPOSE_PROJECT_NAME:-}"
  [ -n "$n" ] || n="$(valeur_env COMPOSE_PROJECT_NAME)"
  [ -n "$n" ] || n="$(basename -- "$STACK_DIR" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9_-')"
  printf '%s\n' "$n"
}


# --- borg ------------------------------------------------------------------------
# Lit BORG_PREFIX / BORG_REPO / BORG_PASSPHRASE dans le .env et prepare
# l'environnement. La cle SSH est DEDIEE au depot (une cle = un depot sur
# borgwarehouse) et elle seule est proposee (-oIdentitiesOnly=yes), sinon
# l'agent SSH en proposerait une autre et BWH refuserait.
borg_env() {
  BORG_PREFIX="$(valeur_env BORG_PREFIX)"
  BORG_REPO="$(valeur_env BORG_REPO)"
  BORG_PASSPHRASE="$(valeur_env BORG_PASSPHRASE)"
  SSH_KEY="$SCRIPTS_DIR/.ssh/${BORG_PREFIX}_ed25519"
  export BORG_REPO BORG_PASSPHRASE
  export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
  if [ -n "$BORG_PREFIX" ] && [ -f "$SSH_KEY" ]; then
    export BORG_RSH="/usr/bin/ssh -oStrictHostKeyChecking=accept-new -oIdentitiesOnly=yes -i $SSH_KEY"
  fi
}

borg_requis() {
  borg_env
  [ -n "$BORG_PREFIX" ] && [ -n "$BORG_REPO" ] && [ -n "$BORG_PASSPHRASE" ] \
    || erreur "BORG_PREFIX / BORG_REPO / BORG_PASSPHRASE absents du .env : lancer make init."
  command -v borg >/dev/null || erreur "borg introuvable (apt install borgbackup)."
}

# Codes borg : 0 ok, 1 avertissement (un fichier qui bouge pendant la lecture :
# l'archive est complete pour tout le reste), >= 2 vraie erreur.
borg_tolerant() {
  local rc=0
  "$@" || rc=$?
  [ "$rc" -lt 2 ] || erreur "'$1 $2' a echoue (code $rc)"
  [ "$rc" -eq 0 ] || avert "avertissement borg (code 1), voir ci-dessus."
  return 0
}

# Derniere archive de CETTE stack (le glob protege d'une autre stack qui
# partagerait le depot).
derniere_archive() {
  borg list --glob-archives "$BORG_PREFIX-*" --last 1 --format '{archive}{NL}' "$BORG_REPO"
}

# lire_archive : renseigne, pour $ARCHIVE,
#   ORIGINE  dossier de la stack au moment de la sauvegarde (commentaire pose
#            par backup.sh, a defaut le docker-compose.yml le moins profond) ;
#            vide si l'archive ne vient pas du modele
#   N        nombre de composants de ORIGINE (/poule/Gits/forgejo -> 3), pour
#            --strip-components
#   TAILLE   taille d'origine de l'archive, en octets
lire_archive() {
  local info cand
  info="$(borg info --json "$BORG_REPO::$ARCHIVE")"
  ORIGINE="$(printf '%s' "$info" | sed -n 's/.*"comment": *"stack_dir=\([^"]*\)".*/\1/p' | awk 'NR == 1')"
  if [ -z "$ORIGINE" ]; then
    # awk et sort lisent TOUT : pas de SIGPIPE pour borg (voir chemin_dump).
    cand="$(borg list --format '{path}{NL}' "$BORG_REPO::$ARCHIVE" \
      | awk '/\/docker-compose\.yml$/ { print length($0) "\t" $0 }' | sort -n | awk -F'\t' 'NR == 1 { print $2 }')"
    [ -z "$cand" ] || ORIGINE="/$(dirname -- "$cand")"
  fi
  N=0
  [ -z "$ORIGINE" ] || N="$(printf '%s\n' "${ORIGINE#/}" | awk -F/ '{ print NF }')"
  TAILLE="$(printf '%s' "$info" | grep -o '"original_size": *[0-9]*' | awk 'NR == 1' | grep -o '[0-9]*$' || true)"
  TAILLE="${TAILLE:-0}"
}

# extraire_archive <dossier neuf> <composants a retirer> <taille attendue> [options et chemins borg...]
# Toujours dans un dossier NEUF : borg extract n'efface pas ce qui n'est pas
# dans l'archive, extraire par-dessus melangerait deux etats. Root et
# --numeric-ids : les fichiers gardent les uid des conteneurs.
extraire_archive() {
  local dest="$1" strip="$2" taille="$3" libre
  shift 3
  [ ! -e "$dest" ] || erreur "$dest existe deja."
  mkdir -p "$dest"
  libre="$(df -Pk "$dest" | awk 'NR == 2 { print $4 * 1024 }')"
  [ "$taille" -lt "$libre" ] || { rmdir "$dest"; erreur "place insuffisante dans $(dirname "$dest") ($(numfmt --to=iec "$taille") demandes)."; }
  (cd "$dest" && borg extract --numeric-ids --lock-wait 300 --strip-components "$strip" \
      "$BORG_REPO::$ARCHIVE" "$@")
}


# --- Garde-fous ----------------------------------------------------------------------
verifier_frontend() {
  docker network inspect frontend >/dev/null 2>&1 \
    || { echo "[verifier] ERREUR : reseau docker 'frontend' absent (stack TraefikV3)." >&2; return 1; }
}

# Deux dossiers avec le meme nom de projet se prennent leurs conteneurs.
verifier_projet() {
  local nom ici d autres=""
  nom="$(nom_projet)"
  [ -n "$(valeur_env COMPOSE_PROJECT_NAME)" ] \
    || { echo "[verifier] ERREUR : COMPOSE_PROJECT_NAME vide dans le .env (il nomme les routeurs Traefik)." >&2; return 1; }
  case "$nom" in *[!a-z0-9-]*) echo "[verifier] ERREUR : COMPOSE_PROJECT_NAME=$nom : minuscules, chiffres et - seulement." >&2; return 1 ;; esac
  ici="$(readlink -f "$STACK_DIR")"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    [ "$(readlink -f "$d" 2>/dev/null || printf '%s' "$d")" = "$ici" ] || autres="$autres $d"
  done < <(docker ps -a --filter "label=com.docker.compose.project=$nom" \
             --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null | sort -u)
  if [ -n "$autres" ]; then
    echo "[verifier] ERREUR : le projet \"$nom\" appartient deja a :$autres" >&2
    return 1
  fi
}

# Ports non-HTTP publies (PORTS_PUBLIES de stack.sh, "service:VARIABLE") :
# libres, ou deja tenus par CE projet.
verifier_ports() {
  local p var port ok=0 tenu
  for p in "${PORTS_PUBLIES[@]}"; do
    var="${p#*:}"; port="$(valeur_env "$var")"
    [ -n "$port" ] || { echo "[verifier] ERREUR : $var vide dans le .env." >&2; ok=1; continue; }
    tenu="$(docker ps --filter "publish=$port" --format '{{.Label "com.docker.compose.project"}}' | awk 'NR == 1')"
    if [ -n "$tenu" ] && [ "$tenu" != "$(nom_projet)" ]; then
      echo "[verifier] ERREUR : port $port ($var) deja publie par le projet $tenu." >&2; ok=1
    elif [ -z "$tenu" ] && [ -n "$(ss -ltnH "sport = :$port" 2>/dev/null)" ]; then
      echo "[verifier] ERREUR : port $port ($var) deja ecoute sur l'hote." >&2; ok=1
    fi
  done
  return $ok
}

# PostgreSQL : le tag doit etre EXACTEMENT la version des donnees. Une image
# plus recente ne monte pas la base : elle en cree une VIDE a cote.
verifier_postgres() {
  [ "$DB_ENGINE" = postgres ] || return 0
  local tag dir vers
  tag="$(valeur_env POSTGRES_TAG)"
  dir="$STACK_DIR/$DB_DIR"
  [ -n "$tag" ] || { echo "[verifier] ERREUR : POSTGRES_TAG vide." >&2; return 1; }
  case "$tag" in *[!0-9]*) echo "[verifier] ERREUR : POSTGRES_TAG=$tag : une majeure seule (ex. 18)." >&2; return 1 ;; esac
  [ -d "$dir" ] || return 0
  # db/ appartient a l'uid postgres : lecture via un conteneur jetable.
  vers="$(docker run --rm --network none --entrypoint sh -v "$dir:/d:ro" "postgres:$tag-bookworm" \
          -c 'cat /d/PG_VERSION /d/*/docker/PG_VERSION 2>/dev/null' </dev/null | sort -u | tr '\n' ' ')"
  vers="${vers% }"
  [ -n "$vers" ] || return 0
  if [ "$vers" != "$tag" ]; then
    echo "[verifier] ERREUR : la base est en PostgreSQL $vers, POSTGRES_TAG=$tag." >&2
    echo "           Une autre image creerait une base VIDE a cote. Remettre POSTGRES_TAG=$vers." >&2
    return 1
  fi
}

# Un *_HOST du .env est un nom PUBLIC : make secours le renomme en -secours et
# exige qu'il reponde. Un *_HOST qui n'est dans aucune regle Traefik (nom d'un
# service interne, reste d'un ancien .env) ferait echouer cette preuve en 404.
# Avertissement seulement : la stack demarre quand meme.
verifier_hotes() {
  local config k v
  config="$(compose config 2>/dev/null)" || return 0   # compose config signale deja l'erreur
  config="$(printf '%s\n' "$config" | grep -E 'traefik\.http\.routers\.[^.]+\.rule' || true)"
  for k in $(cles_env '_HOST$'); do
    case "$k" in *MAIL*|*SMTP*) continue ;; esac
    v="$(valeur_env "$k")"
    [ -n "$v" ] || continue
    case "$config" in
      *"\`$v\`"*) : ;;
      *) avert "$k=$v n'est dans aucune regle Traefik : make secours le prendrait pour un domaine public et echouerait. Le retirer du .env s'il ne sert pas (un nom de service interne se fixe dans le compose)." ;;
    esac
  done
  return 0
}

verifier_tout() {
  local ok=0
  verifier_frontend || ok=1
  verifier_projet   || ok=1
  verifier_ports    || ok=1
  verifier_postgres || ok=1
  verifier_hotes
  return $ok
}


# --- Moteurs de base -------------------------------------------------------------------
# Le dump est depose DANS la stack (scripts/dump/) pour partir dans la meme
# archive que les fichiers : tout est coherent au meme instant.
DUMP_DIR="$SCRIPTS_DIR/dump"

dump_none() { :; }

dump_postgres() {
  # User et base lus DANS le conteneur : le mot de passe ne transite pas ici.
  compose exec -T "$DB_SERVICE" sh -c 'exec pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' \
    > "$DUMP_DIR/base.dump" </dev/null
  [ -s "$DUMP_DIR/base.dump" ] || erreur "dump PostgreSQL vide."
}

# MariaDB >= 11 n'a plus mysqldump / mysql (seulement mariadb-dump / mariadb) :
# on prend celui qui existe dans l'image. Mot de passe root par MYSQL_PWD, pas
# en argument (-p...) : un argument se lit dans /proc de l'hote le temps de la
# commande.
dump_mysql() {
  compose exec -T "$DB_SERVICE" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec "$(command -v mariadb-dump || command -v mysqldump)" -u root \
      --single-transaction --quick --routines --triggers "$MYSQL_DATABASE"' \
    > "$DUMP_DIR/base.sql" </dev/null
  [ -s "$DUMP_DIR/base.sql" ] || erreur "dump MySQL vide."
}

dump_sqlite() {
  # API Online Backup : snapshot coherent pendant que l'application tourne.
  command -v sqlite3 >/dev/null || erreur "sqlite3 introuvable (apt install sqlite3)."
  local f
  for f in "${SQLITE_FILES[@]}"; do
    mkdir -p "$DUMP_DIR/$(dirname -- "$f")"
    sqlite3 "$STACK_DIR/$f" ".backup '$DUMP_DIR/$f'"
  done
}

# verifier_dump_<moteur> <archive> : lit le dump EN UNE SEULE PASSE, sans rien
# ecrire sur le disque. Jamais de grep -q / head : ils fermeraient le tuyau,
# borg prendrait un SIGPIPE (141) et on jugerait borg au lieu du dump.
# Pipes sous « set -eo pipefail » : le lecteur doit TOUT lire (pas de exit
# dans awk, pas de head ni de grep -q). S'il s'arrete avant la fin, l'ecrivain
# recoit SIGPIPE, le pipe echoue et le script meurt sans message (vu sur un
# check : arret net, verdict ko erreurs=0, selon la taille de la liste).
chemin_dump() {  # <nom de fichier> -> chemin dans l'archive, ou vide
  printf '%s\n' "$CONTENU" | awk -F'\t' -v n="/scripts/dump/$1" '!t && $1 > 0 && substr($2, length($2) - length(n) + 1) == n {print $2; t = 1}'
}

verifier_dump_none() { :; }

verifier_dump_postgres() {
  local p; p="$(chemin_dump base.dump)"
  [ -n "$p" ] || { ko "aucun dump PostgreSQL dans l'archive."; return; }
  [ -n "$(compose ps -q "$DB_SERVICE")" ] || { ko "$DB_SERVICE arrete : impossible de derouler le dump."; return; }
  set +o pipefail
  # pg_restore -f /dev/null deroule le dump ENTIER (la table des matieres est
  # au debut : verifier l'en-tete ne prouverait rien). Celui du conteneur :
  # meme version que pg_dump.
  if borg extract --stdout "$BORG_REPO::$1" "$p" 2>/dev/null \
      | compose exec -T "$DB_SERVICE" pg_restore -f /dev/null 2>/dev/null; then
    ok "dump PostgreSQL complet et lisible par pg_restore"
  else
    ko "dump PostgreSQL ILLISIBLE ou TRONQUE : sauvegarde non restaurable."
  fi
  set -o pipefail
}

verifier_dump_mysql() {
  local p v; p="$(chemin_dump base.sql)"
  [ -n "$p" ] || { ko "aucun dump MySQL dans l'archive."; return; }
  # Une passe awk : marqueur de fin de mysqldump + motifs propres au service.
  v="$(borg extract --stdout "$BORG_REPO::$1" "$p" | MOTIFS="$(printf '%s\n' "${MOTIFS_DUMP[@]}")" awk '
    BEGIN { n = split(ENVIRON["MOTIFS"], m, "\n"); for (i = 1; i <= n; i++) if (m[i] != "") vu[m[i]] = 0 }
    /^-- Dump completed/ { fin = 1 }
    { for (k in vu) if (!vu[k] && index($0, k)) vu[k] = 1 }
    END { manque = ""; for (k in vu) if (!vu[k]) manque = manque " [" k "]"; print (fin + 0) "|" manque }')"
  [ "${v%%|*}" = 1 ] && ok "dump MySQL complet (-- Dump completed)" \
                     || ko "dump MySQL TRONQUE : pas de marqueur de fin."
  [ -z "${v#*|}" ] || ko "motifs absents du dump :${v#*|}"
}

verifier_dump_sqlite() {
  local f p
  for f in "${SQLITE_FILES[@]}"; do
    p="$(chemin_dump "$f")"
    if [ -z "$p" ]; then ko "snapshot SQLite absent : $f"; continue; fi
    set +o pipefail
    if [ "$(borg extract --stdout "$BORG_REPO::$1" "$p" | head -c 15)" = "SQLite format 3" ]; then
      ok "snapshot SQLite valide : $f"
    else
      ko "snapshot SQLite corrompu : $f"
    fi
    set -o pipefail
  done
}

# restaurer_<moteur> : la base a ete demarree SEULE, vide, par l'image.
restaurer_none() { :; }

restaurer_postgres() {
  [ -s "$DUMP_DIR/base.dump" ] || erreur "dump absent : $DUMP_DIR/base.dump"
  compose exec -T "$DB_SERVICE" sh -c 'exec pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --exit-on-error --no-owner --role="$POSTGRES_USER"' \
    < "$DUMP_DIR/base.dump"
}

restaurer_mysql() {
  [ -s "$DUMP_DIR/base.sql" ] || erreur "dump absent : $DUMP_DIR/base.sql"
  # MYSQL_PWD : voir dump_mysql.
  compose exec -T "$DB_SERVICE" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec "$(command -v mariadb || command -v mysql)" -u root "$MYSQL_DATABASE"' \
    < "$DUMP_DIR/base.sql"
}

restaurer_sqlite() {
  local f
  for f in "${SQLITE_FILES[@]}"; do
    [ -s "$DUMP_DIR/$f" ] || erreur "snapshot absent : $DUMP_DIR/$f"
    cp -a "$DUMP_DIR/$f" "$STACK_DIR/$f"
  done
}


# --- Sante des conteneurs -------------------------------------------------------------
# attendre_sante <timeout_s> [service...] : chaque conteneur doit etre
# "healthy" (ou "running" s'il n'a pas de healthcheck). On n'abandonne pas sur
# "unhealthy" tant que le conteneur tourne sans redemarrer : une migration de
# schema peut rendre une app muette plusieurs minutes.
attendre_sante() {
  local timeout="$1" attente=0 c etat tous
  shift
  while :; do
    tous=1
    for c in $(compose ps -q "$@"); do
      etat="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}} {{.State.Running}} {{.RestartCount}}' "$c")"
      case "$etat" in
        "healthy "*|"running true"*) : ;;
        *" false "*|*" true "[1-9]*) dire "conteneur $(docker inspect -f '{{.Name}}' "$c") : $etat"; return 1 ;;
        *) tous=0 ;;
      esac
    done
    [ "$tous" = 1 ] && [ -n "$(compose ps -q "$@")" ] && return 0
    [ "$attente" -lt "$timeout" ] || return 1
    sleep 5; attente=$((attente + 5))
  done
}


# --- Ce qui est propre a la stack ---------------------------------------------------------
# Valeurs par defaut, puis stack.sh les surcharge.
APP_SERVICE="" DB_ENGINE=none DB_SERVICE="" DB_DIR=db
EXCLUDES=() FICHIERS_ATTENDUS=(.env docker-compose.yml) MOTIFS_DUMP=() SQLITE_FILES=()
PORTS_PUBLIES=() SECOURS_EXCLUDES=() QUOTA_DEFAUT_GO=10 HEALTH_TIMEOUT=600
avant_sauvegarde() { :; }
apres_sauvegarde() { :; }
verifier_secours() { :; }
# shellcheck source=stack.sh
. "$SCRIPTS_DIR/stack.sh"
