#!/bin/bash
set -euo pipefail

##### INSTRUCTION
#
# Configure (ou reprend) la sauvegarde de la stack vers borgwarehouse (BWH).
# Lance par :  make init   (sudo ; interactif)
#
# Selon l'etat du .env et du depot :
#
#   pas de BORG_REPO                 NOUVEAU : cle SSH dediee, depot via l'API
#                                    (ou a la main), passphrase, borg init,
#                                    coffre, cron, logrotate, 1re sauvegarde, check
#   depot vide (init interrompu)     REPRISE la ou il s'est arrete
#   cle absente, BORG_* presents     SERVEUR NEUF : nouvelle cle a coller dans le
#                                    depot BWH (elle remplace l'ancienne)
#   depot AVEC archives, lisible     rien a regenerer : cron + logrotate + check
#   depot illisible (autre raison)   REFUS, rien n'est modifie
#
# Invariant : ne JAMAIS generer une passphrase pour un depot qui a des archives
# (elles deviendraient definitivement illisibles).
#
# TOKEN BWH : un seul appel API, le POST qui cree le depot. Un token avec la
# SEULE permission "create" suffit (Account > Integrations) ; tout le reste
# passe par SSH avec la cle dediee. Jamais stocke. Lu dans BW_API_TOKEN, puis
# borgwarehouse_ccc_api (nom exporte sur les serveurs de prod), sinon au clavier.
# URL et port SSH par defaut : BWH_URL et BWH_SSH_PORT de l'environnement.
#####

TAG=init
. "$(dirname -- "$0")/commun.sh"

racine_requise
[ -t 0 ] || erreur "make init est interactif : le lancer depuis un terminal."
[ -f "$STACK_ENV" ] || erreur ".env absent : make env d'abord."
for outil in borg ssh-keygen openssl curl crontab flock; do
  command -v "$outil" >/dev/null || erreur "$outil introuvable."
done

PROJET="$(nom_projet)"
SCRIPT_BACKUP="$SCRIPTS_DIR/backup.sh"
SCRIPT_CHECK="$SCRIPTS_DIR/check_backup.sh"
borg_env


#### 0. ETAT DU DEPOT ####
ETAT=nouveau
if [ -n "$BORG_REPO" ]; then
  [ -n "$BORG_PREFIX" ] || erreur "BORG_REPO est dans le .env mais pas BORG_PREFIX : a completer."
  if [ ! -f "$SSH_KEY" ]; then
    [ -n "$BORG_PASSPHRASE" ] || erreur "BORG_REPO sans cle ni passphrase : remettre la passphrase du coffre dans le .env."
    dire "serveur neuf (ou cle perdue) : nouvelle cle SSH pour le depot $BORG_REPO."
    mkdir -p "$SCRIPTS_DIR/.ssh"; chmod 700 "$SCRIPTS_DIR/.ssh"
    ssh-keygen -t ed25519 -N '' -C "borg-$BORG_PREFIX" -f "$SSH_KEY" >/dev/null
    echo
    dire "Dans borgwarehouse, ouvrir le depot et REMPLACER sa cle SSH par :"
    echo; cat "$SSH_KEY.pub"; echo
    demander "Entree quand c'est fait" >/dev/null
    borg_env
  fi
  ERR="$(mktemp)"
  if ARCHIVES="$(borg list --short "$BORG_REPO" 2>"$ERR" </dev/null)"; then
    if [ -n "$ARCHIVES" ]; then ETAT=archives; else ETAT=vide; fi
  elif grep -qiE 'does not exist|is not a valid repository' "$ERR"; then
    ETAT=non_initialise
  else
    echo >&2; sed 's/^/         /' "$ERR" >&2; rm -f "$ERR"
    erreur "depot $BORG_REPO illisible. Il a peut-etre des archives : rien n'est modifie.
         Causes : BWH arrete, sauvegarde en cours (verrou), cle refusee, passphrase fausse."
  fi
  rm -f "$ERR"
fi
dire "etat : $ETAT"


#### 1. FREQUENCE ####
echo
dire "Frequence : 1) quotidienne (recommande)  2) hebdomadaire  3) aucune (cron a la main)"
case "$(demander "Choix" 1)" in
  2) JOURS=0;   ALERTE=864000; AGE_MAX=169 ;;
  3) JOURS="";  ALERTE=90000;  AGE_MAX=25  ;;
  *) JOURS="*"; ALERTE=90000;  AGE_MAX=25  ;;
esac
PLANIF=""
if [ -n "$JOURS" ]; then
  # Une heure differente par stack : deux borg create simultanes se genent.
  HEURE="$(demander "Heure (0-23, une autre par stack sur ce serveur)" 3)"
  case "$HEURE" in [0-9]|1[0-9]|2[0-3]) : ;; *) erreur "heure invalide." ;; esac
  PLANIF="$((RANDOM % 60)) $HEURE * * $JOURS"
fi
ecrire_env AGE_MAX_HEURES "$AGE_MAX"


#### 2. NOUVEAU DEPOT ####
if [ "$ETAT" = nouveau ]; then
  BORG_PREFIX="$(demander "Prefixe des archives (nomme aussi la cle SSH)" "$PROJET-$(hostname -s)")"
  case "$BORG_PREFIX" in ''|*[!a-zA-Z0-9_-]*) erreur "prefixe : lettres, chiffres, - et _ seulement." ;; esac
  SSH_KEY="$SCRIPTS_DIR/.ssh/${BORG_PREFIX}_ed25519"
  if [ ! -f "$SSH_KEY" ]; then
    mkdir -p "$SCRIPTS_DIR/.ssh"; chmod 700 "$SCRIPTS_DIR/.ssh"
    ssh-keygen -t ed25519 -N '' -C "borg-$BORG_PREFIX" -f "$SSH_KEY" >/dev/null
  fi
  chmod 600 "$SSH_KEY"
  export BORG_RSH="/usr/bin/ssh -oStrictHostKeyChecking=accept-new -oIdentitiesOnly=yes -i $SSH_KEY"

  BW_URL="$(demander "URL de borgwarehouse" "${BWH_URL:-http://localhost:3000}")"
  BW_URL="${BW_URL%/}"
  BW_HOTE="$(printf '%s' "$BW_URL" | sed -e 's#^https\?://##' -e 's#[:/].*##')"
  # Defaut : 2222 pour un BWH local (README borgwarehouse), 2226 pour celui de
  # Code Commun. BWH_SSH_PORT de l'environnement l'emporte.
  case "$BW_HOTE" in localhost|127.0.0.1) defaut_port=2222 ;; *) defaut_port=2226 ;; esac
  BW_PORT="$(demander "Port SSH de borgwarehouse" "${BWH_SSH_PORT:-$defaut_port}")"
  # Tester AVANT de creer le depot : un mauvais port se voit ici, pas apres.
  timeout 5 bash -c "exec 3<>/dev/tcp/$BW_HOTE/$BW_PORT" 2>/dev/null \
    || erreur "SSH de borgwarehouse injoignable sur $BW_HOTE:$BW_PORT (mauvais port ? pare-feu ?)."
  TOKEN="${BW_API_TOKEN:-${borgwarehouse_ccc_api:-}}"
  if [ -z "$TOKEN" ]; then
    read -r -s -p "[init] Token API BWH, permission 'create' seule (vide = a la main) : " TOKEN || true
    echo
  fi
  if [ -n "$TOKEN" ]; then
    QUOTA="$(demander "Quota du depot (Go)" "$QUOTA_DEFAUT_GO")"
    case "$QUOTA" in ''|*[!0-9]*) erreur "quota : un entier." ;; esac
    REPONSE="$(curl -sS --fail-with-body -X POST "$BW_URL/api/v1/repositories" \
      -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
      --data-binary @- <<EOF
{"alias": "$BORG_PREFIX", "sshPublicKey": "$(cat "$SSH_KEY.pub")", "storageSize": $QUOTA,
 "comment": "$PROJET - cree par make init", "alert": $ALERTE, "lanCommand": false, "appendOnlyMode": false}
EOF
)" || erreur "appel API BWH refuse (token ? URL ?). Relancer make init : rien n'est perdu."
    # Reponse {"id":2,"repositoryName":"c1ddd097"} : l'adresse SSH est deterministe.
    NOM="$(printf '%s' "$REPONSE" | sed -n 's/.*"repositoryName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
    [ -n "$NOM" ] || erreur "reponse inattendue de l'API : $REPONSE"
    BORG_REPO="ssh://borgwarehouse@$BW_HOTE:$BW_PORT/./$NOM"
    dire "depot cree : $NOM"
  else
    dire "Sur $BW_URL : New repository, coller cette cle, regler Alert ($((ALERTE / 3600)) h),"
    dire "puis copier l'adresse SSH du depot (icone en haut a droite de la vignette)."
    echo; cat "$SSH_KEY.pub"; echo
    BORG_REPO="$(demander "Adresse SSH du depot")"
  fi
  case "$BORG_REPO" in ssh://*|/*) : ;; *) erreur "adresse : ssh://... ou /chemin." ;; esac
  BORG_PASSPHRASE="$(openssl rand -base64 32)"
  # .env ecrit AVANT borg init : un echec ensuite ne perd pas la passphrase.
  ecrire_env BORG_PREFIX "$BORG_PREFIX"
  ecrire_env BORG_REPO "$BORG_REPO"
  ecrire_env BORG_PASSPHRASE "'$BORG_PASSPHRASE'"
  chmod 600 "$STACK_ENV"
  borg_env
  ETAT=non_initialise
fi

if [ "$ETAT" = non_initialise ]; then
  [ -n "$BORG_PASSPHRASE" ] || { BORG_PASSPHRASE="$(openssl rand -base64 32)"; ecrire_env BORG_PASSPHRASE "'$BORG_PASSPHRASE'"; borg_env; }
  dire "borg init (repokey-blake2)..."
  borg init -e repokey-blake2 "$BORG_REPO"
  ETAT=vide
fi


#### 3. COFFRE ####
if [ "$ETAT" = vide ]; then
  echo
  echo "================================================================"
  echo " A METTRE AU COFFRE-FORT, MAINTENANT. Sans passphrase et cle borg,"
  echo " les archives sont un bloc chiffre definitivement illisible. Sans"
  echo " depot et prefixe, on ne sait pas ou les chercher."
  echo "================================================================"
  echo "Depot      : $BORG_REPO"
  echo "Prefixe    : $BORG_PREFIX"
  echo "Passphrase : $BORG_PASSPHRASE"
  echo "Cle du depot (borg key export) :"
  borg key export "$BORG_REPO"
  echo
  [ "$(demander "Taper OUI quand c'est au coffre")" = OUI ] \
    || erreur "abandon. Depot et .env en place : relancer make init pour reprendre."
fi


#### 4. CRON ROOT + LOGROTATE ####
LOG="/var/log/borg-$BORG_PREFIX.log"
if [ -n "$PLANIF" ]; then
  LIGNE="$PLANIF (bash $SCRIPT_BACKUP && bash $SCRIPT_CHECK) >> $LOG 2>&1"
  ACTUEL="$(crontab -l 2>/dev/null || true)"
  # Chemin absolu : plusieurs stacks cohabitent. Lignes commentees ignorees.
  if grep -v '^[[:space:]]*#' <<<"$ACTUEL" | grep -Fq -- "$SCRIPT_BACKUP"; then
    dire "ligne de cron deja presente : inchangee."
  else
    printf '%s\n%s\n' "$ACTUEL" "$LIGNE" | grep -v '^[[:space:]]*$' | crontab -
    dire "cron root : $LIGNE"
  fi
fi
cat > "/etc/logrotate.d/borg-$BORG_PREFIX" <<EOF
$LOG {
    weekly
    rotate 8
    compress
    missingok
    notifempty
}
EOF
dire "logrotate : /etc/logrotate.d/borg-$BORG_PREFIX"


#### 5. PREMIERE SAUVEGARDE ET VERIFICATION ####
if [ "$ETAT" = vide ]; then
  etape "premiere sauvegarde"
  bash "$SCRIPT_BACKUP"
fi
etape "verification"
bash "$SCRIPT_CHECK"
dire "termine."
