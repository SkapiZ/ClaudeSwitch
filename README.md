<p align="center"><img src="ClaudeSwitch.png" width="128" alt=""></p>

<h1 align="center">Claude Switch</h1>

<p align="center">Plusieurs comptes Claude sur le même PC Windows, sans jamais se déconnecter.<br>
Un clic sur un compte : l'app Claude (et Claude Code) passent dessus.</p>

<p align="center"><a href="https://github.com/SkapiZ/ClaudeSwitch/archive/refs/heads/main.zip"><b>⬇️ Télécharger Claude Switch</b></a></p>

## Installation

1. [Télécharge le zip](https://github.com/SkapiZ/ClaudeSwitch/archive/refs/heads/main.zip).
2. Clic droit sur le zip → **Extraire tout…**
3. Dans le dossier extrait, double-clique sur **Installer.cmd**.
   Si Windows affiche un avertissement, clique sur **Exécuter** (ou **Informations complémentaires → Exécuter quand même**).

L'app s'installe dans `%LOCALAPPDATA%\Programs\ClaudeSwitch` : tu peux ensuite supprimer le zip et le dossier extrait.
Un raccourci « Claude Switch » apparaît sur le Bureau et dans le menu Démarrer, et une icône près de l'horloge.

## Utilisation

- La première fois, l'app demande quel compte est connecté dans Claude : donne-lui un nom.
- Ajoute tes autres comptes avec **Ajouter un compte**.
- Pour basculer : clique sur un compte dans la fenêtre (ou appuie sur sa touche, 1 à 9), ou sur l'icône près de l'horloge (petite flèche ^ en bas à droite).
- Après la bascule, l'app vérifie que Claude s'est bien rouvert sur ce compte et te prévient sinon.
- La première fois sur un nouveau compte, Claude s'ouvre sur une session vierge : connecte-toi une fois, c'est tout.
- Si Claude est ouvert, l'app demande confirmation avant de le fermer (désactivable).
- **Raccourci clavier** (facultatif) : dans les réglages, clique sur « Aucun » puis appuie sur la combinaison de ton choix. Elle passe au compte suivant depuis n'importe où.

## Mises à jour

L'app vérifie toute seule à chaque ouverture. Quand une nouvelle version existe, un bandeau **Mise à jour disponible** apparaît : un clic et c'est fait.

Une version n'est proposée que si ses tests automatiques sont passés. Elle est vérifiée avant d'être installée, et si elle ne démarre pas, l'ancienne version revient toute seule.

## À savoir

- Fonctionne avec l'app Claude pour Windows (Microsoft Store ou installeur classique). Windows 10/11, rien d'autre à installer.
- Chaque compte garde sa connexion et ses conversations locales. Les réglages de Claude Code (settings.json, CLAUDE.md, commandes, agents, skills) sont communs à tous les comptes.
- En cas de souci, les sessions mises de côté sont dans `%LOCALAPPDATA%\ClaudeSwitch\backups` (gardées 30 jours).
- **Désinstaller.cmd** retire les raccourcis et l'icône.

Projet perso, non officiel, sans lien avec Anthropic.
