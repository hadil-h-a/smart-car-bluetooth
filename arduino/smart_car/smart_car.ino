/*
  Smart Car UNO - ton code + controle Bluetooth (app Flutter) + journalisation
  Le module Bluetooth HC-05/HC-06 est branche sur le port serie materiel (D0 RX / D1 TX).
  => debranche le module pendant le televersement.
  => ne fais plus de Serial.print de debug : tout ce qui sort est lu par l'application.

  App -> voiture : F B L R S | A (suivi de ligne) | M (manuel) | 1..9 (vitesse manuelle)
  Voiture -> app : LOG,<dist_cm>,<ir G D>,<mode>,<feu>,<phare>
                   EVT,CIRCUIT,<numero>,<duree_ms>
                   EVT,OBSTACLE,<dist_cm>
                   MODE,A|M
*/

// Moteur Gauche (L298N)
const int ENA = 5;
const int IN1 = 6;
const int IN2 = 7;

// Moteur Droit (L298N)
const int IN3 = 8;
const int IN4 = 9;
const int ENB = 10;

// Capteurs suivi de ligne
const int CAPTEUR_GAUCHE = A2;
const int CAPTEUR_DROIT  = A3;

// Capteur Ultrasons (HC-SR04)
const int TRIG_PIN = A0;
const int ECHO_PIN = A1;

// Buzzer actif
const int BUZZER = 12;

// Module Feux Tricolores
const int FEU_ROUGE = 2;
const int FEU_JAUNE = 3;
const int FEU_VERT  = 4;

// Capteur de lumière KY-018 (A4) + Phare (D13)
const int KY018_PIN = A4;
const int PHARE     = 13;

int seuilAllumer  = 120;
int seuilEteindre = 190;
bool capteurLumiereActif = true;
bool phareAllume = false;
int derniereLum = 0;

const int VITESSE_BASE      = 200;
const int VITESSE_VIRAGE    = 190;
const int DISTANCE_OBSTACLE = 5; // cm

// Durées des phases du feu (en millisecondes)
const unsigned long DUREE_VERT  = 20000;
const unsigned long DUREE_JAUNE = 500;
const unsigned long DUREE_ROUGE = 1000;

enum EtatFeu {
  FEU_ETAT_VERT,
  FEU_ETAT_JAUNE,
  FEU_ETAT_ROUGE
};

EtatFeu etatFeuActuel = FEU_ETAT_VERT;
unsigned long debutPhaseFeu = 0;

unsigned long derniereMesureUltrasons = 0;
long distanceCm = 999;
int lecturesSansEcho = 0;
int detectionsProchesConsecutives = 0;
bool obstacleConfirme = false;
bool obstacleSignale = false;

// ---- Bluetooth / application ----
char modeCar = 'A';          // 'A' = suivi de ligne (ton comportement d'origine), 'M' = manuel
char derniereCommande = 'S'; // F B L R S
int vitesseManuelle = 200;

// ---- Journal / circuits ----
unsigned long dernierLog = 0;
unsigned long debutTour = 0;
unsigned long dernierTour = 0;
int nbCircuits = 0;
const unsigned long DELAI_ENTRE_CIRCUITS = 4000;

int lireLumiereMoyenne() {
  long somme = 0;
  for (int i = 0; i < 8; i++) {
    somme += analogRead(KY018_PIN);
    delay(2);
  }
  return (int)(somme / 8);
}

void calibrerLumiere() {
  long somme = 0;
  for (int i = 0; i < 20; i++) {
    somme += analogRead(KY018_PIN);
    delay(20);
  }
  int lumAmbiante = (int)(somme / 20);

  // Si le capteur reste collé à 0 ou >= 1020, passe en mode secours
  if (lumAmbiante <= 2 || lumAmbiante >= 1020) {
    capteurLumiereActif = false;
  } else {
    capteurLumiereActif = true;
    seuilAllumer  = max(10, lumAmbiante - 30);
    seuilEteindre = min(1010, lumAmbiante + 30);
  }
}

void setup() {
  Serial.begin(9600);   // HC-05 / HC-06 sur D0-D1

  pinMode(ENA, OUTPUT);
  pinMode(IN1, OUTPUT);
  pinMode(IN2, OUTPUT);
  pinMode(IN3, OUTPUT);
  pinMode(IN4, OUTPUT);
  pinMode(ENB, OUTPUT);

  pinMode(CAPTEUR_GAUCHE, INPUT);
  pinMode(CAPTEUR_DROIT, INPUT);

  pinMode(TRIG_PIN, OUTPUT);
  pinMode(ECHO_PIN, INPUT);

  pinMode(BUZZER, OUTPUT);
  digitalWrite(BUZZER, LOW);

  pinMode(FEU_ROUGE, OUTPUT);
  pinMode(FEU_JAUNE, OUTPUT);
  pinMode(FEU_VERT, OUTPUT);

  pinMode(KY018_PIN, INPUT);
  pinMode(PHARE, OUTPUT);
  digitalWrite(PHARE, LOW);

  arreter();
  calibrerLumiere();
  debutPhaseFeu = millis();
  debutTour = millis();
  appliquerLedsFeu(FEU_ETAT_VERT);
}

void loop() {
  lireBluetooth();
  mettreAJourFeu();
  mettreAJourPhares();

  // Lecture non bloquante des ultrasons toutes les 120 ms
  if (millis() - derniereMesureUltrasons >= 120) {
    derniereMesureUltrasons = millis();
    long d = mesurerDistanceCm();

    if (d > 0) {
      distanceCm = d;
      lecturesSansEcho = 0;

      if (d <= DISTANCE_OBSTACLE) {
        detectionsProchesConsecutives++;
        if (detectionsProchesConsecutives >= 2) {
          obstacleConfirme = true;
        }
      } else {
        detectionsProchesConsecutives = 0;
        obstacleConfirme = false;
      }
    } else {
      lecturesSansEcho++;
      detectionsProchesConsecutives = 0;
      if (lecturesSansEcho >= 3) {
        distanceCm = 999;
        obstacleConfirme = false;
      }
    }
  }

  envoyerJournal();

  // 1. Priorité absolue : obstacle confirmé <= 5 cm -> arrêt + buzzer sur D12
  //    (en manuel, seulement si la voiture avance ou est en train d'avancer)
  bool avanceVersObstacle = (modeCar == 'A') || (derniereCommande == 'F');
  if (obstacleConfirme && avanceVersObstacle) {
    arreter();
    digitalWrite(BUZZER, HIGH);
    if (!obstacleSignale) {
      obstacleSignale = true;
      Serial.print("EVT,OBSTACLE,");
      Serial.println(distanceCm);
    }
    return;
  } else {
    digitalWrite(BUZZER, LOW);
    if (!obstacleConfirme) obstacleSignale = false;
  }

  // Mode manuel : les commandes de l'application pilotent directement les moteurs
  if (modeCar == 'M') {
    appliquerCommandeManuelle();
    return;
  }

  // ----- Mode automatique (ton code d'origine) -----

  // 2. Feu rouge -> arrêt
  if (etatFeuActuel == FEU_ETAT_ROUGE) {
    arreter();
    return;
  }

  // 3. Feu vert ou jaune -> suivi de ligne
  int gauche = digitalRead(CAPTEUR_GAUCHE);
  int droit  = digitalRead(CAPTEUR_DROIT);

  if (gauche == LOW && droit == LOW) {
    avancer(VITESSE_BASE);
  }
  else if (gauche == HIGH && droit == LOW) {
    tournerGauche(VITESSE_VIRAGE);
  }
  else if (gauche == LOW && droit == HIGH) {
    tournerDroite(VITESSE_VIRAGE);
  }
  else {
    // Les 2 capteurs sur le noir = bande d'arrivee -> circuit termine
    compterCircuit();
    avancer(VITESSE_BASE);
  }
}

// ---------------- Bluetooth ----------------

void lireBluetooth() {
  while (Serial.available()) {
    char c = (char)Serial.read();

    if (c == 'A' || c == 'M') {
      modeCar = c;
      derniereCommande = 'S';
      arreter();
      Serial.print("MODE,");
      Serial.println(modeCar);
    }
    else if (c >= '1' && c <= '9') {
      vitesseManuelle = map(c - '0', 1, 9, 90, 255);
    }
    else if (c == 'F' || c == 'B' || c == 'L' || c == 'R' || c == 'S') {
      if (modeCar == 'M') derniereCommande = c;
    }
  }
}

void appliquerCommandeManuelle() {
  switch (derniereCommande) {
    case 'F': avancer(vitesseManuelle); break;
    case 'B': reculer(vitesseManuelle); break;
    case 'L': pivoter(-vitesseManuelle, vitesseManuelle); break;
    case 'R': pivoter(vitesseManuelle, -vitesseManuelle); break;
    default:  arreter();
  }
}

// ---------------- Journal ----------------

void compterCircuit() {
  unsigned long maintenant = millis();
  if (maintenant - dernierTour < DELAI_ENTRE_CIRCUITS) return;
  nbCircuits++;
  Serial.print("EVT,CIRCUIT,");
  Serial.print(nbCircuits);
  Serial.print(",");
  Serial.println(maintenant - debutTour);
  debutTour = maintenant;
  dernierTour = maintenant;
}

void envoyerJournal() {
  if (millis() - dernierLog < 500) return;
  dernierLog = millis();

  Serial.print("LOG,");
  Serial.print(distanceCm);
  Serial.print(",");
  Serial.print(digitalRead(CAPTEUR_GAUCHE));
  Serial.print(digitalRead(CAPTEUR_DROIT));
  Serial.print(",");
  Serial.print(modeCar);
  Serial.print(",");
  Serial.print(etatFeuActuel == FEU_ETAT_VERT ? "VERT" :
               (etatFeuActuel == FEU_ETAT_JAUNE ? "JAUNE" : "ROUGE"));
  Serial.print(",");
  Serial.println(phareAllume ? "ON" : "OFF");
}

// ---------------- Phare / feu ----------------

void mettreAJourPhares() {
  if (!capteurLumiereActif) {
    // Mode secours si le capteur est absent ou bloqué : allumé quand le robot roule
    phareAllume = (etatFeuActuel != FEU_ETAT_ROUGE && !obstacleConfirme);
    digitalWrite(PHARE, phareAllume ? HIGH : LOW);
    return;
  }

  derniereLum = lireLumiereMoyenne();

  if (!phareAllume && derniereLum < seuilAllumer) {
    phareAllume = true;
  } else if (phareAllume && derniereLum > seuilEteindre) {
    phareAllume = false;
  }

  digitalWrite(PHARE, phareAllume ? HIGH : LOW);
}

void mettreAJourFeu() {
  unsigned long ecoule = millis() - debutPhaseFeu;

  if (etatFeuActuel == FEU_ETAT_VERT && ecoule >= DUREE_VERT) {
    etatFeuActuel = FEU_ETAT_JAUNE;
    debutPhaseFeu = millis();
    appliquerLedsFeu(FEU_ETAT_JAUNE);
  }
  else if (etatFeuActuel == FEU_ETAT_JAUNE && ecoule >= DUREE_JAUNE) {
    etatFeuActuel = FEU_ETAT_ROUGE;
    debutPhaseFeu = millis();
    appliquerLedsFeu(FEU_ETAT_ROUGE);
  }
  else if (etatFeuActuel == FEU_ETAT_ROUGE && ecoule >= DUREE_ROUGE) {
    etatFeuActuel = FEU_ETAT_VERT;
    debutPhaseFeu = millis();
    appliquerLedsFeu(FEU_ETAT_VERT);
  }
}

void appliquerLedsFeu(EtatFeu etat) {
  digitalWrite(FEU_ROUGE, (etat == FEU_ETAT_ROUGE) ? HIGH : LOW);
  digitalWrite(FEU_JAUNE, (etat == FEU_ETAT_JAUNE) ? HIGH : LOW);
  digitalWrite(FEU_VERT,  (etat == FEU_ETAT_VERT)  ? HIGH : LOW);
}

long mesurerDistanceCm() {
  digitalWrite(TRIG_PIN, LOW);
  delayMicroseconds(2);
  digitalWrite(TRIG_PIN, HIGH);
  delayMicroseconds(10);
  digitalWrite(TRIG_PIN, LOW);

  long duree = pulseIn(ECHO_PIN, HIGH, 25000);
  if (duree == 0) return -1;
  return duree * 0.034 / 2;
}

// ---------------- Moteurs ----------------

void avancer(int vitesse) {
  digitalWrite(IN1, HIGH);
  digitalWrite(IN2, LOW);
  digitalWrite(IN3, HIGH);
  digitalWrite(IN4, LOW);
  analogWrite(ENA, vitesse);
  analogWrite(ENB, vitesse);
}

void reculer(int vitesse) {
  digitalWrite(IN1, LOW);
  digitalWrite(IN2, HIGH);
  digitalWrite(IN3, LOW);
  digitalWrite(IN4, HIGH);
  analogWrite(ENA, vitesse);
  analogWrite(ENB, vitesse);
}

// Rotation sur place : gauche/droite entre -255 et 255
void pivoter(int gauche, int droite) {
  digitalWrite(IN1, gauche > 0);
  digitalWrite(IN2, gauche < 0);
  digitalWrite(IN3, droite > 0);
  digitalWrite(IN4, droite < 0);
  analogWrite(ENA, abs(gauche));
  analogWrite(ENB, abs(droite));
}

void tournerGauche(int vitesse) {
  digitalWrite(IN1, LOW);
  digitalWrite(IN2, LOW);
  digitalWrite(IN3, HIGH);
  digitalWrite(IN4, LOW);
  analogWrite(ENA, 0);
  analogWrite(ENB, vitesse);
}

void tournerDroite(int vitesse) {
  digitalWrite(IN1, HIGH);
  digitalWrite(IN2, LOW);
  digitalWrite(IN3, LOW);
  digitalWrite(IN4, LOW);
  analogWrite(ENA, vitesse);
  analogWrite(ENB, 0);
}

void arreter() {
  digitalWrite(IN1, LOW);
  digitalWrite(IN2, LOW);
  digitalWrite(IN3, LOW);
  digitalWrite(IN4, LOW);
  analogWrite(ENA, 0);
  analogWrite(ENB, 0);
}
