# =============================================================================
# Makefile — Hypostasia V3
#
# DEUX PARTIES
#
#   1. Les cibles COMMUNES du modele stack-service (cooperative Code
#      Commun) : env, up, down, init, backup, check, secours, restore,
#      update... Elles sont IDENTIQUES dans toutes les stacks de la
#      cooperative : un admin les tape sans relire ce fichier. Ne pas les
#      modifier ici : corriger le modele, puis recopier.
#   2. Les cibles PROPRES a Hypostasia : installation, services de dev,
#      tests, extension, production.
#
# `make` sans argument affiche l'aide des deux parties.
# / Two parts: the stack-service shared targets (identical in every
# stack, never edited here), then Hypostasia's own targets.
#
# POURQUOI CE FICHIER EXISTE (14 aout 2026)
#
# Le lancement de dev a derive pendant des semaines sans que personne ne
# le voie : la commande exacte vivait dans une passation Markdown — un
# document qu'on lit, pas qu'on execute. Ce Makefile la rend
# EXECUTABLE : ce qui se tape ne peut plus diverger de ce qui est ecrit.
# / The exact command lived in a Markdown handover — a document you
# read, not one you run.
#
# TOUT SE LANCE DEPUIS L'HOTE, jamais depuis l'interieur du conteneur :
# chaque cible passe par `docker compose`. On tape `make dev` depuis la
# racine du depot, pas apres un `docker compose exec web bash`.
# / Everything runs from the host through docker compose.
#
# AUCUN NOM DE CONTENEUR ICI : compose les nomme d'apres
# COMPOSE_PROJECT_NAME. On vise toujours le SERVICE : `docker compose
# exec web`. / No container names: always target the service.
#
# IL N'Y A PAS DE CIBLE DE RECHARGEMENT PARTIEL (decision du 15 aout 2026)
#
# Pour tout refaire, une seule voie : arreter la stack, supprimer la
# base (`db/`, en root : `sudo rm -rf db`), puis `make install`. Un
# rechargement partiel laisse un melange — la moitie des donnees
# d'avant, la moitie d'apres. Les etapes restent appelables a la main
# pour un cas particulier : `docker compose exec web bash
# bin/install.sh fixtures` (ou `statiques`, ou `llm`).
# / No partial-reload target: one way to redo everything.
# =============================================================================


# =============================================================================
# 1. CIBLES COMMUNES — modele stack-service, NE PAS MODIFIER ICI
# =============================================================================

# Table des matieres de la stack. La logique vit dans scripts/.
# Modele stack-service : les cibles communes sont identiques dans toutes les
# stacks ; les cibles propres au service vont en fin de fichier.
.PHONY: help env verifier up down restart logs ps init backup check list mount umount extraire secours secours-stop restore update

DC := docker compose
# Sauvegarde, verification et restauration lisent des fichiers appartenant aux
# uid des conteneurs : root obligatoire. sudo est ajoute tout seul.
SUDO := $(shell [ "$$(id -u)" -eq 0 ] || echo sudo)
PROJET := $(or $(shell sed -n 's/^[[:space:]]*COMPOSE_PROJECT_NAME[[:space:]]*=[[:space:]]*//p' .env 2>/dev/null | tail -n1 | tr -d "'\""),$(notdir $(CURDIR)))
MOUNTPOINT ?= /tmp/borg-mount-$(PROJET)

help:
	@echo "Stack $(PROJET) — cibles :"
	@echo ""
	@echo "  make env            prepare le .env (secrets generes, rien n'est ecrase)"
	@echo "  make up             garde-fous, puis demarre"
	@echo "  make down | restart | ps | logs"
	@echo ""
	@echo "  make init           sauvegarde borgwarehouse : cle, depot, cron, 1re sauvegarde (sudo)"
	@echo "  make backup         sauvegarde maintenant (sudo)"
	@echo "  make check          la derniere sauvegarde est-elle restaurable ? (sudo)"
	@echo "  make list           archives du depot (sudo)"
	@echo "  make mount [ARCHIVE=<nom>] / make umount   archives en lecture seule (sudo)"
	@echo "  make extraire [QUOI=tout|base|<chemin>] [ARCHIVE=<nom>] [DEST=<dossier>] [DEPOT=<depot>]"
	@echo "                     sort une archive dans ../<archive>/, sans rien demarrer (sudo)"
	@echo ""
	@echo "  make secours [ARCHIVE=<nom>]   remonte une archive a cote, sur un domaine de secours (sudo)"
	@echo "  make secours-stop              supprime la copie de secours (sudo)"
	@echo "  make restore [ARCHIVE=<nom>]   restaure A LA PLACE de la stack (sudo)"
	@echo ""
	@echo "  make update         sauvegarde, pull, redemarrage, attente du vert (sudo)"

env:
	@bash scripts/env_init.sh

verifier:
	@bash scripts/verifier.sh

up: verifier
	$(DC) up -d

down:
	$(DC) down

restart:
	$(DC) restart

ps:
	$(DC) ps

logs:
	$(DC) logs -f --tail 100

init:
	@$(SUDO) bash scripts/init_backup.sh

backup:
	@$(SUDO) bash scripts/backup.sh

check:
	@$(SUDO) bash scripts/check_backup.sh

# Meme environnement borg que les scripts (cle dediee, passphrase du .env).
BORG := . scripts/commun.sh; borg_requis;

list:
	@$(SUDO) bash -c '$(BORG) borg list --glob-archives "$$BORG_PREFIX-*" "$$BORG_REPO"'

mount:
	@$(SUDO) bash -c '$(BORG) mkdir -p "$(MOUNTPOINT)"; c="$$BORG_REPO"; [ -z "$(ARCHIVE)" ] || c="$$BORG_REPO::$(ARCHIVE)"; \
	  borg mount -o ro "$$c" "$(MOUNTPOINT)" && echo "[mount] $(MOUNTPOINT) (sudo ls) — demonter : make umount"'

umount:
	@$(SUDO) borg umount "$(MOUNTPOINT)" && echo "[umount] $(MOUNTPOINT) demonte"

extraire:
	@$(SUDO) env ARCHIVE="$(ARCHIVE)" QUOI="$(QUOI)" DEST="$(DEST)" DEPOT="$(DEPOT)" UIDS="$(UIDS)" bash scripts/extraire.sh

secours:
	@$(SUDO) env ARCHIVE="$(ARCHIVE)" SECOURS_DOMAIN="$(SECOURS_DOMAIN)" SECOURS_DIR="$(SECOURS_DIR)" bash scripts/secours.sh secours

secours-stop:
	@$(SUDO) env SECOURS_DIR="$(SECOURS_DIR)" bash scripts/secours.sh stop

restore:
	@$(SUDO) env ARCHIVE="$(ARCHIVE)" bash scripts/secours.sh restore

update:
	@$(SUDO) bash scripts/update.sh


# =============================================================================
# 2. CIBLES PROPRES A HYPOSTASIA
# =============================================================================

# `make` sans argument : l'aide des deux parties, pas seulement celle du
# modele. / Plain `make` shows both parts.
.DEFAULT_GOAL := aide

SETTINGS_TEST ?= hypostasia.settings_test_opus

CONF_DEV := /app/supervisord-dev.conf
CONF_PROD := /app/supervisord.conf

# La socket declaree par supervisord-dev.conf. Sa PRESENCE est le seul
# signe fiable que supervisord tourne : le code de retour de
# `supervisorctl status` est non nul des qu'UN programme n'est pas
# RUNNING — s'y fier ferait refuser `make relance` exactement quand un
# service est tombe, c'est-a-dire quand on en a besoin.
# / The socket's presence is the reliable signal: supervisorctl's exit
# code is non-zero as soon as one program is down.
SOCKET_DEV := /tmp/supervisor-dev.sock
SOCKET_PROD := /tmp/supervisor.sock

# LES DEUX SOCKETS NE SONT PAS LA MEME. `supervisord-dev.conf` ouvre
# /tmp/supervisor-dev.sock, `supervisord.conf` ouvre /tmp/supervisor.sock.
# Attendre celle de dev sur une machine de production boucle SANS FIN,
# et rien dans la sortie ne dit pourquoi.
# / The two sockets differ; waiting for the dev one on production loops
# forever.
SOCKET_DU_MODE = $$(grep -qiE '^[[:space:]]*DEBUG[[:space:]]*=[[:space:]]*(true|1|yes)' .env 2>/dev/null \
	&& echo $(SOCKET_DEV) || echo $(SOCKET_PROD))

# Raccourcis : `DANS` execute une commande dans le conteneur web (son
# dossier de travail est /app), `SUPERVISORCTL` pilote les services de dev.
# `-T` : pas de pseudo-terminal, la sortie reste lisible dans un tube.
# / Shorthands: run in the web container, and drive the dev services.
DANS := $(DC) exec -T web
DANS_INTERACTIF := $(DC) exec web
SUPERVISORCTL := $(DC) exec -T web supervisorctl -c $(CONF_DEV)

# Les tests coûteux sont TOUS opt-in, et par deux mecanismes distincts :
# une variable d'environnement (TESTS_DOCLING, TESTS_LLM_REELS) ET un
# tag Django. Il faut les deux — le tag seul ne suffit pas a les lancer,
# la variable seule ne suffit pas a les isoler.
# / Costly tests are opt-in through BOTH an env var and a Django tag.
EXCLUSIONS_RAPIDES := --exclude-tag=e2e --exclude-tag=docling --exclude-tag=llm_reel

# Les scripts de demarrage vivent dans bin/ et s'executent DANS le
# conteneur. Ce Makefile ne recopie jamais leurs commandes : il les
# appelle. Deux definitions d'une meme sequence finissent toujours par
# diverger — c'est ce qui a produit les deux dernieres pannes.
# / The Makefile calls the scripts in bin/, never duplicates them.
SCRIPT_D_INSTALLATION := bin/install.sh

# Celui-ci, en revanche, tourne sur l'HOTE et AVANT tout conteneur :
# `docker compose` lit le .env, il faut donc qu'il existe deja. Il pose
# les questions propres a Hypostasia, puis passe la main a `make env`.
# / This one runs on the HOST and BEFORE any container: compose reads
# the .env, so it must already exist.
SCRIPT_DE_CONFIGURATION := bin/configurer_env.sh

# Le bilan de production : secrets, DEBUG/NGINX_CONF, depot declare. Il
# tourne sur l'hote, sans root. La preuve de la sauvegarde est `make
# check`, qui demande root. / Production report, host side, no root.
SCRIPT_DE_VERIFICATION_PROD := bin/verifier_prod.sh

# Le recapitulatif du matin, envoye a la main : il pilote Docker, donc
# il vit sur l'hote. Le planificateur Celery l'envoie deja chaque matin.
# / The morning recap, sent by hand from the host.
SCRIPT_DU_RECAPITULATIF := bin/recapitulatif.sh
SCRIPT_DE_PAQUETAGE_EXTENSION := bin/paqueter_l_extension.sh

.PHONY: aide install dev status stop relance logs-web shell django-check \
        collectstatic test test-rapide test-suite test-e2e test-docling \
        test-llm test-tout verif-prod prod-update prod-status \
        recapitulatif extension-zip extension-zip-chrome \
        .verif-services .verif-docker

# Ce Makefile PILOTE Docker, il ne l'installe pas. Sans lui, chaque
# cible echouerait sur un « command not found » qui ne dit pas quoi
# faire. / This Makefile drives Docker; it does not install it.
.verif-docker:
	@command -v docker >/dev/null 2>&1 || { \
		echo ""; \
		echo "  Docker est introuvable sur cette machine."; \
		echo "  Ce Makefile pilote Docker depuis l'hote — il ne"; \
		echo "  l'installe pas. Voir https://docs.docker.com/engine/install/"; \
		echo ""; \
		exit 1; \
	}

##@ Aide

aide:  ## Affiche cette aide
	@echo ""
	@echo "  \033[1mHypostasia\033[0m — a lancer depuis l'hote, jamais dans le conteneur."
	@echo "  \033[2mLe Makefile appelle les scripts de bin/ et scripts/, il ne les recopie pas.\033[0m"
	@echo ""
	@echo "  \033[1mStack (modele stack-service, communes a toutes les stacks)\033[0m"
	@$(MAKE) --no-print-directory help | sed '1,2d; s/^/  /'
	@# Les CHIFFRES comptent dans la classe : sans eux, `test-e2e` etait
	@# absent de cette aide sans que rien ne le signale. Les sections
	@# viennent des lignes `##@`.
	@# / Digits matter; sections come from `##@` lines.
	@awk 'BEGIN {FS = ":.*?## "} \
		/^##@ / {printf "\n  \033[1m%s\033[0m\n", substr($$0, 5)} \
		/^[a-zA-Z0-9_-]+:.*?## / \
		{printf "    \033[36m%-16s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@echo ""
	@echo "  \033[1mOptions\033[0m"
	@echo "    S=<nom>          cible un programme (relance, logs-web) ou une suite (tests)"
	@echo "    CONFIRME=oui     saute la question des cibles qui coutent de l'argent"
	@echo ""
	@echo "  \033[1mCe qui coute\033[0m"
	@echo "    Premiere install : ~3 min (deux conversions PDF). Ensuite : ~10 s."
	@echo "    \033[36minstall\033[0m ne refacture JAMAIS : l'analyse deja faite est sautee."
	@echo "    Seul \033[36mtest-llm\033[0m appelle les API payantes."
	@echo ""

# -----------------------------------------------------------------------------
# Cycle de vie — developpement
# -----------------------------------------------------------------------------

##@ Demarrer et surveiller

install: .verif-docker  ## TOUT : .env + conteneurs + installation + services (idempotent, gratuit)
	@# Le conteneur lance lui-meme bin/start-dev.sh (ou start-prod.sh
	@# selon DEBUG), qui enchaine bin/install.sh puis supervisord : il
	@# n'y a qu'une commande a taper.
	@# / The container runs bin/start-dev.sh by itself.
	@# Le .env d'abord : compose le LIT. Sans lui, POSTGRES_PASSWORD
	@# est vide et la base refuse de s'initialiser. Ce script ne fait
	@# rien si le fichier existe deja.
	@# / The .env first: compose reads it.
	@bash $(SCRIPT_DE_CONFIGURATION)
	@# LES DOSSIERS MONTES, CREES PAR L'HOTE — sinon c'est le DEMON
	@# Docker qui les cree, donc root. `staticfiles/` et `media/` sont
	@# montes dans nginx et absents d'un clone frais (git les ignore) :
	@# au premier `up -d`, Docker les pose en root:root, et le conteneur
	@# web — qui tourne en uid 1000 — ne peut plus y ecrire.
	@# `collectstatic` echoue, `bin/install.sh` s'arrete sous `set -e`,
	@# et `restart: unless-stopped` relance le conteneur en boucle.
	@# Constate en production le 16 aout 2026, sur un clone neuf.
	@# `db/` est cree ici aussi : PostgreSQL en prend ensuite possession.
	@#
	@# Le `mkdir -p` de bin/install.sh ne rattrape rien : il tourne DANS
	@# le conteneur, apres coup, et `mkdir -p` reussit sur un dossier
	@# existant quel qu'en soit le proprietaire.
	@# / Created by the HOST, or the Docker daemon creates them as root.
	@mkdir -p staticfiles media logs tmp/audio db
	@# Les garde-fous du modele : reseau frontend, nom de projet unique,
	@# version de PostgreSQL egale a celle des donnees de db/.
	@# / The model's guards: frontend network, unique project, PG version.
	@bash scripts/verifier.sh
	$(DC) up -d
	@echo "--- attente des services (premiere install : ~3 min, conversions PDF) ---"
	@socket=$(SOCKET_DU_MODE); \
	 until $(DC) exec -T web test -S $$socket 2>/dev/null; do sleep 3; done
	@# Le premier appel vise la conf de dev, le second celle de prod ;
	@# le `|| true` final evite qu'un programme FATAL arrete
	@# l'installation AVANT le bilan de production ci-dessous —
	@# `supervisorctl status` sort en non-nul des qu'un programme n'est
	@# pas RUNNING. / A FATAL program must not stop the install before
	@# the production report below.
	@$(SUPERVISORCTL) status 2>/dev/null \
		|| $(DANS) supervisorctl -c $(CONF_PROD) status \
		|| true
	@# Le bilan de production : secrets, DEBUG/NGINX_CONF, depot de
	@# sauvegarde declare. Il se saute tout seul sur un poste de dev, et
	@# n'arrete JAMAIS l'installation — le depot borg se cree DEPUIS la
	@# machine installee (`make init`), exiger qu'il existe deja tiendrait
	@# de l'oeuf et de la poule.
	@# / Skipped on a dev box, advisory on production.
	@bash $(SCRIPT_DE_VERIFICATION_PROD) --a-l-installation || true
	@echo ""
	@# Le domaine est LU dans le .env, pas ecrit en dur.
	@# / Read from the .env, never hard-coded.
	@echo "Le site : https://$$(grep -E '^APP_HOST=' .env | cut -d= -f2)/   —   les journaux : make logs"

dev: install  ## Synonyme d'install (le conteneur s'installe et demarre seul)
	@:

status: .verif-docker  ## Etat des services de dev (supervisord)
	@if $(DC) exec -T web test -S $(SOCKET_DEV) 2>/dev/null; then \
		$(SUPERVISORCTL) status; \
	else \
		echo "Les services ne tournent pas. Les demarrer : make dev"; \
	fi

# Garde-fou des cibles qui n'ont aucun sens sans supervisord. Sans lui,
# elles rendaient un message brut de supervisorctl — « no such file » sur
# un chemin de socket — qui ne dit pas quoi faire.
# / Guard for the targets that make no sense without supervisord.
.verif-services: .verif-docker
	@$(DC) exec -T web test -S $(SOCKET_DEV) 2>/dev/null || { \
		echo "Les services ne tournent pas. Les demarrer : make dev"; \
		exit 1; \
	}

stop: .verif-services  ## Arrete tous les services de dev (supervisord, pas les conteneurs)
	@$(SUPERVISORCTL) shutdown

# `restart` appartient au modele (redemarre les conteneurs). Relancer un
# PROGRAMME de supervisord — un worker Celery apres une tache neuve — c'est
# `relance`. / `restart` restarts containers; `relance` restarts a
# supervisord program.
relance: .verif-services  ## Relance un programme de dev : make relance S=celery_worker (tout sans S)
	@if [ -n "$(S)" ]; then $(SUPERVISORCTL) restart $(S); \
	else $(SUPERVISORCTL) restart all; fi

logs-web:  ## Suit les journaux du conteneur web, filtres : make logs-web S=docling
	@# Les services de supervisord ecrivent sur la sortie standard du
	@# conteneur : un seul flux. Filtrer par programme se fait au grep,
	@# faute de prefixe pose par supervisord.
	@# / All programs write to the container's stdout: one stream.
	@if [ -n "$(S)" ]; then \
		$(DC) logs -f web 2>&1 | grep -i --line-buffered "$(S)"; \
	else \
		$(DC) logs -f web; \
	fi

shell:  ## Ouvre un shell dans le conteneur web
	@$(DANS_INTERACTIF) bash

# -----------------------------------------------------------------------------
# Commandes Django
# -----------------------------------------------------------------------------

##@ Django

django-check: .verif-docker  ## Verification Django (manage.py check)
	@$(DANS) python manage.py check

collectstatic:  ## Collecte les statiques — utile AVANT un deploiement
	@echo "Rappel : inutile en dev (nginx/dev.conf ne sert pas /static/,"
	@echo "le runserver les sert via les finders quand DEBUG=true)."
	@$(DANS) bash $(SCRIPT_D_INSTALLATION) statiques

# -----------------------------------------------------------------------------
# Tests — une suite a la fois, JAMAIS --parallel
#
# La base de test est PARTAGEE ($(SETTINGS_TEST) -> une seule base) :
# deux executions simultanees se detruisent mutuellement la base en plein
# vol. C'est arrive le 14 aout 2026 entre deux sessions. D'ou `--noinput`
# partout, et aucune cible qui lance deux suites de front.
# / The test database is shared: two concurrent runs destroy each other.
# -----------------------------------------------------------------------------

##@ Tests — une suite a la fois, jamais --parallel

test:  ## Aide des cibles de test et de leur cout
	@echo ""
	@echo "  make test-rapide      tout sauf e2e/docling/llm"
	@echo "                        1748 tests, ~7 min 30 (mesure du 15 aout 2026)"
	@echo "  make test-suite S=... une suite precise — quelques secondes"
	@echo "                        ex: S=front.tests.test_taches_ingestion"
	@echo "  make test-e2e         30 fichiers Playwright, plusieurs minutes"
	@echo "                        ex: make test-e2e S=test_09_alignement"
	@echo "  make test-docling     conversions Docling REELLES (~85 s)"
	@echo "  make test-llm         appels LLM REELS — FACTURES, demande confirmation"
	@echo "  make test-tout        rapide + e2e + docling (PAS le LLM payant)"
	@echo ""

test-rapide:  ## Tous les tests sauf e2e/docling/llm — 1748 tests, ~7 min 30
	$(DANS) python manage.py test $(EXCLUSIONS_RAPIDES) \
		--settings=$(SETTINGS_TEST) --noinput

test-suite:  ## Une suite precise : make test-suite S=front.tests.test_x
	@if [ -z "$(S)" ]; then \
		echo "Usage : make test-suite S=front.tests.test_taches_ingestion"; \
		exit 1; \
	fi
	$(DANS) python manage.py test $(S) --settings=$(SETTINGS_TEST) --noinput

test-e2e:  ## Tests navigateur Playwright : make test-e2e [S=test_09_alignement]
	$(DANS) python manage.py test front.tests.e2e$(if $(S),.$(S)) \
		--settings=$(SETTINGS_TEST) --noinput --keepdb

test-docling:  ## Conversions Docling reelles (~85 s, opt-in)
	$(DC) exec -T -e TESTS_DOCLING=1 web \
		python manage.py test hypostasis_extractor --tag=docling \
		--settings=$(SETTINGS_TEST) --noinput

test-llm:  ## Appels LLM REELS — FACTURES (CONFIRME=oui pour sauter la question)
	@if [ "$(CONFIRME)" != "oui" ]; then \
		echo ""; \
		echo "  ATTENTION : ces tests appellent REELLEMENT les API des"; \
		echo "  fournisseurs de modeles. Ils sont FACTURES."; \
		echo ""; \
		printf "  Taper 'oui' pour continuer : "; \
		read reponse; \
		[ "$$reponse" = "oui" ] || { echo "  Annule."; exit 1; }; \
	fi
	$(DC) exec -T -e TESTS_LLM_REELS=1 web \
		python manage.py test hypostasis_extractor --tag=llm_reel \
		--settings=$(SETTINGS_TEST) --noinput

test-tout:  ## rapide + e2e + docling, dans cet ordre. Sans le LLM payant.
	@echo "=== 1/3 — suite rapide ==="
	@$(MAKE) --no-print-directory test-rapide
	@echo "=== 2/3 — navigateur ==="
	@$(MAKE) --no-print-directory test-e2e
	@echo "=== 3/3 — Docling reel ==="
	@$(MAKE) --no-print-directory test-docling
	@echo ""
	@echo "Le LLM reel n'est PAS inclus (il est facture) : make test-llm"

##@ Bilan de production (la sauvegarde : make init / backup / check, ci-dessus)

verif-prod:  ## Bilan de prod sans root : secrets, DEBUG/NGINX_CONF, depot declare
	@bash $(SCRIPT_DE_VERIFICATION_PROD)

##@ Extension navigateur (a lancer depuis l'hote)

extension-zip:  ## Fabrique dist/hypostasia-extension-<version>.zip pour addons.mozilla.org
	@bash $(SCRIPT_DE_PAQUETAGE_EXTENSION)

extension-zip-chrome:  ## Le meme paquet, sans les cles Firefox, pour le Chrome Web Store
	@bash $(SCRIPT_DE_PAQUETAGE_EXTENSION) chrome

##@ Le recapitulatif du matin (deja planifie ; ceci l'envoie a la main)

recapitulatif:  ## Envoie le recapitulatif du matin a la main (ARGS=--a-blanc pour voir)
	@bash $(SCRIPT_DU_RECAPITULATIF) $(ARGS)

# -----------------------------------------------------------------------------
# Production
#
# Ces deux cibles ne s'executent QUE sur la machine de production. Le
# garde-fou lit DEBUG dans .env : sur un poste de dev (DEBUG=true), elles
# refusent de tourner plutot que de faire des degats a moitie.
# / These two run on the production machine only; the guard reads DEBUG.
# -----------------------------------------------------------------------------

##@ Production (refusent de tourner sur un poste de dev)

prod-update:  ## Sauvegarde, code, images, migrations, relance (refuse si DEBUG=true)
	@if [ ! -f .env ]; then \
		echo "REFUS : pas de .env — impossible de verifier ou l'on est."; \
		exit 1; \
	fi
	@if grep -qiE '^[[:space:]]*DEBUG[[:space:]]*=[[:space:]]*(true|1|yes)' .env; then \
		echo ""; \
		echo "  REFUS : .env porte DEBUG=true — cette machine est un poste"; \
		echo "  de developpement. Sur un poste de dev, utiliser : make dev"; \
		echo ""; \
		exit 1; \
	fi
	@# La sauvegarde passe AVANT le nouveau code : une migration ratee
	@# se rattrape par `make restore` de cette archive-la.
	@# / Backup BEFORE the new code: a failed migration is undone by
	@# restoring this very archive.
	@$(SUDO) bash scripts/backup.sh
	git pull
	@# Images, garde-fous, redemarrage, attente du vert. La sauvegarde
	@# vient d'etre faite. / Images, guards, restart, wait for green.
	@$(SUDO) bash scripts/update.sh --no-backup
	$(DANS) uv sync
	$(DANS) python manage.py migrate
	$(DANS) python manage.py collectstatic --noinput
	$(DANS) supervisorctl -c $(CONF_PROD) restart \
		gunicorn daphne celery_worker celery_worker_docling celery_beat
	@$(DANS) supervisorctl -c $(CONF_PROD) status

prod-status:  ## Etat des programmes de production (supervisord)
	@$(DANS) supervisorctl -c $(CONF_PROD) status
