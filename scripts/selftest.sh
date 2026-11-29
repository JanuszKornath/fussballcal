#!/bin/bash
#
# selftest.sh — prüft die OCR-Toolchain, von der SpielplanOffline abhängt,
# die Saisonlogik aus saison.sh und die Auswertung der Fehlversuche am
# Eintrage-Formular aus loginwatch.sh.
#
# Fussball.de verschleiert Datum und Uhrzeit über einen eigenen Webfont: die
# Ziffern stehen als Codepoints aus dem Unicode-Private-Use-Bereich im HTML,
# erst der Font macht daraus lesbare Zahlen. SpielplanOffline lädt deshalb den
# Font, rendert die Codepoints mit ImageMagick zu einem Bild, liest sie per
# tesseract zurück und baut daraus eine Übersetzungstabelle.
#
# Scheitert einer dieser Schritte, bleibt die Verschleierung stehen: Vereine,
# Spielorte und Heim/Auswärts sind im Log korrekt, aber jedes Spiel steht auf
# "0.0.0" ohne Uhrzeit und wird mit "[FEHLER?]" markiert. Dieses Skript zeigt,
# welcher Schritt hakt.
#
# Aufruf:  ./selftest.sh          (nutzt einen Systemfont für den Test)
# Rückgabe: 0 = alles in Ordnung, 1 = mindestens ein Test fehlgeschlagen

set -uo pipefail

# Pfade der Installation, wie deploy.sh sie neben dieses Skript geschrieben hat
# (spo.env) — sonst prüfte der Selbsttest bei einem verschobenen Rollout den
# Standardpfad statt der tatsächlichen Installation. Umgebungsvariablen gehen vor.
SPO_ENV="${SPO_ENV:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/spo.env}"
if [ -r "$SPO_ENV" ]; then
    # shellcheck source=/dev/null  # Pfad steht erst zur Laufzeit fest
    . "$SPO_ENV"
fi

fehler=0
ok()   { printf '  \033[32mOK\033[0m    %s\n' "$*"; }
warn() { printf '  \033[33mHINWEIS\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31mFEHLER\033[0m %s\n' "$*"; fehler=1; }

echo "fussballcal — Selbsttest (OCR-Toolchain, Saisonlogik, Loginwatch)"
echo "------------------------------------------------------------------"

# ------------------------------------------------------------------
# 1. Programme vorhanden?
# ------------------------------------------------------------------
echo "[1] Benötigte Programme"
CONVERT=""
for prog in gawk wget perl iconv; do
    if command -v "$prog" >/dev/null 2>&1; then ok "$prog ($(command -v "$prog"))"
    else bad "$prog fehlt — 'sudo apt install $prog'"; fi
done

# ImageMagick 7 liefert nur noch 'magick', ältere Versionen 'convert'.
if command -v convert >/dev/null 2>&1; then
    CONVERT=$(command -v convert); ok "convert ($CONVERT)"
elif command -v magick >/dev/null 2>&1; then
    CONVERT=$(command -v magick)
    warn "nur 'magick' gefunden (ImageMagick 7), kein 'convert'."
    warn "In mysetup.sh CONVERT=$CONVERT setzen, sonst bricht SpielplanOffline ab."
else
    bad "ImageMagick fehlt — 'sudo apt install imagemagick'"
fi

if command -v tesseract >/dev/null 2>&1; then
    ok "tesseract ($(tesseract --version 2>&1 | head -1))"
    if tesseract --list-langs 2>/dev/null | grep -qx deu; then
        ok "Sprachpaket 'deu' vorhanden"
    else
        bad "Sprachpaket 'deu' fehlt — 'sudo apt install tesseract-ocr-deu'"
    fi
else
    bad "tesseract fehlt — 'sudo apt install tesseract-ocr tesseract-ocr-deu'"
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# ------------------------------------------------------------------
# 2. Saisonlogik
# ------------------------------------------------------------------
# Braucht kein fussball.de und keine OCR: geprüft wird gegen synthetische
# ICS-Dateien, wie sie SpielplanOffline erzeugt. Der Punkt ist die
# Unterscheidung, die es vorher nicht gab — "leer, weil die Saison zu Ende ist"
# gegen "leer, weil die Toolchain kaputt ist".
echo
echo "[2] Saisonlogik (scripts/saison.sh)"
SAISON_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/saison.sh"
if [ ! -r "$SAISON_LIB" ]; then
    bad "saison.sh nicht gefunden neben $0 — update_all.sh bricht damit ab."
else
    # shellcheck source=/dev/null  # Pfad steht erst zur Laufzeit fest
    . "$SAISON_LIB"

    pruef() { # pruef <beschreibung> <erwartet> <ist>
        if [ "$2" = "$3" ]; then ok "$1"
        else bad "$1 (erwartet '$2', ist '$3')"; fi
    }

    # Bausteine für eine ICS wie aus fussball2csv.awk. Der Zeitzonenblock im
    # Kopf enthält selbst eine DTSTART-Zeile — die darf nicht als Spiel zählen.
    mach_ics() {
        local f="$1" d; shift
        printf 'BEGIN:VCALENDAR\nVERSION:2.0\nBEGIN:VTIMEZONE\nTZID:Europe/Berlin\nDTSTART:19810329T020000\nEND:VTIMEZONE\n' >"$f"
        for d in "$@"; do
            printf '\nBEGIN:VEVENT\nUID:ID%s@SpielplanOffline\nDTSTART;TZID=Europe/Berlin:%sT153000\nDTEND;TZID=Europe/Berlin:%sT172000\nSUMMARY:A - B\nEND:VEVENT\n' "$d" "$d" "$d" >>"$f"
        done
        printf '\nEND:VCALENDAR\n' >>"$f"
    }

    URL2526='https://www.fussball.de/mannschaft/x/-/saison/2526/team-id/011MI#!/'

    # -- Fenster aus der URL
    if saison_aus_url "$URL2526"; then
        pruef "Saison aus der URL gelesen" "2526" "$SAISON"
        pruef "Fenster beginnt vor der Spielzeit" "2025-06-01" "$FENSTER_START"
        pruef "Fenster endet nach der Spielzeit" "2026-07-31" "$FENSTER_ENDE"
    else
        bad "saison_aus_url erkennt '.../saison/2526/...' nicht"
    fi
    if saison_aus_url 'https://www.fussball.de/verein/sv-beispiel/-/id/00ES1234'; then
        bad "Vereinslink liefert eine Saison, obwohl er nicht saisongebunden ist"
    else
        ok "Vereinslink liefert keine Saison (bleibt beim rollierenden Fenster)"
    fi

    # -- Statusermittlung
    status_fuer() { # status_fuer <heute> <spieldatum...>
        local heute="$1"; shift
        saison_aus_url "$URL2526" >/dev/null
        mach_ics "$TMP/saison.ics" "$@"
        ics_kennzahlen "$TMP/saison.ics" "$heute"
        saison_status "$heute"
        echo "$STATUS"
    }
    pruef "Spiel steht noch an"            "LAUFEND"                    "$(status_fuer 20260301 20260210 20260405)"
    pruef "Winterpause ist kein Saisonende" "LAUFEND"                   "$(status_fuer 20260105 20251220 20260210)"
    pruef "letztes Spiel innerhalb der Karenz" "LAUFEND"                "$(status_fuer 20260615 20260601)"
    pruef "letztes Spiel lange her"        "SAISONENDE_VERMUTLICH"      "$(status_fuer 20260711 20260601)"
    pruef "Saisonfenster abgelaufen"       "KEINE_SPIELE_MEHR_ERWARTET" "$(status_fuer 20270105 20260601)"
    pruef "leer am Saisonanfang"           "VORSAISON"                  "$(status_fuer 20250715)"
    pruef "leer mitten in der Saison"      "LEER_UNERWARTET"            "$(status_fuer 20260301)"

    # -- Hinweis-Termin
    saison_aus_url "$URL2526" >/dev/null
    mach_ics "$TMP/hinweis.ics" 20260510 20260601
    ics_kennzahlen "$TMP/hinweis.ics" 20260711
    ergaenze_saisonhinweis "$TMP/hinweis.ics" "tsv_test"
    pruef "Hinweis-Termin angehängt" "3" "$(grep -c '^BEGIN:VEVENT' "$TMP/hinweis.ics")"
    pruef "Kalender bleibt genau einmal geschlossen" "1" "$(grep -c '^END:VCALENDAR$' "$TMP/hinweis.ics")"
    pruef "END:VCALENDAR steht am Ende" "END:VCALENDAR" "$(tail -1 "$TMP/hinweis.ics")"
    pruef "Hinweis liegt nach dem letzten Spiel" "DTSTART;VALUE=DATE:20260602" \
          "$(grep '^DTSTART;VALUE=DATE:' "$TMP/hinweis.ics")"
    pruef "UID ist stabil (kein Duplikat in der App)" "UID:saisonende-tsv_test-2526@fussballcal" \
          "$(grep '^UID:saisonende' "$TMP/hinweis.ics")"
    if command -v iconv >/dev/null 2>&1; then
        if iconv -f UTF-8 -t UTF-8 "$TMP/hinweis.ics" >/dev/null 2>&1; then
            ok "Ausgabe ist gültiges UTF-8"
        else
            bad "Hinweis-Termin macht die Datei zu ungültigem UTF-8"
        fi
    fi

    # Ohne Saison in der URL gibt es keinen Hinweis-Termin. Der Fall ist der
    # Vereinslink in der Sommerpause: rollierendes Fenster wie in update_all.sh
    # (Ende immer in der Zukunft), letztes Spiel länger als die Karenz her, die
    # neuen Ansetzungen noch nicht veröffentlicht. Der Status ist dann
    # SAISONENDE_VERMUTLICH, aber "neuen Kalender abonnieren" wäre falsch – der
    # Kalender läuft von selbst in die neue Saison weiter.
    saison_aus_url 'https://www.fussball.de/verein/sv-beispiel/-/id/00ES1234' >/dev/null || true
    FENSTER_START="$(date -d '20260711 -2 months' +%F)"
    FENSTER_ENDE="$(date -d '20260711 +12 months' +%F)"
    mach_ics "$TMP/verein.ics" 20260510 20260601
    ics_kennzahlen "$TMP/verein.ics" 20260711
    saison_status 20260711
    pruef "Vereinslink in der Sommerpause: Status" "SAISONENDE_VERMUTLICH" "$STATUS"
    cp "$TMP/verein.ics" "$TMP/verein.vorher"
    if ergaenze_saisonhinweis "$TMP/verein.ics" "sv_beispiel"; then
        bad "Vereinslink bekommt einen Hinweis-Termin, obwohl er nicht saisongebunden ist"
    else
        ok "Vereinslink bekommt keinen Hinweis-Termin (nicht saisongebunden)"
    fi
    if cmp -s "$TMP/verein.ics" "$TMP/verein.vorher"; then
        ok "Kalender des Vereinslinks bleibt unverändert"
    else
        bad "Kalender des Vereinslinks wurde verändert"
    fi

    # -- Laufende Spielnummer aus der DESCRIPTION entfernen
    printf 'DESCRIPTION:Kreisliga Musterkreis/Herren, 7. Spiel - Nr. 012345678, importiert mit SpielplanOffline(HF) \n' \
        >"$TMP/nummer.ics"
    entferne_laufende_nummer "$TMP/nummer.ics"
    pruef "Laufende Spielnummer aus DESCRIPTION entfernt" \
          "DESCRIPTION:Kreisliga Musterkreis/Herren, Nr. 012345678, importiert mit SpielplanOffline(HF) " \
          "$(cat "$TMP/nummer.ics")"

    # -- Abgeschlossene Saisons ruhen lassen
    #
    # Geprüft wird die Entscheidung, nicht der Abruf: archiv_ruht() bekommt eine
    # bestehende ICS und eine Statusdatei und sagt, ob der Update-Lauf die Zeile
    # auslassen darf. Fenster der Saison 25/26 ist 2025-06-01 .. 2026-07-31.
    ruht() { # ruht <heute> <geprueft|-> <spieldatum...>
        local heute="$1" geprueft="$2"; shift 2
        saison_aus_url "$URL2526" >/dev/null
        mach_ics "$TMP/archiv.ics" "$@"
        rm -f "$TMP/archiv.state"
        [ "$geprueft" = "-" ] || printf 'status=KEINE_SPIELE_MEHR_ERWARTET\ngeprueft=%s\n' \
            "$geprueft" >"$TMP/archiv.state"
        if archiv_ruht "$TMP/archiv.ics" "$TMP/archiv.state" "$heute"; then echo ja; else echo nein; fi
    }
    pruef "laufende Saison wird abgefragt" "nein" \
          "$(ruht 20260301 2026-03-01T06:00:00+01:00 20260210 20260405)"
    pruef "abgeschlossene Saison ruht"     "ja" \
          "$(ruht 20260901 2026-08-27T06:00:00+02:00 20260601)"
    pruef "nach der Frist wird nachgefasst" "nein" \
          "$(ruht 20260901 2026-07-23T06:00:00+02:00 20260601)"
    pruef "ohne Statusdatei wird abgefragt" "nein" \
          "$(ruht 20260901 - 20260601)"
    pruef "unlesbarer Zeitstempel wird abgefragt" "nein" \
          "$(ruht 20260901 irgendwann 20260601)"

    # Die veröffentlichte Datei eines beendeten Kalenders enthält den
    # Hinweis-Termin. Der zählt mit und verschiebt LETZTES_SPIEL um einen Tag –
    # die Entscheidung muss trotzdem stehen (siehe archiv_ruht()).
    saison_aus_url "$URL2526" >/dev/null
    mach_ics "$TMP/archiv.ics" 20260601
    ics_kennzahlen "$TMP/archiv.ics" 20260901
    ergaenze_saisonhinweis "$TMP/archiv.ics" "tsv_test"
    printf 'status=KEINE_SPIELE_MEHR_ERWARTET\ngeprueft=2026-08-27T06:00:00+02:00\n' \
        >"$TMP/archiv.state"
    if archiv_ruht "$TMP/archiv.ics" "$TMP/archiv.state" 20260901; then
        ok "angehängter Hinweis-Termin ändert die Entscheidung nicht"
    else
        bad "angehängter Hinweis-Termin lässt den Kalender wieder abfragen"
    fi

    # Ein Vereinslink ist nicht saisongebunden – für den gibt es kein
    # Fensterende und damit nie ein Archiv.
    saison_aus_url 'https://www.fussball.de/verein/sv-beispiel/-/id/00ES1234' >/dev/null || true
    mach_ics "$TMP/archiv.ics" 20260601
    printf 'geprueft=2026-08-27T06:00:00+02:00\n' >"$TMP/archiv.state"
    if archiv_ruht "$TMP/archiv.ics" "$TMP/archiv.state" 20260901; then
        bad "Vereinslink ruht, obwohl er nicht saisongebunden ist"
    else
        ok "Vereinslink ruht nie (nicht saisongebunden)"
    fi

    # Ohne bestehende Datei gibt es nichts zu bewahren.
    saison_aus_url "$URL2526" >/dev/null
    rm -f "$TMP/fehlt.ics"
    if archiv_ruht "$TMP/fehlt.ics" "$TMP/archiv.state" 20260901; then
        bad "fehlende ICS ruht, statt den Kalender zu erzeugen"
    else
        ok "fehlende ICS wird abgefragt"
    fi

    # Der Pandemie-Fall: wird SPO_SAISON_NACHLAUF erhöht, weil ein Verband die
    # Spielzeit streckt, rückt das Fensterende nach hinten. Der Kalender muss
    # dann von selbst wieder abgefragt werden – ohne dass jemand die
    # Statusdateien anfasst. Das ist der Grund, aus dem archiv_ruht() die
    # Entscheidung neu berechnet, statt 'status=' aus der .state zu glauben.
    SAISON_NACHLAUF_ALT="$SAISON_NACHLAUF"
    SAISON_NACHLAUF="12 months"
    saison_aus_url "$URL2526" >/dev/null
    mach_ics "$TMP/archiv.ics" 20260601
    printf 'status=KEINE_SPIELE_MEHR_ERWARTET\ngeprueft=2026-08-27T06:00:00+02:00\n' \
        >"$TMP/archiv.state"
    if archiv_ruht "$TMP/archiv.ics" "$TMP/archiv.state" 20260901; then
        bad "gestrecktes Saisonfenster weckt den Kalender nicht wieder auf"
    else
        ok "gestrecktes Saisonfenster weckt den Kalender wieder auf"
    fi
    SAISON_NACHLAUF="$SAISON_NACHLAUF_ALT"

    # Der README erlaubt beim Saisonwechsel auch, in teams.txt nur die URL der
    # bestehenden Zeile auf die neue Saison umzuschreiben. Dann liegt dort noch
    # die abgeschlossene Datei der alten Saison mit frischem 'geprueft' — ruhte
    # die 30 Tage, stünde der Kalender ausgerechnet zum Saisonstart still. Das
    # Fenster kommt aber aus der AKTUELLEN URL, und das der neuen Saison läuft.
    saison_aus_url "$URL2526" >/dev/null
    mach_ics "$TMP/archiv.ics" 20260601
    ics_kennzahlen "$TMP/archiv.ics" 20260915
    ergaenze_saisonhinweis "$TMP/archiv.ics" "tsv_test"
    printf 'geprueft=2026-09-10T06:00:00+02:00\n' >"$TMP/archiv.state"
    saison_aus_url 'https://www.fussball.de/mannschaft/x/-/saison/2627/team-id/011MJ#!/' >/dev/null
    if archiv_ruht "$TMP/archiv.ics" "$TMP/archiv.state" 20260915; then
        bad "auf die neue Saison umgeschriebene URL bleibt im Archiv stehen"
    else
        ok "auf die neue Saison umgeschriebene URL wird sofort abgefragt"
    fi

    unset -f pruef mach_ics status_fuer ruht
fi

# ------------------------------------------------------------------
# 3. Auswertung der Fehlversuche am Formular
# ------------------------------------------------------------------
# Ebenfalls ohne fussball.de und ohne OCR: geprüft wird gegen synthetische
# nginx-Logzeilen. Der Punkt sind die beiden Verwechslungen, die den Bericht
# wertlos machen würden — die 401-Zeile jedes ganz normalen Seitenaufrufs als
# Angriff zu zählen, und Fehlversuche fremder vhosts derselben nginx-Instanz
# mitzuzählen.
echo
echo "[3] Fehlversuche am Formular (scripts/loginwatch.sh)"
LOGINWATCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/loginwatch.sh"
if [ ! -x "$LOGINWATCH" ]; then
    warn "loginwatch.sh nicht gefunden neben $0 — Auswertung nicht geprüft."
else
    zeile() { # zeile <anzahl> <text-mit-client>
        local i
        for ((i = 0; i < $1; i++)); do
            printf '2026/03/01 12:00:%02d [error] 1#1: *%d %s\n' $((i % 60)) "$i" "$2"
        done
    }
    REQ='request: "GET /add_team.php HTTP/1.1", host: "x"'
    {
        zeile 30 "limiting requests, excess: 5.700 by zone \"fussballcal_login\", client: 203.0.113.7, server: _, $REQ"
        zeile 14 "user \"admin\": password mismatch, client: 203.0.113.8, server: _, $REQ"
        zeile  4 "user \"neu\" was not found in \"/etc/nginx/fussballcal.htpasswd\", client: 203.0.113.8, server: _, $REQ"
        # Muss ignoriert werden: die 401-Antwort, mit der jeder Login beginnt.
        zeile 99 "no user/password was provided for basic authentication, client: 198.51.100.1, server: _, $REQ"
        # Muss ignoriert werden: anderer vhost, andere Rate-Limit-Zone.
        zeile 99 'user "bob": password mismatch, client: 198.51.100.2, server: intern, request: "GET /webmail/ HTTP/1.1"'
        zeile 99 'limiting requests, excess: 1.000 by zone "andere", client: 198.51.100.3, server: _, request: "GET /x HTTP/1.1"'
    } >"$TMP/error.log"

    bericht="$(LOGINWATCH_LOG="$TMP/error.log" LOGINWATCH_STATE="$TMP/loginwatch.state" \
               "$LOGINWATCH" --dry-run 2>&1)" || true

    zeilen_fuer() { printf '%s\n' "$bericht" | awk -v ip="$1" '$1 == ip { print $2, $3 }'; }
    if [ "$(zeilen_fuer 203.0.113.7)" = "30 0" ]; then
        ok "Blocks aus der Rate-Limit-Zone werden gezählt (30)"
    else
        bad "Blocks falsch gezählt: '$(zeilen_fuer 203.0.113.7)' statt '30 0'"
    fi
    if [ "$(zeilen_fuer 203.0.113.8)" = "0 18" ]; then
        ok "Fehllogins werden gezählt (14 x falsches Passwort + 4 x unbekannter Benutzer)"
    else
        bad "Fehllogins falsch gezählt: '$(zeilen_fuer 203.0.113.8)' statt '0 18'"
    fi
    for ip in 198.51.100.1 198.51.100.2 198.51.100.3; do
        case "$ip" in
            *.1) was="die 401-Antwort jedes normalen Aufrufs" ;;
            *.2) was="Fehllogins eines fremden vhosts" ;;
            *)   was="eine fremde Rate-Limit-Zone" ;;
        esac
        if [ -z "$(zeilen_fuer "$ip")" ]; then
            ok "ignoriert: $was"
        else
            bad "$was wird mitgezählt ($ip) — der Bericht meldete damit Fehlalarme."
        fi
    done
    # Der Probelauf darf den Zustand nicht anfassen (sonst verschöbe ein
    # Selbsttest die Leseposition des Cron-Jobs).
    if [ -e "$TMP/loginwatch.state" ]; then
        bad "--dry-run hat eine Zustandsdatei geschrieben — das verschiebt den Cron-Job."
    else
        ok "--dry-run lässt den Zustand des Cron-Jobs unberührt"
    fi
    unset -f zeile zeilen_fuer
fi

# Die folgenden Abschnitte brauchen ImageMagick. Saisonlogik und Auswertung
# oben liefen schon durch, deshalb hier mit dem bisherigen Ergebnis aussteigen
# statt hart mit 1 — sonst verdeckte ein fehlendes ImageMagick, ob sie in
# Ordnung waren.
[ -n "$CONVERT" ] || { echo; echo "Ohne ImageMagick sind keine weiteren Tests möglich."; exit "$fehler"; }

PROBE="30.08.2026"
printf '%s\n%s\n%s\n' "$PROBE" "$PROBE" "$PROBE" > "$TMP/text.txt"

# Irgendeinen TrueType-Font zum Testen suchen (im Echtbetrieb kommt der Font
# von fussball.de).
FONT=$(fc-list -f '%{file}\n' 2>/dev/null | grep -i '\.ttf$' | sort | head -1)
[ -n "$FONT" ] || FONT=$(find /usr/share/fonts -name '*.ttf' 2>/dev/null | sort | head -1)

# ------------------------------------------------------------------
# 4. ImageMagick-Sicherheitsrichtlinie
# ------------------------------------------------------------------
echo
echo "[4] ImageMagick-Sicherheitsrichtlinie (policy.xml)"
if [ -z "$FONT" ]; then
    warn "kein TrueType-Font zum Testen gefunden — 'sudo apt install fonts-dejavu-core'"
else
    if "$CONVERT" -background white -fill black -font "$FONT" -pointsize 40 \
         label:@"$TMP/text.txt" "$TMP/at.png" >/dev/null 2>&1; then
        ok "'label:@datei' ist erlaubt"
    else
        warn "'label:@datei' ist durch policy.xml gesperrt (Standard unter Debian/Ubuntu:"
        warn "  <policy domain=\"path\" rights=\"none\" pattern=\"@*\"/>)."
        warn "Das ist in Ordnung — der gepatchte runscript.awk übergibt den Text direkt."
        warn "Achtung: Nach einem Update von vendor/SpielplanOffline muss der Patch"
        warn "erneut angewendet werden, sonst fehlen wieder alle Datums-/Zeitangaben."
    fi

    if "$CONVERT" -background white -fill black -font "$FONT" -pointsize 40 \
         -kerning 9 -interword-spacing 27 \
         label:"$(cat "$TMP/text.txt")" "$TMP/direkt.png" >/dev/null 2>&1 \
       && [ -s "$TMP/direkt.png" ]; then
        ok "Textrendering wie im gepatchten runscript.awk funktioniert"
    else
        bad "ImageMagick kann keinen Text rendern — ohne Bild gibt es keine OCR."
    fi
fi

# ------------------------------------------------------------------
# 5. OCR-Durchstich
# ------------------------------------------------------------------
echo
echo "[5] OCR-Durchstich (Text -> Bild -> Text)"
if [ -s "$TMP/direkt.png" ] && command -v tesseract >/dev/null 2>&1; then
    tesseract "$TMP/direkt.png" "$TMP/ocr" -l deu --psm 6 >/dev/null 2>&1
    if [ -s "$TMP/ocr.txt" ] && grep -q "$PROBE" "$TMP/ocr.txt"; then
        ok "'$PROBE' wurde korrekt zurückgelesen"
    else
        bad "OCR liefert nicht den erwarteten Text. Gelesen: $(tr '\n' ' ' < "$TMP/ocr.txt" 2>/dev/null)"
    fi
else
    bad "kein Testbild vorhanden — OCR-Durchstich übersprungen"
fi

# ------------------------------------------------------------------
# 6. Lokale Patches im vendorten Tool
# ------------------------------------------------------------------
echo
echo "[6] Lokale Patches in SpielplanOffline"
TOOL_DIR="${SPO_TOOL_DIR:-/srv/spielplanoffline/SpielplanOffline}"
if [ -d "$TOOL_DIR" ]; then
    # shellcheck disable=SC2016  # das Suchmuster soll wörtlich stehen bleiben
    if grep -q 'label:\\"\$(cat ' "$TOOL_DIR/runscript.awk" 2>/dev/null; then
        ok "runscript.awk: Patch für die ImageMagick-Richtlinie ist aktiv"
    else
        bad "runscript.awk in $TOOL_DIR ist ungepatcht (nutzt noch 'label:@datei')."
    fi
    if grep -q 'halbiere die Seitenlaenge' "$TOOL_DIR/runscript.awk" 2>/dev/null; then
        ok "runscript.awk: Patch für die selbstregelnde Seitenlänge ist aktiv"
    else
        bad "runscript.awk in $TOOL_DIR hat keine selbstregelnde Seitenlänge — bei großen"
        bad "Spielplänen scheitert ImageMagick mit 'width or height exceeds limit'."
    fi
    if grep -q ">:utf8" "$TOOL_DIR/iconv.perl" 2>/dev/null; then
        ok "iconv.perl: Patch für UTF-8-Ausgabe ist aktiv"
    else
        bad "iconv.perl in $TOOL_DIR ist ungepatcht — Umlaute landen als Latin-1 in der .ics."
    fi
    # Ergebnis nur nach Anpfiff: fussball.de füllt auch bei kommenden Spielen
    # die Ergebnisfelder mit Platzhalter-Zeichen, die OCR macht daraus mal
    # Ziffern, mal nichts. Ohne den Patch flackert der Titel, und jeder Wechsel
    # ist für Kalender-Apps eine Terminänderung (mit Mail an Abonnenten).
    if grep -q 'Ergebnis nur nach Anpfiff' "$TOOL_DIR/fussball2csv.awk" 2>/dev/null; then
        ok "fussball2csv.awk: Patch 'Ergebnis nur nach Anpfiff' ist vorhanden"
        if command -v gawk >/dev/null 2>&1; then
            f2c_tmp=$(mktemp -d)
            f2c_spiel() {  # Datum Zeit links rechts
                printf '<tr class="row-headline visible-small">\n<td colspan="7">Sonntag, %s - %s Uhr | Herren | Liga</td></tr>\n' "$1" "$2"
                printf '<tr><td class="column-club"><div class="club-name">\nA-Stadt\n</div></td>\n'
                printf '<td class="column-club"><div class="club-name">\nTitelverein\n</div></td>\n'
                printf '<td class="column-score">\n<a href="https://www.fussball.de/spiel/x/-/spiel/ABCD"><span class="score-left">%s</span><span class="colon">:</span><span class="score-right">%s</span></a>\n</td></tr>\n' "$3" "$4"
            }
            {
                echo '<html><head><title>Titelverein Titelverein - FUSSBALL.DE</title></head><body><table><tbody>'
                f2c_spiel 06.09.2026 15:00 2 1                      # gespielt
                f2c_spiel 13.09.2026 15:00 3 '&#xE651;'             # halb entschlüsselt
                f2c_spiel 04.10.2026 15:00 0 3                      # Zukunft, OCR-Phantom
                f2c_spiel 11.10.2026 15:00 '&#xE65D;' '&#xE669;'    # Zukunft, Platzhalter
                echo '</tbody></table></body></html>'
            } > "$f2c_tmp/spielplan.html"
            ( cd "$TOOL_DIR" && gawk -f fussball2csv.awk -v csvfile="$f2c_tmp/out.ics" \
                  -v style=ICS -v Heute=202609291200 "$f2c_tmp/spielplan.html" ) >/dev/null 2>&1
            f2c_ist=$(grep '^SUMMARY:' "$f2c_tmp/out.ics" 2>/dev/null | grep -o '([0-9?]:[0-9?])' | tr '\n' ' ')
            f2c_soll='(2:1) (?:?) (?:?) (?:?) '
            if [ "$f2c_ist" = "$f2c_soll" ]; then
                ok "fussball2csv.awk: Ergebnisse nur bei gespielten Partien, sonst (?:?)"
            else
                bad "fussball2csv.awk: Ergebnisse im Titel falsch — erwartet '$f2c_soll', erhalten '$f2c_ist'"
            fi
            # Ausgefallene Spiele: fussball.de schreibt "Ausfall" in die
            # Ergebnisspalte. Ohne Patch 5 blieb so ein Spiel als normaler
            # Termin stehen; erwartet wird das "ABGESAGT! " im Titel.
            {
                echo '<html><head><title>Titelverein Titelverein - FUSSBALL.DE</title></head><body><table><tbody>'
                f2c_spiel 06.09.2026 15:00 2 1
                printf '<tr class="row-headline visible-small">\n<td colspan="7">Sonntag, 13.09.2026 - 15:00 Uhr | Herren | Liga</td></tr>\n'
                printf '<tr><td class="column-club"><div class="club-name">\nA-Stadt\n</div></td>\n'
                printf '<td class="column-club"><div class="club-name">\nTitelverein\n</div></td>\n'
                printf '<td class="column-score">\n<a href="https://www.fussball.de/spiel/x/-/spiel/EFGH"><span class="info-text">Ausfall</span></a>\n</td></tr>\n'
                printf '<tr class="row-headline visible-small">\n<td colspan="7">Sonntag, 20.09.2026 - 15:00 Uhr | Herren | Liga</td></tr>\n'
                printf '<tr><td class="column-club"><div class="club-name">\nAusfallhausen\n</div></td>\n'
                printf '<td class="column-club"><div class="club-name">\nTitelverein\n</div></td>\n'
                printf '<td class="column-score">\n<a href="https://www.fussball.de/spiel/x/-/spiel/IJKL">\nAusfall\n</a>\n</td></tr>\n'
                f2c_spiel 27.09.2026 15:00 1 1
                echo '</tbody></table></body></html>'
            } > "$f2c_tmp/ausfall.html"
            rm -f "$f2c_tmp/out.ics"
            ( cd "$TOOL_DIR" && gawk -f fussball2csv.awk -v csvfile="$f2c_tmp/out.ics" \
                  -v style=ICS -v Heute=202609291200 "$f2c_tmp/ausfall.html" ) >/dev/null 2>&1
            f2c_ist=$(grep '^SUMMARY:' "$f2c_tmp/out.ics" 2>/dev/null \
                | sed 's/^SUMMARY:\(ABGESAGT! \)\{0,1\}.*/[\1]/' | tr '\n' ' ')
            f2c_soll='[] [ABGESAGT! ] [ABGESAGT! ] [] '
            if [ "$f2c_ist" = "$f2c_soll" ]; then
                ok "fussball2csv.awk: ausgefallene Spiele ('Ausfall') werden als ABGESAGT markiert"
            else
                bad "fussball2csv.awk: 'Ausfall' nicht erkannt — erwartet '$f2c_soll', erhalten '$f2c_ist'"
            fi
            rm -rf "$f2c_tmp"
        else
            warn "gawk fehlt — Funktionstest für 'Ergebnis nur nach Anpfiff' übersprungen."
        fi
    else
        bad "fussball2csv.awk in $TOOL_DIR ist ungepatcht — Platzhalter bei kommenden"
        bad "Spielen werden zu Phantom-Ergebnissen, der Titel flackert von Lauf zu Lauf."
    fi
else
    warn "$TOOL_DIR nicht gefunden (kein installiertes Tool geprüft)."
    warn "Pfad ggf. per SPO_TOOL_DIR setzen."
fi

echo "------------------------------------------------------------------"
if [ "$fehler" -eq 0 ]; then
    echo "Ergebnis: Toolchain in Ordnung."
else
    echo "Ergebnis: Es gibt Probleme (siehe FEHLER oben)."
fi
exit "$fehler"
