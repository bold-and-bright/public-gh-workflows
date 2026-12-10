# public-gh-workflows

## Update Kirby CMS

```yml
name: Update Kirby CMS

on:
  workflow_dispatch:
    inputs:
      updates:
        description: 'JSON-Objekt mit Paketnamen und Versionen (z. B. {"getkirby/cms":"4.7.1","filp/whoops":"2.18.0"})'
        required: true

jobs:
  call-shared:
    uses: bold-and-bright/public-gh-workflows/.github/workflows/update-kirby.yml@main
    with:
      updates: ${{ inputs.updates }}
    secrets:
      GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

## Deploy Kirby CMS

`Place a maintenance.php file under .github/workflows/ to be used as a temporary index.php during deployment`

```yml
name: Kirby Deployment

on:
  push:
    branches:
      - main
      - stage

jobs:
  deploy:
    uses: bold-and-bright/public-gh-workflows/.github/workflows/deploy-kirby.yml@main
    with:
      branch: ${{ github.ref_name }}
    secrets:
      PROD_HOST: ${{ secrets.PROD_HOST }}
      PROD_USER: ${{ secrets.PROD_USER }}
      PROD_PASSWORD: ${{ secrets.PROD_PASSWORD }}
      PROD_REMOTE_PATH: ${{ secrets.PROD_REMOTE_PATH }}
      PROD_SFTP: ${{ secrets.PROD_SFTP }}
      STAGE_HOST: ${{ secrets.STAGE_HOST }}
      STAGE_USER: ${{ secrets.STAGE_USER }}
      STAGE_PASSWORD: ${{ secrets.STAGE_PASSWORD }}
      STAGE_REMOTE_PATH: ${{ secrets.STAGE_REMOTE_PATH }}
      STAGE_SFTP: ${{ secrets.STAGE_SFTP }}
```

## Deploy NUXT

`Place a maintenance.html file under .github/workflows/ to be used as a temporary index.html during deployment`

```yml
name: Kirby Deployment

on:
  push:
    branches:
      - main
      - stage

jobs:
  deploy:
    uses: bold-and-bright/public-gh-workflows/.github/workflows/deploy-nuxt.yml@main
    with:
      branch: ${{ github.ref_name }}
    secrets:
      PROD_HOST: ${{ secrets.PROD_HOST }}
      PROD_USER: ${{ secrets.PROD_USER }}
      PROD_PASSWORD: ${{ secrets.PROD_PASSWORD }}
      PROD_REMOTE_PATH: ${{ secrets.PROD_REMOTE_PATH }}
      PROD_SFTP: ${{ secrets.PROD_SFTP }}
      STAGE_HOST: ${{ secrets.STAGE_HOST }}
      STAGE_USER: ${{ secrets.STAGE_USER }}
      STAGE_PASSWORD: ${{ secrets.STAGE_PASSWORD }}
      STAGE_REMOTE_PATH: ${{ secrets.STAGE_REMOTE_PATH }}
      STAGE_SFTP: ${{ secrets.STAGE_SFTP }}
```

## Wartungsmeldung an Boldspace

Composite Action: meldet nach einem erfolgreichen Production-Deploy an den
Wartungs-Eingang von Boldspace, **was gepflegt wurde** — Grundlage des
Wartungsprotokolls, das Kund:innen in ihrem Portal sehen.

Ohne diesen Schritt erfaehrt Boldspace von automatischen Updates nichts, und
der Schalter „Routine-Patches automatisch veroeffentlichen" kann nichts tun:
das Protokoll bleibt leer, obwohl laufend gepflegt wird.

### Einbau

Als **letzter Schritt des Deploy-Jobs**, nach dem Health-Check und neben der
Teams-Karte. Das aufrufende Repository muss mit `fetch-depth: 0` ausgecheckt
sein — ohne Historie und Tags gibt es keinen Vergleichsstand.

```yml
- name: Wartungsmeldung an Boldspace
  if: >-
    steps.env.outputs.target == 'prod' &&
    github.event.inputs.dry_run != 'true' &&
    steps.health.outputs.healthy == 'true' &&
    vars.BOLDSPACE_URL != ''
  continue-on-error: true
  uses: bold-and-bright/public-gh-workflows/report-maintenance@main
  with:
    boldspace-url: ${{ vars.BOLDSPACE_URL }}
    worker-token: ${{ secrets.BOLDSPACE_WORKER_TOKEN }}
    public-url: ${{ vars.PROD_PUBLIC_URL }}
    version: ${{ steps.version.outputs.version }}
    subject: "Ihrer Website"
```

`continue-on-error: true` ist Pflicht, und `vars.BOLDSPACE_URL != ''` in der
Bedingung Absicht: solange die Adresse nicht gesetzt ist, laeuft der Schritt
gar nicht. Ein Deploy aendert sich erst, wenn die Einrichtung fertig ist.

### Eingaben

| Eingabe | Pflicht | Bedeutung |
| --- | --- | --- |
| `boldspace-url` | ja | Adresse der Boldspace-Instanz. Der Hostname entscheidet ueber den Mandanten. |
| `worker-token` | ja | Worker-Token aus einem Secret. |
| `public-url` | nein | Live-Adresse: Projektzuordnung als Rueckfallebene, und die PHP-Version des Servers. |
| `version` | nein | Deployte Version (`v1.4.0`). Leer = `git describe`. |
| `subject` | nein | Genitiv, so steht es in der Zusammenfassung: „die technischen Bausteine **Ihrer Website**". Fuer eine App z. B. „Ihrer App", fuer ein Backend „des Backends Ihrer App". |
| `label` | nein | Kennzeichen vor dem Titel, wenn mehrere Repositories in dasselbe Boldspace-Projekt melden („App", „Backend"). |

### Einrichtung je Projekt

1. **Secret und Variable** (am besten organisationsweit, dann gilt es fuer alle
   Projekte):
   - Variable `BOLDSPACE_URL` — die Adresse der Boldspace-Instanz. Kein
     Geheimnis, deshalb eine Variable: nur so laesst sich der Schritt in der
     `if`-Bedingung abfragen.
   - Secret `BOLDSPACE_WORKER_TOKEN` — erzeugen mit
     `php backend/bin/tenant.php worker-token --slug=<mandant> --name=<name>`.
     Der Token wird genau einmal ausgegeben.
2. **Im Boldspace-Projekt** unter Automatisierung das Repository (oder die
   Live-Adresse) hinterlegen. Ein Projekt darf mehrere Repositories fuehren —
   so melden App-Frontend und Backend in dasselbe Projekt.
3. Im Wartungsprotokoll des Projekts das Kundenportal einschalten und
   entscheiden, ob Routine-Patches automatisch veroeffentlicht werden.

Es wird **keine Projekt-ID** mitgeschickt: Boldspace findet das Projekt selbst
ueber Repository oder Live-Adresse. Deshalb laesst sich die Action unveraendert
in jedes Projekt einbauen.

### Was gemeldet wird

- **Stand (Inventar)**, immer: die Leitkomponente (Kirby, TYPO3, WordPress,
  Symfony, Laravel) aus dem Lockfile und die PHP-Version des Servers aus
  `X-Powered-By`. Nennt der Server sie nicht, wird sie nicht gemeldet — ein
  fehlender Stand ist sichtbar, ein falscher nicht. Node wird bewusst nicht
  gemeldet: bei einer statischen Seite oder einer SPA laeuft es nur im Build.
- **Ein Ereignis je Leitkomponente**, wenn sich ihre Version geaendert hat
  („Kirby auf 6.1.0 aktualisiert"). Die ganze Familie (`symfony/*`) gehoert
  dazu — ein Symfony-Release bewegt zwanzig Pakete und bleibt eine Nachricht.
- **Ein Sammelereignis** fuer alle uebrigen direkten Abhaengigkeiten
  („Routinepflege: 7 Komponenten aktualisiert"). Transitive Pakete bleiben
  draussen.

Gemeldet werden nur **Versionsspruenge**. Ein neu hinzugekommenes Paket ist
keine Pflege, sondern ein Feature — sonst meldete der erste Release nach „wir
bauen Capacitor ein" dem Kunden 19 aktualisierte Komponenten, von denen keine
einzige aktualisiert wurde.

Verglichen wird gegen den **vorherigen Release-Tag**. Ein Re-Deploy derselben
Version trifft ueber `source_ref` auf dasselbe Ereignis (kein Duplikat); ein
Rollback oder der Re-Deploy eines aelteren Tags meldet nichts.

Die Titel formuliert die Action selbst und uebernimmt nie einen Commit- oder
PR-Betreff: bei eingeschaltetem Auto-Publish geht der Titel unveraendert an
Kund:innen, und „bump glob from 11.0.0 to 15.0.0" ist kein Satz, den man einem
Kunden schickt. Dafuer gibt es einen Test (`tests/report-maintenance.sh`), der
das echte Skript gegen einen echten HTTP-Server faehrt.

### Lokal pruefen

```bash
tests/report-maintenance.sh
```
