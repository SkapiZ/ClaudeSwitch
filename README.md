<p align="center"><img src="ClaudeSwitch.png" width="128" alt=""></p>

<h1 align="center">Claude Switch</h1>

<p align="center">Plusieurs comptes Claude sur le même PC Windows, sans jamais se déconnecter.<br>
Un clic sur un compte : l'app Claude (et Claude Code) passent dessus.</p>

<p align="center"><a href="https://github.com/SkapiZ/ClaudeSwitch/archive/refs/heads/main.zip"><b>⬇️ Télécharger Claude Switch</b></a> · <a href="#english">English</a></p>

## Installation

1. [Télécharge le zip](https://github.com/SkapiZ/ClaudeSwitch/archive/refs/heads/main.zip).
2. Clic droit sur le zip → **Extraire tout…**
3. Dans le dossier extrait, double-clique sur **Installer.cmd**.
   Si Windows affiche un avertissement, clique sur **Exécuter** (ou **Informations complémentaires → Exécuter quand même**).

Une petite fenêtre te laisse choisir le dossier d'installation (par défaut `%LOCALAPPDATA%\Programs\ClaudeSwitch`) et supprime ensuite le dossier extrait et le zip.
Un raccourci « Claude Switch » apparaît sur le Bureau et dans le menu Démarrer, et une icône près de l'horloge.

## Utilisation

- Au premier lancement, un guide explique le fonctionnement, te laisse choisir ta langue, puis te demande quel compte est connecté dans Claude. L'onglet **Guide** de la barre du bas le réaffiche.
- Ajoute tes autres comptes avec **Ajouter un compte**.
- Pour basculer : clique sur un compte dans la fenêtre (ou appuie sur sa touche, 1 à 9), ou sur l'icône près de l'horloge (petite flèche ^ en bas à droite).
- Après la bascule, l'app vérifie que Claude s'est bien rouvert sur ce compte et te prévient sinon.
- La première fois sur un nouveau compte, Claude s'ouvre sur une session vierge : connecte-toi une fois, c'est tout.
- Si Claude est ouvert, l'app demande confirmation avant de le fermer (désactivable).
- La barre du bas donne accès aux onglets : **Comptes**, **Réglages** (engrenage : Claude Code, confirmation, historique, icône, raccourci clavier, langue, mises à jour), **Nouveautés** (notes de patch), **Guide**, **Journal** et **Dossier** des sessions.
- **Claude Code suit le compte choisi** : activé, Claude Code (terminal, VS Code, onglet Code) change de compte en même temps que l'app Claude. Désactivé, il reste toujours connecté au même compte.

Langues (avec leur drapeau) : français, anglais, espagnol, allemand, portugais du Portugal et du Brésil, italien, néerlandais. L'app prend la langue de Windows.

**Une langue manque ?** Dépose un fichier `.json` dans `%LOCALAPPDATA%\ClaudeSwitch\langs`, au même format que `ClaudeSwitch.lang.json` (un bloc par langue, par exemple `"pl": { "lang.name": "Polski", ... }`). L'app le charge au démarrage, sans connexion. Les textes non traduits s'affichent en anglais. Le même fichier peut aussi corriger quelques textes d'une langue existante.

## Confidentialité

- **Tout reste sur ton PC.** Les sessions de chaque compte sont rangées dans ton dossier Windows (`%LOCALAPPDATA%\ClaudeSwitch` et `%USERPROFILE%\.claudeswitch`), protégées comme les données de Claude lui-même. L'app ne voit jamais ton mot de passe : tu te connectes dans Claude, pas dans Claude Switch.
- **Aucune donnée envoyée.** Pas de statistiques, pas de compte, pas de serveur. L'app n'utilise Internet que pour : les **mises à jour** (elle demande à GitHub la dernière version de ce dépôt) ; le **quota**, que ton propre Claude Code demande à Anthropic, sans en consommer ; un **accessoire** que tu fais dessiner (ta phrase est envoyée à Claude) ; et **Discord**, si tu le relies. Les mises à jour et le quota se coupent dans **Réglages**.
- **Mises à jour signées.** Elles ne s'installent que si tu cliques sur **Mettre à jour**, si les tests automatiques du dépôt sont passés, et si la version est **signée par l'auteur** : `update.json` porte une signature (`update.sig`) et l'empreinte de chaque fichier. La clé qui signe reste sur le PC de l'auteur, jamais sur GitHub : même un compte GitHub piraté ne peut pas faire installer autre chose. Un fichier modifié en route est refusé avant d'être lancé.
- **Historique de Claude Code.** Par défaut, chaque compte a son propre historique (conversations, mémoire). Dans **··· → Modifier**, tu choisis avec quels comptes le partager ; l'option **Historique Claude Code commun** le partage entre tous. À éviter entre un compte pro et un compte perso, pour qu'une conversation pro ne soit jamais reprise avec le compte perso.
- **Retirer un compte** range sa session dans `%LOCALAPPDATA%\ClaudeSwitch\backups`, supprimée automatiquement au bout de 30 jours. Pour tout effacer tout de suite, supprime ce dossier.

### En entreprise

- L'app est un script PowerShell non signé, lancé avec `-ExecutionPolicy Bypass`. Les PC où les scripts sont bloqués (AppLocker, mode de langage restreint) ne pourront pas la lancer.
- Les mises à jour viennent de ce dépôt GitHub. Pour figer une version, coupe **Vérifier les mises à jour**.
- Chaque compte se connecte normalement dans Claude, avec ses propres identifiants.

## À savoir

- Fonctionne avec l'app Claude pour Windows (Microsoft Store ou installeur classique). Windows 10/11, rien d'autre à installer.
- Chaque compte garde sa connexion et ses conversations locales. Les réglages de Claude Code (settings.json, CLAUDE.md, commandes, agents, skills) sont communs à tous les comptes.
- En cas de souci, les sessions mises de côté sont dans `%LOCALAPPDATA%\ClaudeSwitch\backups` (gardées 30 jours).
- Pour désinstaller : **Paramètres Windows › Applications › Claude Switch**, ou **Désinstaller.cmd**. La case **Tout supprimer** retire aussi les comptes enregistrés, les sauvegardes et les réglages.

### Publier une version (auteur)

1. Monter `version`, `notes` et ajouter l'entrée dans `history` de `update.json` (toutes les langues).
2. `powershell -ExecutionPolicy Bypass -File outils\Sign-Release.ps1` : remplit les empreintes et écrit `update.sig`. À refaire après toute modification d'un fichier de l'app.
3. `tests\Test-ClaudeSwitch.ps1` doit passer (il vérifie la signature), puis commit et push.

Les clés sont dans `%USERPROFILE%\.claudeswitch-cles` (création : `-NewKeys`). La clé principale est chiffrée par Windows et ne marche que sur ce PC. La clé de secours (`secours.xml`) se garde hors du PC ; si la principale est perdue : `Sign-Release.ps1 -Secours -SecoursFile <chemin>`.

---

## English

Several Claude accounts on the same Windows PC, without ever signing out. Click an account: the Claude app (and Claude Code) switch to it.

**Install:** [download the zip](https://github.com/SkapiZ/ClaudeSwitch/archive/refs/heads/main.zip), extract it, double-click **Installer.cmd** and pick the install folder (the downloaded folder and zip are deleted afterwards). Uninstall from Windows Settings › Apps, with an optional **Delete everything**. A first-run guide lets you pick your language (English, French, Spanish, German, Portuguese from Portugal and Brazil, Italian, Dutch; a missing language can be added with a `.json` pack in `%LOCALAPPDATA%\ClaudeSwitch\langs`) and explains everything.

**Privacy:** everything stays on your PC (`%LOCALAPPDATA%\ClaudeSwitch` and `%USERPROFILE%\.claudeswitch`). No telemetry, no server, no account. The only network call checks GitHub for a new version, and you can turn it off. Updates install only when you click **Update**. Claude Code history is per account by default; sharing it across accounts is optional. Avoid it if you mix personal and work accounts. Removed accounts go to a backup folder that is cleared after 30 days.

**In a company:** it is an unsigned PowerShell script run with `-ExecutionPolicy Bypass`, and updates come from this GitHub repository (they can be turned off).

---

Projet perso, non officiel, sans lien avec Anthropic. · Personal project, unofficial, not affiliated with Anthropic.
