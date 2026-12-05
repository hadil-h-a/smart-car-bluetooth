# Smart Car : contrôle Bluetooth, suivi de ligne et journalisation

Voiture 4WD Arduino UNO pilotée depuis un téléphone Android (application Flutter) par Bluetooth classique (HC-05).

## Contenu du dépôt

| Dossier | Contenu |
|---|---|
| `arduino/smart_car/` | Code de la voiture (`smart_car.ino`) |
| `server/` | Serveur d'analyse du journal (FastAPI) |
| `flutter_app/` | Code de l'application (`lib/main.dart`), dépendances et permissions Android |

## Fonctionnalités

- Mode manuel : flèches avant, arrière, gauche, droite, curseur de vitesse, STOP
- Mode suivi de ligne avec 2 capteurs infrarouges
- Arrêt devant un obstacle (ultrasons), arrêt au feu rouge, phare automatique
- Journal en temps réel (capteurs, circuits, obstacles), export CSV
- Analyse du journal par un serveur sur le même WiFi

## Architecture

```
Téléphone (Flutter) --Bluetooth--> HC-05 --D0/D1--> Arduino UNO --> L298N / capteurs
Téléphone --WiFi--> Serveur Python (PC)
```

Protocole : le téléphone envoie des lettres (`F B L R S A M 1..9`), la voiture répond par des lignes
`LOG,dist,ir,mode,feu,phare`, `EVT,CIRCUIT,n,duree`, `EVT,OBSTACLE,dist`, `MODE,A|M`.

## Installation

### 1. Arduino
Ouvrir `arduino/smart_car/smart_car.ino` dans l'IDE Arduino et téléverser sur l'UNO.
Débrancher le HC-05 (D0/D1) pendant le téléversement.

### 2. Serveur
```bash
cd server
pip install -r requirements.txt
python server.py
```

### 3. Application Flutter
```bash
flutter create smart_car_bt
cd smart_car_bt
flutter pub add flutter_bluetooth_classic_serial permission_handler http material_ui
```
Remplacer `lib/main.dart` par `flutter_app/lib/main.dart`, ajouter les permissions de
`flutter_app/AndroidManifest_a_ajouter.xml` dans `android/app/src/main/AndroidManifest.xml`,
puis remplacer l'adresse IP `192.168.0.49` dans `main.dart` par celle du PC.
```bash
flutter run
```

## Brochage

| Composant | Broches |
|---|---|
| L298N | ENA 5, IN1 6, IN2 7, IN3 8, IN4 9, ENB 10 |
| Capteurs de ligne | A2 (gauche), A3 (droit) |
| Ultrasons HC-SR04 | TRIG A0, ECHO A1 |
| Buzzer | D12 |
| Feux tricolores | D2, D3, D4 |
| KY-018 + phare | A4, D13 |
| HC-05 | D0 (RX), D1 (TX) |
