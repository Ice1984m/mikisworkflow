#!/data/data/com.termux/files/usr/bin/bash
set -Eeuo pipefail
umask 077

MAX_POGINGEN="${MAX_POGINGEN:-50}"

BASE="$HOME/.mikisworkflow-expert"
TOR_DIR="$BASE/tor"
DATA_DIR="$TOR_DIR/data"
LOG_DIR="$BASE/logs"
STATE_DIR="$BASE/state"

TORRC="$TOR_DIR/torrc"
TOR_LOG="$LOG_DIR/tor.log"
TOR_PID="$STATE_DIR/tor.pid"
HISTORY="$STATE_DIR/history.tsv"

SOCKS_HOST="127.0.0.1"
SOCKS_PORT="9150"
CONTROL_PORT="9151"

MULLVAD_PACKAGE="net.mullvad.mullvadvpn"
TOR_BROWSER_PACKAGE="org.torproject.torbrowser"

red()    { printf '\033[1;31m%s\033[0m\n' "$*" >&2; }
green()  { printf '\033[1;32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[1;33m%s\033[0m\n' "$*"; }
blue()   { printf '\033[1;34m%s\033[0m\n' "$*"; }

die() {
    red "$1"
    exit 1
}

trap 'red "Expertworkflow-fout op regel $LINENO, code $?."' ERR
trap 'yellow "Workflow gestopt."; exit 130' INT TERM

mkdir -p "$DATA_DIR" "$LOG_DIR" "$STATE_DIR"
touch "$HISTORY"

chmod 700 \
    "$BASE" \
    "$TOR_DIR" \
    "$DATA_DIR" \
    "$LOG_DIR" \
    "$STATE_DIR"

chmod 600 "$HISTORY"

case "$MAX_POGINGEN" in
    ''|*[!0-9]*)
        die "MAX_POGINGEN moet een getal zijn."
        ;;
esac

[ "$MAX_POGINGEN" -ge 1 ] ||
    die "MAX_POGINGEN moet minimaal 1 zijn."

[ "$MAX_POGINGEN" -le 50 ] ||
    MAX_POGINGEN=50

pakket_aanwezig() {
    pm list packages |
        grep -qx "package:$1"
}

vereisten_controleren() {
    local fout=0

    for programma in \
        tor curl jq nc pgrep sha256sum python am pm
    do
        if ! command -v "$programma" >/dev/null 2>&1; then
            red "Programma ontbreekt: $programma"
            fout=1
        fi
    done

    [ "$fout" -eq 0 ]
}

maak_torrc() {
    cat > "$TORRC" <<EOF
DataDirectory $DATA_DIR

SocksPort $SOCKS_HOST:$SOCKS_PORT IsolateSOCKSAuth IsolateDestAddr IsolateDestPort
ControlPort $SOCKS_HOST:$CONTROL_PORT

CookieAuthentication 1
CookieAuthFileGroupReadable 0

ClientOnly 1
AvoidDiskWrites 1
SafeLogging 1
SafeSocks 1
TestSocks 1
ClientRejectInternalAddresses 1

WarnPlaintextPorts 21,23,25,80,109,110,143
RejectPlaintextPorts 21,23,25,109,110,143

LearnCircuitBuildTimeout 1
CircuitBuildTimeout 60
MaxCircuitDirtiness 600

Log notice file $TOR_LOG
EOF

    chmod 600 "$TORRC"
}

tor_draait() {
    if [ -f "$TOR_PID" ]; then
        local pid
        pid="$(cat "$TOR_PID" 2>/dev/null || true)"

        if [ -n "$pid" ] &&
           kill -0 "$pid" 2>/dev/null
        then
            return 0
        fi
    fi

    pgrep -f "tor.*$TORRC" >/dev/null 2>&1
}

stop_tor() {
    if [ -f "$TOR_PID" ]; then
        local pid
        pid="$(cat "$TOR_PID" 2>/dev/null || true)"

        if [ -n "$pid" ] &&
           kill -0 "$pid" 2>/dev/null
        then
            kill "$pid" 2>/dev/null || true

            for _ in 1 2 3 4 5; do
                kill -0 "$pid" 2>/dev/null || break
                sleep 1
            done

            kill -9 "$pid" 2>/dev/null || true
        fi
    fi

    pkill -f "tor.*$TORRC" 2>/dev/null || true
    rm -f "$TOR_PID"
}

start_tor() {
    stop_tor

    : > "$TOR_LOG"

    tor --verify-config -f "$TORRC" \
        >/dev/null 2>&1 ||
        die "Tor-configuratie is ongeldig."

    tor -f "$TORRC" >>"$TOR_LOG" 2>&1 &
    local pid=$!

    printf '%s\n' "$pid" > "$TOR_PID"

    for _ in $(seq 1 75); do
        kill -0 "$pid" 2>/dev/null || return 1

        if grep -q "Bootstrapped 100%" "$TOR_LOG"; then
            return 0
        fi

        sleep 2
    done

    return 1
}

tor_curl() {
    local gebruikersnaam
    gebruikersnaam="$(
        python - <<'PY'
import secrets
print(secrets.token_hex(16))
PY
    )"

    curl -fsS \
        --proxy "socks5h://$SOCKS_HOST:$SOCKS_PORT" \
        --proxy-user "$gebruikersnaam:x" \
        --connect-timeout 20 \
        --max-time 90 \
        --retry 2 \
        --retry-delay 3 \
        "$@"
}

basisinternet_ok() {
    local ok=0

    for url in \
        "https://api.github.com" \
        "https://api.cloudflare.com/client/v4" \
        "https://check.torproject.org/"
    do
        if curl -fsS \
            --connect-timeout 12 \
            --max-time 25 \
            "$url" \
            -o /dev/null
        then
            ok=$((ok + 1))
        fi
    done

    [ "$ok" -ge 2 ]
}

tor_route_ok() {
    tor_curl \
        "https://check.torproject.org/api/ip" |
        jq -e '.IsTor == true' >/dev/null
}

github_tor_ok() {
    tor_curl \
        "https://api.github.com/rate_limit" |
        jq -e '.resources.core.limit > 0' >/dev/null
}

cloudflare_tor_ok() {
    tor_curl \
        "https://api.cloudflare.com/client/v4" \
        -o /dev/null
}

sla_resultaat_op() {
    local poging="$1"
    local categorie="$2"
    local actie="$3"
    local resultaat="$4"

    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$(date -Iseconds)" \
        "$poging" \
        "$categorie" \
        "$actie" \
        "$resultaat" \
        >> "$HISTORY"
}

classificeer_log() {
    local bestand="$1"

    if grep -Eqi \
        'permission denied|operation not permitted' \
        "$bestand"
    then
        echo "android-of-bestandsrechten"
    elif grep -Eqi \
        'could not resolve|name or service not known' \
        "$bestand"
    then
        echo "dns-fout"
    elif grep -Eqi \
        'network is unreachable|no route to host' \
        "$bestand"
    then
        echo "vpn-of-basisnetwerk"
    elif grep -Eqi \
        'connection refused|socks|9150' \
        "$bestand"
    then
        echo "lokale-tor-proxy"
    elif grep -Eqi \
        'timed out|timeout|bootstrap|handshake' \
        "$bestand"
    then
        echo "tor-bootstrap-timeout"
    else
        echo "onbekend"
    fi
}

start_expert() {
    basisinternet_ok || {
        red "Basisinternet is niet stabiel."

        echo
        echo "Controleer:"
        echo "1. Mullvad is verbonden."
        echo "2. Always-on VPN staat aan."
        echo "3. Block connections without VPN staat aan."
        echo "4. Android Private DNS staat uit."
        echo "5. Secure DNS in gewone browsers staat uit."
        echo "6. Mullvad mag onbeperkt op de achtergrond draaien."

        exit 1
    }

    maak_torrc

    local vorige_hash=""
    local herhaling=0

    for poging in $(seq 1 "$MAX_POGINGEN"); do
        echo
        blue "Expertcontrole $poging van $MAX_POGINGEN"

        local log
        log="$LOG_DIR/poging-$(printf '%02d' "$poging").log"

        : > "$log"

        if start_tor >>"$log" 2>&1 &&
           tor_route_ok >>"$log" 2>&1 &&
           github_tor_ok >>"$log" 2>&1 &&
           cloudflare_tor_ok >>"$log" 2>&1
        then
            sla_resultaat_op \
                "$poging" \
                "geslaagd" \
                "geen" \
                "succes"

            green "Expert Tor-route is actief."
            status
            return 0
        fi

        tail -n 200 "$TOR_LOG" >>"$log" 2>/dev/null || true

        local categorie
        categorie="$(classificeer_log "$log")"

        local hash
        hash="$(
            sed -E \
                -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}[^ ]*//g' \
                -e 's/[0-9]+ms/<tijd>/g' \
                -e 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g' \
                "$log" |
            sha256sum |
            awk '{print $1}'
        )"

        if [ "$hash" = "$vorige_hash" ]; then
            herhaling=$((herhaling + 1))
        else
            vorige_hash="$hash"
            herhaling=0
        fi

        local actie="tor-volledig-herstarten"
        local wachten=5

        case "$categorie" in
            dns-fout)
                actie="stoppen-en-dns-instellingen-openen"
                sla_resultaat_op \
                    "$poging" "$categorie" "$actie" "handmatig-nodig"

                stop_tor

                am start \
                    -a android.settings.PRIVATE_DNS_SETTINGS \
                    >/dev/null 2>&1 || true

                die "Zet Android Private DNS uit en probeer opnieuw."
                ;;

            vpn-of-basisnetwerk)
                actie="vpn-instellingen-openen"
                sla_resultaat_op \
                    "$poging" "$categorie" "$actie" "handmatig-nodig"

                stop_tor

                am start \
                    -a android.settings.VPN_SETTINGS \
                    >/dev/null 2>&1 || true

                die "Herstel eerst de Mullvad-systeemverbinding."
                ;;

            lokale-tor-proxy)
                actie="tor-data-lock-opruimen"
                stop_tor
                rm -f "$DATA_DIR/lock"
                wachten=3
                ;;

            tor-bootstrap-timeout)
                actie="geleidelijke-backoff"
                stop_tor
                wachten=$((poging * 2))
                [ "$wachten" -le 30 ] || wachten=30
                ;;

            android-of-bestandsrechten)
                sla_resultaat_op \
                    "$poging" "$categorie" \
                    "stoppen" "permanent"

                die "Android- of bestandsrechten ontbreken."
                ;;

            *)
                stop_tor
                wachten=5
                ;;
        esac

        sla_resultaat_op \
            "$poging" "$categorie" "$actie" "opnieuw"

        yellow "Categorie: $categorie"
        yellow "Actie: $actie"

        if [ "$herhaling" -ge 5 ]; then
            sla_resultaat_op \
                "$poging" "$categorie" \
                "stoppen-na-identieke-fout" \
                "mislukt"

            red "Dezelfde fout kwam zesmaal identiek terug."
            red "Blind verder herhalen verhoogt de betrouwbaarheid niet."
            red "Gebruik eventueel een officiële bridge in Tor Browser."
            return 1
        fi

        sleep "$wachten"
    done

    die "Geen stabiele route na $MAX_POGINGEN controles."
}

status() {
    echo
    echo "=========================================="
    echo " MIKISWORKFLOW EXPERT STATUS"
    echo "=========================================="

    pakket_aanwezig "$MULLVAD_PACKAGE" &&
        green "Mullvad-app: aanwezig" ||
        red "Mullvad-app: niet gevonden"

    pakket_aanwezig "$TOR_BROWSER_PACKAGE" &&
        green "Tor Browser: aanwezig" ||
        red "Tor Browser: niet gevonden"

    tor_draait &&
        green "Termux Tor-proces: actief" ||
        yellow "Termux Tor-proces: niet actief"

    nc -z "$SOCKS_HOST" "$SOCKS_PORT" 2>/dev/null &&
        green "Geïsoleerde SOCKS-proxy: actief" ||
        yellow "Geïsoleerde SOCKS-proxy: niet bereikbaar"

    echo
    echo "SOCKS-adres: socks5h://127.0.0.1:$SOCKS_PORT"
    echo "Logs: $LOG_DIR"
}

audit() {
    echo
    echo "=========================================="
    echo " EXPERT PRIVACY-AUDIT"
    echo "=========================================="

    pakket_aanwezig "$MULLVAD_PACKAGE" &&
        green "Mullvad geïnstalleerd" ||
        red "Mullvad ontbreekt"

    pakket_aanwezig "$TOR_BROWSER_PACKAGE" &&
        green "Tor Browser geïnstalleerd" ||
        red "Tor Browser ontbreekt"

    if basisinternet_ok; then
        green "Basisinternet bereikbaar"
    else
        red "Basisinternet mislukt"
    fi

    if tor_draait && tor_route_ok; then
        green "Termux gebruikt een bevestigde Tor-route"
    else
        yellow "Geen bevestigde Termux Tor-route"
    fi

    cat <<'EOF'

Handmatig controleren:

Mullvad:
  [ ] Always-on VPN aan
  [ ] Block connections without VPN aan
  [ ] Split tunneling uit
  [ ] Local network sharing uit
  [ ] Custom DNS uit
  [ ] Quantum-resistant tunnel aan
  [ ] DAITA aan bij verhoogd dreigingsniveau
  [ ] Multihop aan bij verhoogd dreigingsniveau
  [ ] Batterijgebruik onbeperkt

Android:
  [ ] Private DNS uit
  [ ] Geen tweede VPN-app actief
  [ ] Geen onbekende certificaten geïnstalleerd
  [ ] Geen onbekende toegankelijkheidsdiensten actief
  [ ] USB-debugging uit wanneer niet gebruikt
  [ ] App-installatie uit onbekende bronnen uit

Tor Browser:
  [ ] Security Level = Safest
  [ ] HTTPS-Only aan
  [ ] Geen extra extensies
  [ ] Geen persoonlijke accounts gebruiken
  [ ] Alleen geverifieerde onion-adressen openen
EOF
}

vpn_instellingen() {
    if pakket_aanwezig "$MULLVAD_PACKAGE"; then
        monkey \
            -p "$MULLVAD_PACKAGE" \
            -c android.intent.category.LAUNCHER \
            1 >/dev/null 2>&1 || true
    fi

    am start \
        -a android.settings.VPN_SETTINGS \
        >/dev/null 2>&1 || true
}

dns_instellingen() {
    am start \
        -a android.settings.PRIVATE_DNS_SETTINGS \
        >/dev/null 2>&1 ||
    am start \
        -a android.settings.WIRELESS_SETTINGS \
        >/dev/null 2>&1 || true

    echo "Zet Private DNS uit zolang Mullvad de systeem-VPN is."
}

tor_browser() {
    pakket_aanwezig "$TOR_BROWSER_PACKAGE" ||
        die "Tor Browser is niet geïnstalleerd."

    am start \
        -a android.intent.action.VIEW \
        -d "https://check.torproject.org/" \
        -p "$TOR_BROWSER_PACKAGE" \
        >/dev/null 2>&1 ||
    die "Tor Browser kon niet worden geopend."
}

urlencode() {
    python - "$*" <<'PY'
import sys
from urllib.parse import quote_plus

print(quote_plus(sys.argv[1]))
PY
}

zoek() {
    shift

    [ "$#" -gt 0 ] ||
        die "Geef zoekwoorden op."

    pakket_aanwezig "$TOR_BROWSER_PACKAGE" ||
        die "Tor Browser is niet geïnstalleerd."

    local gecodeerd
    gecodeerd="$(urlencode "$*")"

    am start \
        -a android.intent.action.VIEW \
        -d "https://duckduckgo.com/?q=$gecodeerd" \
        -p "$TOR_BROWSER_PACKAGE" \
        >/dev/null 2>&1 ||
    die "Zoekopdracht kon niet worden geopend."
}

onion() {
    local adres="${2:-}"

    adres="${adres#http://}"
    adres="${adres#https://}"
    adres="${adres%%/*}"
    adres="${adres,,}"

    printf '%s' "$adres" |
        grep -Eq '^[a-z2-7]{56}\.onion$' ||
        die "Ongeldig modern onion-adres."

    pakket_aanwezig "$TOR_BROWSER_PACKAGE" ||
        die "Tor Browser is niet geïnstalleerd."

    echo "Open alleen adressen die de officiële eigenaar publiceert."

    am start \
        -a android.intent.action.VIEW \
        -d "http://$adres/" \
        -p "$TOR_BROWSER_PACKAGE" \
        >/dev/null 2>&1 ||
    die "Onion-adres kon niet worden geopend."
}

tor_shell() {
    tor_draait || start_expert

    local gebruikersnaam
    gebruikersnaam="$(
        python - <<'PY'
import secrets
print(secrets.token_hex(16))
PY
    )"

    export ALL_PROXY="socks5h://$gebruikersnaam:x@$SOCKS_HOST:$SOCKS_PORT"
    export HTTPS_PROXY="$ALL_PROXY"
    export HTTP_PROXY="$ALL_PROXY"

    export all_proxy="$ALL_PROXY"
    export https_proxy="$ALL_PROXY"
    export http_proxy="$ALL_PROXY"

    export NO_PROXY="127.0.0.1,localhost"
    export no_proxy="$NO_PROXY"

    echo "Nieuwe geïsoleerde Tor-shell gestart."
    echo "Typ exit om terug te keren."

    exec bash
}

run_via_tor() {
    shift

    [ "$#" -gt 0 ] ||
        die "Geen opdracht opgegeven."

    tor_draait || start_expert

    local gebruikersnaam
    gebruikersnaam="$(
        python - <<'PY'
import secrets
print(secrets.token_hex(16))
PY
    )"

    export ALL_PROXY="socks5h://$gebruikersnaam:x@$SOCKS_HOST:$SOCKS_PORT"
    export HTTPS_PROXY="$ALL_PROXY"
    export HTTP_PROXY="$ALL_PROXY"

    export all_proxy="$ALL_PROXY"
    export https_proxy="$ALL_PROXY"
    export http_proxy="$ALL_PROXY"

    export NO_PROXY="127.0.0.1,localhost"
    export no_proxy="$NO_PROXY"

    exec "$@"
}

geschiedenis() {
    if [ -s "$HISTORY" ]; then
        column -t -s $'\t' "$HISTORY" 2>/dev/null ||
            cat "$HISTORY"
    else
        echo "Nog geen resultaten opgeslagen."
    fi
}

vereisten_controleren ||
    die "Benodigde programma's ontbreken."

maak_torrc

case "${1:-help}" in
    start)
        start_expert
        ;;

    stop)
        stop_tor
        green "Tor gestopt."
        ;;

    restart)
        stop_tor
        start_expert
        ;;

    status)
        status
        ;;

    audit)
        audit
        ;;

    vpn)
        vpn_instellingen
        ;;

    dns)
        dns_instellingen
        ;;

    torbrowser)
        tor_browser
        ;;

    zoek)
        zoek "$@"
        ;;

    onion)
        onion "$@"
        ;;

    shell)
        tor_shell
        ;;

    run)
        run_via_tor "$@"
        ;;

    geschiedenis)
        geschiedenis
        ;;

    logs)
        ls -lah "$LOG_DIR"
        ;;

    help|-h|--help)
        cat <<'EOF'
MikisWorkflow Expert

  mikisworkflow-expert audit
  mikisworkflow-expert vpn
  mikisworkflow-expert dns

  mikisworkflow-expert start
  mikisworkflow-expert stop
  mikisworkflow-expert restart
  mikisworkflow-expert status

  mikisworkflow-expert torbrowser
  mikisworkflow-expert zoek <zoekwoorden>
  mikisworkflow-expert onion <adres.onion>

  mikisworkflow-expert shell
  mikisworkflow-expert run <opdracht>

  mikisworkflow-expert geschiedenis
  mikisworkflow-expert logs

Deze workflow:
- beveiligt Termux-verkeer via een geïsoleerde Tor SOCKS-proxy;
- gebruikt Tor Browser voor web- en onion-verkeer;
- configureert Android niet zonder jouw toestemming;
- garandeert geen volledige anonimiteit.
EOF
        ;;

    *)
        die "Onbekende opdracht. Gebruik: mikisworkflow-expert help"
        ;;
esac
