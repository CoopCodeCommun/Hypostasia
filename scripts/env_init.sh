#!/bin/bash
set -euo pipefail

##### INSTRUCTION
#
# Prepare le .env de la stack. Lance par :  make env   (rejouable)
#
#   1. env_example -> .env s'il n'existe pas (chmod 600)
#   2. demande COMPOSE_PROJECT_NAME, puis chaque *_HOST et *_PORT vide
#   3. genere les valeurs VIDES precedees d'une ligne "# @genere" dans
#      env_example (openssl rand -hex 32 : aucun caractere qui gene compose).
#      "# @genere-mdp" : idem + "-Aa" (apps qui exigent majuscule et
#      caractere special dans un mot de passe)
#   4. liste les variables obligatoires (${VAR:?} du compose) encore vides,
#      puis valide avec docker compose config
#
# Ne touche JAMAIS a une valeur deja remplie : un mot de passe de base change
# apres l'initialisation de la base, c'est une app qui ne s'y connecte plus.
#####

TAG="env"
. "$(dirname -- "$0")/commun.sh"

EXEMPLE="$STACK_DIR/env_example"
[ -f "$EXEMPLE" ] || erreur "env_example absent."

if [ ! -f "$STACK_ENV" ]; then
  cp "$EXEMPLE" "$STACK_ENV"
  dire ".env cree depuis env_example."
fi
chmod 600 "$STACK_ENV"

# 2. Nom du projet, hotes, ports.
if [ -z "$(valeur_env COMPOSE_PROJECT_NAME)" ]; then
  defaut="$(basename -- "$STACK_DIR" | tr 'A-Z_' 'a-z-' | tr -cd 'a-z0-9-')"
  n="$(demander "COMPOSE_PROJECT_NAME (unique sur le serveur : minuscules, chiffres, -)" "$defaut")"
  case "$n" in ''|*[!a-z0-9-]*) erreur "nom invalide : $n" ;; esac
  ecrire_env COMPOSE_PROJECT_NAME "$n"
fi
for k in $(cles_env '_(HOST|PORT)$'); do
  [ -n "$(valeur_env "$k")" ] && continue
  v="$(demander "$k")"
  [ -n "$v" ] && ecrire_env "$k" "$v"
done

# 3. Secrets marques. Sortie awk : "<cle> <genere|genere-mdp>".
while read -r k type; do
  [ -n "$k" ] && [ -z "$(valeur_env "$k")" ] || continue
  v="$(openssl rand -hex 32)"
  [ "$type" = genere-mdp ] && v="$v-Aa"
  ecrire_env "$k" "$v"
  dire "$k genere."
done < <(awk 'match($0, /^#[[:space:]]*@genere(-mdp)?/) { t = substr($0, RSTART, RLENGTH); sub(/^#[[:space:]]*@/, "", t); next_t = t; next }
              next_t != "" && /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/ { k = $0; sub(/=.*/, "", k); gsub(/[[:space:]]/, "", k); print k, next_t; next_t = ""; next }
              { next_t = "" }' "$EXEMPLE")

# 4. Obligatoires encore vides, puis validation par compose.
VIDES=""
for k in $(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*:\?' "$STACK_DIR/docker-compose.yml" | sed 's/^\${//; s/:?$//' | sort -u); do
  [ -n "$(valeur_env "$k")" ] || VIDES="$VIDES $k"
done
if [ -n "$VIDES" ]; then
  avert "a remplir a la main dans .env :$VIDES"
  exit 1
fi
compose config -q && dire ".env complet, docker compose config OK."
