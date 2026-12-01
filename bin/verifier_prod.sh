#!/bin/bash
# =============================================================================
# bin/verifier_prod.sh — Ce qui manque a cette machine pour tenir en prod
# / bin/verifier_prod.sh — What this machine still lacks for production
#
# S'EXECUTE DEPUIS L'HOTE.   Lance par :  make verif-prod
# Appele aussi par `make install`, avec `--a-l-installation`.
#
# CE QU'IL REGARDE
#
#   Configuration   secrets vides ou d'exemple, DEBUG et NGINX_CONF
#                   coherents, APP_HOST renseigne
#   Sauvegarde      depot borg declare dans le .env. La preuve complete
#                   (fraicheur, contenu, dump deroule, supervision) est
#                   `make check` : elle demande root, ce bilan non.
#
# POURQUOI CES CONTROLES-LA
#
# Aucun des trois defauts qu'il cherche ne se signale tout seul :
#   - une prod tournant avec la SECRET_KEY du fichier d'exemple
#     fonctionne parfaitement, jusqu'au jour ou quelqu'un forge une
#     session ;
#   - `DEBUG=true` avec la conf nginx de prod envoie `/` vers le port
#     8001, ou personne n'ecoute : 502 sur tout le site ;
#   - un depot jamais configure, c'est une sauvegarde qui n'existe pas,
#     et rien ne le dit avant le jour ou on en a besoin.
# / None of these announces itself; each shows up at the worst moment.
#
# DEUX COMPORTEMENTS
#
#   make verif-prod              controle TOUT, sort en code non nul au
#                                moindre probleme (utilisable en
#                                monitoring)
#   --a-l-installation           saute tout sur un poste de dev
#                                (DEBUG=true) : la sauvegarde borg n'y a
#                                pas de sens. Sur une machine de prod, il
#                                affiche le bilan sans jamais faire
#                                echouer l'installation — le depot se
#                                cree DEPUIS la machine installee, exiger
#                                qu'il existe deja tiendrait de l'oeuf et
#                                de la poule.
# / Standalone: checks everything, non-zero on any problem. At install
# time: skipped on a dev box, advisory on production.
# =============================================================================
set -uo pipefail

REPERTOIRE_DU_SCRIPT="$(cd -- "$(dirname -- "$0")" && pwd)"
REPERTOIRE_DU_PROJET="$(dirname "$REPERTOIRE_DU_SCRIPT")"
FICHIER_ENV="${ENV_FILE:-$REPERTOIRE_DU_PROJET/.env}"

A_L_INSTALLATION=0
[ "${1:-}" = "--a-l-installation" ] && A_L_INSTALLATION=1

NOMBRE_D_ERREURS=0
ok()   { echo "  [ok]   $*"; }
ko()   { echo "  [KO]   $*"; NOMBRE_D_ERREURS=$((NOMBRE_D_ERREURS + 1)); }
note() { echo "  [--]   $*"; }

if [ ! -f "$FICHIER_ENV" ]; then
    echo "[prod] .env introuvable : $FICHIER_ENV" >&2
    exit 1
fi
# Le .env n'est JAMAIS source : il est ecrit pour docker compose, pas
# pour bash (`UID` y serait en lecture seule, une valeur avec espaces
# casserait la ligne). On lit les cles une a une, comme scripts/commun.sh.
# / The .env is never sourced: it is written for compose, not bash.
lire_env() {  # lire_env CLE -> derniere valeur, sans guillemets encadrants
    local valeur
    valeur="$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$FICHIER_ENV" | tail -n1)"
    valeur="${valeur%\"}"; valeur="${valeur#\"}"
    valeur="${valeur%\'}"; valeur="${valeur#\'}"
    printf '%s\n' "$valeur"
}
DEBUG="$(lire_env DEBUG)"
NGINX_CONF="$(lire_env NGINX_CONF)"
APP_HOST="$(lire_env APP_HOST)"
# Lues par indirection (`${!variable}`) dans la boucle des secrets.
# / Read through indirection in the secrets loop.
# shellcheck disable=SC2034
SECRET_KEY="$(lire_env SECRET_KEY)"
# shellcheck disable=SC2034
POSTGRES_PASSWORD="$(lire_env POSTGRES_PASSWORD)"
BORG_REPO="$(lire_env BORG_REPO)"

# Sur un poste de dev, ces controles n'ont pas de sens : ni depot borg,
# ni secrets de production. / On a dev box these checks are
# meaningless.
EN_DEV=0
case "${DEBUG:-}" in
    true|True|TRUE|1|yes) EN_DEV=1 ;;
esac
if [ "$A_L_INSTALLATION" = 1 ] && [ "$EN_DEV" = 1 ]; then
    echo "[prod] poste de developpement (DEBUG=true) — verifications de production sautees."
    exit 0
fi

echo
echo "[prod] Bilan de production — $REPERTOIRE_DU_PROJET"
echo


#### 1. CONFIGURATION ####
echo "1. Configuration"

# Les valeurs du fichier d'exemple, restees telles quelles.
# / The example file's values, left as they are.
MOTIF_D_EXEMPLE="CHANGEZ_MOI"
for variable in SECRET_KEY POSTGRES_PASSWORD; do
    valeur="${!variable:-}"
    if [ -z "$valeur" ]; then
        ko "$variable est vide dans le .env."
    elif case "$valeur" in *"$MOTIF_D_EXEMPLE"*) true ;; *) false ;; esac; then
        ko "$variable porte encore la valeur du fichier d'exemple."
    else
        ok "$variable renseignee."
    fi
done

# `example.com` n'est pas qu'un detail de forme : c'est la valeur que
# `bin/configurer_env.sh` ecrit quand il tourne SANS TERMINAL, faute de
# pouvoir poser la question. Une prod installee par un script part donc
# avec ce domaine-la, traefik route un hote qui n'existe pas, et le
# bilan dirait « rien a signaler » s'il se contentait du non-vide.
# / It is the value written when the config script runs with no
# terminal: a scripted production install starts with a fake domain.
case "${APP_HOST:-}" in
    "")
        ko "APP_HOST est vide : traefik ne peut router aucun hote."
        ;;
    *example.com|*example.org|*exemple.fr)
        ko "APP_HOST vaut $APP_HOST — le domaine d'exemple. Traefik route un hote qui n'existe pas."
        ;;
    *)
        ok "APP_HOST : $APP_HOST"
        ;;
esac

# DEBUG et NGINX_CONF vont ENSEMBLE. En dev, runserver sert le HTTP et
# le WebSocket sur 8000 ; en prod, gunicorn tient le 8001 et daphne le
# 8000. Croiser les deux reglages donne un site entierement en 502.
# / DEBUG and NGINX_CONF must move together, or the whole site 502s.
CONF_NGINX="${NGINX_CONF:-default.conf}"
if [ "$EN_DEV" = 1 ] && [ "$CONF_NGINX" != "dev.conf" ]; then
    ko "DEBUG=true avec NGINX_CONF=$CONF_NGINX : nginx enverrait / vers le port 8001, ou personne n'ecoute (502 sur tout le site)."
elif [ "$EN_DEV" = 0 ] && [ "$CONF_NGINX" = "dev.conf" ]; then
    ko "DEBUG=false avec NGINX_CONF=dev.conf : gunicorn tourne sur 8001 mais ne recevrait aucun trafic."
else
    ok "DEBUG et NGINX_CONF coherents (DEBUG=${DEBUG:-non defini}, $CONF_NGINX)."
fi

if [ "$EN_DEV" = 1 ]; then
    note "DEBUG=true : cette machine n'est PAS une machine de production."
fi


#### 2. SAUVEGARDE ####
echo
echo "2. Sauvegarde"

# Ce bilan tourne sans root : il ne peut ni lire le crontab de root, ni
# derouler le dump. Il dit seulement si un depot est declare. La vraie
# preuve est `make check` (root) : fraicheur de la derniere archive,
# contenu, dump deroule en entier, supervision.
# / Without root this report only checks that a repository is declared;
# `make check` is the real proof.
if [ -z "${BORG_REPO:-}" ]; then
    ko "aucun depot borg dans le .env : la sauvegarde n'existe pas. La configurer :  make init"
else
    ok "depot declare : $BORG_REPO"
    note "restaurabilite reelle : make check (root, deroule le dump)"
fi


#### VERDICT ####
echo
if [ "$NOMBRE_D_ERREURS" -eq 0 ]; then
    echo "[prod] Rien a signaler."
    exit 0
fi

echo "[prod] $NOMBRE_D_ERREURS point(s) a regler avant de considerer cette machine comme une prod."
if [ "$A_L_INSTALLATION" = 1 ]; then
    # A l'installation, on informe : on n'arrete pas. Le depot borg se
    # cree DEPUIS la machine installee. / At install time we inform.
    echo "[prod] (l'installation continue : ce bilan n'est qu'un avertissement)"
    exit 0
fi
exit 1
