# La stack suit le modèle stack-service / The stack follows the stack-service model

**Date :** 2026-12-01
**Migration :** Non (aucune migration Django). **Mais la base change de place** :
du volume nommé `pgdata` (`postgres:17-alpine`) vers le dossier `./db`
(`postgres:17-bookworm`). Une machine existante se bascule par dump et
restauration : procédure ci-dessous.

## Résumé / Summary

**Quoi / What :** Hypostasia adopte le modèle stack-service de la coopérative
Code Commun. Le compose suit ses conventions : aucun `container_name`,
`COMPOSE_PROJECT_NAME` obligatoire, routeur Traefik nommé d'après le projet
avec HSTS, healthcheck et rotation des journaux sur chaque service, PostgreSQL et
Redis sur un réseau interne, base dans `./db`. La sauvegarde, sa vérification,
la copie de secours, l'extraction et la restauration passent par les scripts
communs du modèle (`scripts/*.sh`) ; seul `scripts/stack.sh` est propre au
projet. Le Makefile porte les cibles communes du modèle, puis celles du projet.
/ Hypostasia adopts the Code Commun stack-service model: compose conventions,
shared backup / check / rescue / restore scripts, shared Makefile targets.

**Pourquoi / Why :** la même sauvegarde que les autres stacks de la coopérative,
avec deux gestes qui n'existaient pas : `make secours` prouve qu'une archive
remonte et répond, à côté de la production ; `make extraire` sort une base sans
rien démarrer. / Same backup as every other stack, plus a provable rescue copy.

### Ce qui change pour les commandes / Command changes

| Avant | Maintenant |
|---|---|
| `make check` (Django) | `make django-check` |
| `make restart S=celery_worker` | `make relance S=celery_worker` |
| `make logs S=docling` | `make logs-web S=docling` |
| `make backup` (se configurait seul au 1er lancement) | `make init` une fois, puis `make backup` |
| `make backup-check` | `make check` |
| `make restore` (écrasait la base) | `make restore` (remplace la stack, l'ancienne gardée à côté) |
| `make prod-update CONTENEUR=…` | `make prod-update` (sauvegarde d'abord) |
| `docker exec hypostasia_web …` | `docker compose exec web …` |
| `docker compose down -v && make install` (tout refaire) | `make down && sudo rm -rf db && make install` (dev seulement) |
| — | `make env`, `make verifier`, `make up`, `make ps`, `make list`, `make mount`, `make extraire`, `make secours`, `make update` |

### Fichiers modifiés / Modified files

| Fichier / File | Changement / Change |
|---|---|
| `docker-compose.yml` | Conventions du modèle (voir Quoi). `DOMAIN` et `SITE_URL` dérivés de `APP_HOST`. `nginx:stable-alpine`. `stop_grace_period: 330s` sur web (les workers ont jusqu'à 300 s pour finir) |
| `docker-compose-prod.yml` | Supprimé : un seul compose pour dev et prod |
| `env_example` | Remplace `.env.example`. `COMPOSE_PROJECT_NAME`, `APP_HOST` (ex-`DOMAIN`), `POSTGRES_TAG=17` ; secrets marqués `# @genere`. `UID`/`GID` retirés (inutilisés) |
| `scripts/*.sh` | Les 9 scripts communs du modèle, copiés tels quels |
| `scripts/stack.sh` | Neuf : base `postgres` dans `db/`, exclusions (`.venv`, `.cache`…), `apres_restauration` (clés API vidées, mails en console), `verifier_secours` |
| `Makefile` | Cibles communes du modèle en tête, cibles du projet ensuite ; plus de nom de conteneur |
| `bin/configurer_env.sh` | Pose les trois questions puis passe la main à `scripts/env_init.sh` (secrets, nom du projet) |
| `bin/verifier_prod.sh` | Lit le `.env` clé par clé ; contrôle `APP_HOST` ; la sauvegarde renvoie à `make check` |
| `bin/backup.sh`, `check_backup.sh`, `init_backup.sh`, `restore.sh` | Supprimés |
| `front/tests/test_stack_service.py` | Neuf : stack.sh, compose, env_example et Makefile d'accord entre eux |
| `front/tests/test_sauvegarde_borg.py` | Supprimé avec les scripts qu'il lisait (ses tests sur l'installation sont repris) |
| `front/tests/test_script_d_installation.py` | `APP_HOST`, secrets tirés par `env_init.sh` |
| `.gitignore` | `scripts/.ssh/`, `scripts/dump/`, `docker-compose.override.yml` |
| `README.md`, `AGENTS.md`, `PLAN/PASSATION.md`, docstrings | Nouvelles commandes |

### Trois défauts de la restauration, corrigés le même jour / Three restore defects

Trouvés en préparant le déplacement de la prod, avant tout `make secours`.
`make check` ne pouvait pas les voir : il prouve que l'archive est complète,
pas qu'elle redémarre.

- **Le dossier de la stack restauré appartenait à root** (défaut du modèle
  stack-service, corrigé dans le modèle puis recopié dans `scripts/secours.sh`).
  `borg extract --strip-components` retire l'entrée du dossier racine : il
  garde le propriétaire du `mkdir`, root. Le conteneur web (uid 1000) écrit à
  la racine du dépôt (`.venv`, `.cache`, `logs`) : il aurait redémarré en
  boucle. `secours.sh` rend désormais au dossier le propriétaire lu dans
  l'archive. Mesuré en root : `0:0` sans le correctif, `1000:1000` avec.
- **`staticfiles/` était exclu de l'archive** (`scripts/stack.sh`). nginx le
  monte : absent, Docker le crée en root, et `collectstatic` échoue. Il part
  désormais dans l'archive (5,6 Mo). Verrouillé par
  `test_les_dossiers_montes_par_nginx_restent_dans_l_archive`.
- **`make check` lancé depuis un autre serveur voyait l'archive vide**
  (défaut du modèle, corrigé dans le modèle puis recopié dans
  `scripts/check_backup.sh`). Il cherchait `.env`, `manage.py`, `media/`… sous
  le chemin de la stack locale, alors que l'archive les range sous le chemin
  du serveur qui l'a faite : quatre KO à tort. Il lit désormais le dossier
  d'origine dans l'archive, comme `make secours`. Constaté sur le serveur
  d'exercice, reproduit puis vérifié avec un dépôt borg local.

Le premier `make secours`, sur un serveur d'exercice, a remonté la prod et
répondu 200, puis échoué sur un hôte fantôme : le `.env` de prod portait encore
`POSTGRES_HOST` (ancien `.env.example`), que `make secours` prend pour un
domaine public. La ligne est inutile (le compose fixe `POSTGRES_HOST: postgres`)
et se supprime. Le modèle `make verifier` signale désormais tout `*_HOST`
absent des règles Traefik, et `make secours` affiche ses identifiants même
quand il échoue.

---

## Bascule d'une machine existante / Switching an existing machine

À faire **une fois** par machine, par le mainteneur, **dans un terminal à part**
(les cibles de sauvegarde affichent des secrets). La production est coupée
pendant les étapes 3 à 8.

### Production

1. **Avant de tirer le code** : une sauvegarde avec l'ancien système, et sa
   vérification : `make backup && make backup-check`.
2. **Dump de la base**, hors du dépôt, ancien conteneur toujours en marche
   (`docker ps` donne le nom du conteneur PostgreSQL) :
   ```bash
   docker exec <conteneur_postgres> sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' \
     > ~/hypostasia-avant-bascule.dump
   ls -lh ~/hypostasia-avant-bascule.dump     # non vide
   ```
3. **Arrêter l'ancienne stack, SANS `-v`** : l'ancien volume reste intact, c'est
   le filet. Si la prod tournait avec `-f docker-compose-prod.yml`, le redonner :
   `docker compose [-f docker-compose-prod.yml] down`.
4. `git pull`.
5. **Le `.env`** : ajouter `COMPOSE_PROJECT_NAME=hypostasia`,
   `APP_HOST=<la valeur de DOMAIN>` et `POSTGRES_TAG=17`, puis supprimer les
   lignes `DOMAIN` et `POSTGRES_HOST`. `make env` doit finir par « .env complet ».
6. **La clé SSH et le cron de l'ancien système** :
   ```bash
   mkdir -p scripts/.ssh && chmod 700 scripts/.ssh
   mv bin/.ssh/<BORG_PREFIX>_ed25519* scripts/.ssh/
   crontab -e        # supprimer la ligne qui appelle bin/backup.sh
   ```
7. **La nouvelle base, puis la restauration** :
   ```bash
   mkdir -p db && make verifier
   docker compose up -d postgres            # attendre « healthy » : make ps
   docker compose exec -T postgres sh -c \
     'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --exit-on-error --no-owner --role="$POSTGRES_USER"' \
     < ~/hypostasia-avant-bascule.dump
   ```
8. `make install`, puis `make ps` : les quatre services passent `healthy`. Le
   site répond, les notes d'avant sont là.
9. **La sauvegarde du modèle** : `make backup` d'abord (la dernière archive
   doit être au nouveau format), puis `make init` (dépôt existant : il pose le
   cron root et logrotate, sans nouvelle passphrase), puis `make check`.
10. `make secours` (un domaine de secours en wildcard vers le serveur est
    demandé), vérifier la copie, `make secours-stop`.
11. Une fois rassuré, quelques jours plus tard : supprimer l'ancien volume
    (`docker volume ls | grep pgdata`, puis `docker volume rm …`) et
    `~/hypostasia-avant-bascule.dump` (données personnelles).

**Retour arrière** (avant l'étape 11) : l'ancien volume n'a pas été touché.
Revenir au commit précédent, puis relancer l'ancienne stack.

### Poste de dev

L'ancienne base de dev est dans le volume `hypostasia_pgdata`. Pour la garder :

```bash
docker run -d --name pg-ancien -v hypostasia_pgdata:/var/lib/postgresql/data postgres:17-alpine
docker exec pg-ancien sh -c 'pg_dump -U hypostasia -Fc hypostasia' > ~/hypostasia-dev.dump
docker rm -f pg-ancien
```

Puis l'étape 5 (avec `APP_HOST=h.localhost`), l'étape 7 avec ce dump, et `make
install`. Sans cette restauration, `make install` part d'une base vide et
recharge les documents étalons. Si une clé de modèle est dans le `.env`, il
relance alors leur analyse : **c'est facturé**.

## Comment tester (à la main) / Manual test

### Test 1 — l'aide

1. `make` : l'aide montre la section « Stack (modèle stack-service) », puis les
   sections du projet.
2. `make django-check` : « System check identified no issues ».

### Test 2 — le démarrage

1. `make verifier` : « [verifier] OK (hypostasia) ».
2. `make install`, puis `make ps` : `postgres`, `redis`, `web`, `nginx`, tous
   `healthy`. Le premier passage de `web` peut prendre plusieurs minutes.
3. Le site répond sur `https://<APP_HOST>/`.
4. `make relance S=celery_worker` relance le worker ; `make logs-web S=celery`
   suit ses journaux.

### Test 3 — le garde-fou DEBUG / NGINX_CONF

1. Sur un poste de dev, mettre `NGINX_CONF=default.conf` en gardant
   `DEBUG=true`, puis `docker compose up -d nginx`.
2. Après quelques minutes, `make ps` montre `nginx` en `unhealthy` : son
   healthcheck traverse nginx jusqu'à Django et reçoit un 502.
3. Remettre `NGINX_CONF=dev.conf`.

### Test 4 — la sauvegarde (prod, root)

1. `make check` : verdict ok, dont « dump PostgreSQL complet et lisible par
   pg_restore » et `media/` présent.
2. `make secours` : « La sauvegarde … remonte et répond ». Dans la copie, les
   `*_API_KEY` sont vides et `EMAIL_BACKEND` vaut la console :
   `sudo grep -E '_API_KEY|EMAIL_BACKEND' /srv/secours/hypostasia-secours/.env`.
3. `make secours-stop`.

### Tests automatiques

```bash
make test-suite S=front.tests.test_stack_service
make test-suite S=front.tests.test_script_d_installation
```
