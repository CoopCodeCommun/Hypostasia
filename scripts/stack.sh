# shellcheck shell=bash
# shellcheck disable=SC2034  # variables lues par commun.sh et les scripts
##### INSTRUCTION
#
# CE QUI DISTINGUE LA STACK HYPOSTASIA. C'est le SEUL fichier .sh de scripts/
# a adapter : les autres sont identiques dans toutes les stacks (copies du
# modele stack-service) et ne se modifient pas ici.
#
# Source par commun.sh, apres ses valeurs par defaut.
#
# Les scripts Python de scripts/ (verifier_les_maquettes.py...) sont des
# outils de dev du projet : ils n'ont rien a voir avec la sauvegarde.
#
# Verrouille par front/tests/test_stack_service.py.
#####

# Service applicatif principal (nom dans docker-compose.yml).
APP_SERVICE=web

# Moteur de base. PostgreSQL monte ./db : ces fichiers bruts sont EXCLUS de
# l'archive, la sauvegarde passe par un dump coherent. Les copier a chaud
# donnerait une base corrompue.
DB_ENGINE=postgres
DB_SERVICE=postgres
DB_DIR=db

# Exclusions EN PLUS des communes (.git, scripts/.ssh, db/, verrous).
# Le conteneur web monte TOUT le depot dans /app, avec HOME=/app : il y ecrit
# son environnement Python (.venv, ~6 Go), le cache des modeles et de uv
# (.cache, ~3 Go) et ses fichiers de session. Tout cela se reconstruit seul :
# bin/install.sh relance `uv sync`, les modeles se retelechargent.
# media/ n'est PAS exclu : les PDF, audios et transcriptions sont hors git et
# irremplacables.
# staticfiles/ n'est PAS exclu non plus, bien qu'il se reconstruise : nginx le
# monte. Absent apres make restore ou make secours, Docker le creerait en root,
# et collectstatic (uid 1000) ne pourrait plus y ecrire. Il pese quelques Mo.
EXCLUDES=(
  .venv
  .cache
  .local
  .config
  .pki
  .ruff_cache
  .bash_history
  logs
  tmp
  dist
)

# Ce que make check exige de trouver dans l'archive.
FICHIERS_ATTENDUS=(.env docker-compose.yml manage.py media/)

# Aucun port non-HTTP : tout passe par Traefik.
PORTS_PUBLIES=()

# Rien d'exclu de la copie de secours : media/ tient en moins d'un Go.
SECOURS_EXCLUDES=()

QUOTA_DEFAUT_GO=20
# Attente max du retour au vert, en secondes. Apres make secours ou make
# restore, .venv et .cache sont absents (exclus de l'archive) : le premier
# demarrage refait `uv sync` et retelecharge les modeles (Docling, juges
# locaux). Compter une demi-heure sur une connexion moyenne.
HEALTH_TIMEOUT=2400


# --- Hook OBLIGATOIRE pour make secours ------------------------------------------------
# Ce qui parle DEHORS dans Hypostasia :
#   - les fournisseurs de modeles (Google, OpenAI, Anthropic, Mistral,
#     OpenRouter, Ollama distant) : chaque appel est FACTURE ;
#   - les mails : le recapitulatif du matin, envoye par celery_beat a tous
#     les utilisateurs, et les mails d'invitation.
# Le generique a deja mis *MAIL*_HOST a smtp.invalid. On va plus loin : les
# mails partent dans la console, quel que soit le reglage SMTP.
# Le .env de la COPIE est lu par Django (load_dotenv dans settings.py) : le
# modifier ici suffit.
apres_restauration() {
  local cle_api
  for cle_api in $(cles_env '_API_KEY$'); do
    ecrire_env "$cle_api" ""
  done
  ecrire_env EMAIL_BACKEND django.core.mail.backends.console.EmailBackend
}

# Preuve metier : la base restauree porte des notes.
verifier_secours() {
  compose exec -T "$APP_SERVICE" python manage.py shell -c \
    "from core.models import Page; raise SystemExit(0 if Page.objects.exists() else 1)" </dev/null
}
