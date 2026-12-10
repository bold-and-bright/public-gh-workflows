#!/usr/bin/env bash
#
# Meldet nach einem erfolgreichen Production-Deploy an Boldspace, was an
# diesem Projekt gepflegt wurde — damit im Wartungsprotokoll des Kunden steht,
# was wir getan haben (Repo boldspace, docs/maintenance/README.md, Abschnitt
# "Eingang fuer Pipelines").
#
# Warum es diesen Schritt gibt: Updates laufen in unseren Projekten weitgehend
# automatisch durch (Dependabot bzw. Update-Workflow -> CI -> Deploy).
# Boldspace erfuhr davon nichts, und damit konnte auch der Schalter
# "Routine-Patches automatisch veroeffentlichen" nichts tun: das Protokoll
# blieb leer, obwohl laufend gepflegt wurde.
#
# Zwei Dinge gehen hier raus:
#
#   1. PUT  /api/v1/maintenance/stack   — der Stand (z. B. kirby, symfony,
#      php). Immer, auch wenn sich nichts geaendert hat: das Inventar markiert
#      alles aelter als 90 Tage als veraltet, und genau daraus entsteht die
#      Zielgruppe eines Sicherheitshinweises. Ein Deploy ist der
#      zuverlaessigste Moment, an dem wir diesen Stand kennen.
#   2. POST /api/v1/maintenance/events  — ein Ereignis je Anlass, aber nur
#      wenn sich wirklich eine Version geaendert hat.
#
# Grundsaetze, die den Code erklaeren:
#
#   • Der Deploy darf hieran NIE scheitern. Das Skript endet immer mit 0 und
#     meldet Probleme als ::warning::. Eine fehlende Wartungsmeldung ist ein
#     Schoenheitsfehler, ein roter Deploy ist ein Betriebsproblem.
#   • Der Titel geht bei eingeschaltetem Auto-Publish UNVERAENDERT an
#     Kund:innen. Deshalb formuliert dieses Skript die Titel selbst und
#     uebernimmt nie einen Commit- oder PR-Titel: "bump glob from 11.0.0 to
#     15.0.0" ist kein Satz, den man einem Kunden schickt.
#   • Mehrere Pakete in einem Lauf ergeben EIN Ereignis. Ein Ereignis je Paket
#     wuerde Kund:innen fuenf Benachrichtigungen fuer einen Dienstagvormittag
#     schicken.
#   • `source_ref` haengt an der deployten Version, nicht an der Run-ID: ein
#     Re-Deploy derselben Version ist derselbe Vorgang und soll ueber die
#     Idempotenz des Eingangs auf dasselbe Ereignis treffen (200 statt 201).
#
# Aufruf (alles ueber Umgebungsvariablen, nichts als Argument) — in der Regel
# ueber die Action, die daneben liegt:
#
#   BOLDSPACE_URL=https://app.example.tld \
#   BOLDSPACE_WORKER_TOKEN=... \
#   DEPLOY_VERSION=v1.4.0 \
#   PUBLIC_URL=https://www.example.tld \
#   SUBJECT="Ihrer Website" \
#   LABEL="" \
#   report-maintenance.sh
#
# Der Token steht nur in der Umgebung und wird curl ueber eine temporaere
# --config-Datei uebergeben — nicht als Argument, damit er nicht in der
# Prozessliste steht, und nirgends im Log.

# Bewusst kein `set -e`: ein fehlgeschlagenes curl, ein fehlendes jq, ein
# kaputtes Lockfile — nichts davon darf das Skript (und damit den Deploy-Step)
# abbrechen. Gemeldet wird, was geht; der Rest wird zur Warnung.
set -uo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$ROOT" || exit 0

BOLDSPACE_URL="${BOLDSPACE_URL:-}"
BOLDSPACE_WORKER_TOKEN="${BOLDSPACE_WORKER_TOKEN:-}"
DEPLOY_VERSION="${DEPLOY_VERSION:-}"
PUBLIC_URL="${PUBLIC_URL:-}"
REPO_SLUG="${GITHUB_REPOSITORY:-}"
RUN_URL="${RUN_URL:-}"
# Wie der Kunde das Ding nennt, im Genitiv — es steht so in der
# Zusammenfassung: "die technischen Bausteine <SUBJECT>".
SUBJECT="${SUBJECT:-Ihrer Website}"
# Kurzes Kennzeichen vor dem Titel, wenn mehrere Repositories in dasselbe
# Boldspace-Projekt melden ("App", "Backend"). Sonst leer.
LABEL="${LABEL:-}"

note() { printf '::notice::%s\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }

# ── Konfiguration ─────────────────────────────────────────────────────────
# Fehlt sie, ist das kein Fehler, sondern "noch nicht eingerichtet". Die
# Meldung nennt die Secrets, damit niemand danach suchen muss.
if [ -z "$BOLDSPACE_URL" ] || [ -z "$BOLDSPACE_WORKER_TOKEN" ]; then
  note "Boldspace-Meldung uebersprungen: BOLDSPACE_URL und/oder BOLDSPACE_WORKER_TOKEN sind nicht gesetzt (siehe README der Action)."
  exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
  warn "jq fehlt – die Boldspace-Meldung wird uebersprungen."
  exit 0
fi

BOLDSPACE_URL="${BOLDSPACE_URL%/}"
PUBLIC_URL="${PUBLIC_URL%/}"
TITLE_PREFIX=""
[ -n "$LABEL" ] && TITLE_PREFIX="${LABEL} – "

# ── curl mit Token, ohne Token im Log ─────────────────────────────────────
CURL_CONFIG="$(mktemp)"
chmod 600 "$CURL_CONFIG"
trap 'rm -f "$CURL_CONFIG"' EXIT
printf 'header = "Authorization: Bearer %s"\n' "$BOLDSPACE_WORKER_TOKEN" > "$CURL_CONFIG"

# send METHOD PATH PAYLOAD  → gibt "HTTP-Code<TAB>Body" aus (Body einzeilig).
send() {
  local method="$1" path="$2" payload="$3" out code body
  out="$(curl -sS --no-progress-meter -X "$method" \
          -K "$CURL_CONFIG" \
          -H 'Content-Type: application/json' \
          -H 'Accept: application/json' \
          --max-time 30 --retry 2 --retry-delay 5 \
          --data-binary "$payload" \
          -w '\n%{http_code}' \
          "${BOLDSPACE_URL}${path}" 2>&1)"
  code="$(printf '%s' "$out" | tail -n1)"
  body="$(printf '%s' "$out" | sed '$d' | tr -d '\n')"
  printf '%s\t%s\n' "$code" "$body"
}

# ── Projektzuordnung ──────────────────────────────────────────────────────
# Boldspace findet das Projekt selbst: ueber das Repository oder ueber die
# Live-Adresse (beides steht in den Automatisierungs-Einstellungen des
# Projekts). Keine hartkodierte Projekt-ID — die waere in einer geteilten
# Action auch gar nicht moeglich, und ein Projekt kann mehrere Repositories
# fuehren (ein Boldspace-Projekt fuer App-Frontend und Backend).
#
# Der Eingang wertet `repo` und `production_url` nicht gleichzeitig aus: ist
# `repo` gesetzt, zaehlt nur das. Darum zwei Versuche statt eines Requests mit
# beiden Angaben — sonst bliebe ein Projekt, bei dem nur die Live-Adresse
# hinterlegt ist, dauerhaft unerreichbar.
project_hints() {
  if [ -n "$REPO_SLUG" ]; then printf 'repo\t%s\n' "$REPO_SLUG"; fi
  if [ -n "$PUBLIC_URL" ]; then printf 'production_url\t%s\n' "$PUBLIC_URL"; fi
}

if [ -z "$(project_hints)" ]; then
  warn "Weder GITHUB_REPOSITORY noch PUBLIC_URL bekannt – ohne eine der beiden Angaben kann Boldspace das Projekt nicht zuordnen."
  exit 0
fi

# post_with_project PATH PAYLOAD_WITHOUT_PROJECT LABEL
# Versucht die Zuordnungen der Reihe nach. 422 heisst "passt nicht" und ist
# der einzige Fall, in dem die naechste Angabe probiert wird; alles andere
# (201, 200, 401, 503) ist eine Antwort und beendet den Versuch.
post_with_project() {
  local path="$1" payload="$2" label="$3" key value full result code body
  while IFS=$'\t' read -r key value; do
    [ -n "$key" ] || continue
    full="$(printf '%s' "$payload" | jq -c --arg k "$key" --arg v "$value" '. + {($k): $v}')"
    result="$(send POST "$path" "$full")"
    code="${result%%$'\t'*}"
    body="${result#*$'\t'}"
    case "$code" in
      201|200)
        local id published
        id="$(printf '%s' "$body" | jq -r '.data.id // empty' 2>/dev/null)"
        published="$(printf '%s' "$body" | jq -r 'if (.data.published_at // null) == null then "Entwurf (wartet auf Freigabe)" else "veroeffentlicht" end' 2>/dev/null)"
        if [ "$code" = "201" ]; then
          note "${label}: gemeldet (Ereignis ${id:-?}, ${published:-?}, Zuordnung ueber ${key})."
        else
          note "${label}: war schon gemeldet (Ereignis ${id:-?}) – Idempotenz hat gegriffen, nichts doppelt angelegt."
        fi
        return 0
        ;;
      422)
        note "${label}: Zuordnung ueber ${key} hat nicht gepasst (${body}) – naechste Angabe."
        ;;
      *)
        warn "${label}: Boldspace antwortet HTTP ${code} (${body}). Der Deploy bleibt erfolgreich."
        return 0
        ;;
    esac
  done <<< "$(project_hints)"
  warn "${label}: Boldspace konnte das Projekt nicht zuordnen. Repository oder Live-Adresse in den Automatisierungs-Einstellungen des Projekts hinterlegen."
  return 0
}

# ── Leitkomponenten ───────────────────────────────────────────────────────
# Das CMS bzw. das Anwendungsgeruest ist das, was Kund:innen von ihrem Projekt
# kennen. "Kirby auf 6.1.0 aktualisiert" ist eine Information; in einer Liste
# mit sechs Paketen waere es eine Zeile unter anderen. Diese Pakete bekommen
# deshalb ein eigenes Ereignis — und ihre Familie (symfony/*, getkirby/*) wird
# aus dem Sammelereignis herausgenommen: ein Symfony-Release bewegt zwanzig
# Pakete auf einmal, und "Routinepflege: 23 Komponenten" waere dieselbe
# Nachricht, nur unverstaendlich.
#
# Spalten: Paket · Komponente · Art · Kanal · Anzeigename · Familie · was es ist
leads() {
  cat <<'EOF'
getkirby/cms	kirby	cms_update	cms	Kirby	getkirby/*	das Content-Management-System
typo3/cms-core	typo3	cms_update	cms	TYPO3	typo3/cms-*	das Content-Management-System
johnpbloch/wordpress-core	wordpress	cms_update	cms	WordPress	johnpbloch/wordpress*	das Content-Management-System
symfony/framework-bundle	symfony	dependency_update	composer	Symfony	symfony/*	das Anwendungsgeruest
laravel/framework	laravel	dependency_update	composer	Laravel	laravel/*	das Anwendungsgeruest
EOF
}

# ── Lockfiles lesen ───────────────────────────────────────────────────────
# `show REF PFAD` liest eine Datei aus einem Git-Ref ("" = Arbeitsstand).
show() {
  if [ -z "$1" ]; then cat "$2" 2>/dev/null; else git show "$1:$2" 2>/dev/null; fi
}

# deps_at REF → TSV "name<TAB>version<TAB>channel"
#
# Nur DIREKTE Abhaengigkeiten: was in composer.json/package.json steht, haben
# wir ausgewaehlt und pflegen wir. Transitive Pakete gehen in dieselben
# Updates ein, aber als Liste fuer Kund:innen sind sie Rauschen.
#
# Version aus composer.lock: "v4.7.2" und "4.7.2" sind dieselbe Version. Der
# Kunde liest die Zahl, nicht das v.
deps_at() {
  local ref="$1" direct versions

  direct="$(show "$ref" composer.json | jq -r '(.require // {}) | keys[]' 2>/dev/null \
            | grep -v '^php$' | grep -v '^ext-')"
  versions="$(show "$ref" composer.lock | jq -r '(.packages // [])[] | "\(.name)\t\(.version)"' 2>/dev/null \
              | sed -E 's/\tv/\t/')"
  if [ -n "$direct" ] && [ -n "$versions" ]; then
    awk -F'\t' 'NR==FNR{d[$1]=1;next} ($1 in d){print $1"\t"$2"\tcomposer"}' \
      <(printf '%s\n' "$direct") <(printf '%s\n' "$versions")
  fi

  direct="$(show "$ref" package.json | jq -r '((.dependencies // {}) + (.devDependencies // {})) | keys[]' 2>/dev/null)"
  # lockfileVersion 2/3 fuehrt Pakete unter "node_modules/<name>", Version 1
  # unter "dependencies". Beides lesen, damit ein npm-Upgrade das Skript nicht
  # stumm macht.
  versions="$(show "$ref" package-lock.json | jq -r '
      ((.packages // {}) | to_entries[]
        | select(.key | startswith("node_modules/"))
        | "\(.key | sub("^node_modules/";""))\t\(.value.version // "")"),
      ((.dependencies // {}) | to_entries[] | "\(.key)\t\(.value.version // "")")
    ' 2>/dev/null | awk -F'\t' '$2 != ""')"
  if [ -n "$direct" ] && [ -n "$versions" ]; then
    awk -F'\t' 'NR==FNR{d[$1]=1;next} ($1 in d) && !($1 in seen){seen[$1]=1;print $1"\t"$2"\tnpm"}' \
      <(printf '%s\n' "$direct") <(printf '%s\n' "$versions")
  fi
}

NOW_DEPS="$(deps_at "")"

# ── Stand (Inventar) ──────────────────────────────────────────────────────
# Kleingeschriebene Komponentennamen: das Inventar speichert sie klein, und
# die Oberflaeche macht daraus wieder "PHP" und "Kirby". "PHP" zu melden
# erzeugt eine zweite Zeile fuer dieselbe Sache.
STACK='[]'
add_stack() { # NAME VERSION CHANNEL
  [ -n "${2:-}" ] || return 0
  STACK="$(printf '%s' "$STACK" | jq -c \
    --arg c "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" \
    --arg v "$2" --arg ch "$3" '. + [{component:$c, version:$v, channel:$ch}]')"
}

# Leitkomponente × aktueller Stand → Komponente, Version, Kanal.
while IFS=$'\t' read -r component version channel; do
  [ -n "$component" ] || continue
  add_stack "$component" "$version" "$channel"
done <<< "$(awk -F'\t' '
  NR==FNR { have[$1]=$2; next }
  ($1 in have) { print $2"\t"have[$1]"\t"$4 }
' <(printf '%s\n' "$NOW_DEPS") <(leads))"

# PHP-Version des SERVERS, nicht die des Runners. Der Workflow baut mit einer
# eigenen PHP-Version; die ins Inventar zu schreiben waere eine Angabe, die
# nach Wahrheit aussieht und keine ist. Viele Hoster schicken sie im Header
# `X-Powered-By`. Kommt sie nicht, wird sie nicht gemeldet — ein fehlender
# Stand ist sichtbar, ein falscher nicht.
#
# Node wird bewusst NICHT gemeldet: bei einer statischen Seite oder einer
# ausgelieferten SPA laeuft es nur im Build, nicht in Produktion. Im Inventar
# waere es die falsche Antwort auf "welche Projekte sind von dieser Luecke
# betroffen".
if [ -n "$PUBLIC_URL" ]; then
  # GET mit `-D -` statt HEAD: Server, die HEAD mit 405/501 abweisen, sind
  # haeufiger als man denkt, und der Body interessiert hier nicht.
  PHP_NOW="$(curl -sS -o /dev/null -D - --max-time 20 --location --max-redirs 5 "$PUBLIC_URL/" 2>/dev/null \
             | tr -d '\r' | awk 'tolower($1)=="x-powered-by:"{print $2}' \
             | sed -n 's#^[Pp][Hh][Pp]/##p' | head -n1)"
  if [ -n "${PHP_NOW:-}" ]; then
    add_stack php "$PHP_NOW" runtime
  else
    note "Der Server nennt seine PHP-Version nicht (kein X-Powered-By) – PHP wird nicht ins Inventar gemeldet."
  fi
fi

if [ "$(printf '%s' "$STACK" | jq 'length')" -gt 0 ]; then
  STACK_PAYLOAD="$(jq -nc --argjson stack "$STACK" '{source:"pipeline", stack:$stack}')"
  while IFS=$'\t' read -r key value; do
    [ -n "$key" ] || continue
    result="$(send PUT /api/v1/maintenance/stack \
      "$(printf '%s' "$STACK_PAYLOAD" | jq -c --arg k "$key" --arg v "$value" '. + {($k): $v}')")"
    code="${result%%$'\t'*}"
    if [ "$code" = "200" ] || [ "$code" = "201" ]; then
      note "Stand gemeldet ($(printf '%s' "$STACK" | jq -r 'map(.component + " " + .version) | join(", ")'))."
      break
    fi
    if [ "$code" = "422" ]; then
      note "Stand: Zuordnung ueber ${key} hat nicht gepasst – naechste Angabe."
      continue
    fi
    warn "Stand konnte nicht gemeldet werden (HTTP ${code})."
    break
  done <<< "$(project_hints)"
else
  note "Kein Stand zu melden: dieses Projekt fuehrt keine Leitkomponente, und der Server nennt keine PHP-Version."
fi

# `stack` wird nur mitgeschickt, wenn es etwas zu schicken gibt.
STACK_FIELD='{}'
[ "$(printf '%s' "$STACK" | jq 'length')" -gt 0 ] \
  && STACK_FIELD="$(jq -nc --argjson s "$STACK" '{stack:$s}')"

# ── Was hat sich geaendert? ───────────────────────────────────────────────
# Vergleichsstand ist der vorherige Release-Tag — dieselbe Logik wie die
# Teams-Karte: HEAD ist beim Deploy auf main soeben getaggt, also zaehlt der
# Tag davor.
git fetch --tags --force --quiet 2>/dev/null
LATEST="$(git tag -l 'v*.*.*' --sort=-v:refname | head -n1)"
BASE=""
if [ -n "$LATEST" ]; then
  if [ "$(git rev-list -n1 "$LATEST" 2>/dev/null)" = "$(git rev-parse HEAD)" ]; then
    BASE="$(git tag -l 'v*.*.*' --sort=-v:refname | sed -n '2p')"
  else
    BASE="$LATEST"
  fi
fi

if [ -z "$BASE" ]; then
  note "Kein vorheriger Release-Tag – es gibt keinen Stand, mit dem sich vergleichen liesse. Nur der Stand wurde gemeldet."
  exit 0
fi
# Rollback oder Re-Deploy eines aelteren Tags: der Vergleich liefe rueckwaerts
# und meldete Downgrades als Pflege. Dann lieber nichts melden.
if ! git merge-base --is-ancestor "$BASE" HEAD 2>/dev/null; then
  note "${BASE} liegt nicht vor dem deployten Stand (Rollback oder Re-Deploy eines aelteren Tags) – kein Wartungsereignis."
  exit 0
fi

CHANGED="$(awk -F'\t' '
  NR==FNR { old[$1]=$2; next }
  ($1 in old) && old[$1] != $2 { print $1"\t"old[$1]"\t"$2"\t"$3 }
' <(deps_at "$BASE") <(printf '%s\n' "$NOW_DEPS"))"

if [ -z "$CHANGED" ]; then
  note "Keine Versionsaenderung zwischen ${BASE} und dem deployten Stand – kein Wartungsereignis."
  exit 0
fi

echo "Geaenderte Abhaengigkeiten gegenueber ${BASE}:"
printf '%s\n' "$CHANGED" | awk -F'\t' '{printf "  %s %s -> %s (%s)\n", $1, $2, $3, $4}'

VERSION="${DEPLOY_VERSION:-$(git describe --tags --always 2>/dev/null || echo dev)}"
REF_BASE="${REPO_SLUG:-$(basename "$ROOT")}@${VERSION}"

# Anzeigename eines Pakets: "filp/whoops" → "Whoops". Der Vendor-Teil sagt
# Kund:innen nichts; der Paketname steht ohnehin in den Details fuer das Team.
label_of() {
  printf '%s' "${1##*/}" | awk '{print toupper(substr($0,1,1)) substr($0,2)}'
}

# details_of "<TSV-Zeilen>" → JSON-Objekt fuer `details` (bleibt im Team:
# Paketnamen, Vergleichsstand, Link auf den Lauf). Die TSV-Zeilen kommen als
# Argument, nicht ueber stdin — eine verschachtelte Kommandosubstitution, die
# an derselben Pipe liest, ist eine Fehlerquelle ohne Gegenwert.
details_of() {
  jq -nc \
    --arg base "$BASE" \
    --arg version "$VERSION" \
    --arg run "$RUN_URL" \
    --argjson packages "$(printf '%s\n' "$1" \
        | jq -Rn '[inputs | split("\t") | {name:.[0], from:.[1], to:.[2], channel:.[3]}]')" \
    '{compared_with:$base, deployed_version:$version, packages:$packages}
     + (if ($run|length) > 0 then {run:$run} else {} end)'
}

REASSURANCE="Routinepflege ohne Ausfallzeit; an den Funktionen und an Ihren Daten aendert sich dadurch nichts."

# ── 1. Leitkomponenten: je ein eigenes Ereignis ───────────────────────────
REST="$CHANGED"
while IFS=$'\t' read -r pkg component kind channel name family thing; do
  [ -n "$pkg" ] || continue
  LEAD_LINE="$(printf '%s\n' "$CHANGED" | awk -F'\t' -v p="$pkg" '$1==p')"
  [ -n "$LEAD_LINE" ] || continue

  # Die ganze Familie gehoert zu diesem Ereignis — und nicht mehr ins
  # Sammelereignis.
  # "symfony/*" → "symfony/": alles, was so anfaengt, kam mit demselben
  # Release und gehoert in dieses Ereignis.
  FAMILY_PREFIX="${family%%\**}"
  FAMILY_ROWS="$LEAD_LINE"
  if [ -n "$FAMILY_PREFIX" ]; then
    FAMILY_ROWS="$(printf '%s\n' "$CHANGED" | awk -F'\t' -v p="$FAMILY_PREFIX" 'index($1, p) == 1')"
  fi
  REST="$(awk -F'\t' 'NR==FNR{drop[$1]=1;next} !($1 in drop)' \
    <(printf '%s\n' "$FAMILY_ROWS") <(printf '%s\n' "$REST"))"

  FROM="$(printf '%s' "$LEAD_LINE" | cut -f2)"
  TO="$(printf '%s' "$LEAD_LINE" | cut -f3)"
  PAYLOAD="$(jq -nc \
    --arg ref "${REF_BASE}#${component}" \
    --arg kind "$kind" --arg component "$component" --arg channel "$channel" \
    --arg from "$FROM" --arg to "$TO" \
    --arg title "${TITLE_PREFIX}${name} auf ${TO} aktualisiert" \
    --arg summary "Wir haben ${thing} ${SUBJECT} von Version ${FROM} auf ${TO} aktualisiert. ${REASSURANCE}" \
    --argjson details "$(details_of "$FAMILY_ROWS")" \
    --argjson stack "$STACK_FIELD" \
    '{source:"pipeline", source_ref:$ref, kind:$kind, severity:"routine",
      component:$component, channel:$channel, version_from:$from, version_to:$to,
      title:$title, summary:$summary, details:$details} + $stack')"
  echo "Nutzlast (${name}):"
  printf '%s\n' "$PAYLOAD" | jq '.'
  post_with_project /api/v1/maintenance/events "$PAYLOAD" "${name} ${FROM} → ${TO}"
done <<< "$(leads)"

# ── 2. Alles andere: ein Ereignis fuer den ganzen Lauf ────────────────────
# Bewusst OHNE `component`: die Kundenansicht zeigt Komponente und
# Versionssprung als eigene Zeile, und "Bootstrap 5.3.9 → 5.3.10" waere dort
# bei sechs Paketen willkuerlich herausgegriffen. Die Liste steht im
# Zusammenfassungstext, die genauen Namen in den Details fuer das Team.
if [ -n "$REST" ]; then
  COUNT="$(printf '%s\n' "$REST" | grep -c '')"
  LIST="$(printf '%s\n' "$REST" | head -n 8 | while IFS=$'\t' read -r name from to _; do
            printf '%s %s → %s, ' "$(label_of "$name")" "$from" "$to"
          done | sed 's/, $//')"
  if [ "$COUNT" -gt 8 ]; then
    LIST="${LIST} und $((COUNT - 8)) weitere"
  fi
  if [ "$COUNT" -eq 1 ]; then
    TITLE="${TITLE_PREFIX}Routinepflege: eine Komponente aktualisiert"
  else
    TITLE="${TITLE_PREFIX}Routinepflege: ${COUNT} Komponenten aktualisiert"
  fi
  PAYLOAD="$(jq -nc \
    --arg ref "${REF_BASE}#deps" \
    --arg title "$TITLE" \
    --arg summary "Wir haben die technischen Bausteine ${SUBJECT} auf den aktuellen Stand gebracht. ${REASSURANCE}

Aktualisiert: ${LIST}." \
    --argjson details "$(details_of "$REST")" \
    --argjson stack "$STACK_FIELD" \
    '{source:"pipeline", source_ref:$ref, kind:"dependency_update", severity:"routine",
      title:$title, summary:$summary, details:$details} + $stack')"
  echo "Nutzlast (Abhaengigkeiten):"
  printf '%s\n' "$PAYLOAD" | jq '.'
  post_with_project /api/v1/maintenance/events "$PAYLOAD" "${COUNT} Abhaengigkeit(en)"
fi

exit 0
