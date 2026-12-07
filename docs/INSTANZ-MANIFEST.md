# Instanz-Manifest und Betriebsvertrag

Status: umgesetzt. Gilt für den Cloud-Betrieb mit `deploy/cloud/termind-cloud.sh`.

Zwei Teile:

1. **Manifest** – was der Betreiber über eine Instanz festlegt. Eine Datei pro Instanz, einzige Quelle der Wahrheit.
2. **Vertrag** – was das termind-Image dafür zusagt. Gilt für jede Version mit derselben Vertragsnummer.

## 1. Manifest

Datei: `/srv/termind/instances/<name>/instance.env`. Format `KEY=wert`, eine Angabe pro Zeile, `#` für Kommentare. Das Skript liest die Datei Zeile für Zeile (nicht mit `source`), prüft jeden Wert und lehnt unbekannte Schlüssel mit Zeilenangabe ab. Es braucht keinen YAML-Parser. An die App gehen nur die erlaubten Zusatz-Einstellungen, nicht die ganze Datei.

```ini
# termind-Instanz
MANIFEST_VERSION=1

# Pflicht
NAME=kunde-a
DOMAIN=termine.kunde-a.de
IMAGE_TAG=1.0

# Grenzen (Standardwerte)
MEMORY=256m
CPUS=1.0

# Verwaltung (nur zur Information, die App liest das nicht)
CUSTOMER="Kunde A GmbH"
CONTACT=it@kunde-a.de
PLAN=standard
CREATED=2026-11-25

# Backups
HOST_BACKUP_KEEP=14

# Erlaubte Zusatz-Einstellungen der App (optional)
# ALLOW_PRIVATE_HOSTS=true
# CALENDAR_SYNC_MINUTES=5
# BACKUP_HOURS=24
```

| Feld | Pflicht | Bedeutung |
| --- | --- | --- |
| `MANIFEST_VERSION` | ja | Formatversion. Das Skript lehnt unbekannte Versionen ab |
| `NAME` | ja | Kurzname, `a-z`, `0-9`, `-`, 2–31 Zeichen. Gleich dem Ordnernamen |
| `DOMAIN` | ja | Öffentliche Domain. Daraus wird `PUBLIC_URL=https://<DOMAIN>` |
| `IMAGE_TAG` | ja | Angeheftete Version: `1.0` folgt Fehlerbehebungen, `1.0.0` steht ganz fest, `latest` folgt allem |
| `MEMORY`, `CPUS` | nein | Grenzen pro Container |
| `CUSTOMER`, `CONTACT`, `PLAN`, `CREATED` | nein | Nur für den Betreiber |
| `HOST_BACKUP_KEEP` | nein | Wie viele Backups das Skript für diese Instanz auf dem Server behält (die App hat mit `BACKUP_KEEP` eine eigene Einstellung für ihre täglichen Backups) |
| `ALLOW_PRIVATE_HOSTS`, `CALENDAR_SYNC_MINUTES`, `BACKUP_HOURS` | nein | Werden an die App durchgereicht. Andere Variablen nicht |

Regeln für die Datei: Pro Schlüssel eine Zeile, doppelte Schlüssel sind ein Fehler. Keine Kommentare hinter einem Wert: alles nach dem `=` gehört zum Wert (`IMAGE_TAG=1.0 # alt` wird abgelehnt, bei `CUSTOMER`, `CONTACT` und `PLAN` würde der Kommentar still Teil des Textes). Ein Schlüssel ohne Zeile nimmt den Standard (`MEMORY`, `CPUS`, `HOST_BACKUP_KEEP`). Eine Zeile mit leerem Wert gilt dagegen als Wert und ist bei `IMAGE_TAG`, `MEMORY`, `CPUS` und `HOST_BACKUP_KEEP` ein Fehler. Leer erlaubt sind `CUSTOMER`, `CONTACT`, `PLAN`, `CREATED` und die drei Durchreich-Variablen (leer heißt: nicht gesetzt). `instance.env` und `compose.yml` haben Modus 600, der Ordner `instances/` Modus 700.

**Nicht** im Manifest: Geheimnisse. Der Schlüssel (`secret.key`) und der Einrichtungscode (`setup-token`) erzeugt die App selbst in `data/`. Das Skript legt den Einrichtungscode in `data/setup-token` ab (die App liest ihn dort); in der `compose.yml` steht er nicht mehr.

`compose.yml` und die Caddy-Datei werden aus dem Manifest erzeugt und nicht mehr von Hand geändert.

## 2. Vertrag des Images (Vertrag 1)

Was jede termind-Version mit Vertrag 1 zusagt:

| Thema | Zusage |
| --- | --- |
| Netzwerk | HTTP auf Port `3000` (änderbar über `PORT`), hinter einem Reverse Proxy mit `TRUST_PROXY=true` |
| Pflicht-Einstellung | `PUBLIC_URL` (https). Ohne sie startet die App nicht |
| Daten | Ausschließlich unter `/data`: `termind.db` (+ `-wal`, `-shm`), `secret.key`, `setup-token`, `backups/` |
| Rechte | Läuft als Nutzer `node` (UID 1000), verträgt ein schreibgeschütztes Dateisystem mit `/tmp` als tmpfs, braucht keine Sonderrechte |
| Gesundheit | `GET /healthz` antwortet `200 {"ok":true}`, sobald die App bereit ist |
| Datenbank | Migrationen laufen beim Start automatisch und nur vorwärts. Zurück zu einer älteren Version geht nur über ein Backup |
| Backup | `node server/index.js backup <datei>` schreibt eine konsistente Kopie im laufenden Betrieb. Vollständig ist ein Backup nur mit `secret.key` |
| Notfall | `node server/index.js reset-password <email> [--disable-2fa]` gibt einen Link zum Zurücksetzen aus |
| Versionen | Tags `x.y.z`, `x.y`, `latest`. Innerhalb einer Hauptversion keine Handarbeit beim Update. Was Betreiber tun müssen, steht im Changelog unter „Hinweise für Betreiber“ |

Ändert sich eine dieser Zusagen, steigt die Vertragsnummer, und das Changelog nennt die Schritte. Neue optionale Einstellungen ändern den Vertrag nicht.

## 3. Befehle im Skript

- `create <name> <domain>` schreibt `instance.env` mit Standardwerten (`TERMIND_TAG`, `TERMIND_MEMORY`, `BACKUP_KEEP`), erzeugt daraus `compose.yml` und die Caddy-Datei und legt `data/setup-token` an. `CUSTOMER`, `CONTACT` und `PLAN` bleiben leer und lassen sich nachtragen.
- `render <name>|--all` liest und prüft das Manifest, erzeugt die Dateien neu und startet die Instanz neu. Bei einem ungültigen Manifest bleibt alles unverändert.
- `update <name>|--all` sichert, erzeugt neu und zieht das Image zu `IMAGE_TAG` jeder Instanz. Scheitert bei einer Instanz Backup oder Update, wird sie übersprungen, die übrigen laufen weiter, der Gesamtlauf endet mit Fehler.
- `list` zeigt Version, Kunde und Tarif. Instanzen ohne Manifest sind markiert.
- `adopt <name>|--all` übernimmt nur unveränderte, vom Skript selbst erzeugte Instanzen. Es liest Image, Domain, Einrichtungscode und `mem_limit` aus der alten `compose.yml`, baut daraus die frühere Vorlage von `compose.yml` und Caddy-Datei nach und vergleicht sie Byte für Byte. Der Einrichtungscode muss das Format des früheren `create` haben (48 Hex-Zeichen). Weicht eine der Dateien ab (von Hand geändert, zusätzliche Einstellungen, eigene Caddy-Zeilen), bricht `adopt` mit einem kurzen `diff` ab (Einrichtungscode maskiert) und legt nichts an: dann `instance.env` von Hand anlegen und `render <name>` ausführen. Auch ein fremdes Image (`TERMIND_REPO=<repo>` setzen), ein Digest (`@sha256:…`) oder eine `PUBLIC_URL`, die nicht zur Caddy-Datei passt, führen zum Abbruch. Die frühere Vorlage kannte `ALLOW_PRIVATE_HOSTS`, `CALENDAR_SYNC_MINUTES` und `BACKUP_HOURS` nicht, sie werden bei `adopt` nicht übernommen. Ein vorhandener `SETUP_TOKEN` wandert nach `data/setup-token`, damit ein verschickter Einrichtungslink gültig bleibt. Einmalig beim Umstieg.
- `backup` legt `instance.env` mit ins Archiv und behält `HOST_BACKUP_KEEP` Stück (das frische Backup bleibt immer). Es bricht mit Fehler ab, statt Symlinks in `data/` zu folgen. `restore` spielt `instance.env` nicht zurück, die Instanz behält ihr Manifest, und lehnt Archive mit Symlinks oder Unterordnern ab. Der Pfad zur Sicherung muss vollständig angegeben werden (beginnt mit `/`). Scheitert ein Schritt nach dem Stoppen der Instanz, startet sie mit dem alten Stand neu. Bei ungültigem Manifest warnt `backup` und nutzt `BACKUP_KEEP`.

## Entschiedene Fragen

1. **Format**: `instance.env`, kein YAML.
2. **Standard für `IMAGE_TAG`** bei neuen Instanzen: `1.0` (nur Fehlerbehebungen automatisch).
3. **Kundendaten**: im Manifest nur `CUSTOMER` (Firmenname) und `CONTACT` (technische Kontaktadresse), dazu `PLAN` und `CREATED`. Nichts Vertragliches.

## 3. Betrieb über SaaS-Instant (Coolify)

Die Verwaltung SaaS-Instant legt Instanzen als `<kunde>.termind.de` an. Grundlage sind `docker-compose.coolify.yml` (Dienst `web`, Port 80) und `saas-instant.manifest.yaml` im Repository. Das ist ein eigener Weg neben dem Cloud-Skript.

| Variable | Wirkung |
|---|---|
| `APP_URL` | wird `PUBLIC_URL` (Pflicht in Produktion) |
| `SETUP_TOKEN` | Einrichtungscode; der Link mit Code steht dann nicht im Log |
| `METRICS_TOKEN` | schaltet `/api/metrics` frei, mindestens 32 Zeichen, sonst 404 |
| `SMTP_HOST`, `SMTP_PORT` (587), `SMTP_USER`, `SMTP_PASS`, `SMTP_FROM` | legen beim Start den Postausgang an, aber nur solange im Admin keiner gespeichert ist. Port 465 = TLS, sonst STARTTLS. `SMTP_FROM` als `Name <a@b.de>` oder `a@b.de`. Die Testmail in „Erste Schritte“ bleibt nötig. Der Eintrag gilt als „vom Betreiber bereitgestellt“: Bei jedem Start übernimmt termind Host, Port, Sicherheit, Benutzer, Passwort und Absenderadresse aus `SMTP_*` (rotierte Passwörter kommen an), Absendername und Antwortadresse gehören dem Inhaber, fehlt später `SMTP_HOST`, bleibt der letzte Stand. Server und Absenderadresse sind im Admin fest. Speichert der Inhaber einen eigenen Mailserver samt Passwort, gehört der Eintrag ihm und der Start fasst ihn nicht mehr an |

Endpunkte:

- `GET /healthz` → `{ "ok": true }`
- `GET /api/setup-status` → `{ "benoetigtSetup": true|false }`
- `GET /api/metrics` mit `Authorization: Bearer <METRICS_TOKEN>` → Datenbankstatus, Anzahl aller Konten (es gibt kein Deaktiviert-Feld), Tag der letzten Anmeldung (Sitzungen leben 30 Tage, danach `null`), Version, `werte.bookings_30d` (in 30 Tagen angelegte Buchungen, nur bestätigte und offene), `werte.last_entry_at` (Tag der zuletzt angelegten Buchung, jeder Status). Keine Personendaten.
- `GET /api/organisation` (Vorschlag für eine Vertragserweiterung, `organisationPath` im Manifest) mit demselben Bearer-Token → `name`, `strasse`, `hausnummer`, `postleitzahl`, `ort`, `land`, `rechnungsEmail`, `ustIdNr`, `vollstaendig`, `geaendertAm`; leere Felder sind `null`. Die Angaben pflegt der Inhaber unter Einstellungen → Organisation & Rechnung, den Namen gibt er schon bei der Einrichtung an.
- `METRICS_TOKEN` schaltet damit zwei Lese-Endpunkte frei (`/api/metrics`, `/api/organisation`), beide nur lesend. `/api/metrics` vergleicht den Parameter `nameAbdruck` (SHA-256-hex des normalisierten Organisationsnamens) und antwortet mit `organisationsnameStimmt` true/false, `null` ohne Namen oder ohne gültigen Abdruck. Die Normalisierung steht in `shared/companyName.ts`, eine Kopie aus saas-instant.
- `POST /api/auth/setup` nach abgeschlossener Einrichtung → 410
