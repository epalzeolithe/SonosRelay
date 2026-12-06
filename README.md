# SonosRelay

Application **macOS** (SwiftUI, macOS 26+) qui déclare sur le réseau local, via Bonjour, un récepteur **AirPlay** (`_airplay._tcp` sur le port 7100 et `_raop._tcp` sur le port 7001).

- Identifiant de bundle : `com.epalzeolithe.SonosRelay` — schéma Xcode : `SonosRelay`
- Non sandboxée, comme les autres projets.
- Le numéro de build s'incrémente automatiquement quand les sources changent (`Scripts/build-number.sh`, état dans `.build-number`) et s'affiche en bas de la fenêtre.

## Fonctionnement

iPhone/iPad/Mac (AirPlay) → **SonosRelay** → haut-parleurs du Mac et/ou enceinte Sonos.

- **Récepteur AirPlay 1 (RAOP)** écrit en Swift : annonce Bonjour `_raop._tcp` (port RTSP 7100 ; le port 7000 est pris par le « Récepteur AirPlay » de macOS), défi `Apple-Challenge` signé avec la clé AirPort Express, clé AES déchiffrée en RSA-OAEP, flux RTP/UDP chiffré AES-CBC, décodage ALAC (AudioToolbox), réordonnancement et demandes de retransmission, volume et métadonnées (titre, artiste, album, pochette).
- **Lecture locale** : AVAudioEngine (option « Jouer sur ce Mac »).
- **Relais Sonos** : PCM → `ffmpeg` (MP3 256 kbit/s) → petit serveur HTTP (`http://<ip du Mac>:8090/airplay.mp3`) → commande UPnP `SetAVTransportURI` + `Play` (`x-rincon-mp3radio://`). Les enceintes sont trouvées en SSDP ou saisies par IP. Sans `ffmpeg` (Homebrew : `brew install ffmpeg`), le flux est servi en WAV. À la fin de la session, Sonos n'est arrêté que s'il joue encore notre flux.

Au premier lancement, macOS demande l'autorisation **Réseau local** : il faut l'accepter (Réglages Système → Confidentialité et sécurité → Réseau local), sinon l'annonce Bonjour reste en attente.

Limites : AirPlay 1 seulement (pas d'AirPlay 2 / FairPlay), pas de synchronisation multi-pièces, latence de l'ordre de la seconde côté Sonos.

## Barre des menus et ouverture à la connexion

L'icône AirPlay de la barre des menus donne l'état, démarre/arrête le récepteur, choisit le groupe Sonos et rouvre la fenêtre ; l'app continue de tourner fenêtre fermée. L'option « Ouvrir à la connexion » utilise `SMAppService` (visible dans Réglages Système → Général → Ouverture).

L'icône de l'app est générée par `swift Scripts/make-icon.swift`.

## Test sans iPhone

`python3 Scripts/test_raop.py [hôte] [port]` simule un émetteur AirPlay (défi RSA, AES, ALAC, perte de paquet) et joue 3 s d'un la 440 Hz.

## Compilation

Le projet Xcode est généré par [XcodeGen](https://github.com/yonaskolb/XcodeGen) depuis `project.yml` :

```sh
xcodegen generate
xcodebuild -project SonosRelay.xcodeproj -scheme SonosRelay -configuration Release build
```
