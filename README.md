# SpaceRecall

<img src="Resources/AppIcon-1024.png" alt="Icône de SpaceRecall" width="160">

Petite application de barre des menus pour macOS qui remet chaque fenêtre sur son écran **et sur son bureau
(Space)** après une mise en veille, un verrouillage ou une reconnexion des écrans.

Avec plusieurs écrans et plusieurs bureaux par écran, macOS a tendance à tout rassembler sur l'écran intégré au
réveil. SpaceRecall relève en continu la disposition (fenêtre → écran → bureau → position), détecte l'incident,
attend que les écrans soient revenus et stables, puis replace les fenêtres déplacées.

Fiche du projet : https://electro-crea.com/applications/spacerecall/

## Ce qu'elle fait

- **Relevé continu** de la disposition, plus des profils nommés enregistrés à la demande.
- **Une disposition par configuration d'écrans** : le Mac seul, le Mac avec un écran, avec deux. Chaque ensemble
  d'écrans a son relevé et ses profils, qui ne s'écrasent pas entre eux.
- **Reconnaissance des écrans par leur numéro de série**, pas par l'UUID que macOS change parfois au rebranchement.
- **Restauration** manuelle (menu ou raccourci ⌃⌥⌘R) ou automatique après veille, avec prévisualisation et annulation.
- **Garde-fou** : une frappe, un clic ou un défilement pendant la restauration l'interrompt.
- **Journal local** dans `~/Library/Logs/SpaceRecall/SpaceRecall.log`, titres de fenêtres masqués par défaut.
- **Interface en français ou en anglais** selon la langue du système : français si macOS le préfère, anglais sinon.
- Aucune connexion réseau, aucune télémétrie. Les données restent dans `~/Library/Application Support/SpaceRecall/`.

## Configurations d'écrans et profils

Une configuration est l'ensemble des écrans branchés. SpaceRecall tient un relevé continu par configuration et
utilise seule celle qui correspond aux écrans présents.

- **Enregistrer la disposition** met à jour le profil actif des écrans présents. S'il n'y en a pas, elle en crée un,
  nommé d'après le nombre d'écrans (« 1 écran », « 3 écrans »).
- **Dispositions → Enregistrer sous un nouveau nom…** ajoute un profil pour les mêmes écrans. Le sous-menu liste
  tous les profils et permet de restaurer, renommer ou supprimer chacun. Un profil ne se restaure qu'avec les écrans
  pour lesquels il a été enregistré ; le dernier enregistré ou restauré est le profil actif de sa configuration.
- **Quand un écran est débranché ou ajouté**, la référence devient le dernier relevé fait avec les écrans présents,
  à défaut leur profil actif. Les fenêtres sont replacées d'office si la restauration automatique est activée ;
  sinon le menu indique combien de fenêtres sont à replacer.
- Un écran absent n'est tenu pour débranché qu'après 20 s sans changement d'écran (`waitSeconds`), parce que les
  écrans externes reviennent un par un au réveil. Rien ne bascule tant que les écrans sont en veille.

## Comment, sans désactiver SIP

Sur macOS récent, les API privées qui déplacent une fenêtre d'un bureau à l'autre sont ignorées silencieusement pour
les fenêtres des autres applications. Le seul chemin trouvé sans désactiver SIP : afficher le bureau cible sur son
écran (bascule ⌃← / ⌃→ simulée), déplacer la fenêtre par l'API d'accessibilité, vérifier, puis revenir au bureau
d'origine. Une restauration fait donc défiler brièvement les bureaux concernés. Les constats détaillés sont dans
[`docs/prototype-findings.md`](docs/prototype-findings.md).

## Installation

1. Télécharger `SpaceRecall-<version>.zip` depuis les [releases](https://github.com/patrick-reybaud/spacerecall/releases),
   décompresser, glisser `SpaceRecall.app` dans `Applications`.
2. L'application n'est pas notariée par Apple et macOS la bloque au premier lancement : l'autoriser dans
   **Réglages Système → Confidentialité et sécurité → Ouvrir quand même** (sur macOS 14, clic droit → **Ouvrir**
   suffit), ou `xattr -dr com.apple.quarantine /Applications/SpaceRecall.app`.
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
| `waitSeconds` | float | délai sans changement d'écran avant de basculer sur la configuration des écrans restants (20 s) |
| `excludedBundles` | tableau | identifiants d'applications à ne jamais déplacer |
| `displayAliases` | dictionnaire | noms d'écrans affichés (`sn:<série>` → nom) |
| `logTitles` | bool | écrire les titres de fenêtres en clair dans le journal |

## Construire

```sh
swift test                      # tests du planificateur et des configurations d'écrans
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
