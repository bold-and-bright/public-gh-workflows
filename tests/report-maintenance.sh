#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# Prueft report-maintenance/report-maintenance.sh — den Schritt, der nach einem
# erfolgreichen Production-Deploy an Boldspace meldet, was gepflegt wurde.
#
# Warum als eigener Test: der gemeldete Titel geht bei eingeschaltetem
# Auto-Publish UNVERAENDERT an Kund:innen. Ein Fehler hier schickt keinen
# roten Lauf, sondern "bump glob from 11.0.0 to 15.0.0" an einen Kunden — oder
# schlimmer, er laesst den Deploy an einer Meldung scheitern. Und weil die
# Action geteilt ist, traegt ein Fehler hier in jedes Projekt, das sie ruft.
#
# Der Test fuehrt das echte Skript aus, gegen einen echten HTTP-Server
# (tests/report-maintenance/intake-stub.py) und echte Git-Repos mit zwei
# Release-Tags. Kein Nachbau, kein Lesen des Quelltexts.
#
# Geprueft wird:
#   1. Zwei Ereignisse: das CMS fuer sich, der Rest gebuendelt — und die Titel
#      sind Saetze in Kundensprache, kein Dependabot-Betreff.
#   2. Der Stand (Inventar) geht immer raus, mit kleingeschriebenen Namen.
#   3. `source_ref` bleibt ueber Wiederholungen desselben Deploys gleich.
#   4. Ohne Versionsaenderung entsteht kein Ereignis — auch nicht fuer ein
#      neu hinzugekommenes Paket.
#   5. Ein Fehler des Eingangs beendet das Skript trotzdem mit 0.
#   6. Ohne Secrets passiert nichts — und der Token steht in keiner Ausgabe.
#   7. Passt die Zuordnung ueber das Repository nicht, wird die Live-Adresse
#      probiert.
#   8. Ein Symfony-Release bewegt zwanzig Pakete und ergibt trotzdem EIN
#      verstaendliches Ereignis; `label` und `subject` landen im Text.
# ──────────────────────────────────────────────────────────────────────────────
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/report-maintenance/report-maintenance.sh"
STUB="$ROOT/tests/report-maintenance/intake-stub.py"
WORK="$(mktemp -d)"
SERVER_PID=""
FAILED=0
TOKEN="tok_$(date +%s)_geheim"

# Der Stub wird mehrfach neu gestartet. `wait` nach dem kill, damit bash den
# beendeten Job nicht quer durch die Testausgabe meldet ("Terminated: 15").
stop_stub() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null
    wait "$SERVER_PID" 2>/dev/null
    SERVER_PID=""
  fi
  return 0
}

cleanup() {
  stop_stub
  rm -rf "$WORK"
  return 0
}
trap cleanup EXIT

ok()  { printf '  ok    %s\n' "$1"; }
bad() { printf '  FEHLER %s\n' "$1"; FAILED=1; }

for tool in python3 jq git curl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "$tool fehlt." >&2; exit 1; }
done

git_init() { # $1 = Verzeichnis
  cd "$1" || return 1
  git init -q .
  git config user.email t@example.invalid
  git config user.name Test
  git config commit.gpgsign false
}

# ── Ein Kirby-Repo mit zwei Releases ─────────────────────────────────────────
# v1.0.0: Kirby 6.0.3, Bootstrap 5.3.9, glob 11.0.0
# v1.1.0: Kirby 6.1.0, Bootstrap 5.3.10, glob 11.0.1 (HEAD, wie nach dem
#         Auto-Tag-Step) — also drei Versionsspruenge, einer davon das CMS.
make_cms_repo() { # $1 = Zielverzeichnis
  mkdir -p "$1"
  git_init "$1" || return 1
  write_cms_manifests 6.0.3 5.3.9 11.0.0
  git add -A && git commit -qm "release 1.0.0" && git tag v1.0.0
  write_cms_manifests 6.1.0 5.3.10 11.0.1
  git add -A && git commit -qm "chore(deps): update dependencies" && git tag v1.1.0
  cd - >/dev/null || return 1
}

write_cms_manifests() { # $1 = Kirby, $2 = Bootstrap, $3 = glob
  cat > composer.json <<JSON
{ "require": { "php": "~8.3.0", "getkirby/cms": "^6.0", "vlucas/phpdotenv": "^5.8" } }
JSON
  cat > composer.lock <<JSON
{ "packages": [
    { "name": "getkirby/cms", "version": "$1" },
    { "name": "vlucas/phpdotenv", "version": "v5.8.0" },
    { "name": "psr/log", "version": "3.0.0" }
  ] }
JSON
  cat > package.json <<JSON
{ "dependencies": { "bootstrap": "^5.3.9", "glob": "^11.0.0" },
  "devDependencies": { "sass-embedded": "^1.108.0" } }
JSON
  cat > package-lock.json <<JSON
{ "lockfileVersion": 3, "packages": {
    "": { "name": "site" },
    "node_modules/bootstrap": { "version": "$2" },
    "node_modules/glob": { "version": "$3" },
    "node_modules/sass-embedded": { "version": "1.108.0" },
    "node_modules/glob/node_modules/minimatch": { "version": "9.0.0" }
  } }
JSON
}

# ── Ein Symfony-Repo mit zwei Releases ───────────────────────────────────────
# Ein Symfony-Patchrelease bewegt alle symfony/*-Pakete auf einmal. Dazu ein
# fremdes Paket (api-platform/symfony), das NICHT zur Familie gehoert, obwohl
# "symfony" im Namen steht.
make_symfony_repo() { # $1 = Zielverzeichnis
  mkdir -p "$1"
  git_init "$1" || return 1
  write_symfony_manifests 7.4.12 4.1.0
  git add -A && git commit -qm "release 1.0.0" && git tag v1.0.0
  write_symfony_manifests 7.4.13 4.1.1
  git add -A && git commit -qm "chore(deps): symfony 7.4.13" && git tag v1.1.0
  cd - >/dev/null || return 1
}

write_symfony_manifests() { # $1 = Symfony, $2 = api-platform
  cat > composer.json <<JSON
{ "require": {
    "php": ">=8.3", "ext-ctype": "*",
    "symfony/framework-bundle": "7.4.*",
    "symfony/console": "7.4.*",
    "symfony/yaml": "7.4.*",
    "api-platform/symfony": "^4.1",
    "doctrine/orm": "^3.3"
  } }
JSON
  cat > composer.lock <<JSON
{ "packages": [
    { "name": "symfony/framework-bundle", "version": "v$1" },
    { "name": "symfony/console", "version": "v$1" },
    { "name": "symfony/yaml", "version": "v$1" },
    { "name": "api-platform/symfony", "version": "v$2" },
    { "name": "doctrine/orm", "version": "3.3.0" }
  ] }
JSON
}

start_stub() { # $1 = MODE, $2 = Logdatei, $3 = PHP-Header
  stop_stub
  : > "$2"
  local portfile="$WORK/port.$$"
  : > "$portfile"
  MODE="$1" REQUEST_LOG="$2" PHP_HEADER="${3-PHP/8.3.14}" \
    python3 "$STUB" > "$portfile" 2>"$WORK/stub.err" &
  SERVER_PID=$!
  local port=""
  local _ignored
  for _ignored in $(seq 1 50); do
    port="$(head -n1 "$portfile" | tr -d '[:space:]')"
    [ -n "$port" ] && break
    sleep 0.1
  done
  [ -n "$port" ] || { echo "Stub startete nicht: $(cat "$WORK/stub.err")" >&2; return 1; }
  STUB_URL="http://127.0.0.1:$port"
}

# run_report <Repo> [weitere Umgebung …] → Ausgabe in $OUT, Rueckgabecode in $RC
run_report() {
  local d="$1"; shift
  OUT="$(cd "$d" && env \
    BOLDSPACE_URL="$STUB_URL" \
    BOLDSPACE_WORKER_TOKEN="$TOKEN" \
    GITHUB_REPOSITORY="bold-and-bright/beispiel" \
    PUBLIC_URL="$STUB_URL" \
    DEPLOY_VERSION="v1.1.0" \
    RUN_URL="https://github.com/bold-and-bright/beispiel/actions/runs/1" \
    "$@" \
    bash "$SCRIPT" 2>&1)"
  RC=$?
}

# Hilfsfunktionen auf dem Anfrage-Log
events() { jq -c 'select(.method == "POST") | .body' "$1"; }
stacks() { jq -c 'select(.method == "PUT") | .body' "$1"; }
event_of() { jq -c --arg k "$2" 'select(.method == "POST") | .body | select(.kind == $k)' "$1" | head -n1; }

LOG="$WORK/requests.jsonl"

# ── 1 + 2: der Normalfall ────────────────────────────────────────────────────
echo "1/8  Ein Deploy mit CMS- und Paket-Updates meldet zwei Ereignisse und den Stand"
start_stub ok "$LOG" || exit 1
make_cms_repo "$WORK/cms"
run_report "$WORK/cms"

[ "$RC" -eq 0 ] || bad "das Skript endete mit $RC statt 0"

CMS="$(event_of "$LOG" cms_update)"
DEPS="$(event_of "$LOG" dependency_update)"

if [ -n "$CMS" ]; then
  ok "Kirby-Ereignis gemeldet"
  [ "$(jq -r '.component' <<< "$CMS")" = "kirby" ] \
    || bad "component ist \"$(jq -r '.component' <<< "$CMS")\" statt \"kirby\" (das Inventar speichert klein)"
  [ "$(jq -r '.version_from' <<< "$CMS")" = "6.0.3" ] \
    || bad "version_from ist $(jq -r '.version_from' <<< "$CMS") statt 6.0.3"
  [ "$(jq -r '.version_to' <<< "$CMS")" = "6.1.0" ] \
    || bad "version_to ist $(jq -r '.version_to' <<< "$CMS") statt 6.1.0"
  [ "$(jq -r '.title' <<< "$CMS")" = "Kirby auf 6.1.0 aktualisiert" ] \
    || bad "Titel lautet \"$(jq -r '.title' <<< "$CMS")\""
  [ "$(jq -r '.severity' <<< "$CMS")" = "routine" ] || bad "severity ist nicht routine"
  [ "$(jq -r '.source' <<< "$CMS")" = "pipeline" ] || bad "source ist nicht pipeline"
  jq -e '.summary | test("Ihrer Website")' >/dev/null <<< "$CMS" \
    || bad "die Zusammenfassung nennt nicht, um was es geht: $(jq -r '.summary' <<< "$CMS")"
else
  bad "kein cms_update gemeldet"
fi

if [ -n "$DEPS" ]; then
  ok "Sammelereignis fuer die uebrigen Pakete gemeldet"
  # Zwei Spruenge (Bootstrap, glob) — und Kirby ist NICHT doppelt dabei.
  [ "$(jq -r '.details.packages | length' <<< "$DEPS")" = "2" ] \
    || bad "$(jq -r '.details.packages | length' <<< "$DEPS") Pakete in den Details statt 2"
  jq -e '.details.packages | map(.name) | index("getkirby/cms") == null' >/dev/null <<< "$DEPS" \
    || bad "Kirby steckt zusaetzlich im Sammelereignis"
  [ "$(jq -r '.title' <<< "$DEPS")" = "Routinepflege: 2 Komponenten aktualisiert" ] \
    || bad "Titel lautet \"$(jq -r '.title' <<< "$DEPS")\""
  jq -e '(.component // "") == ""' >/dev/null <<< "$DEPS" \
    || bad "das Sammelereignis setzt eine Komponente – in der Kundenansicht waere die willkuerlich"
  jq -e '.summary | test("Bootstrap 5.3.9 → 5.3.10")' >/dev/null <<< "$DEPS" \
    || bad "die Zusammenfassung nennt den Versionssprung von Bootstrap nicht: $(jq -r '.summary' <<< "$DEPS")"
  # Transitive Pakete gehoeren nicht in die Liste fuer Kund:innen.
  jq -e '.details.packages | map(.name) | index("minimatch") == null' >/dev/null <<< "$DEPS" \
    || bad "ein transitives Paket (minimatch) wurde mitgemeldet"
else
  bad "kein dependency_update gemeldet"
fi

# Kein Dependabot-Betreff in irgendeinem Titel.
if events "$LOG" | jq -e -s 'map(.title) | all(test("(?i)bump |^chore|dependabot") | not)' >/dev/null; then
  ok "kein Titel sieht nach einem Dependabot-Betreff aus"
else
  bad "ein Titel uebernimmt den Commit-/PR-Betreff: $(events "$LOG" | jq -r '.title' | tr '\n' ' ')"
fi

echo "2/8  Der Stand geht mit kleingeschriebenen Komponentennamen raus"
STACK="$(stacks "$LOG" | head -n1)"
if [ -n "$STACK" ]; then
  jq -e '.stack | map(.component) | index("kirby") != null' >/dev/null <<< "$STACK" \
    || bad "kirby fehlt im Stand"
  jq -e '.stack | map(.component) | index("php") != null' >/dev/null <<< "$STACK" \
    || bad "php fehlt im Stand (X-Powered-By des Servers)"
  jq -e '.stack | all(.component == (.component | ascii_downcase))' >/dev/null <<< "$STACK" \
    || bad "mindestens ein Komponentenname ist nicht kleingeschrieben: $(jq -c '.stack' <<< "$STACK")"
  [ "$(jq -r '.stack[] | select(.component == "php") | .version' <<< "$STACK")" = "8.3.14" ] \
    || bad "die PHP-Version kommt nicht aus dem Server-Header"
  [ "$(jq -r '.stack[] | select(.component == "kirby") | .version' <<< "$STACK")" = "6.1.0" ] \
    || bad "die Kirby-Version im Stand ist nicht die deployte"
  jq -e '.stack | map(.component) | index("node") == null' >/dev/null <<< "$STACK" \
    || bad "node steht im Stand – es laeuft nur im Build, nicht in Produktion"
  ok "Stand gemeldet: $(jq -r '[.stack[] | .component + " " + .version] | join(", ")' <<< "$STACK")"
else
  bad "kein PUT auf /maintenance/stack"
fi

# ── 3: Idempotenz ───────────────────────────────────────────────────────────
echo "3/8  Derselbe Deploy zweimal → gleiche source_ref (der Eingang erkennt ihn wieder)"
FIRST="$(events "$LOG" | jq -r '.source_ref' | sort | tr '\n' ' ')"
start_stub known "$WORK/second.jsonl" || exit 1
run_report "$WORK/cms"
SECOND="$(events "$WORK/second.jsonl" | jq -r '.source_ref' | sort | tr '\n' ' ')"
if [ "$FIRST" = "$SECOND" ] && [ -n "$FIRST" ]; then
  ok "source_ref unveraendert: $FIRST"
else
  bad "source_ref hat sich geaendert: \"$FIRST\" → \"$SECOND\""
fi
if grep -q 'war schon gemeldet' <<< "$OUT"; then
  ok "ein 200 des Eingangs wird als Idempotenz-Treffer protokolliert"
else
  bad "der 200 des Eingangs wurde nicht als bekanntes Ereignis gemeldet"
fi
[ "$RC" -eq 0 ] || bad "der zweite Lauf endete mit $RC"

# ── 4: nichts geaendert ─────────────────────────────────────────────────────
echo "4/8  Ein Deploy ohne Versionsaenderung meldet kein Ereignis, aber den Stand"
start_stub ok "$WORK/nochange.jsonl" || exit 1
cp -R "$WORK/cms" "$WORK/plain"
(cd "$WORK/plain" && echo "nur Inhalt" > content.txt && git add -A \
  && git commit -qm "content: Text geaendert" && git tag v1.2.0) >/dev/null
run_report "$WORK/plain" DEPLOY_VERSION=v1.2.0
[ "$RC" -eq 0 ] || bad "das Skript endete mit $RC"
if [ -z "$(events "$WORK/nochange.jsonl")" ]; then
  ok "kein Ereignis"
else
  bad "es wurde ein Ereignis gemeldet, obwohl sich keine Version geaendert hat"
fi
if [ -n "$(stacks "$WORK/nochange.jsonl")" ]; then
  ok "der Stand ging trotzdem raus (das Inventar darf nicht veralten)"
else
  bad "kein Stand gemeldet"
fi

# Ein NEU hinzugekommenes Paket ist keine Pflege, sondern ein Feature — es
# wurde nichts aktualisiert. Sonst meldete der erste Release nach "wir bauen
# Capacitor ein" dem Kunden 19 aktualisierte Komponenten, von denen keine
# einzige aktualisiert wurde.
echo "     … und ein neu hinzugekommenes Paket ist keine Pflege"
start_stub ok "$WORK/added.jsonl" || exit 1
cp -R "$WORK/cms" "$WORK/added"
(cd "$WORK/added" \
  && jq '.dependencies += {"dompurify": "^3.2.0"}' package.json > p.tmp && mv p.tmp package.json \
  && jq '.packages += {"node_modules/dompurify": {"version": "3.2.7"}}' package-lock.json > l.tmp && mv l.tmp package-lock.json \
  && git add -A && git commit -qm "feat: Inhalte bereinigen" && git tag v1.2.0) >/dev/null
run_report "$WORK/added" DEPLOY_VERSION=v1.2.0
[ "$RC" -eq 0 ] || bad "das Skript endete mit $RC"
if [ -z "$(events "$WORK/added.jsonl")" ]; then
  ok "kein Ereignis fuer ein neues Paket"
else
  bad "ein neues Paket wurde als Aktualisierung gemeldet: $(events "$WORK/added.jsonl" | jq -r '.title' | tr '\n' ' ')"
fi

# ── 5: der Eingang antwortet mit einem Fehler ───────────────────────────────
echo "5/8  Ein Fehler des Eingangs darf den Deploy nicht scheitern lassen"
start_stub error "$WORK/error.jsonl" || exit 1
run_report "$WORK/cms"
if [ "$RC" -eq 0 ]; then
  ok "Rueckgabecode 0 trotz HTTP 500"
else
  bad "das Skript endete mit $RC – der Deploy-Step waere rot geworden"
fi
grep -q '::warning::' <<< "$OUT" || bad "der Fehlschlag steht nicht als Warnung im Log"

echo "     … und ein Eingang, der ueberhaupt nicht antwortet, auch nicht"
stop_stub
run_report "$WORK/cms"
[ "$RC" -eq 0 ] || bad "ohne erreichbaren Eingang endete das Skript mit $RC"

# ── 6: ohne Secrets, und kein Token in der Ausgabe ──────────────────────────
echo "6/8  Ohne Secrets passiert nichts, und der Token steht in keiner Ausgabe"
start_stub ok "$WORK/nosecret.jsonl" || exit 1
run_report "$WORK/cms" BOLDSPACE_WORKER_TOKEN=""
[ "$RC" -eq 0 ] || bad "ohne Token endete das Skript mit $RC"
if [ -z "$(cat "$WORK/nosecret.jsonl")" ]; then
  ok "keine Anfrage ohne Token"
else
  bad "es ging eine Anfrage raus, obwohl kein Token gesetzt war"
fi
start_stub ok "$WORK/token.jsonl" || exit 1
run_report "$WORK/cms"
if grep -qF "$TOKEN" <<< "$OUT"; then
  bad "der Token steht in der Ausgabe des Skripts"
else
  ok "der Token kommt in der Ausgabe nicht vor"
fi
if jq -e -s 'all(.auth | startswith("Bearer "))' "$WORK/token.jsonl" >/dev/null; then
  ok "jede Anfrage traegt den Bearer-Token im Header"
else
  bad "eine Anfrage ging ohne Authorization-Header raus"
fi

# ── 7: Zuordnung ueber die Live-Adresse ─────────────────────────────────────
echo "7/8  Passt das Repository nicht, wird die Live-Adresse probiert"
start_stub by_url "$WORK/byurl.jsonl" || exit 1
run_report "$WORK/cms"
[ "$RC" -eq 0 ] || bad "das Skript endete mit $RC"
if jq -e -s 'map(select(.method == "POST" and (.body.production_url // "") != "")) | length >= 2' "$WORK/byurl.jsonl" >/dev/null; then
  ok "nach dem 422 ging dieselbe Meldung mit production_url raus"
else
  bad "kein Zweitversuch ueber die Live-Adresse: $(jq -c -s 'map({m:.method, keys:(.body|keys)})' "$WORK/byurl.jsonl")"
fi

# ── 8: Symfony-Release, label und subject ───────────────────────────────────
echo "8/8  Ein Symfony-Release bleibt EIN Ereignis; label und subject stehen im Text"
start_stub ok "$WORK/symfony.jsonl" || exit 1
make_symfony_repo "$WORK/api"
run_report "$WORK/api" LABEL="Backend" SUBJECT="des Backends Ihrer App"
[ "$RC" -eq 0 ] || bad "das Skript endete mit $RC"

SF="$(jq -c 'select(.method=="POST") | .body | select(.component == "symfony")' "$WORK/symfony.jsonl" | head -n1)"
AGG="$(jq -c 'select(.method=="POST") | .body | select((.component // "") == "")' "$WORK/symfony.jsonl" | head -n1)"

if [ -n "$SF" ]; then
  ok "Symfony-Ereignis gemeldet"
  [ "$(jq -r '.kind' <<< "$SF")" = "dependency_update" ] \
    || bad "kind ist \"$(jq -r '.kind' <<< "$SF")\" – Symfony ist kein CMS"
  [ "$(jq -r '.title' <<< "$SF")" = "Backend – Symfony auf 7.4.13 aktualisiert" ] \
    || bad "Titel lautet \"$(jq -r '.title' <<< "$SF")\""
  [ "$(jq -r '.version_from' <<< "$SF")" = "7.4.12" ] \
    || bad "version_from ist $(jq -r '.version_from' <<< "$SF") statt 7.4.12 (das v gehoert nicht in die Kundenansicht)"
  [ "$(jq -r '.details.packages | length' <<< "$SF")" = "3" ] \
    || bad "$(jq -r '.details.packages | length' <<< "$SF") Pakete in den Details statt 3 (die ganze Familie)"
  jq -e '.details.packages | map(.name) | index("api-platform/symfony") == null' >/dev/null <<< "$SF" \
    || bad "api-platform/symfony wurde zur Symfony-Familie gezaehlt – nur das Praefix \"symfony/\" gehoert dazu"
  jq -e '.summary | test("des Backends Ihrer App")' >/dev/null <<< "$SF" \
    || bad "subject steht nicht in der Zusammenfassung: $(jq -r '.summary' <<< "$SF")"
  [ "$(jq -r '.source_ref' <<< "$SF")" = "bold-and-bright/beispiel@v1.1.0#symfony" ] \
    || bad "source_ref lautet \"$(jq -r '.source_ref' <<< "$SF")\""
else
  bad "kein Symfony-Ereignis: $(jq -c 'select(.method=="POST") | .body | {kind, component, title}' "$WORK/symfony.jsonl" | tr '\n' ' ')"
fi

if [ -n "$AGG" ]; then
  if [ "$(jq -r '.title' <<< "$AGG")" = "Backend – Routinepflege: eine Komponente aktualisiert" ] \
     && [ "$(jq -r '.details.packages | length' <<< "$AGG")" = "1" ]; then
    ok "die Pakete eines Symfony-Releases ergeben keine zwanzig Zeilen im Sammelereignis"
  else
    bad "das Sammelereignis lautet \"$(jq -r '.title' <<< "$AGG")\" mit $(jq -r '.details.packages | length' <<< "$AGG") Paketen – erwartet war \"eine Komponente\" mit 1 (die symfony/*-Pakete gehoeren ins Symfony-Ereignis)"
  fi
else
  bad "kein Sammelereignis fuer api-platform/symfony"
fi

if jq -e -s 'map(select(.method=="PUT") | .body.stack | map(.component)) | first | index("symfony") != null' "$WORK/symfony.jsonl" >/dev/null; then
  ok "symfony steht im Inventar"
else
  bad "symfony fehlt im Stand: $(jq -c 'select(.method=="PUT") | .body.stack' "$WORK/symfony.jsonl")"
fi

echo
if [ "$FAILED" -eq 0 ]; then
  echo "Alle Pruefungen gruen."
else
  echo "Mindestens eine Pruefung ist rot." >&2
fi
exit "$FAILED"
