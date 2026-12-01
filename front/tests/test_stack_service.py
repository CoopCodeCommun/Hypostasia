"""
La stack suit le modele stack-service de la cooperative Code Commun.
/ The stack follows the Code Commun stack-service model.

LOCALISATION : front/tests/test_stack_service.py

Lancer avec :
    docker compose exec web python manage.py test \\
        front.tests.test_stack_service \\
        --settings=hypostasia.settings_test_opus

POURQUOI CES TESTS

Le modele stack-service fournit la sauvegarde, sa verification, la
copie de secours et la restauration. Ses scripts sont communs a toutes
les stacks de la cooperative : ils vivent dans `scripts/` et ne se
modifient pas ici. Ce qui est propre a Hypostasia tient dans
`scripts/stack.sh`, dans `docker-compose.yml` et dans `env_example`.

Ces trois fichiers doivent rester d'accord entre eux. Un desaccord ne
leve aucune erreur au demarrage. Il se decouvre le jour ou on restaure :
une base introuvable, des medias absents de l'archive, ou une copie de
secours qui envoie des mails au nom de la production.
/ Disagreements between these files raise nothing at startup; they
surface on the day you restore.

Ces tests ne lancent aucune sauvegarde. Ils lisent les fichiers.
/ These tests run no backup; they read the files.
"""

from pathlib import Path

import yaml
from django.conf import settings
from django.test import TestCase

# Les scripts communs du modele : identiques dans toutes les stacks.
# / The model's shared scripts: identical in every stack.
SCRIPTS_COMMUNS_DU_MODELE = (
    "scripts/commun.sh",
    "scripts/env_init.sh",
    "scripts/verifier.sh",
    "scripts/init_backup.sh",
    "scripts/backup.sh",
    "scripts/check_backup.sh",
    "scripts/secours.sh",
    "scripts/extraire.sh",
    "scripts/update.sh",
)
SCRIPT_PROPRE_A_LA_STACK = "scripts/stack.sh"
SCRIPT_DE_VERIFICATION_PROD = "bin/verifier_prod.sh"

# Les cibles communes du Makefile du modele. Elles portent le meme nom
# dans toutes les stacks : un admin les tape sans relire le Makefile.
# / The model's shared Makefile targets: same names in every stack.
CIBLES_COMMUNES_DU_MODELE = (
    "help", "env", "verifier", "up", "down", "restart", "ps", "logs",
    "init", "backup", "check", "list", "mount", "umount", "extraire",
    "secours", "secours-stop", "restore", "update",
)


def _contenu(chemin_relatif):
    """Rend le texte integral d'un fichier du depot."""
    return (Path(settings.BASE_DIR) / chemin_relatif).read_text(encoding="utf-8")


def _lignes_utiles(chemin_relatif):
    """
    Rend les lignes d'un fichier, sans les commentaires ni les lignes vides.
    / Returns a file's lines, comments and blanks excluded.

    LOCALISATION : front/tests/test_stack_service.py

    Les commentaires CITENT des commandes sans les lancer. Un test qui
    les lirait passerait au vert sur une simple mention.
    / Comments name commands without running them.
    """
    lignes = []
    for ligne in _contenu(chemin_relatif).splitlines():
        nettoyee = ligne.strip()
        if not nettoyee or nettoyee.startswith("#"):
            continue
        lignes.append(nettoyee)
    return lignes


def _valeur_de_stack_sh(nom_de_la_variable):
    """
    Rend la valeur brute d'une variable de scripts/stack.sh.
    / Returns the raw value of a scripts/stack.sh variable.

    LOCALISATION : front/tests/test_stack_service.py

    Exemple : `DB_DIR=db` rend `db` ; `EXCLUDES=(.venv .cache)` rend
    `(.venv .cache)`. On lit la derniere affectation, comme bash.
    / Example: DB_DIR=db returns db. The last assignment wins, as in bash.
    """
    valeur_trouvee = None
    for ligne in _lignes_utiles(SCRIPT_PROPRE_A_LA_STACK):
        if ligne.startswith(f"{nom_de_la_variable}="):
            valeur_trouvee = ligne.split("=", 1)[1]
    return valeur_trouvee


def _elements_d_un_tableau_de_stack_sh(nom_du_tableau):
    """
    Rend les elements d'un tableau bash de scripts/stack.sh.
    / Returns the items of a bash array of scripts/stack.sh.

    LOCALISATION : front/tests/test_stack_service.py

    Un tableau peut tenir sur plusieurs lignes :
        EXCLUDES=(
          .venv
          .cache
        )
    On recolle donc tout ce qui se trouve entre la parenthese ouvrante
    et la parenthese fermante.
    / An array may span several lines; everything between the brackets
    is joined.
    """
    morceaux = []
    dans_le_tableau = False
    for ligne in _lignes_utiles(SCRIPT_PROPRE_A_LA_STACK):
        if ligne.startswith(f"{nom_du_tableau}=("):
            dans_le_tableau = True
            ligne = ligne.split("=(", 1)[1]
        if not dans_le_tableau:
            continue
        # Un commentaire en fin de ligne ne fait pas partie du tableau.
        # / A trailing comment is not part of the array.
        ligne_sans_commentaire = ligne.split(" #", 1)[0]
        if ")" in ligne_sans_commentaire:
            morceaux.append(ligne_sans_commentaire.split(")", 1)[0])
            break
        morceaux.append(ligne_sans_commentaire)
    return " ".join(morceaux).split()


def _compose():
    """
    Rend docker-compose.yml lu par PyYAML.
    / Returns docker-compose.yml parsed by PyYAML.

    PyYAML resout l'ancre `*logging` : chaque service porte alors sa
    cle `logging`, comme compose la voit.
    / PyYAML resolves the `*logging` anchor, as compose does.
    """
    return yaml.safe_load(_contenu("docker-compose.yml"))


def _cibles_du_makefile():
    """
    Rend le nom des cibles du Makefile (lignes `nom:` non indentees).
    / Returns the Makefile target names.
    """
    cibles = set()
    for ligne in _contenu("Makefile").splitlines():
        if not ligne or ligne[0] in "\t #." or ":" not in ligne:
            continue
        nom, _, reste = ligne.partition(":")
        # `VAR := valeur` est une variable, pas une cible.
        # / `VAR := value` is a variable, not a target.
        if reste.startswith("=") or " " in nom:
            continue
        cibles.add(nom.strip())
    return cibles


def _corps_d_une_cible(nom_de_la_cible):
    """
    Rend les lignes du corps d'une cible, sans les commentaires de recette.
    / Returns a target's body lines, recipe comments excluded.
    """
    corps = []
    dans_la_cible = False
    for ligne in _contenu("Makefile").splitlines():
        if ligne.startswith(f"{nom_de_la_cible}:"):
            dans_la_cible = True
            continue
        if not dans_la_cible:
            continue
        if ligne.startswith("\t"):
            nettoyee = ligne.strip()
            if nettoyee.startswith("@#") or nettoyee.startswith("#"):
                continue
            corps.append(nettoyee)
        elif ligne.strip():
            break
    return corps


class LesScriptsDuModeleSontPresentsTest(TestCase):
    """
    LOCALISATION : front/tests/test_stack_service.py
    """

    def test_les_scripts_communs_sont_ranges_dans_scripts(self):
        for chemin in SCRIPTS_COMMUNS_DU_MODELE + (SCRIPT_PROPRE_A_LA_STACK,):
            with self.subTest(script=chemin):
                self.assertTrue(
                    (Path(settings.BASE_DIR) / chemin).is_file(),
                    f"{chemin} est absent : recopier le modele stack-service.",
                )

    def test_les_anciens_scripts_de_sauvegarde_ont_disparu(self):
        """
        Deux facons de sauvegarder finiraient par diverger.
        / Two ways to back up would drift apart.

        LOCALISATION : front/tests/test_stack_service.py

        Un cron qui appelle encore l'ancien script ferait deux archives
        par nuit, de formes differentes : la verification de l'une ne
        dirait rien de l'autre.
        / A cron still calling the old script would make two archives a
        night, of different shapes.
        """
        for chemin in ("bin/backup.sh", "bin/check_backup.sh",
                       "bin/init_backup.sh", "bin/restore.sh"):
            with self.subTest(script=chemin):
                self.assertFalse(
                    (Path(settings.BASE_DIR) / chemin).exists(),
                    f"{chemin} existe encore a cote des scripts du modele.",
                )


class LaStackEtLeComposeSontDAccordTest(TestCase):
    """
    scripts/stack.sh doit decrire le compose tel qu'il est.
    / scripts/stack.sh must describe the compose file as it is.

    LOCALISATION : front/tests/test_stack_service.py
    """

    def test_le_service_de_la_base_existe_dans_le_compose(self):
        # Sans lui, le dump vise un service inconnu et la sauvegarde
        # echoue chaque nuit. / Otherwise the dump targets no service.
        self.assertEqual(_valeur_de_stack_sh("DB_ENGINE"), "postgres")
        service_de_la_base = _valeur_de_stack_sh("DB_SERVICE")
        self.assertIn(service_de_la_base, _compose()["services"])

    def test_le_dossier_de_la_base_est_celui_que_monte_postgres(self):
        """
        Les fichiers bruts de la base sont EXCLUS de l'archive.
        / The database's raw files are EXCLUDED from the archive.

        LOCALISATION : front/tests/test_stack_service.py

        Copier les fichiers d'une base qui tourne donne une base
        corrompue. La sauvegarde passe donc par un dump, et exclut
        `DB_DIR`. Si `DB_DIR` ne designe pas le vrai dossier monte, les
        fichiers bruts partent dans chaque archive : lourds et inutiles.
        / Copying a running database's files gives a corrupt database;
        DB_DIR must name the actual mounted folder.
        """
        dossier_de_la_base = _valeur_de_stack_sh("DB_DIR")
        service_de_la_base = _valeur_de_stack_sh("DB_SERVICE")
        montages = _compose()["services"][service_de_la_base]["volumes"]

        montages_du_dossier = [
            montage for montage in montages
            if montage.startswith(f"./{dossier_de_la_base}:")
        ]
        self.assertTrue(
            montages_du_dossier,
            f"PostgreSQL ne monte pas ./{dossier_de_la_base} : la base vit "
            f"ailleurs, et rien ne l'exclut de l'archive.",
        )

    def test_l_archive_doit_contenir_les_medias_et_le_fichier_d_environnement(self):
        # media/ porte les PDF, les audios et les transcriptions. Ils sont
        # hors git, donc irremplacables. / media/ is outside git.
        fichiers_attendus = _elements_d_un_tableau_de_stack_sh("FICHIERS_ATTENDUS")

        for attendu in (".env", "docker-compose.yml", "media/"):
            with self.subTest(attendu=attendu):
                self.assertIn(attendu, fichiers_attendus)

    def test_les_dossiers_reconstructibles_sont_exclus_de_l_archive(self):
        """
        L'archive prend tout le dossier, sauf ce qui se reconstruit.
        / The archive takes the whole folder, except what can be rebuilt.

        LOCALISATION : front/tests/test_stack_service.py

        Le conteneur web monte tout le depot dans /app. Il y ecrit son
        environnement Python (.venv, ~6 Go) et le cache des modeles
        (.cache, ~3 Go). Sans exclusion, chaque archive emporterait
        9 Go qu'un `uv sync` et un telechargement refont seuls.
        / The web container writes its venv and model cache into the
        repository: 9 GB that rebuild themselves.
        """
        exclusions = _elements_d_un_tableau_de_stack_sh("EXCLUDES")

        for dossier in (".venv", ".cache", "logs", "tmp"):
            with self.subTest(dossier=dossier):
                self.assertIn(dossier, exclusions)

        self.assertNotIn(
            "media",
            exclusions,
            "media/ est exclu de l'archive : les PDF et les audios ne "
            "seraient jamais sauvegardes.",
        )

    def test_les_dossiers_montes_par_nginx_restent_dans_l_archive(self):
        """
        Un dossier monte absent est cree par Docker, donc par root.
        / A missing mounted folder is created by Docker, hence by root.

        LOCALISATION : front/tests/test_stack_service.py

        Apres `make restore` ou `make secours`, la stack demarre par
        `docker compose up`, sans passer par `make install`. Si
        `staticfiles/` manque, le demon Docker le cree en root pour le
        monter dans nginx : `collectstatic` (uid 1000) ne peut plus y
        ecrire, `bin/install.sh` s'arrete sous `set -e`, et le conteneur
        web redemarre en boucle. Il pese quelques Mo : il part dans
        l'archive.
        / If staticfiles/ is missing, Docker creates it as root and the
        web container loops; it weighs a few MB, so it is archived.
        """
        exclusions = _elements_d_un_tableau_de_stack_sh("EXCLUDES")
        montages_de_nginx = _compose()["services"]["nginx"]["volumes"]

        for montage in montages_de_nginx:
            if not montage.startswith("./"):
                continue
            dossier = montage[2:].split(":", 1)[0].split("/", 1)[0]
            with self.subTest(dossier=dossier):
                self.assertNotIn(dossier, exclusions)


class LaCopieDeSecoursNeParlePasDehorsTest(TestCase):
    """
    Une copie de secours ne doit rien envoyer au nom de la production.
    / A rescue copy must send nothing on behalf of production.

    LOCALISATION : front/tests/test_stack_service.py

    `make secours` remonte une archive a cote de la production. La copie
    a les memes cles API et la meme configuration de mail. Sans
    `apres_restauration`, elle pourrait envoyer le recapitulatif du matin
    aux vrais utilisateurs, ou appeler un modele payant.
    / The copy has the same API keys and mail settings.
    """

    def _corps_de_apres_restauration(self):
        lignes = _lignes_utiles(SCRIPT_PROPRE_A_LA_STACK)
        debut = next(
            index for index, ligne in enumerate(lignes)
            if ligne.startswith("apres_restauration()")
        )
        corps = []
        for ligne in lignes[debut + 1:]:
            if ligne == "}":
                break
            corps.append(ligne)
        return "\n".join(corps)

    def test_le_crochet_est_ecrit(self):
        # Le modele livre un crochet qui echoue expres (`return 1`) tant
        # qu'il n'est pas ecrit. / The model ships a hook that fails on
        # purpose until it is written.
        self.assertNotIn("return 1", self._corps_de_apres_restauration())

    def test_les_cles_api_sont_videes(self):
        self.assertIn("_API_KEY", self._corps_de_apres_restauration())

    def test_les_mails_partent_dans_la_console(self):
        corps = self._corps_de_apres_restauration()
        self.assertIn("EMAIL_BACKEND", corps)
        self.assertIn("console", corps)


class LeComposeSuitLesConventionsTest(TestCase):
    """
    LOCALISATION : front/tests/test_stack_service.py
    """

    def test_aucun_nom_de_conteneur_n_est_fige(self):
        # Deux instances sur un meme serveur se prendraient leurs
        # conteneurs, et la copie de secours ne pourrait pas demarrer.
        # / Two instances on one server would steal each other's containers.
        for nom, service in _compose()["services"].items():
            with self.subTest(service=nom):
                self.assertNotIn("container_name", service)

    def test_aucun_service_ne_recoit_tout_le_fichier_d_environnement(self):
        # `env_file: .env` ferait entrer les BORG_* dans les conteneurs.
        # / env_file would push the BORG_* values into the containers.
        for nom, service in _compose()["services"].items():
            with self.subTest(service=nom):
                self.assertNotIn("env_file", service)

    def test_le_nom_du_projet_est_obligatoire(self):
        # Il nomme les routeurs Traefik. Vide, compose interpole une
        # chaine vide et les labels sont casses.
        # / It names the Traefik routers.
        self.assertIn(
            "${COMPOSE_PROJECT_NAME:?",
            _contenu("docker-compose.yml"),
        )

    def test_chaque_service_a_un_healthcheck_et_des_journaux_tournants(self):
        for nom, service in _compose()["services"].items():
            with self.subTest(service=nom):
                self.assertIn("healthcheck", service)
                self.assertEqual(
                    service.get("logging", {}).get("driver"),
                    "json-file",
                    "Sans rotation, un conteneur bavard remplit le disque.",
                )

    def test_postgresql_suit_la_version_du_fichier_d_environnement(self):
        # `-bookworm` fige la glibc : une autre glibc change l'ordre de
        # tri des textes, et les index deviennent faux.
        # / bookworm pins glibc, hence the collation order.
        image = _compose()["services"][_valeur_de_stack_sh("DB_SERVICE")]["image"]
        self.assertIn("${POSTGRES_TAG", image)
        self.assertTrue(image.endswith("-bookworm"))

    def test_la_base_et_redis_vivent_sur_un_reseau_interne(self):
        compose = _compose()
        reseaux_internes = [
            nom for nom, reseau in compose["networks"].items()
            if (reseau or {}).get("internal") is True
        ]
        self.assertTrue(reseaux_internes, "Aucun reseau interne declare.")

        for nom_du_service in ("postgres", "redis"):
            with self.subTest(service=nom_du_service):
                reseaux_du_service = compose["services"][nom_du_service]["networks"]
                for reseau in reseaux_du_service:
                    self.assertIn(
                        reseau,
                        reseaux_internes,
                        f"{nom_du_service} est joignable hors du reseau "
                        f"interne, par {reseau}.",
                    )

    def test_chaque_variable_obligatoire_est_declaree_dans_env_example(self):
        """
        `make env` ne remplit que ce qu'env_example declare.
        / make env only fills what env_example declares.

        LOCALISATION : front/tests/test_stack_service.py
        """
        import re

        obligatoires = set(
            re.findall(r"\$\{([A-Z_][A-Z0-9_]*):\?", _contenu("docker-compose.yml"))
        )
        declarees = set(
            re.findall(r"^([A-Z_][A-Z0-9_]*)=", _contenu("env_example"), re.MULTILINE)
        )
        for variable in sorted(obligatoires):
            with self.subTest(variable=variable):
                self.assertIn(variable, declarees)

    def test_les_fichiers_de_travail_de_la_sauvegarde_sont_ignores_par_git(self):
        # La cle SSH du depot et le dump de la base n'ont rien a faire
        # sur la forge. / The repository key and the dump never go to git.
        gitignore = _contenu(".gitignore").splitlines()
        for motif in ("/scripts/.ssh/", "/scripts/dump/", "/docker-compose.override.yml"):
            with self.subTest(motif=motif):
                self.assertIn(motif, gitignore)


class LeMakefileSuitLeModeleTest(TestCase):
    """
    LOCALISATION : front/tests/test_stack_service.py
    """

    def test_les_cibles_communes_existent(self):
        cibles = _cibles_du_makefile()
        for cible in CIBLES_COMMUNES_DU_MODELE:
            with self.subTest(cible=cible):
                self.assertIn(cible, cibles)

    def test_les_cibles_de_dev_renommees_existent(self):
        # `check` et `restart` appartiennent au modele : la verification
        # Django et la relance d'un programme supervisord ont pris un
        # autre nom. / check and restart belong to the model.
        cibles = _cibles_du_makefile()
        for cible in ("django-check", "relance"):
            with self.subTest(cible=cible):
                self.assertIn(cible, cibles)

    def test_les_cibles_de_sauvegarde_appellent_les_scripts(self):
        for cible, script in (
            ("init", "scripts/init_backup.sh"),
            ("backup", "scripts/backup.sh"),
            ("check", "scripts/check_backup.sh"),
            ("secours", "scripts/secours.sh"),
            ("restore", "scripts/secours.sh"),
            ("update", "scripts/update.sh"),
        ):
            with self.subTest(cible=cible):
                self.assertIn(script, "\n".join(_corps_d_une_cible(cible)))

    def test_aucune_commande_borg_n_est_recopiee_dans_le_makefile(self):
        sous_commandes = ("borg create", "borg prune", "borg init", "borg extract")
        for ligne in _lignes_utiles("Makefile"):
            for sous_commande in sous_commandes:
                with self.subTest(ligne=ligne):
                    self.assertNotIn(sous_commande, ligne)

    def test_le_makefile_ne_vise_plus_un_conteneur_par_son_nom(self):
        # Le nom d'un conteneur depend de COMPOSE_PROJECT_NAME : on passe
        # par `docker compose exec web`. / Container names depend on the
        # project name.
        for ligne in _lignes_utiles("Makefile"):
            with self.subTest(ligne=ligne):
                self.assertNotIn("hypostasia_web", ligne)


class LInstallationVerifieLaProductionTest(TestCase):
    """
    LOCALISATION : front/tests/test_stack_service.py
    """

    def test_l_installation_appelle_la_verification_de_production(self):
        corps = "\n".join(_corps_d_une_cible("install"))
        self.assertIn("SCRIPT_DE_VERIFICATION_PROD", corps)

    def test_la_verification_ne_fait_jamais_echouer_l_installation(self):
        """
        Une prod pas encore sauvegardee doit pouvoir s'installer.
        / A not-yet-backed-up production must still install.

        LOCALISATION : front/tests/test_stack_service.py

        Le depot borg se cree DEPUIS la machine installee (`make init`).
        Exiger qu'il existe deja bloquerait l'installation.
        / The borg repository is created from the installed machine.
        """
        lignes = [
            ligne for ligne in _corps_d_une_cible("install")
            if "SCRIPT_DE_VERIFICATION_PROD" in ligne
        ]
        self.assertTrue(lignes, "La verification n'est pas appelee.")
        for ligne in lignes:
            with self.subTest(ligne=ligne):
                self.assertIn("|| true", ligne)

    def test_l_installation_attend_le_socket_du_mode_ou_elle_tourne(self):
        """
        Le socket de prod n'est pas celui de dev.
        / The production socket is not the dev one.

        LOCALISATION : front/tests/test_stack_service.py

        `supervisord-dev.conf` ouvre `/tmp/supervisor-dev.sock`,
        `supervisord.conf` ouvre `/tmp/supervisor.sock`. Attendre celui
        de dev sur une machine de production boucle SANS FIN.
        / Waiting for the dev socket on production loops forever.
        """
        corps = "\n".join(_corps_d_une_cible("install"))
        self.assertIn("SOCKET_DU_MODE", corps)
        self.assertNotIn("SOCKET_DEV", corps)

        definition = [
            ligne for ligne in _contenu("Makefile").splitlines()
            if ligne.startswith("SOCKET_DU_MODE")
        ]
        self.assertTrue(definition, "SOCKET_DU_MODE n'est pas defini.")
        self.assertIn("DEBUG", definition[0])

    def test_la_verification_de_production_controle_debug_et_nginx(self):
        # La conf de prod avec DEBUG=true envoie `/` vers le port 8001,
        # ou personne n'ecoute : 502 sur tout le site.
        # / The production nginx config with DEBUG=true 502s everything.
        code = "\n".join(_lignes_utiles(SCRIPT_DE_VERIFICATION_PROD))
        self.assertIn("NGINX_CONF", code)
        self.assertIn("DEBUG", code)
        self.assertIn("exit 1", code)
