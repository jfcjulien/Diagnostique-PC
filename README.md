# Outil de diagnostic système

Outil PowerShell portable qui automatise les vérifications de
support courantes (PC lent, espace disque, batterie, audio…) et produit un rapport
HTML lisible pour faciliter la création de tickets.

---

## Contenu

| Fichier | Rôle |
|---------|------|
| `Diag.ps1` | Le script de diagnostic + l'interface graphique |
| `Diag.bat` | Le lanceur (à double-cliquer) |

Garde **les deux fichiers dans le même dossier**.

---

## Prérequis

- Windows 10 ou 11
- **Windows PowerShell 5.1** (celui livré avec Windows — *pas* PowerShell 7)
- Droits administrateur (l'outil les demande automatiquement)

---

## Lancement

1. Double-clique sur **`Diag.bat`** (jamais sur le `.ps1` directement).
2. Clique **« Oui »** dans la fenêtre UAC qui s'affiche.
3. L'interface apparaît, la console reste masquée.
4. Règle les paramètres si besoin, puis clique **« Lancer le diagnostic »**.
5. À la fin, le rapport HTML s'ouvre tout seul.

> Le script gère lui-même l'élévation : même lancé sans droits admin, il se relance
> automatiquement en demandant l'UAC, en mode STA, console cachée.

---

## Paramètres réglables

- **Processus gourmands à lister** (défaut : 5)
- **Plus gros dossiers C:** — *case à cocher, décochée par défaut* (test lent, à activer
  seulement quand on cherche où part l'espace disque)
- **Erreurs journal (24h)** (défaut : 20)
- **Seuil espace disque bas** (défaut : 20 Go) → alerte rouge en dessous
- **Seuil CPU par process** (défaut : 15 %) → process en rouge au-delà
- **Seuil RAM par process** (défaut : 500 Mo) → process en rouge au-delà
- **Dossier d'export** (défaut : `%TEMP%`)
- Cases optionnelles : **rapport de batterie**, **accès Micro/Caméra**

---

## Tests réalisés

- **Infos PC** : modèle, n° de série BIOS, version OS, uptime + alerte si le
  *Démarrage rapide* est activé (il fausse l'uptime).
- **Stockage** : espace libre, taille de la base d'indexation, résidus de mise à niveau
  (`Windows.old`, `$Windows.~BT/~WS`), santé S.M.A.R.T., corbeille.
- **Ressources** : charge CPU/RAM globale + top des processus gourmands (OneDrive,
  Outlook, Excel, Windows Update et l'antivirus sont surlignés).
- **Réseau** : Wi-Fi (SSID/signal) ou Ethernet (débit) + ping vers 8.8.8.8.
- **Micro/Caméra** (si coché) : état Autorisé/Refusé dans le registre.
- **Batterie** (si coché) : rapport `powercfg` (message clair si poste fixe sans batterie).
- **Journal d'événements** : erreurs/critiques des dernières 24 h.

---

## Comment la santé du disque est déterminée

Le verdict **n'est pas calculé par l'outil**, mais par Windows à partir des données
**S.M.A.R.T.** internes du disque (auto-surveillance du matériel). L'outil lit la
propriété `HealthStatus` et la traduit en couleur :

| Verdict Windows | Couleur | Signification |
|-----------------|---------|---------------|
| `Healthy` | Vert | Aucune panne prévue par le disque |
| `Warning` | Orange | Le disque signale un risque |
| autre / `Unhealthy` | Rouge | Problème détecté |

À titre **informatif** (sans changer la couleur), trois indicateurs complémentaires
sont affichés : **usure SSD** (% de vie consommée), **température**, **erreurs de
lecture**. Un disque peut être `Healthy` tout en ayant une usure élevée — d'où
l'intérêt de jeter aussi un œil à ces colonnes pour anticiper une panne.

---

## Fichiers produits

Dans le dossier d'export :

- `Diag_<NomDuPC>_<date_heure>.html` — le rapport (ouvert automatiquement)
- `Diag_<NomDuPC>_<date_heure>.log.txt` — le journal (tests passés, erreurs, accès refusés)
- `BatteryReport_<NomDuPC>_<date_heure>.html` — si l'option batterie est cochée

---

## En cas de souci

- **« L'exécution de scripts est désactivée »** → lance bien via `Diag.bat` (il force
  `-ExecutionPolicy Bypass`), pas par un clic droit > Exécuter.
- **Pas de fenêtre / rien ne s'affiche** → vérifie que tu utilises Windows PowerShell 5.1
  et non PowerShell 7.
- **Analyse très lente** → la case « Plus gros dossiers C: » est la seule étape lente ;
  laisse-la décochée en usage courant.
- **Colonnes usure/température vides** → normal, certains disques n'exposent pas ces
  compteurs (signalé en avertissement, pas une erreur).

---

## Notes techniques

- Diagnostics exécutés dans un **runspace** séparé → interface non bloquante, barre de
  progression thread-safe.
- Chaque test isolé dans son propre `try/catch` : une erreur n'interrompt jamais les autres.
- Rapport en **UTF-8** (`<meta charset>` + fichier UTF-8) pour les accents ; valeurs
  dynamiques échappées en HTML.
- Aucun module externe : uniquement des cmdlets natives Windows 10/11.
