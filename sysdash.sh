#!/usr/bin/env bash
# =============================================================================
#  sysdash.sh — Tableau de bord système en Bash
#  Projet semestriel « Systèmes d'Exploitation » — UIR / ESIN
#
#  Trois modules qui interrogent le système RÉEL :
#    1. Moniteur  : CPU, mémoire, swap, charge, processus — lus dans /proc
#    2. Logs      : top IP, erreurs 404, échecs d'authentification (grep/sed/awk)
#    3. Audit     : /etc/passwd, permissions faibles, SUID/SGID, umask
#
#  Usage rapide :  ./sysdash.sh           (menu interactif)
#                  ./sysdash.sh --help    (toutes les options)
#
#  Codes de retour (voir aussi --help) :
#    0  succès
#    1  erreur générale
#    2  mauvaise utilisation (option inconnue, argument manquant)
#    3  dépendance ou fichier introuvable / illisible
#  130  interrompu par Ctrl+C (128 + numéro du signal SIGINT = 2)
# =============================================================================

# pipefail : un pipeline échoue si UNE de ses commandes échoue (pas seulement
# la dernière). On n'utilise pas « set -e » : dans un menu interactif, une
# commande qui échoue (ex. grep sans résultat → code 1) ne doit pas tuer le
# programme ; on teste les codes de retour explicitement à la place.
set -o pipefail

# Les messages contiennent des accents : on s'assure d'un encodage UTF-8 pour
# que ${#chaine} compte des caractères et non des octets (alignement).
if [[ $(locale charmap 2>/dev/null) != "UTF-8" ]]; then
    export LC_ALL=C.UTF-8
fi

# -----------------------------------------------------------------------------
#  Constantes et configuration par défaut
# -----------------------------------------------------------------------------
readonly VERSION="1.0.0"
readonly PROG="${0##*/}"                       # nom du script sans le chemin
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR

readonly E_OK=0 E_GENERAL=1 E_USAGE=2 E_MISSING=3 E_INTERRUPT=130

INTERVAL=2          # secondes entre deux rafraîchissements du moniteur
SORT_KEY="cpu"      # tri des processus : cpu | mem | pid
TOP_N=10            # nombre de processus affichés
ONCE=0              # 1 = une seule mesure puis sortie (mode non interactif)
USE_COLOR=1
ACCESS_LOG=""       # chemin du log HTTP (vide = détection automatique)
AUTH_LOG=""         # chemin du log d'authentification
AUDIT_DIR="/etc"    # répertoire scanné pour les fichiers en écriture pour tous
SUID_DIRS="/usr /bin /sbin /opt"  # répertoires scannés pour SUID/SGID

IN_MONITOR=0        # 1 quand la boucle du moniteur tourne (gestion de Ctrl+C)
STOP_MONITOR=0      # mis à 1 par le trap SIGINT pour quitter le moniteur
TMP_DIR=""          # répertoire temporaire, supprimé à la sortie

# Nombre de processeurs logiques
NCPU=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)
(( NCPU < 1 )) && NCPU=1
# Taille d'une page mémoire en octets (RSS dans /proc est exprimé en pages)
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || echo 4096)

# -----------------------------------------------------------------------------
#  Couleurs (désactivées si la sortie n'est pas un terminal ou avec --no-color)
# -----------------------------------------------------------------------------
setup_colors() {
    if (( USE_COLOR )) && [[ -t 1 ]]; then
        C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'; C_DIM=$'\e[2m'
        C_RED=$'\e[31m';  C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
        C_BLUE=$'\e[34m'; C_CYAN=$'\e[36m'
    else
        C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""
        C_YELLOW=""; C_BLUE=""; C_CYAN=""
    fi
}

# -----------------------------------------------------------------------------
#  Fonctions utilitaires d'affichage et d'erreur
# -----------------------------------------------------------------------------
# Les messages d'erreur vont sur stderr (descripteur 2) pour ne pas polluer
# stdout (descripteur 1), qui peut être redirigé vers un fichier ou un pipe.
err()  { printf '%s[ERREUR]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
warn() { printf '%s[ATTENTION]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
info() { printf '%s[INFO]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }

# die MESSAGE [CODE] : affiche une erreur et quitte avec le code donné
die() { err "$1"; exit "${2:-$E_GENERAL}"; }

# Titre de section encadré
title() {
    printf '\n%s%s══ %s ══%s\n' "$C_BOLD" "$C_BLUE" "$*" "$C_RESET"
}

# pause : attend Entrée avant de revenir au menu (seulement en interactif)
pause() {
    [[ -t 0 ]] || return 0
    printf '\n%sAppuyez sur Entrée pour revenir au menu...%s' "$C_DIM" "$C_RESET"
    read -r _ || true
}

# bar POURCENT LARGEUR : dessine une barre de progression colorée
#   vert < 60 %, jaune < 85 %, rouge au-delà
bar() {
    local pct=$1 width=${2:-30} filled color
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100
    filled=$(( pct * width / 100 ))
    if   (( pct < 60 )); then color=$C_GREEN
    elif (( pct < 85 )); then color=$C_YELLOW
    else                      color=$C_RED
    fi
    printf '%s[' "$color"
    printf '%*s' "$filled" '' | tr ' ' '#'
    printf '%*s' $(( width - filled )) '' | tr ' ' '.'
    printf ']%s' "$C_RESET"
}

# pad TEXTE LARGEUR : affiche TEXTE complété par des espaces jusqu'à LARGEUR
# caractères. (printf %-Ns compte des OCTETS : « é » en vaut 2 en UTF-8.)
pad() {
    local n=$(( $2 - ${#1} ))
    (( n < 0 )) && n=0
    printf '%s%*s' "$1" "$n" ''
}

# human_kb N : convertit des kio en unité lisible (Mio / Gio)
human_kb() {
    awk -v kb="$1" 'BEGIN {
        if (kb >= 1048576)   printf "%.1f Gio", kb / 1048576
        else if (kb >= 1024) printf "%.1f Mio", kb / 1024
        else                 printf "%d Kio", kb
    }'
}

# -----------------------------------------------------------------------------
#  Nettoyage et gestion des signaux (trap)
# -----------------------------------------------------------------------------
# cleanup est appelée à CHAQUE sortie du script (normale, erreur, ou signal)
# grâce à « trap cleanup EXIT ». Elle restaure le terminal et efface les
# fichiers temporaires : c'est la « sortie propre » demandée.
cleanup() {
    local code=$?
    # Réafficher le curseur (caché pendant le moniteur) et remettre le
    # terminal dans un état normal (echo des touches, mode ligne).
    if [[ -t 1 ]]; then
        tput cnorm 2>/dev/null || printf '\e[?25h'
    fi
    [[ -t 0 ]] && stty sane 2>/dev/null
    [[ -n $TMP_DIR && -d $TMP_DIR ]] && rm -rf -- "$TMP_DIR"
    exit "$code"
}

# Gestionnaire de SIGINT (Ctrl+C) :
#  - dans le moniteur : on lève un drapeau pour revenir au menu ;
#  - ailleurs : on quitte proprement avec le code 130 (128 + SIGINT).
on_sigint() {
    if (( IN_MONITOR )); then
        STOP_MONITOR=1
    else
        printf '\n'
        info "Interruption (Ctrl+C) — au revoir."
        exit "$E_INTERRUPT"
    fi
}

# SIGTERM (kill PID) : sortie propre, code 143 (128 + 15)
on_sigterm() { printf '\n'; info "SIGTERM reçu — arrêt."; exit 143; }

trap cleanup EXIT
trap on_sigint INT
trap on_sigterm TERM

# -----------------------------------------------------------------------------
#  Vérification des dépendances
# -----------------------------------------------------------------------------
check_deps() {
    local cmd missing=()
    for cmd in awk sed grep sort uniq head find stat tr mktemp; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    (( ${#missing[@]} == 0 )) || die "commande(s) manquante(s) : ${missing[*]}" "$E_MISSING"
    [[ -r /proc/stat && -r /proc/meminfo ]] \
        || die "/proc introuvable : ce script nécessite Linux." "$E_MISSING"
}

# =============================================================================
#  AIDE (--help)
# =============================================================================
usage() {
    cat <<EOF
${C_BOLD}sysdash ${VERSION}${C_RESET} — tableau de bord système (Bash, Linux)

${C_BOLD}USAGE${C_RESET}
  $PROG [OPTIONS]

  Sans option de module, lance le menu interactif en boucle.

${C_BOLD}MODULES (exécution directe, sans menu)${C_RESET}
  -m, --monitor         Moniteur système (CPU, mémoire, charge, processus)
  -l, --logs            Analyse des logs (top IP, 404, échecs d'auth.)
  -a, --audit           Audit des permissions (passwd, SUID/SGID, umask)
  -s, --sysinfo         Informations système (noyau, distribution, uptime)

${C_BOLD}OPTIONS${C_RESET}
  -i, --interval N      Rafraîchissement du moniteur en secondes (défaut : $INTERVAL)
      --sort CLE        Tri des processus : cpu | mem | pid (défaut : $SORT_KEY)
  -n, --top N           Nombre de processus affichés (défaut : $TOP_N)
      --once            Moniteur : une seule mesure puis sortie (scripts, tests)
      --access FICHIER  Log HTTP au format Apache/Nginx « combined »
      --auth FICHIER    Log d'authentification (auth.log / secure)
      --audit-dir DIR   Répertoire scanné pour fichiers modifiables par tous
                        (défaut : $AUDIT_DIR)
      --no-color        Désactive les couleurs
  -h, --help            Affiche cette aide
  -v, --version         Affiche la version

${C_BOLD}TOUCHES DANS LE MONITEUR${C_RESET}
  c = tri par CPU   m = tri par mémoire   p = tri par PID
  + / - = intervalle   q ou Ctrl+C = retour au menu

${C_BOLD}CODES DE RETOUR${C_RESET}
  0 succès · 1 erreur générale · 2 mauvaise utilisation
  3 dépendance/fichier manquant · 130 interrompu (Ctrl+C)

${C_BOLD}EXEMPLES${C_RESET}
  $PROG                                  # menu interactif
  $PROG -m -i 1 --sort mem               # moniteur, 1 s, tri mémoire
  $PROG --monitor --once > snapshot.txt  # instantané redirigé dans un fichier
  $PROG -l --access samples/access.log --auth samples/auth.log
  sudo $PROG -a                          # audit complet (lit /etc/shadow)
EOF
}

# =============================================================================
#  MODULE 1 — MONITEUR SYSTÈME (lecture de /proc)
# =============================================================================

# read_cpu_totals : lit la 1re ligne de /proc/stat
#   cpu  user nice system idle iowait irq softirq steal guest guest_nice
# Les valeurs sont des temps CUMULÉS (en ticks) depuis le démarrage. Pour
# obtenir un pourcentage, on fait la différence entre deux lectures.
# Résultat dans deux variables globales : CPU_TOTAL et CPU_IDLE.
read_cpu_totals() {
    local _cpu user nice system idle iowait irq softirq steal _rest
    read -r _cpu user nice system idle iowait irq softirq steal _rest < /proc/stat
    CPU_IDLE=$(( idle + iowait ))
    CPU_TOTAL=$(( user + nice + system + idle + iowait + irq + softirq + steal ))
}

# snapshot_procs NOM_TABLEAU : parcourt /proc/[0-9]* et remplit un tableau
# associatif PID -> "utime+stime" (temps CPU cumulé du processus, en ticks).
#
# Format de /proc/PID/stat : « PID (comm) S PPID ... »
# Le nom (comm) peut contenir des espaces ou des parenthèses : on coupe donc
# après la DERNIÈRE « ) ». Champs restants (numérotés à partir de 1) :
#   1=état  2=PPID  12=utime  13=stime  22=rss (en pages)
snapshot_procs() {
    local -n _snap=$1            # référence nommée vers le tableau de l'appelant
    local dir pid line rest
    local -a f
    _snap=()
    for dir in /proc/[0-9]*; do
        pid=${dir#/proc/}
        # Le processus peut disparaître entre le « for » et la lecture :
        # on ignore silencieusement l'erreur (2>/dev/null) et on continue.
        { read -r line < "$dir/stat"; } 2>/dev/null || continue
        rest=${line##*) }
        read -ra f <<< "$rest"
        _snap[$pid]=$(( f[11] + f[12] ))
    done
}

# collect_procs : construit la liste des processus avec leur %CPU calculé
# sur l'intervalle écoulé entre les deux instantanés PREV_PROCS et une
# nouvelle lecture. Écrit dans PROC_LINES (une ligne par processus) et
# compte les processus par état dans STATE_COUNT.
#
# Format de chaque ligne : PID<TAB>USER<TAB>ETAT<TAB>CPU%x10<TAB>RSS_Kio<TAB>COMMANDE
collect_procs() {
    local dcpu_total=$1          # ticks CPU totaux écoulés (tous cœurs)
    local dir pid line rest comm state ticks prev dticks cpu10 rss_kb uid user key val
    local -a f
    PROC_LINES=""
    # Tableau ASSOCIATIF (-A) : les clés sont des lettres d'état (R, S, ...).
    # Un tableau indexé classique évaluerait « R » comme une variable → 0.
    declare -gA STATE_COUNT=()
    declare -gA NEW_PROCS=()
    for dir in /proc/[0-9]*; do
        pid=${dir#/proc/}
        { read -r line < "$dir/stat"; } 2>/dev/null || continue
        comm=${line#*(}; comm=${comm%)*}         # texte entre ( et la dernière )
        rest=${line##*) }
        read -ra f <<< "$rest"
        state=${f[0]}
        ticks=$(( f[11] + f[12] ))
        NEW_PROCS[$pid]=$ticks
        STATE_COUNT[$state]=$(( ${STATE_COUNT[$state]:-0} + 1 ))

        # %CPU = ticks consommés par le processus / ticks écoulés par cœur.
        # On multiplie par 1000 pour garder une décimale en arithmétique
        # entière (Bash ne gère pas les nombres à virgule).
        prev=${PREV_PROCS[$pid]:-$ticks}
        dticks=$(( ticks - prev ))
        if (( dcpu_total > 0 )); then
            cpu10=$(( dticks * 1000 * NCPU / dcpu_total ))
        else
            cpu10=0
        fi
        rss_kb=$(( f[21] * PAGE_SIZE / 1024 ))

        # Propriétaire : UID réel lu dans /proc/PID/status, puis traduit en
        # nom grâce à la table UID_NAME construite depuis /etc/passwd.
        uid=""
        { while read -r key val _; do
              [[ $key == Uid: ]] && { uid=$val; break; }
          done < "$dir/status"; } 2>/dev/null
        user=${UID_NAME[$uid]:-$uid}

        PROC_LINES+="${pid}"$'\t'"${user:0:10}"$'\t'"${state}"$'\t'"${cpu10}"$'\t'"${rss_kb}"$'\t'"${comm}"$'\n'
    done
}

# load_uid_names : table associative UID -> nom d'utilisateur (/etc/passwd)
load_uid_names() {
    declare -gA UID_NAME=()
    local name _x uid _rest
    while IFS=: read -r name _x uid _rest; do
        UID_NAME[$uid]=$name
    done < /etc/passwd
}

# draw_monitor : affiche un écran complet du moniteur
draw_monitor() {
    local cpu_pct=$1
    local mem_total=0 mem_avail=0 mem_free=0 buffers=0 cached=0 swap_total=0 swap_free=0
    local key val _unit

    # --- Mémoire : /proc/meminfo (valeurs en kio) -------------------------
    # MemAvailable = estimation de la mémoire réellement utilisable sans
    # swapper (inclut le cache récupérable) : c'est la bonne mesure de
    # « RAM libre », plus juste que MemFree.
    while read -r key val _unit; do
        case $key in
            MemTotal:)     mem_total=$val ;;
            MemFree:)      mem_free=$val ;;
            MemAvailable:) mem_avail=$val ;;
            Buffers:)      buffers=$val ;;
            Cached:)       cached=$val ;;
            SwapTotal:)    swap_total=$val ;;
            SwapFree:)     swap_free=$val ;;
        esac
    done < /proc/meminfo
    local mem_used=$(( mem_total - mem_avail ))
    local mem_pct=$(( mem_total > 0 ? mem_used * 100 / mem_total : 0 ))
    local swap_used=$(( swap_total - swap_free ))
    local swap_pct=$(( swap_total > 0 ? swap_used * 100 / swap_total : 0 ))

    # --- Charge : /proc/loadavg --------------------------------------------
    # « 0.52 0.58 0.59 2/345 12345 » = charge moyenne sur 1, 5, 15 min,
    # processus exécutables / total, dernier PID attribué.
    local l1 l5 l15 runq _last
    read -r l1 l5 l15 runq _last < /proc/loadavg

    # --- Uptime : /proc/uptime (secondes depuis le démarrage) -------------
    local up _idle
    read -r up _idle < /proc/uptime
    up=${up%.*}
    local up_str
    up_str=$(printf '%dj %02dh %02dm' $(( up / 86400 )) $(( up % 86400 / 3600 )) $(( up % 3600 / 60 )))

    # --- En-tête -------------------------------------------------------------
    printf '%ssysdash — moniteur%s   %s   uptime %s   %d CPU   tri: %s%s%s   intervalle: %ss\n' \
        "$C_BOLD" "$C_RESET" "$(date '+%H:%M:%S')" "$up_str" "$NCPU" \
        "$C_CYAN" "$SORT_KEY" "$C_RESET" "$INTERVAL"
    printf '%s\n' "────────────────────────────────────────────────────────────────────────────"

    printf ' %-6s ' "CPU";  bar "$cpu_pct" 40; printf ' %3d %%\n' "$cpu_pct"
    printf ' %-6s ' "RAM";  bar "$mem_pct" 40
    printf ' %3d %%  %s / %s\n' "$mem_pct" "$(human_kb "$mem_used")" "$(human_kb "$mem_total")"
    if (( swap_total > 0 )); then
        printf ' %-6s ' "Swap"; bar "$swap_pct" 40
        printf ' %3d %%  %s / %s\n' "$swap_pct" "$(human_kb "$swap_used")" "$(human_kb "$swap_total")"
    else
        printf ' %-6s %s(aucun swap configuré)%s\n' "Swap" "$C_DIM" "$C_RESET"
    fi
    printf ' %sRAM détail :%s libre %s · cache %s · buffers %s · disponible %s\n' \
        "$C_DIM" "$C_RESET" "$(human_kb "$mem_free")" "$(human_kb "$cached")" \
        "$(human_kb "$buffers")" "$(human_kb "$mem_avail")"

    # La charge est « normale » tant qu'elle reste <= nombre de CPU.
    local load_color=$C_GREEN
    if awk -v l="$l1" -v n="$NCPU" 'BEGIN{exit !(l > n)}'; then
        load_color=$C_RED
    elif awk -v l="$l1" -v n="$NCPU" 'BEGIN{exit !(l > n*0.7)}'; then
        load_color=$C_YELLOW
    fi
    printf ' %-6s %s%s %s %s%s  (1/5/15 min, %d CPU)   exécutables/total : %s\n' \
        "Charge" "$load_color" "$l1" "$l5" "$l15" "$C_RESET" "$NCPU" "$runq"

    # --- États des processus -------------------------------------------------
    # R=en cours/prêt  S=sommeil interruptible  D=sommeil non interruptible
    # (attente E/S)  Z=zombie (terminé, pas encore « wait » par le parent)
    # T=stoppé  I=thread noyau inactif
    local total=0 s
    for s in "${!STATE_COUNT[@]}"; do (( total += STATE_COUNT[$s] )); done
    printf ' %-6s %d total : %sR%s=%d  S=%d  %sD%s=%d  %sZ%s=%d  T=%d  I=%d\n' \
        "Proc." "$total" "$C_GREEN" "$C_RESET" "${STATE_COUNT[R]:-0}" "${STATE_COUNT[S]:-0}" \
        "$C_YELLOW" "$C_RESET" "${STATE_COUNT[D]:-0}" "$C_RED" "$C_RESET" "${STATE_COUNT[Z]:-0}" \
        "${STATE_COUNT[T]:-0}" "${STATE_COUNT[I]:-0}"
    printf '%s\n' "────────────────────────────────────────────────────────────────────────────"

    # --- Top N processus ----------------------------------------------------
    # Le tri est délégué à « sort » via un pipe : colonne 4 = %CPU,
    # colonne 5 = RSS, colonne 1 = PID. -t$'\t' : séparateur tabulation,
    # -k4,4nr : tri numérique décroissant sur la seule colonne 4.
    local sort_opts
    # shellcheck disable=SC2054  # les virgules font partie des clés de sort
    case $SORT_KEY in
        cpu) sort_opts=(-t $'\t' -k4,4nr -k5,5nr) ;;
        mem) sort_opts=(-t $'\t' -k5,5nr) ;;
        pid) sort_opts=(-t $'\t' -k1,1n) ;;
    esac
    printf '%s%7s %-10s %2s %7s %10s  %s%s\n' "$C_BOLD" "PID" "USER" "S" "%CPU" "RSS" "COMMANDE" "$C_RESET"
    printf '%s' "$PROC_LINES" | sort "${sort_opts[@]}" | head -n "$TOP_N" |
        awk -F'\t' '{
            # cpu10 contient le %CPU multiplié par 10 → on remet la virgule
            rss = $5
            if (rss >= 1048576) r = sprintf("%.1fG", rss/1048576)
            else if (rss >= 1024) r = sprintf("%.1fM", rss/1024)
            else r = sprintf("%dK", rss)
            printf "%7s %-10s %2s %6.1f%% %10s  %s\n", $1, $2, $3, $4/10, r, $6
        }'
}

# monitor : boucle principale du moniteur
monitor() {
    local prev_total prev_idle dt di cpu_pct key
    load_uid_names
    declare -gA PREV_PROCS=()

    # Première mesure (référence) puis petite attente pour avoir un delta.
    read_cpu_totals
    prev_total=$CPU_TOTAL; prev_idle=$CPU_IDLE
    snapshot_procs PREV_PROCS
    sleep 0.5

    IN_MONITOR=1; STOP_MONITOR=0
    [[ -t 1 ]] && (( ! ONCE )) && tput civis 2>/dev/null   # cacher le curseur

    while (( ! STOP_MONITOR )); do
        read_cpu_totals
        dt=$(( CPU_TOTAL - prev_total ))
        di=$(( CPU_IDLE - prev_idle ))
        # %CPU global = part du temps NON inactif sur l'intervalle
        cpu_pct=$(( dt > 0 ? (dt - di) * 100 / dt : 0 ))

        collect_procs "$dt"

        if (( ONCE )); then
            draw_monitor "$cpu_pct"
            break
        fi
        # On construit l'écran entier puis on l'affiche d'un coup après
        # « clear » : évite le scintillement.
        local screen
        screen=$(draw_monitor "$cpu_pct")
        clear
        printf '%s\n' "$screen"
        printf '%s[c] CPU  [m] mémoire  [p] PID  [+/-] intervalle  [q] retour au menu%s\n' "$C_DIM" "$C_RESET"

        # Les mesures courantes deviennent la référence du prochain tour.
        prev_total=$CPU_TOTAL; prev_idle=$CPU_IDLE
        PREV_PROCS=()
        for key in "${!NEW_PROCS[@]}"; do PREV_PROCS[$key]=${NEW_PROCS[$key]}; done

        (( STOP_MONITOR )) && break
        # read -t sert à la fois de « sleep » et de lecture clavier non
        # bloquante : on attend au plus INTERVAL secondes une touche.
        key=""
        read -rsn1 -t "$INTERVAL" key
        case $key in
            c|C) SORT_KEY=cpu ;;
            m|M) SORT_KEY=mem ;;
            p|P) SORT_KEY=pid ;;
            +)   (( INTERVAL < 10 )) && (( INTERVAL++ )) ;;
            -)   (( INTERVAL > 1 ))  && (( INTERVAL-- )) ;;
            q|Q) STOP_MONITOR=1 ;;
        esac
    done

    IN_MONITOR=0
    [[ -t 1 ]] && tput cnorm 2>/dev/null                  # réafficher le curseur
    return "$E_OK"
}

# =============================================================================
#  MODULE 2 — ANALYSE DE LOGS (/var/log) avec grep / sed / awk
# =============================================================================

# first_readable FICHIER... : affiche le premier fichier existant ET lisible
first_readable() {
    local f
    for f in "$@"; do
        [[ -f $f && -r $f ]] && { printf '%s' "$f"; return 0; }
    done
    return 1
}

# find_logs : choisit les fichiers à analyser.
#  1. chemins donnés par --access / --auth
#  2. emplacements standards de /var/log
#  3. à défaut, les fichiers d'exemple fournis dans code/samples/
find_logs() {
    if [[ -z $ACCESS_LOG ]]; then
        ACCESS_LOG=$(first_readable /var/log/apache2/access.log /var/log/nginx/access.log \
            /var/log/httpd/access_log "$SCRIPT_DIR/samples/access.log") || ACCESS_LOG=""
    fi
    if [[ -z $AUTH_LOG ]]; then
        AUTH_LOG=$(first_readable /var/log/auth.log /var/log/secure \
            "$SCRIPT_DIR/samples/auth.log") || AUTH_LOG=""
    fi
}

# analyze_access FICHIER : statistiques d'un log HTTP « combined »
# Exemple de ligne :
# 192.168.1.10 - - [05/Dec/2026:10:12:01 +0100] "GET /index.html HTTP/1.1" 200 5120 "-" "Mozilla/5.0"
#  $1 = IP   $6 = "MÉTHODE   $7 = URL   $9 = code HTTP   $10 = taille
analyze_access() {
    local log=$1 total n404
    title "Log HTTP : $log"

    total=$(wc -l < "$log")
    printf 'Requêtes totales : %s%d%s\n' "$C_BOLD" "$total" "$C_RESET"

    # --- Top 10 IP -----------------------------------------------------------
    # Pipeline classique : extraire → trier → compter les doublons → trier
    # par nombre décroissant → garder les 10 premiers. Chaque « | » relie la
    # sortie standard d'un processus à l'entrée du suivant (IPC par pipe).
    printf '\n%sTop 10 des adresses IP%s\n' "$C_BOLD" "$C_RESET"
    awk '{ print $1 }' "$log" | sort | uniq -c | sort -rn | head -n 10 |
        awk '{ printf "  %6d  %s\n", $1, $2 }'

    # --- Erreurs 404 ---------------------------------------------------------
    # Regex ERE (grep -E) : on vérifie que le code 404 suit bien la requête
    # entre guillemets, pour ne pas compter un « 404 » apparaissant dans une
    # URL ou une taille. En BRE, les ( ) + seraient littéraux et il faudrait
    # écrire \( \) \+ : c'est la différence BRE / ERE.
    n404=$(grep -cE '"[A-Z]+ [^"]*" 404 ' "$log")
    printf '\n%sErreurs 404 : %d%s' "$C_BOLD" "$n404" "$C_RESET"
    (( total > 0 )) && awk -v a="$n404" -v t="$total" 'BEGIN{printf " (%.1f %% des requêtes)", a*100/t}'
    printf '\n'
    if (( n404 > 0 )); then
        printf '  URL les plus demandées en 404 :\n'
        # Même filtre écrit en BRE avec sed : \{1,\} au lieu de +
        grep -E '"[A-Z]+ [^"]*" 404 ' "$log" |
            sed -n 's/^.*"[A-Z]\{1,\} \([^ ]*\) [^"]*" 404 .*$/\1/p' |
            sort | uniq -c | sort -rn | head -n 5 |
            awk '{ printf "  %6d  %s\n", $1, $2 }'
        printf '  IP générant le plus de 404 :\n'
        awk '$9 == 404 { print $1 }' "$log" | sort | uniq -c | sort -rn | head -n 5 |
            awk '{ printf "  %6d  %s\n", $1, $2 }'
    fi

    # --- Répartition des codes HTTP ------------------------------------------
    printf '\n%sRépartition des codes HTTP%s\n' "$C_BOLD" "$C_RESET"
    awk '$9 ~ /^[0-9][0-9][0-9]$/ { c[$9]++ } END { for (k in c) printf "  %s  %6d\n", k, c[k] }' "$log" | sort
}

# analyze_auth FICHIER : échecs d'authentification SSH / sudo / su
analyze_auth() {
    local log=$1 nfail ninvalid
    title "Log d'authentification : $log"

    # « Failed password for root from 10.0.0.5 port 4242 ssh2 »
    # « Failed password for invalid user admin from 10.0.0.5 port ... »
    nfail=$(grep -c 'Failed password' "$log")
    ninvalid=$(grep -c 'Invalid user' "$log")
    printf 'Mots de passe refusés (Failed password) : %s%d%s\n' "$C_BOLD" "$nfail" "$C_RESET"
    printf 'Utilisateurs inexistants (Invalid user)  : %s%d%s\n' "$C_BOLD" "$ninvalid" "$C_RESET"
    printf 'Échecs sudo / su                         : %s%d%s\n' "$C_BOLD" \
        "$(grep -cE 'sudo:.*authentication failure|su(\[[0-9]+\])?:.*(FAILED|authentication failure)' "$log")" "$C_RESET"

    if (( nfail > 0 )); then
        # sed -E (ERE) : on capture l'IP après « from » avec un groupe ( )
        # et on la réécrit seule grâce à \1. Le -n + /p n'affiche que les
        # lignes où la substitution a réussi.
        printf '\n%sIP sources des échecs (attaques possibles)%s\n' "$C_BOLD" "$C_RESET"
        grep 'Failed password' "$log" |
            sed -nE 's/.* from ([0-9]{1,3}(\.[0-9]{1,3}){3}).*/\1/p' |
            sort | uniq -c | sort -rn | head -n 10 |
            awk '{ flag = ($1 >= 10) ? "  <-- force brute probable" : ""
                   printf "  %6d  %-15s%s\n", $1, $2, flag }'

        printf '\n%sComptes visés%s\n' "$C_BOLD" "$C_RESET"
        grep 'Failed password' "$log" |
            sed -nE 's/.*Failed password for (invalid user )?([^ ]+) from.*/\2/p' |
            sort | uniq -c | sort -rn | head -n 10 |
            awk '{ printf "  %6d  %s\n", $1, $2 }'
    fi

    printf '\n%sConnexions réussies (Accepted)%s : %d\n' "$C_BOLD" "$C_RESET" \
        "$(grep -c 'Accepted ' "$log")"
}

# logs_module : point d'entrée du module 2
logs_module() {
    find_logs
    local rc=$E_OK

    if [[ -n $ACCESS_LOG ]]; then
        [[ -r $ACCESS_LOG ]] || { err "lecture impossible : $ACCESS_LOG"; return "$E_MISSING"; }
        analyze_access "$ACCESS_LOG"
    else
        warn "aucun log HTTP trouvé (utilisez --access FICHIER)."
        rc=$E_MISSING
    fi

    if [[ -n $AUTH_LOG ]]; then
        [[ -r $AUTH_LOG ]] || { err "lecture impossible : $AUTH_LOG (essayez sudo)"; return "$E_MISSING"; }
        analyze_auth "$AUTH_LOG"
    elif command -v journalctl >/dev/null 2>&1; then
        # Systèmes sans auth.log (journald uniquement) : on interroge journald
        info "pas d'auth.log : lecture du journal systemd (sshd)."
        local tmp="$TMP_DIR/journal_auth.log"
        if journalctl -q --no-pager -o short _COMM=sshd > "$tmp" 2>/dev/null && [[ -s $tmp ]]; then
            analyze_auth "$tmp"
        else
            warn "journal sshd vide ou inaccessible."
            rc=$E_MISSING
        fi
    else
        warn "aucun log d'authentification trouvé (utilisez --auth FICHIER)."
        rc=$E_MISSING
    fi
    return "$rc"
}

# =============================================================================
#  MODULE 3 — AUDIT DES PERMISSIONS
# =============================================================================

# explain_perms CHEMIN : explique le calcul octal des permissions d'un fichier
# Exemple : 4755 = SUID(4) | rwx(7) pour u | r-x(5) pour g | r-x(5) pour o
explain_perms() {
    local path=$1 octal sym owner group
    [[ -e $path ]] || { err "introuvable : $path"; return "$E_MISSING"; }

    # stat -c : %a = octal, %A = symbolique, %U/%G = propriétaire/groupe
    read -r octal sym owner group < <(stat -c '%a %A %U %G' -- "$path")
    printf '\n%s%s%s  →  %s%s%s  (octal %s%s%s)   propriétaire %s:%s\n' \
        "$C_BOLD" "$path" "$C_RESET" "$C_CYAN" "$sym" "$C_RESET" "$C_BOLD" "$octal" "$C_RESET" "$owner" "$group"

    # On complète à 4 chiffres : le 1er chiffre = bits spéciaux
    octal=$(printf '%04d' "$octal")
    local special=${octal:0:1}
    local -a who=("propriétaire (u)" "groupe (g)" "autres (o)")
    local i d r w x
    for i in 0 1 2; do
        d=${octal:$(( i + 1 )):1}
        # Chaque chiffre est la somme r=4 + w=2 + x=1 : on teste chaque bit
        # avec un ET binaire (&).
        r=$(( d & 4 ? 4 : 0 )); w=$(( d & 2 ? 2 : 0 )); x=$(( d & 1 ? 1 : 0 ))
        printf '  %s %d = %d(r) + %d(w) + %d(x)  →  %s%s%s\n' "$(pad "${who[$i]}" 18)" "$d" "$r" "$w" "$x" \
            "$( (( r )) && echo r || echo -)" "$( (( w )) && echo w || echo -)" "$( (( x )) && echo x || echo -)"
    done
    printf '  %s %d =' "$(pad "bits spéciaux" 18)" "$special"
    (( special == 0 )) && printf ' aucun'
    (( special & 4 )) && printf ' %sSUID(4000)%s' "$C_RED" "$C_RESET"
    (( special & 2 )) && printf ' %sSGID(2000)%s' "$C_YELLOW" "$C_RESET"
    (( special & 1 )) && printf ' sticky(1000)'
    printf '\n'

    # Diagnostic simple
    local o=${octal:3:1}
    if (( o & 2 )); then
        if (( special & 1 )); then
            printf '  %s(i) modifiable par tous, mais le sticky bit empêche de supprimer les fichiers des autres%s\n' "$C_DIM" "$C_RESET"
        else
            printf '  %s⚠ modifiable par TOUS les utilisateurs (o+w)%s\n' "$C_RED" "$C_RESET"
        fi
    fi
    (( special & 4 )) && printf "  %s⚠ SUID : s'exécute avec les droits de %s%s\n" "$C_YELLOW" "$owner" "$C_RESET"
    return "$E_OK"
}

# audit_passwd : analyse de /etc/passwd (7 champs séparés par « : »)
#   nom:x:UID:GID:commentaire:répertoire:shell
audit_passwd() {
    title "Comptes utilisateurs (/etc/passwd)"

    printf 'Comptes au total : %d\n' "$(wc -l < /etc/passwd)"

    # UID 0 = super-utilisateur. Tout compte autre que root avec UID 0 est
    # une porte dérobée potentielle.
    local uid0
    uid0=$(awk -F: '$3 == 0 && $1 != "root" { print $1 }' /etc/passwd)
    if [[ -n $uid0 ]]; then
        printf '%s⚠ Comptes avec UID 0 autres que root : %s%s\n' "$C_RED" "$uid0" "$C_RESET"
    else
        printf "%s✔ Seul root possède l'UID 0%s\n" "$C_GREEN" "$C_RESET"
    fi

    # Utilisateur « humain » = UID >= 1000 (convention Debian/Ubuntu/Fedora)
    # ET un vrai shell de connexion. 65534 = nobody.
    printf '\n%sUtilisateurs « humains » (UID >= 1000 avec un shell)%s\n' "$C_BOLD" "$C_RESET"
    awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ {
                 printf "  %-15s UID=%-6s GID=%-6s %-25s %s\n", $1, $3, $4, $6, $7; n++ }
             $3 >= 1000 && $3 < 65534 && $7 ~ /(nologin|false)$/ { m++ }
             END { if (!n) print "  (aucun)"
                   if (m)  printf "  (+ %d compte(s) UID >= 1000 sans shell de connexion)\n", m }' /etc/passwd

    printf '\n%sComptes système avec un shell de connexion%s\n' "$C_BOLD" "$C_RESET"
    awk -F: '$3 > 0 && $3 < 1000 && $7 !~ /(nologin|false|sync|shutdown|halt)$/ {
                 printf "  %-15s UID=%-6s %s\n", $1, $3, $7; n++ }
             END { if (!n) print "  (aucun — bon point)" }' /etc/passwd

    # Mot de passe dans /etc/passwd (champ 2 ≠ x) = ancien format, dangereux
    local inline
    inline=$(awk -F: '$2 != "x" && $2 != "*" && $2 != "!" { print $1 }' /etc/passwd)
    [[ -n $inline ]] && printf '%s⚠ Mots de passe stockés dans /etc/passwd : %s%s\n' "$C_RED" "$inline" "$C_RESET"

    # /etc/shadow n'est lisible que par root
    if [[ -r /etc/shadow ]]; then
        local empty
        empty=$(awk -F: '$2 == "" { print $1 }' /etc/shadow)
        if [[ -n $empty ]]; then
            printf '%s⚠ Comptes SANS mot de passe : %s%s\n' "$C_RED" "$empty" "$C_RESET"
        else
            printf '%s✔ Aucun compte sans mot de passe%s\n' "$C_GREEN" "$C_RESET"
        fi
    else
        printf '%s(i) /etc/shadow illisible sans sudo : vérification des mots de passe vides ignorée%s\n' "$C_DIM" "$C_RESET"
    fi
}

# audit_sensitive : permissions attendues des fichiers critiques
audit_sensitive() {
    title "Permissions des fichiers sensibles"
    local entry path expected actual
    # chemin:permission_maximale_attendue
    for entry in /etc/passwd:644 /etc/group:644 /etc/shadow:640 /etc/gshadow:640 /etc/sudoers:440; do
        path=${entry%%:*}; expected=${entry##*:}
        [[ -e $path ]] || continue
        actual=$(stat -c '%a' -- "$path")
        # Un fichier est « trop permissif » s'il a un bit que la valeur
        # attendue n'a pas : actual & ~expected ≠ 0 (calcul en base 8).
        if (( (8#$actual & ~8#$expected) != 0 )); then
            printf '  %s✘ %-14s %4s (attendu ≤ %s)%s\n' "$C_RED" "$path" "$actual" "$expected" "$C_RESET"
        else
            printf '  %s✔ %-14s %4s%s\n' "$C_GREEN" "$path" "$actual" "$C_RESET"
        fi
    done
}

# audit_world_writable : fichiers modifiables par tous + répertoires sans sticky bit
audit_world_writable() {
    title "Permissions faibles"

    # -perm -0002 : le bit « w » pour « autres » est présent (les autres bits
    # peuvent valoir n'importe quoi). -xdev : ne pas traverser d'autres
    # systèmes de fichiers. Les erreurs « Permission non accordée » sont
    # envoyées dans /dev/null.
    printf '%sFichiers modifiables par tous dans %s%s\n' "$C_BOLD" "$AUDIT_DIR" "$C_RESET"
    local out
    out=$(find "$AUDIT_DIR" -xdev -type f -perm -0002 2>/dev/null | head -n 20)
    if [[ -n $out ]]; then
        while IFS= read -r f; do
            printf '  %s%s%s  %s\n' "$C_RED" "$(stat -c '%a %A' -- "$f")" "$C_RESET" "$f"
        done <<< "$out"
    else
        printf '  %s✔ aucun%s\n' "$C_GREEN" "$C_RESET"
    fi

    # Un répertoire modifiable par tous DOIT avoir le sticky bit (comme /tmp,
    # 1777) sinon n'importe qui peut supprimer les fichiers des autres.
    printf '\n%sRépertoires modifiables par tous SANS sticky bit (/, /tmp, /var, /home)%s\n' "$C_BOLD" "$C_RESET"
    out=$(find / /tmp /var /home -xdev -maxdepth 3 -type d -perm -0002 ! -perm -1000 2>/dev/null | sort -u | head -n 20)
    if [[ -n $out ]]; then
        while IFS= read -r f; do
            printf '  %s%s%s  %s\n' "$C_RED" "$(stat -c '%a' -- "$f")" "$C_RESET" "$f"
        done <<< "$out"
    else
        printf '  %s✔ aucun%s\n' "$C_GREEN" "$C_RESET"
    fi
}

# audit_suid : recherche des exécutables SUID / SGID
audit_suid() {
    title "Exécutables SUID / SGID"
    printf "%sSUID (4000) : le programme s'exécute avec l'UID du PROPRIÉTAIRE (souvent root).\n" "$C_DIM"
    printf "SGID (2000) : il s'exécute avec le GID du GROUPE du fichier.%s\n\n" "$C_RESET"

    local dirs=() d
    for d in $SUID_DIRS; do [[ -d $d ]] && dirs+=("$d"); done
    (( ${#dirs[@]} )) || { warn "aucun répertoire à scanner"; return "$E_MISSING"; }

    # \( A -o B \) : OU logique entre deux tests de find
    local results count
    printf '%sRecherche en cours (find)...%s\r' "$C_DIM" "$C_RESET"
    results=$(find "${dirs[@]}" -xdev -type f \( -perm -4000 -o -perm -2000 \) 2>/dev/null | sort)
    count=$(grep -c . <<< "$results")
    printf 'Fichiers trouvés : %s%d%s (dans %s)\n' "$C_BOLD" "$count" "$C_RESET" "${dirs[*]}"
    [[ -z $results ]] && return "$E_OK"

    # Liste de binaires SUID « attendus » sur une distribution standard.
    # Les autres sont signalés pour vérification manuelle.
    local known='^(passwd|sudo|su|mount|umount|ping|chsh|chfn|newgrp|gpasswd|pkexec|crontab|ssh-agent|expiry|chage|unix_chkpwd|fusermount3?|ssh-keysign|dbus-daemon-launch-helper|polkit-agent-helper-1|Xorg\.wrap|wall|write|at|ntfs-3g|pam_extrausers_chkpwd|chrome-sandbox|snap-confine)$'
    local f perm owner name tag
    while IFS= read -r f; do
        read -r perm owner < <(stat -c '%a %U' -- "$f")
        name=${f##*/}
        tag=""
        (( 8#$perm & 8#4000 )) && tag+="SUID "
        (( 8#$perm & 8#2000 )) && tag+="SGID "
        if [[ $name =~ $known ]]; then
            printf '  %4s %-9s %-10s %s\n' "$perm" "$tag" "$owner" "$f"
        else
            printf '  %s%4s %-9s %-10s %s  <-- à vérifier%s\n' "$C_YELLOW" "$perm" "$tag" "$owner" "$f" "$C_RESET"
        fi
    done <<< "$results"
}

# audit_umask : explique le masque courant
# umask retire des droits aux fichiers nouvellement créés :
#   fichier = 666 & ~umask      répertoire = 777 & ~umask
audit_umask() {
    title "umask"
    local m
    m=$(umask)                           # ex. 0022
    local f_perm d_perm
    f_perm=$(printf '%03o' $(( 8#666 & ~8#$m )))
    d_perm=$(printf '%03o' $(( 8#777 & ~8#$m )))
    printf 'umask courant : %s%s%s  (symbolique : %s)\n' "$C_BOLD" "$m" "$C_RESET" "$(umask -S)"
    printf '  nouveau fichier    : 666 & ~%s = %s%s%s\n' "${m: -3}" "$C_CYAN" "$f_perm" "$C_RESET"
    printf '  nouveau répertoire : 777 & ~%s = %s%s%s\n' "${m: -3}" "$C_CYAN" "$d_perm" "$C_RESET"
    printf "  %s(un fichier n'a pas le bit x par défaut : on part de 666, pas de 777)%s\n" "$C_DIM" "$C_RESET"

    if (( (8#$m & 8#002) == 0 )); then
        printf '  %s⚠ les « autres » peuvent écrire dans les nouveaux fichiers (umask trop permissif)%s\n' "$C_RED" "$C_RESET"
    elif (( (8#$m & 8#027) == 8#027 )); then
        printf '  %s✔ umask restrictif%s\n' "$C_GREEN" "$C_RESET"
    else
        printf '  %s✔ umask standard (022 : lecture pour tous, écriture pour le propriétaire)%s\n' "$C_GREEN" "$C_RESET"
    fi
}

# audit_module : point d'entrée du module 3
audit_module() {
    [[ -r /etc/passwd ]] || { err "/etc/passwd illisible"; return "$E_MISSING"; }
    (( EUID != 0 )) && info "exécution sans root : certains fichiers seront ignorés (relancez avec sudo pour un audit complet)."
    audit_passwd
    audit_sensitive
    audit_world_writable
    audit_suid
    audit_umask

    title "Exemples de calcul octal"
    local p
    for p in /etc/passwd /tmp "$(command -v passwd 2>/dev/null)"; do
        [[ -n $p && -e $p ]] && explain_perms "$p"
    done

    # En interactif, l'utilisateur peut demander l'explication d'un fichier
    if [[ -t 0 ]] && (( ! ONCE )); then
        local target
        while true; do
            printf '\n%sChemin à expliquer (Entrée pour terminer) : %s' "$C_BOLD" "$C_RESET"
            read -r target || break
            [[ -z $target ]] && break
            explain_perms "$target"
        done
    fi
    return "$E_OK"
}

# =============================================================================
#  MODULE 4 — INFORMATIONS SYSTÈME (bonus, lié au CO1)
# =============================================================================
sysinfo_module() {
    title "Informations système"
    local distro="inconnue" model
    # /etc/os-release contient des lignes CLE="valeur" ; on extrait PRETTY_NAME
    [[ -r /etc/os-release ]] && distro=$(sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /etc/os-release)
    model=$(awk -F': ' '/^model name/ { print $2; exit }' /proc/cpuinfo)
    printf '  %s %s\n' "$(pad "Hôte" 16)"         "$(cat /proc/sys/kernel/hostname)"
    printf '  %s %s\n' "$(pad "Distribution" 16)" "$distro"
    printf '  %s %s\n' "$(pad "Noyau" 16)"        "$(cat /proc/sys/kernel/osrelease)"
    printf '  %s %s\n' "$(pad "Architecture" 16)" "$(uname -m)"
    printf '  %s %s (%d cœurs logiques)\n' "$(pad "Processeur" 16)" "${model:-?}" "$NCPU"
    printf '  %s %s\n' "$(pad "Mémoire" 16)"      "$(human_kb "$(awk '/^MemTotal/ { print $2 }' /proc/meminfo)")"
    printf '  %s %s\n' "$(pad "Shell courant" 16)" "$BASH ${BASH_VERSION}"
    printf '  %s %s (UID=%d, GID=%d)\n' "$(pad "Utilisateur" 16)" "$(id -un)" "$EUID" "$(id -g)"
    printf '  %s %s\n' "$(pad "Groupes" 16)"      "$(id -Gn)"
    printf '\n%sSystèmes de fichiers%s\n' "$C_BOLD" "$C_RESET"
    df -h -x tmpfs -x devtmpfs -x overlay 2>/dev/null | awk 'NR == 1 || $1 ~ /^\// { printf "  %s\n", $0 }'
    return "$E_OK"
}

# =============================================================================
#  MENU INTERACTIF EN BOUCLE
# =============================================================================
show_menu() {
    clear
    cat <<EOF
${C_BOLD}${C_BLUE}
   ███ sysdash ${VERSION} — tableau de bord système ███${C_RESET}
   ${C_DIM}$(id -un)@$(cat /proc/sys/kernel/hostname) — $(date '+%d/%m/%Y %H:%M')${C_RESET}

   ${C_BOLD}1${C_RESET})  Moniteur système    (CPU, mémoire, charge, processus)
   ${C_BOLD}2${C_RESET})  Analyse des logs    (top IP, 404, échecs d'authentification)
   ${C_BOLD}3${C_RESET})  Audit permissions   (passwd, SUID/SGID, umask)
   ${C_BOLD}4${C_RESET})  Informations système
   ${C_BOLD}5${C_RESET})  Expliquer les permissions d'un fichier
   ${C_BOLD}h${C_RESET})  Aide
   ${C_BOLD}q${C_RESET})  Quitter
EOF
}

main_menu() {
    local choice path
    while true; do
        show_menu
        printf '\n   Votre choix : '
        # read échoue à la fin de l'entrée (Ctrl+D) : on quitte proprement
        if ! read -r choice; then
            printf '\n'; break
        fi
        case $choice in
            1) monitor ;;
            2) logs_module; pause ;;
            3) audit_module; pause ;;
            4) sysinfo_module; pause ;;
            5) printf '   Chemin : '; read -r path && [[ -n $path ]] && explain_perms "$path"; pause ;;
            h|H) usage; pause ;;
            q|Q) break ;;
            "") ;;
            *) err "choix invalide : « $choice »"; sleep 1 ;;
        esac
    done
    info "Au revoir."
}

# =============================================================================
#  ANALYSE DES ARGUMENTS
# =============================================================================
# need_arg OPTION VALEUR : vérifie qu'une option reçoit bien une valeur
need_arg() {
    [[ -n ${2:-} && ${2:0:1} != "-" ]] || die "l'option $1 attend une valeur (voir --help)" "$E_USAGE"
}

# is_uint VALEUR : vrai si VALEUR est un entier positif non nul
is_uint() { [[ $1 =~ ^[1-9][0-9]*$ ]]; }

main() {
    local mode="menu"

    # Pré-analyse : --no-color doit être connu avant d'afficher quoi que ce soit
    local a
    for a in "$@"; do [[ $a == --no-color ]] && USE_COLOR=0; done
    setup_colors

    while (( $# > 0 )); do
        case $1 in
            -h|--help)    usage; exit "$E_OK" ;;
            -v|--version) printf 'sysdash %s\n' "$VERSION"; exit "$E_OK" ;;
            -m|--monitor) mode="monitor" ;;
            -l|--logs)    mode="logs" ;;
            -a|--audit)   mode="audit" ;;
            -s|--sysinfo) mode="sysinfo" ;;
            -i|--interval)
                need_arg "$1" "${2:-}"; is_uint "$2" || die "intervalle invalide : $2" "$E_USAGE"
                INTERVAL=$2; shift ;;
            --sort)
                need_arg "$1" "${2:-}"
                [[ $2 =~ ^(cpu|mem|pid)$ ]] || die "clé de tri invalide : $2 (cpu|mem|pid)" "$E_USAGE"
                SORT_KEY=$2; shift ;;
            -n|--top)
                need_arg "$1" "${2:-}"; is_uint "$2" || die "nombre invalide : $2" "$E_USAGE"
                TOP_N=$2; shift ;;
            --once)       ONCE=1 ;;
            --access)
                need_arg "$1" "${2:-}"
                [[ -r $2 ]] || die "fichier illisible : $2" "$E_MISSING"
                ACCESS_LOG=$2; shift ;;
            --auth)
                need_arg "$1" "${2:-}"
                [[ -r $2 ]] || die "fichier illisible : $2" "$E_MISSING"
                AUTH_LOG=$2; shift ;;
            --audit-dir)
                need_arg "$1" "${2:-}"
                [[ -d $2 ]] || die "répertoire introuvable : $2" "$E_MISSING"
                AUDIT_DIR=$2; shift ;;
            --no-color)   ;;   # déjà traité plus haut
            *) err "option inconnue : $1"; printf 'Essayez « %s --help ».\n' "$PROG" >&2; exit "$E_USAGE" ;;
        esac
        shift
    done

    check_deps
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sysdash.XXXXXX") || die "mktemp a échoué" "$E_GENERAL"

    case $mode in
        menu)
            [[ -t 0 ]] || die "le menu nécessite un terminal (utilisez -m, -l, -a ou -s)" "$E_USAGE"
            main_menu ;;
        monitor) monitor ;;
        logs)    logs_module ;;
        audit)   audit_module ;;
        sysinfo) sysinfo_module ;;
    esac
}

main "$@"
