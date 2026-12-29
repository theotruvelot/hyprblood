# hyprblood

Un tiling window manager pour macOS façon Hyprland, écrit en [Blood](https://github.com/anomalyco/blood). SIP reste activé.

```sh
./install.sh           # compile, installe dans ~/Applications et lance
./install.sh --login   # pareil, et relance à chaque ouverture de session
./install.sh --uninstall
```

Au premier lancement, une fenêtre t'aide à donner l'autorisation Accessibilité. hyprblood démarre dès que c'est fait, range tes fenêtres ouvertes, puis montre un tutoriel de cinq gestes qui avance quand tu les fais. Pour le revoir : menu de hyprblood > Revoir le tutoriel, ou `hyprblood dispatch tutorial`.

## Raccourcis

**Hypr = Caps Lock**, maintenu. Deux appuis rapides donnent le vrai Caps Lock.

| Touches | Effet |
|---|---|
| Hypr + flèches | Changer de fenêtre, ou d'écran |
| Hypr + Shift + flèches | Échanger la fenêtre, ou l'envoyer sur l'autre écran |
| Hypr + Ctrl + flèches | Redimensionner : le bord entre deux fenêtres va dans le sens de la flèche |
| Hypr + 1…9, 0 | Aller au workspace 1 à 10 (sans Shift, même en AZERTY) |
| Hypr + Shift + 1…9, 0 | Y envoyer la fenêtre |
| Hypr + Option + ← → | Workspace existant précédent, suivant |
| Hypr + P | Revenir au workspace d'avant |
| Hypr + Tab | Fenêtre suivante |
| Hypr + Z, Hypr + Shift + Z | Annuler le dernier déplacement, redimensionnement ou envoi ; le refaire |
| Hypr + F / M | Plein écran / maximiser |
| Hypr + T / J | Flottant / tourner le split |
| Hypr + S, Hypr + Shift + S | Afficher le scratchpad, y ranger la fenêtre |
| Hypr + Return / E | Terminal / Finder |
| Hypr + Q | Fermer la fenêtre |
| Hypr + K | Tous les raccourcis |
| Hypr + Shift + R / Q | Recharger les réglages / quitter |

À la souris : lâcher une fenêtre sur une autre les échange, et tirer un bord redimensionne le split.

## Réglages

Dans `~/.config/hyprblood/hyprblood.conf`, avec la syntaxe de Hyprland (`bind`, `binde`, `windowrule`, `exec-once`, `$variables`). `hyprblood check` signale les erreurs, et une ligne fausse n'empêche pas les autres de marcher.

Depuis un script : `~/Applications/Hyprblood.app/Contents/MacOS/hyprblood dispatch workspace 2`. `exec` y est refusé, car n'importe quelle app peut envoyer ces commandes.

## À savoir

- **Caps Lock** doit rester sur « Verr. Maj. » dans Réglages > Clavier > Touches de modification. hyprblood le mappe sur F18 tant qu'il tourne, puis le rend. N'active pas en même temps la Hyper Key de Raycast sur Caps Lock.
- **Dans un champ de mot de passe**, macOS cache le clavier aux apps : les raccourcis s'arrêtent le temps de la saisie.
- **Les workspaces sont ceux de hyprblood**, pas les Spaces de macOS. Garde un seul Space par écran. Les fenêtres cachées sont garées dans un coin, où un point reste visible.
- **Après un crash**, un processus gardien ramène les fenêtres et Caps Lock. À la main : `hyprblood rescue`.
- **Après une recompilation**, macOS redemande la permission (le bouton Autoriser retire d'abord l'ancienne entrée, devenue sans effet), sauf avec un certificat : `HYPRBLOOD_SIGN="…" ./install.sh`.
- **Pas d'animations** : macOS ne permet pas d'en faire de fluides sur les fenêtres des autres apps sans désactiver SIP.
- **Les tailles minimales s'apprennent.** Quand une app refuse sa tuile, ses voisines lui font de la place après un instant. Elles sont retenues d'une fois sur l'autre. Quand des fenêtres ne tiennent pas ensemble, elles s'empilent : une seule s'affiche, en grand, et Hypr + flèche passe à la suivante. Le menu l'indique : `2+1` veut dire qu'une fenêtre est cachée sur le workspace 2.
- **La disposition est mémorisée** dans `~/Library/Application Support/hyprblood/layout` : noms d'apps, tailles et empreinte des titres, jamais les titres. Après un redémarrage du Mac, les fenêtres qui s'ouvrent dans les 2 premières minutes reprennent leur place. Pour repartir de zéro, quitte hyprblood et supprime ce fichier.
- Le journal est dans `~/Library/Logs/hyprblood.log`.

## Code

| Fichier | Rôle |
|---|---|
| `tree.blood` | Layout dwindle |
| `world.blood` | Écrans, workspaces, focus |
| `history.blood` | Annuler et refaire |
| `memory.blood` | Disposition enregistrée entre deux lancements |
| `tour.blood` | Étapes du tutoriel |
| `config.blood` | Lecture des réglages |
| `app.blood` | Relie ces règles aux événements de macOS |
| `mac/shim.m` | Accessibilité, clavier, bordure (Objective-C) |
| `sim/` | Faux macOS scripté, pour tester le programme entier sans toucher à tes fenêtres |

```sh
blood test && sim/run.sh
```

Blood est en pré-alpha : `package.blood` fixe la version 0.0.25.
