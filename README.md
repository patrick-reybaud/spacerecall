# SpaceRecall

<img src="Resources/AppIcon-1024.png" alt="Icône de SpaceRecall" width="160">

Petite application de barre des menus pour macOS qui remet chaque fenêtre sur son écran **et sur son bureau
(Space)** après une mise en veille, un verrouillage ou une reconnexion des écrans.

Avec plusieurs écrans et plusieurs bureaux par écran, macOS a tendance à tout rassembler sur l'écran intégré au
réveil. SpaceRecall relève en continu la disposition (fenêtre → écran → bureau → position), détecte l'incident,
attend que les écrans soient revenus et stables, puis replace les fenêtres déplacées.

Fiche du projet : https://electro-crea.com/applications/spacerecall/

## Ce qu'elle fait

- **Relevé continu** de la disposition, plus des profils enregistrés à la demande (« Enregistrer la disposition »).
- **Reconnaissance des écrans par leur numéro de série**, pas par l'UUID que macOS change parfois au rebranchement.
- **Restauration** manuelle (menu ou raccourci ⌃⌥⌘R) ou automatique après veille, avec prévisualisation et annulation.
- **Garde-fou** : une frappe, un clic ou un défilement pendant la restauration l'interrompt.
- **Journal local** dans `~/Library/Logs/SpaceRecall/SpaceRecall.log`, titres de fenêtres masqués par défaut.
- **Interface en français ou en anglais** selon la langue du système : français si macOS le préfère, anglais sinon.
- Aucune connexion réseau, aucune télémétrie. Les données restent dans `~/Library/Application Support/SpaceRecall/`.

## Comment, sans désactiver SIP

Sur macOS récent, les API privées qui déplacent une fenêtre d'un bureau à l'autre sont ignorées silencieusement pour
les fenêtres des autres applications. Le seul chemin trouvé sans désactiver SIP : afficher le bureau cible sur son
écran (bascule ⌃← / ⌃→ simulée), déplacer la fenêtre par l'API d'accessibilité, vérifier, puis revenir au bureau
d'origine. Une restauration fait donc défiler brièvement les bureaux concernés. Les constats détaillés sont dans
[`docs/prototype-findings.md`](docs/prototype-findings.md).

## Installation

1. Télécharger `SpaceRecall-<version>.zip` depuis les [releases](https://github.com/patrick-reybaud/spacerecall/releases),
   décompresser, glisser `SpaceRecall.app` dans `Applications`.
2. L'application n'est pas notariée par Apple : au premier lancement, clic droit → **Ouvrir**, ou
   `xattr -dr com.apple.quarantine /Applications/SpaceRecall.app`.
3. Autoriser SpaceRecall dans **Réglages Système → Confidentialité et sécurité → Accessibilité** (indispensable).
   L'enregistrement d'écran est facultatif ; il ne sert qu'à lire le titre de certaines fenêtres.
4. Réglages Mission Control attendus : « Les écrans disposent d'espaces distincts » activé, « Réorganiser
   automatiquement les Spaces » désactivé, raccourcis ⌃← / ⌃→ actifs.

Mac à puce Apple, macOS 14 minimum ; développée et testée sur macOS 27 avec un MacBook Pro et deux écrans externes.

## Réglages avancés

Par `defaults write local.spacerecall.SpaceRecall <clé> …` :

| Clé | Type | Rôle |
|---|---|---|
| `hotKeyCode`, `hotKeyModifiers` | int | raccourci global (codes Carbon ; ⌃⌥⌘R par défaut) |
| `stabilitySeconds` | float | durée de stabilité des écrans avant restauration (3 s) |
| `waitSeconds` | float | attente maximale du retour des écrans (30 s) |
| `excludedBundles` | tableau | identifiants d'applications à ne jamais déplacer |
| `displayAliases` | dictionnaire | noms d'écrans affichés (`sn:<série>` → nom) |
| `logTitles` | bool | écrire les titres de fenêtres en clair dans le journal |

## Construire

```sh
swift test                      # tests du planificateur
scripts/build-app.sh            # produit dist/SpaceRecall.app, signée
SIGN_IDENTITY="Mon certificat" scripts/build-app.sh
scripts/render-icon.sh          # aperçu PNG de l'icône
```

L'icône est un document Icon Composer (`Resources/AppIcon.icon`, calques SVG dans `Assets/`), en aplats sans
dégradé : apparences claire,
sombre, teintée et transparente de macOS 26 et suivants. `actool` la compile au build en `Assets.car`, avec un
`AppIcon.icns` de secours pour macOS 14 et 15. Après modification dans Icon Composer, `scripts/render-icon.sh`
régénère l'aperçu `Resources/AppIcon-1024.png`.

Une identité de signature stable conserve l'autorisation d'accessibilité d'une compilation à l'autre ; la signature
ad hoc fonctionne mais macOS redemande l'autorisation après chaque build.

## Langues

Les textes sont écrits côte à côte dans le code, `tr("Enregistrer la disposition", "Save Layout")`, et choisis au
lancement d'après les langues préférées du système (`Sources/SpaceKit/L10n.swift`). Le réglage de langue par
application de macOS (Réglages Système → Général → Langue et région → Applications) est respecté. Le journal suit
la même langue.

## Organisation

| Module | Rôle |
|---|---|
| `SpaceKit` | identité des écrans, inventaire des bureaux, appartenance fenêtre → bureau, bascule, placement AX |
| `SpaceRecallCore` | relevés, profils, planification, persistance, automate veille / reconnexion |
| `SpaceRecall` | l'application de barre des menus |
| `srprobe` | outil en ligne de commande du prototype (`swift run srprobe <commande>`) |

## Licence

MIT, voir [`LICENSE`](LICENSE). SpaceRecall utilise des API privées de macOS (SkyLight) qui peuvent changer sans
préavis d'une version à l'autre.
