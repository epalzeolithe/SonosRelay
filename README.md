# SonosRelay

Application **macOS** (SwiftUI, macOS 26+) qui déclare sur le réseau local, via Bonjour, un récepteur **AirPlay** (`_airplay._tcp` sur le port 7000 et `_raop._tcp` sur le port 7001).

- Identifiant de bundle : `com.epalzeolithe.SonosRelay` — schéma Xcode : `SonosRelay`
- Non sandboxée, comme les autres projets.
- Le numéro de build s'incrémente automatiquement quand les sources changent (`Scripts/build-number.sh`, état dans `.build-number`) et s'affiche en bas de la fenêtre.

## État

La déclaration Bonjour et l'écoute TCP fonctionnent : le Mac apparaît dans les menus AirPlay. Les connexions entrantes sont journalisées puis refusées (`501 Not Implemented`) : le protocole AirPlay (appairage, réception et relais audio vers Sonos) reste à écrire. Voir `../install_airplay_sonos_v5.py` pour la version Linux (UxPlay → FFmpeg → Icecast → Sonos).

## Compilation

Le projet Xcode est généré par [XcodeGen](https://github.com/yonaskolb/XcodeGen) depuis `project.yml` :

```sh
xcodegen generate
xcodebuild -project SonosRelay.xcodeproj -scheme SonosRelay -configuration Release build
```
