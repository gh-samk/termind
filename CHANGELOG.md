# Changelog

## Unveröffentlicht

### Neu

- Organisation und Rechnungsdaten (B2B): Der Organisationsname ist Pflicht bei der Einrichtung, Anschrift, Rechnungs-E-Mail und USt-IdNr. pflegt der Inhaber unter Einstellungen → Organisation & Rechnung. Neuer Pflichtschritt in „Erste Schritte“; bestehende Instanzen sehen ihn als offen. `GET /api/organisation` (mit `METRICS_TOKEN`) und der Namensabgleich `nameAbdruck` in `/api/metrics` machen die Angaben für SaaS-Instant lesbar
- Betrieb über SaaS-Instant/Coolify: `docker-compose.coolify.yml` und `saas-instant.manifest.yaml`. Neue Endpunkte `GET /api/setup-status` und `GET /api/metrics` (nur mit `METRICS_TOKEN`, mindestens 32 Zeichen). `SMTP_*` legt beim Start den Postausgang an, solange im Admin noch keiner gespeichert ist. Mit `SETUP_TOKEN` aus der Umgebung steht der Einrichtungslink nicht mehr im Log
- Cloud-Skript: Jede Instanz hat ein Manifest `instance.env` (Domain, Version, Limits, Kunde, Kontakt, Tarif). `compose.yml` und Caddy-Datei werden daraus erzeugt, siehe `docs/INSTANZ-MANIFEST.md`
- Neue Befehle `render` (nach Änderung am Manifest neu erzeugen) und `adopt` (bestehende Instanzen übernehmen). `list` zeigt Version, Kunde und Tarif
- Neue Instanzen laufen mit der festen Version `1.0` statt `latest`. `update` zieht das Image passend zur `IMAGE_TAG` jeder Instanz
- Backups enthalten `instance.env`, die Anzahl lokaler Backups steht je Instanz im Manifest (`HOST_BACKUP_KEEP`)
- Der Einrichtungscode liegt in `data/setup-token` statt in der `compose.yml`
- Cloud-Skript, Härtung: Backup und Restore folgen keinen Symlinks in `data/`, ein fehlgeschlagenes Backup bricht `update` ab, `BACKUP_KEEP` wird geprüft (ganze Zahl ab 1) und das frische Backup bleibt immer erhalten, Domains werden exakt verglichen, `instance.env` und `compose.yml` haben Modus 600, `update --all` macht bei einem fehlgeschlagenen Backup mit den übrigen Instanzen weiter (Gesamtergebnis: Fehler), Dateien aus `data/` werden nur noch als begrenzte Kopie mit Zeitlimit gelesen (`TERMIND_TIMEOUT`, Standard 300 Sekunden), `restore` verlangt einen vollständigen Pfad (beginnt mit `/`) und lehnt Quellen in fremden Instanzordnern und Symlinks ab, schreibende Befehle sperren sich gegenseitig (`flock`), `restore` startet die Instanz bei einem Fehler mit dem alten Stand neu, `create` räumt bei Fehlern auf und gibt bei einem Caddy-Fehler nur eine Warnung aus

### Hinweise für Betreiber

- Eine bereits abgeschlossene Einrichtung beantwortet `POST /api/auth/setup` jetzt mit 410 statt 409
- Cloud-Betrieb: Bestehende Instanzen einmal mit `termind-cloud adopt --all` übernehmen. Dabei werden `compose.yml` und Caddy-Datei neu erzeugt und die Container neu gestartet. Ohne Manifest funktioniert `update` nicht
- `adopt` übernimmt nur unveränderte, vom Skript erzeugte Instanzen: Die `compose.yml` und die Caddy-Datei werden aus der früheren Vorlage nachgebaut und müssen identisch sein, der Einrichtungscode muss aus 48 Hex-Zeichen bestehen. Bei Abweichungen (von Hand geändert, zusätzliche Umgebungsvariablen, `env_file`, `ports`), fremdem Image (`TERMIND_REPO=<repo>` setzen) oder Digest bricht es für diese Instanz ab, ohne etwas anzulegen. Dann `instance.env` von Hand anlegen und `render <name>` ausführen
- `TERMIND_IMAGE` heißt jetzt `TERMIND_REPO` (ohne Tag) und `TERMIND_TAG` (Version für neue Instanzen, Standard `1.0`)

## 1.0.0 – 2026-11-16

### Neu

- Einrichtung: Feld für den Einrichtungscode (Code oder ganzer Link), früh geprüft. Der Link wird bis zur Einrichtung alle 10 Minuten neu ins Log geschrieben. `SETUP_TOKEN` bleibt optional
- Mail-Assistent mit Anbieter-Vorlagen und „Verbindung testen“ vor dem Speichern, Fehler in Klartext
- Checkliste „Erste Schritte“ mit Fortschritt, Willkommens- und Abschlusskarte, Dialog nach der ersten Terminseite
- Einbetten auch für die Profilseite, mit Anleitung für WordPress, Wix und Jimdo
- „Passwort vergessen?“ per Mail-Link, 10 Ersatzcodes für die Zwei-Faktor-Anmeldung, Notfallbefehl `reset-password <email> [--disable-2fa]`
- Direkt-Knöpfe „Bestätigen“ und „Ablehnen“ in der Anfrage-Mail (sichere Einmal-Links, ausgeführt erst nach Klick auf der Seite)
- Termine verschieben und selbst eintragen (auch ohne Mail an den Gast und außerhalb der Verfügbarkeit), Karte „Heute“, Filter nach Terminseite und Zeitraum, Reiter „Abgesagt“, frühere Termine eines Gasts
- Gäste: Kalender-Knöpfe „Apple / Outlook (.ics)“ und „Google Kalender“, freundliche Fehlerseiten, Ausweg bei gerade vergebener Zeit
- Mail-Platzhalter `{tag}` („heute“, „morgen“, „am Donnerstag, …“) und eigene Texte für Absage-Varianten
- MCP: `list_bookings` kennt die Ansicht „cancelled“, „past“ zeigt keine Abgesagten mehr

### Verbessert

- Verständliche deutsche Fehlermeldungen, die stehen bleiben, bis du sie schließt. Rückgängig bei Ausnahmen
- Rückfrage vor dem Entfernen von Kalendern, Webhooks, Schlüsseln, Zugängen und Passkeys
- Einstellungen neu geordnet, selten Gebrauchtes in der Gruppe „Erweitert“. Fachbegriffe in Klartext mit ?-Erklärungen
- Barrierefreiheit: größere Touch-Flächen, Bedienung per Tastatur, bessere Kontraste
- Zeitzonen-Auswahl mit Klarnamen. Profil und Verfügbarkeit teilen eine Zeitzone
- Gastseiten: Zeitzone sichtbar, Zeiten als Start–Ende, überarbeitete Seite zum Verwalten (Rückfrage, „Bisher“, vergangene und abgesagte Termine), Ladeplatzhalter, Formularfehler am Feld, Dunkelmodus nach Systemeinstellung (eingebettet bleibt es hell, mit `?theme=dark` erzwingbar)
- Mails: Gastgeber genannt, Datum und Uhrzeit im Betreff, Zeiten in der Zeitzone des Gasts, „Zum Kalender hinzufügen“, „Bisher“ bei Verschiebungen, genau ein Kalenderteil pro Mail
- Antworten auf Mails gehen an die richtige Person: Gast-Mails an dich bzw. die Adresse „Antworten an“, Mails an dich an den Gast
- Mail-Vorschau breiter, mit Handy-Ansicht
- Gastgeber-Alltag: Notiz speichert automatisch, Warnung bei ungespeicherten Änderungen, Speichern-Leiste und „Meine Seite“ samt Vorschau auch auf dem Handy

### Sicherheit

- „Passwort vergessen“-Link: 30 Minuten gültig, einmalig, beendet alle Sitzungen. Limits: 3 Anfragen pro Stunde je Adresse, 10 in 15 Minuten je IP
- Direkt-Knöpfe in Mails verfallen nach 7 Tagen, bei Terminbeginn und bei jeder Änderung der Anfrage
- Das gespeicherte SMTP-Passwort gilt nur noch für denselben Server, Port, dieselbe Verschlüsselung und denselben Benutzer

### Hinweise für Betreiber

- **Vor dem Update ein Backup machen.** Die Datenbank-Migrationen 0004 und 0005 laufen beim Start automatisch
- Mailserver in privaten Netzen (auch `127.0.0.1`) werden wie Kalender-Adressen abgelehnt, beim Speichern, Testen und Versenden. Wer ein lokales Mail-Relay nutzt, setzt `ALLOW_PRIVATE_HOSTS=true` (in `.env` und in `docker-compose.yml` unter `environment`)
- Hinter einem Reverse Proxy muss `TRUST_PROXY=true` gesetzt sein (im mitgelieferten Setup schon der Fall)
- Notfallbefehl bei Aussperrung: `docker compose exec termind node server/index.js reset-password <email> [--disable-2fa]`

## 0.1.0

Erste öffentliche Version.

- Buchungsseiten (DE/EN) mit Kalender, Zeitzonen, eigenen Formularfeldern, Einwilligung und Bestätigungsmodus
- Terminseiten mit Ort, Puffern, Vorlauf, Buchungsfenster, Raster und Erinnerungen
- Verfügbarkeit mit mehreren Zeitfenstern pro Tag und Ausnahmen
- Kalender-Abgleich per CalDAV (lesen und schreiben) und ICS-Abo
- Mails über eigenes SMTP mit Kalenderdatei, editierbare Texte mit Vorschau
- Gäste verschieben und sagen ab per persönlichem Link
- Einbett-Script (inline, Popup, schwebend)
- MCP-Server mit API-Schlüsseln und OAuth 2.1 (für Connectors von KI-Assistenten), Vorschau und Bestätigung für kritische Aktionen, KI-Protokoll
- Webhooks mit HMAC-Signatur
- Datenschutz: Anonymisierung nach Frist, Auskunft und Löschung
- Anmeldung mit Passwort, Passkeys und TOTP
- Docker-Image (amd64/arm64), Caddy-Setup, Verwaltungs-Skript für viele Instanzen, automatische Backups
