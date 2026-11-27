# Prototype — constats sur la machine cible (27/11/2026)

Outil : `swift run srprobe <commande>` (module isolé `SpaceKit`).

## Environnement
- macOS 27.2.1 (26B131), MacBook Pro M2 Max, Xcode 27.2 / Swift 6.4.2.
- Mission Control : « Les écrans disposent d'espaces distincts » **activé** (`spans-displays = 0`), réarrangement auto **désactivé** (`mru-spaces = 0`).
- Raccourcis : Ctrl+←/→ activés (79–82) ; « Passer au bureau N » (118+) **désactivés**.
- Permissions du processus hôte : Accessibilité ✓, Enregistrement d'écran ✓.

## Écrans
| Écran | displayID | UUID | Série (IORegistry via CoreDisplay `IODisplayLocation`) | Origine CG |
|---|---|---|---|---|
| Intégré | 1 | 37D8832A-… | — | (0,0) 2056×1329 |
| TCL gauche | 4 | 8970D172-… | X2500000001 | (−1655,−1440) 2560×1440 |
| TCL droit | 5 | 56D56AE0-… | X2600000002 | (905,−1440) 2560×1440 |

`CGDisplaySerialNumber` vaut 0 pour les deux TCL ; le numéro de série alphanumérique est distinctif.
`com.apple.spaces` conserve 11 entrées d'écrans hors ligne à ignorer.

## Capacités
| Capacité | Résultat |
|---|---|
| Inventaire des Spaces par écran (y compris non affichés), rang ordinaire | ✓ `SLSCopyManagedDisplaySpaces` |
| Appartenance fenêtre → Space, y compris bureaux non affichés | ✓ `SLSCopySpacesForWindows` (masque 7) |
| Déplacement inter-Spaces d'une fenêtre **de notre processus** | ✓ `managed` et `addremove` vérifiés |
| Déplacement inter-Spaces d'une fenêtre **d'une autre app** (TextEdit) | ✗ ignoré silencieusement (`managed`, `addremove`) ; la relecture le détecte |
| Astuce `compat` (SLSSpaceSetCompatID + SLSSetWindowListWorkspace) | ✗ `SetWindowListWorkspace` → 1006 (non implémenté) |
| AX standard (`kAXWindows`) sur bureaux non affichés | ✗ 0 fenêtre cachée exposée |
| AX par jeton distant (`_AXUIElementCreateWithRemoteToken`) | ✓ VS Code 7/7 cachées (balayage 0…200 000 : 3,4 s ; à mettre en cache) ; Sublime Text 0 |
| Déplacement AX vers un autre écran | ✓ la fenêtre rejoint le bureau **affiché** de l'écran cible (vérifié) |

## Conséquence pour l'architecture
Sans désactiver SIP (exclu par le cahier des charges), le seul chemin observé pour placer une fenêtre
étrangère dans un bureau précis est : rendre ce bureau visible sur son écran → déplacer la fenêtre via AX
→ revenir au bureau d'origine. Cela implique une bascule visible de bureau ⇒ mode manuel par défaut,
automatique sur activation explicite (§5 du CDC).

## Placement sans SIP — validé (27/11/2026)
`srprobe place <wid> <spaceID>` : bascule Ctrl+←/→ simulée (curseur placé sur l'écran cible) → déplacement AX
→ relecture → retour au bureau d'origine → réactivation de l'app au premier plan.

| Essai | Source | Cible | Résultat |
|---|---|---|---|
| 1 | TextEdit, TCL gauche bureau 5 (**caché**) | TCL droit bureau 3 (**caché**) | ✓ vérifié, vues et focus rétablis |
| 2 | TCL droit bureau 3 (caché) | TCL gauche bureau 5 (caché) | ✓ vérifié, géométrie d'origine exacte |

Mesures : ~0,65 s par cran de bascule (animation Mission Control). Résolution de l'élément AX d'une fenêtre
cachée par balayage de jetons : **9–10 s** pour TextEdit ⇒ à remplacer par un cache CGWindowID → AXUIElement
alimenté pendant la session (les éléments restent valides d'un bureau à l'autre).

SIP : désactiver puis réactiver ne suffit pas — l'injection dans le Dock (yabai) doit être refaite à chaque
lancement du Dock et est bloquée dès que SIP est actif.

## Reste à valider (perturbe l'affichage, accord requis)
1. Bascule par raccourcis : validée. Les cas encore à tester sont un bureau plein écran sur le trajet, l'utilisateur qui tape pendant la bascule et le réglage « Réduire les animations ».
2. Scénario de recette n°1 avec trois fenêtres VS Code.

## Recette n°1 — trois fenêtres VS Code réelles (27/11/2026) ✓
Fenêtres : Workspace_Alpha (TCL droit, bureau 2), Workspace_Beta (TCL droit, bureau 3),
Workspace_Gamma (TCL gauche, bureau 1) — trois bureaux **non affichés**.

| Étape | Commande | Résultat |
|---|---|---|
| Relevé | `srprobe snapshot profil.json 38041 18527 18491` | Bureau + géométrie enregistrés |
| Incident simulé | `srprobe scatter …` | 3/3 sur le bureau affiché du MacBook, 5,1 s (dont 3,4 s de balayage AX) |
| Restauration | `srprobe restore profil.json` | **3/3 vérifiées** (bureau exact + géométrie 2560×1410), vues et focus rétablis, 7,8 s, 10 crans de bascule |
| Rejeu | `srprobe restore profil.json` | 3/3 `already-in-place`, aucune bascule ni déplacement |

Contenu des fenêtres conservé (aucune relance de VS Code ; même CGWindowID tout au long).
Non testé : fenêtre mal placée sur un autre bureau **du même écran** (le déplacement AX ne change peut-être pas de bureau sans changement d'écran).

## Cas limites (27/11/2026)
| Cas | Résultat |
|---|---|
| Mauvais bureau **du même écran** | ✗ un déplacement AX seul ne change pas de bureau → **détour par un autre écran** puis retour : ✓ vérifié |
| Bureau plein écran (type 4) en point de départ, trajets de 7 et 6 crans | ✓ ; la navigation Ctrl+←/→ compte les bureaux plein écran, l'ordre de l'inventaire est respecté |
| Bureau plein écran **au milieu** du trajet | non reproduit : macOS a ajouté le plein écran en fin de liste |
| Fenêtre cachée passée en plein écran via AX | sans effet tant qu'elle n'est pas sur un bureau affiché |
| Garde-fou saisie utilisateur | lit l'état HID matériel ; ⇧⌥⌘⌃ tenu ou clavier/clic/défilement < 0,4 s ⇒ interruption. **Saisie réelle à valider à la main** |
| ⚠️ Incident corrigé | flèche + drapeau Ctrl sans relâchement ⇒ **Ctrl restait verrouillé** dans l'état HID. Désormais : Ctrl↓ → flèche → Ctrl↑, plus un relâchement de sécurité à chaque sortie |
| « Réduire les animations » | clé illisible sans accès complet au disque ; durée par cran mesurée ~0,6–0,7 s |
