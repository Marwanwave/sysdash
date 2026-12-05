# sysdash — Tableau de bord système en Bash

> Projet semestriel · Systèmes d'Exploitation · UIR / ESIN · Pr. Ilias Tougui
> **Projet 1 — sysdash** (Intermediate, note max 17/20)

**Membres du groupe** (TPF, section 2) :

| Nom et prénom | Matricule |
|---|---|
| EL MAGHRAOUI Marwan | 136168 |
| ATTA Omar | 131249 |

---

## Description

`sysdash` est un tableau de bord interactif écrit en **Bash pur**. Il tourne **en boucle** autour d'un menu et
interroge le **système réel** (aucune donnée simulée) :

| Module | Ce qu'il fait | Sources / outils |
|---|---|---|
| **1. Moniteur** | CPU %, RAM, swap, charge 1/5/15 min, nombre de processus par état (R/S/D/Z/T/I), top N des processus triables par CPU / mémoire / PID, rafraîchi en direct | `/proc/stat`, `/proc/meminfo`, `/proc/loadavg`, `/proc/uptime`, `/proc/[pid]/stat`, `/proc/[pid]/status` |
| **2. Logs** | Top 10 des IP, erreurs 404 (URL et IP en cause), répartition des codes HTTP, échecs SSH / sudo / su, IP de force brute, comptes visés | `/var/log/apache2/access.log`, `/var/log/nginx/access.log`, `/var/log/auth.log`, `/var/log/secure`, `journalctl` — avec `grep`, `sed`, `awk`, `sort`, `uniq` |
| **3. Audit** | Comptes de `/etc/passwd` (UID 0, humains, shells), comptes sans mot de passe, permissions des fichiers sensibles, fichiers modifiables par tous, répertoires sans sticky bit, binaires SUID/SGID, `umask`, **explication du calcul octal** | `/etc/passwd`, `/etc/shadow`, `find -perm`, `stat`, `umask` |
| **4. Infos système** | Noyau, distribution, CPU, mémoire, utilisateur, systèmes de fichiers | `/proc/sys/kernel/*`, `/etc/os-release`, `df`, `id` |

Robustesse : gestion des erreurs, **codes de retour** documentés, sortie propre avec **`trap`**
(curseur restauré, fichiers temporaires supprimés, Ctrl+C géré).

---

## Arborescence

```
.
├── README.md                 ← ce fichier
├── report.pdf                ← rapport (approche, difficultés, résultats, liens avec le cours)
├── demo.mp4                  ← vidéo de démonstration (caméra ouverte)
└── code/
    ├── sysdash.sh            ← le script principal (commenté)
    ├── samples/
    │   ├── access.log        ← log HTTP d'exemple (format Apache « combined »)
    │   └── auth.log          ← log d'authentification d'exemple (sshd, sudo, su)
    └── tests/
        └── test_sysdash.sh   ← tests automatiques (16 tests)
```

---

## Prérequis

- **Linux** (le script lit `/proc`) — testé sur Ubuntu 24.04, fonctionne sur Debian, Fedora, WSL2
- **Bash ≥ 4.3** (tableaux associatifs et `local -n`) — vérifier avec `bash --version`
- Outils standards : `awk`, `sed`, `grep`, `sort`, `uniq`, `find`, `stat` (présents par défaut)
- `sudo` facultatif : nécessaire seulement pour lire `/var/log/auth.log` et `/etc/shadow`

Aucune installation de paquet n'est nécessaire.

---

## Installation

Cloner (ou télécharger) ce dépôt, se placer à sa racine, puis :

```bash
chmod +x code/sysdash.sh code/tests/test_sysdash.sh
```

---

## Exécution

### Menu interactif (mode principal)

```bash
./code/sysdash.sh
```

```
   ███ sysdash 1.0.0 — tableau de bord système ███

   1)  Moniteur système    (CPU, mémoire, charge, processus)
   2)  Analyse des logs    (top IP, 404, échecs d'authentification)
   3)  Audit permissions   (passwd, SUID/SGID, umask)
   4)  Informations système
   5)  Expliquer les permissions d'un fichier
   h)  Aide
   q)  Quitter
```

Touches dans le **moniteur** :

| Touche | Action |
|---|---|
| `c` | trier par %CPU |
| `m` | trier par mémoire (RSS) |
| `p` | trier par PID |
| `+` / `-` | augmenter / diminuer l'intervalle de rafraîchissement |
| `q` ou `Ctrl+C` | revenir au menu |

`Ctrl+C` dans le menu quitte proprement (code 130). `Ctrl+D` quitte aussi.

### Lancer un module directement

```bash
./code/sysdash.sh --monitor                  # moniteur en direct
./code/sysdash.sh -m -i 1 --sort mem -n 15   # 1 s, tri mémoire, 15 processus
./code/sysdash.sh --monitor --once           # une seule mesure (utile pour scripts)
./code/sysdash.sh --logs                     # analyse des logs
./code/sysdash.sh --audit                    # audit des permissions
sudo ./code/sysdash.sh --audit               # audit complet (lit /etc/shadow)
./code/sysdash.sh --sysinfo                  # informations système
```

### Analyse des logs : choisir les fichiers

Sans option, `sysdash` cherche dans cet ordre :

1. les fichiers passés avec `--access` / `--auth` ;
2. les emplacements standards de `/var/log` (Apache, Nginx, `auth.log`, `secure`) ;
3. s'il n'y a pas de `auth.log`, le journal systemd (`journalctl _COMM=sshd`) ;
4. à défaut, les fichiers d'exemple de `code/samples/`.

Sur une machine sans serveur web, utilisez les exemples fournis :

```bash
./code/sysdash.sh -l --access code/samples/access.log --auth code/samples/auth.log
```

Pour les vrais logs du système (`auth.log` n'est lisible que par root ou le groupe `adm`) :

```bash
sudo ./code/sysdash.sh -l
```

### Toutes les options

```
-m, --monitor         Moniteur système
-l, --logs            Analyse des logs
-a, --audit           Audit des permissions
-s, --sysinfo         Informations système
-i, --interval N      Rafraîchissement du moniteur en secondes (défaut : 2)
    --sort CLE        Tri des processus : cpu | mem | pid (défaut : cpu)
-n, --top N           Nombre de processus affichés (défaut : 10)
    --once            Moniteur : une seule mesure puis sortie
    --access FICHIER  Log HTTP au format Apache/Nginx « combined »
    --auth FICHIER    Log d'authentification
    --audit-dir DIR   Répertoire scanné pour les fichiers modifiables par tous (défaut : /etc)
    --no-color        Désactive les couleurs
-h, --help            Aide
-v, --version         Version
```

### Codes de retour

| Code | Signification |
|---|---|
| `0` | succès |
| `1` | erreur générale |
| `2` | mauvaise utilisation (option inconnue, valeur invalide, menu sans terminal) |
| `3` | dépendance ou fichier introuvable / illisible |
| `130` | interrompu par Ctrl+C (128 + SIGINT=2) |
| `143` | arrêté par SIGTERM (128 + 15) |

```bash
./code/sysdash.sh --option-inexistante; echo "code = $?"     # → code = 2
```

---

## Tests

```bash
bash code/tests/test_sysdash.sh
```

Les 16 tests vérifient l'aide, les codes de retour d'erreur, le moniteur (`--once`), le tri, l'analyse
des logs d'exemple (top IP, 72 erreurs 404, détection de force brute), l'audit (umask, fichier `666`
volontairement créé puis détecté) et la redirection de la sortie vers un fichier.

---

## Scénario de démonstration (soutenance)

```bash
# 1. Menu → moniteur : CPU / mémoire / charge en direct, tri, sortie propre
./code/sysdash.sh            # choix 1, puis m, c, p, puis q (ou Ctrl+C)
# Dans un 2e terminal, créer de la charge pour voir le CPU monter :
yes > /dev/null &            # puis : kill %1

# 2. Logs : top IP, 404, échecs
./code/sysdash.sh -l --access code/samples/access.log --auth code/samples/auth.log

# 3. Audit : permissions faibles + calcul octal
touch /tmp/faible.txt && chmod 666 /tmp/faible.txt
./code/sysdash.sh -a --audit-dir /tmp      # détecte /tmp/faible.txt
./code/sysdash.sh                          # choix 5 → /usr/bin/passwd (4755 = SUID)
```

---

## Concepts du cours mis en œuvre

- **`/proc`** : pseudo-système de fichiers exposé par le noyau (interface entre noyau et espace utilisateur).
- **États des processus** : R (en exécution / prêt), S (sommeil interruptible), D (attente E/S),
  Z (zombie), T (stoppé), I (thread noyau inactif) — lus dans `/proc/[pid]/stat`.
- **Load average** : nombre moyen de processus en état R ou D sur 1, 5 et 15 min, à comparer au nombre de CPU.
- **RAM vs swap** : `MemAvailable` (mémoire utilisable sans swapper) vs `SwapTotal - SwapFree`.
- **Pipes et redirections comme IPC** : `awk … | sort | uniq -c | sort -rn | head`, `>`, `2>/dev/null`, `<<<`.
- **Regex BRE vs ERE** : en BRE, `\( \)` et `\{1,\}` doivent être échappés
  (`sed -n 's/.*"[A-Z]\{1,\} \([^ ]*\) .*/\1/p'`) ; en ERE (`grep -E`, `sed -E`) on écrit directement
  `( )`, `+`, `{1,3}` (`sed -nE 's/.* from ([0-9]{1,3}(\.[0-9]{1,3}){3}).*/\1/p'`).
- **UID / GID**, **notation octale** (r=4, w=2, x=1), **umask** (`666 & ~umask`, `777 & ~umask`),
  **SUID / SGID / sticky bit** (4000 / 2000 / 1000).
- **Signaux** : `trap` sur `EXIT`, `INT` (Ctrl+C), `TERM`.

Le détail est dans [`report.pdf`](report.pdf).
