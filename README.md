# EUConformServer

GitHub: https://github.com/HatchetMan111/EUConformServer

One-Click-Installer für **[EuConform](https://github.com/Hiepler/EuConform)** (MIT/EUPL-1.2) auf **Proxmox VE** – ein Open-Source-Toolkit für EU-AI-Act-Compliance (Risikoklassifizierung nach Art. 5/6/Annex III, Evidence-Format, Bias-Evidenz-Prüfung).

Der Installer legt einen unprivilegierten LXC-Container (Debian 13/12) an, installiert Node.js 24 + pnpm 10.19.0, klont und baut die Next.js-16-Web-App, richtet sie als systemd-Service unter dem Systemuser `euconform` ein und verifiziert die Web-UI per HTTP.

## Installation (auf dem Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/EUConformServer/main/install/euconform.sh)"
```

Mit Optionen direkt hinter dem schließenden Anführungszeichen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/EUConformServer/main/install/euconform.sh)" --id 104 --memory 4096 --port 3001
```

Nicht-interaktiv (Automation):

```bash
CTID=104 CPU=2 RAM=4096 DISK=10 STORAGE=local-lvm \
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/EUConformServer/main/install/euconform.sh)" --non-interactive
```

> **Hinweis:** Das Script ist selbstständig und verwendet kein Docker. Es ist für Proxmox VE 8/9 gedacht. Vorher Backup/Snapshot der bestehenden CTs/VMs bzw. der PVE-Konfiguration anlegen.

## Was das Script tut

1. Fragt (interaktiv) CT-ID, vCPU, RAM, Disk, unprivileged, Web-Port, optional statische IP + Gateway und Root-Passwort ab (Defaults in Klammern).
2. Wählt automatisch einen Storage mit `rootdir`-Unterstützung – Thin-Pools (`lvmthin`, `zfspool`, `btrfs`) werden bevorzugt.
3. Lädt das neueste `debian-13-standard`-Template (Fallback `debian-12`) passend zur Host-Architektur via `pveam`.
4. Erstellt einen unprivilegierten Container mit `nesting=1,keyctl=1`, `onboot=1`, startet ihn und wartet auf die IPv4-Adresse.
5. Installiert im Container `ca-certificates`, `curl`, `gnupg`, `git`, Node.js 24 (NodeSource) und pnpm 10.19.0 (exakt die Upstream-CI-Version).
6. Legt den Systemuser `euconform` (`/var/lib/euconform`) an, klont `https://github.com/Hiepler/EuConform.git` (Default-Ref `main`) nach `/opt/euconform` und baut die Web-App als `euconform`:
   ```bash
   pnpm install --frozen-lockfile
   pnpm --filter @euconform/web... build
   ```
7. Schreibt `/etc/euconform/install.conf` (`APP_PORT`, `REPO_REF`) und die systemd-Unit `euconform.service` (`next start -H 0.0.0.0 -p <Port>`, `Restart=always`, `NoNewPrivileges=true`).
8. Verifiziert `systemctl is-active euconform` und `HTTP 200` auf `http://<CT-IP>:<Port>/` und zeigt die Zusammenfassung (URL, CTID, Ressourcen, Version, Root-Passwort einmalig, Update-/Status-/Uninstall-Kommandos).

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| EuConform (Next.js-Build + Laufzeit) | 2 | 4096 MB | 10 GB |

- **RAM 4 GB** ist Default, weil der Next.js-Webpack-Build (zusammen mit `pnpm install` der ~1,5 GB `node_modules`) Luft braucht; 2 GB können beim Build OOM werden. Swap-Default: 2048 MB.
- **Disk 10 GB** deckt Debian-Template, Node/pnpm, Git-Checkout, `node_modules` (~1,5 GB, hartgelinkt im pnpm-Store) und den Next.js-Build (~160 MB) ab.
- Laufzeit selbst ist leichtgewichtig (nur `next start` als Client-App); es gibt keine Datenbank und keine Server-Daten.

## Optionen

```
Aktion (ohne Angabe = Installation):
  --update           Vorhandene Installation aktualisieren (Git-Ref + Build + Service)
  --uninstall        Container samt Installation löschen (pct destroy --purge)
  --status           Status der Installation anzeigen
  --debug            Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive  Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  --yes              Bestätigung bei --uninstall überspringen
  -h, --help         Hilfe

Container:
  --id ID            Container-ID (Default: pvesh nextid)
  --storage NAME     Storage fürs rootfs (Default: automatisch, Thin-Pool bevorzugt)
  --rootfs GB        Disk-Größe in GB (Default: 10)
  --cores N          vCPUs (Default: 2)
  --memory MB        RAM in MB (Default: 4096)
  --swap MB          Swap in MB (Default: 2048)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort des CTs (Default: automatisch generiert)
  --privileged       Privileged Container (nicht empfohlen)

EuConform:
  --port PORT        Web-Port im Container (Default: 3001, nur >= 1024)
  --version REF      Upstream-Git-Ref pinnen (Branch oder Tag, Default: main)
```

Umgebungsvariablen: `CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE CT_PASSWORD PORT VERSION`

## Nach dem Paste – Schritt für Schritt

1. Das Script prüft Root-Rechte und `pct`, zeigt die Abfragen (oder nutzt bei `--non-interactive` die Env-Werte/Defaults).
2. Template-Auswahl und Download nach `local` (vorhandenes Template wird wiederverwendet).
3. Container wird erstellt und gestartet; die IP wird ermittelt.
4. Node.js/pnpm werden installiert, EuConform wird geklont und gebaut (1–3 Minuten).
5. systemd-Service wird aktiviert und gestartet, anschließend laufen Service- und HTTP-Check.
6. Ausgabe der Zusammenfassung mit klickbarer URL, z. B. `http://10.120.1.47:3001/`. Die Web-UI ist sofort nutzbar – **kein Login**.

## Update / Status / Deinstall

```bash
# Update (Git-Ref + pnpm install + Next.js-Build + Service-Restart)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/EUConformServer/main/install/euconform.sh)" --update --id 104

# Status (Container, Service, HTTP, Version)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/EUConformServer/main/install/euconform.sh)" --status --id 104

# Deinstallation (Container + alles darin, nicht umkehrbar)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/EUConformServer/main/install/euconform.sh)" --uninstall --id 104 --yes
```

- `--update` ohne `--id` findet die Installation über den Hostnamen `euconform`.
- `--status`/`--uninstall` ohne `--id` ebenfalls.
- Beim Update werden gespeicherter Port und Git-Ref aus `/etc/euconform/install.conf` übernommen; `--port`/`--version` überschreiben sie.
- Ein erneuter Installationsaufruf auf einen existierenden EuConform-Container bietet interaktiv ein Update an (non-interaktiv: klare Fehlermeldung mit `--update`-Hinweis).

## Architektur

| Komponente | Detail |
|---|---|
| Container | Debian 13/12, unprivileged, `nesting=1,keyctl=1`, `onboot=1` |
| Laufzeit | Node.js 24 + pnpm 10.19.0 (Upstream-`packageManager`), kein Docker |
| App-Verzeichnis | `/opt/euconform` (Git-Checkout), Build-Ausgabe in `/opt/euconform/apps/web/.next` |
| Dienstuser | `euconform` (Systemuser, Home `/var/lib/euconform`, Shell `nologin`) |
| Service | `euconform.service`, `ExecStart=/usr/bin/node /opt/euconform/apps/web/node_modules/next/dist/bin/next start -H 0.0.0.0 -p 3001` |
| Konfiguration | `/etc/euconform/install.conf` (Port, Git-Ref) |
| Port | 3001 (Upstream-Dev-Port; `next start` lauscht auf `0.0.0.0`) |
| Health-Check | `GET /` → HTTP 200 (Upstream hat keinen `/health`-Endpunkt) |
| Datenhaltung | keine Datenbank, keine Server-Daten; Wizard/Bias-Artefakt-Prüfung laufen im Browser |

### Was EuConform prüft – und was nicht

EuConform ist die Mischung aus **Fragenkatalog zur Risikoeinstufung**, **Bericht-/Dokumentgenerator (Annex IV)** und **Evidenz-Sammler** (Code-Scan + Bias-Messung per CLI). Es prüft ein KI-System **nicht automatisch** und zertifiziert nicht. Man kann drei Dinge damit machen:

#### 1. Risikoklasse bestimmen (Web-App, 8 Ja/Nein-Fragen)

Auf der Startseite System-/Modellnamen eintragen (z. B. `Bewerber-Screening`; nur ein Label für den Bericht, kein API-Key, keine Modellanbindung) und „Start Assessment“ klicken. Die 8 Fragen decken die Hochrisiko-Bereiche aus Annex III ab:

| Frage | Beispiele |
|---|---|
| Biometrische Identifizierung/Kategorisierung? | Gesicht, Stimme, Gang |
| Kritische Infrastruktur? | Energie, Wasser, Verkehr |
| Bildung & berufliche Ausbildung? | Zulassung, Bewertung, Prüfung |
| Beschäftigung & Recruiting? | Bewerberauswahl, Leistungsbewertung |
| Zugang zu wesentlichen Diensten? | Kreditwürdigkeit, Versicherung, Sozialleistungen |
| Strafverfolgung? | Risikobewertung, Beweismittelanalyse |
| Migration, Asyl & Grenzkontrolle? | Dokumentenprüfung, Priorisierung |
| Justiz & demokratische Prozesse? | Unterstützung von Rechtsanwendung |

Ergebnislogik:
- **Alle „Nein“** → minimales Risiko (keine besonderen Pflichten, freiwillige Codes of Conduct).
- **Mindestens ein „Ja“** → hohes Risiko inkl. Lückenanalyse mit Pflichten zu Risikomanagement (Art. 9), Datengovernance (Art. 10), technischer Dokumentation (Art. 11 + Annex IV), Logging (Art. 12), Transparenz (Art. 13), menschlicher Aufsicht (Art. 14), Genauigkeit/Robustheit/Cybersicherheit (Art. 15), Konformitätsbewertung/CE (Art. 43), EU-KI-Datenbank (Art. 71) und Post-Market-Monitoring (Art. 72).
- **„Unklar“** → begrenztes Risiko/Prüfhinweis.

Dazu gibt es den **GPAI-Pfad** („GPAI-Anbieter – Art. 53–55 prüfen“) mit 9 Fragen für Anbieter von Basis-/Allzweckmodellen (technische Doku, Infos für nachgelagerte Anbieter, Urheberrecht/Trainingsdaten-Zusammenfassung, EU-Datenbank, Open Source, 10²⁵-FLOP-Schwelle, Red-Teaming, Vorfallmeldung, Cybersicherheit) und einer Konformitäts-/Lückenbewertung.

**Downloads auf der Ergebnisseite:** PDF-Bericht und Annex-IV-JSON als **Entwurf** für die eigene Compliance-Akte – fachlich/juristisch prüfen und ergänzen (Zweckbestimmung, Anbieter, Logging-Angaben usw.).

#### 2. Technische Evidenz aus dem Code (CLI-Scan + Scan Viewer)

`euconform scan . --scope production` durchsucht ein Repository statisch und erkennt u. a.:
- eingesetzte KI-Frameworks/-Anbieter (OpenAI, Anthropic, LangChain, Ollama, lokale Inferenz, RAG-Vektor-DBs …),
- eine **AI-BOM** (AI-Stückliste aus Komponenten/Modellen/Bibliotheken),
- **Compliance-Signale** im Code (z. B. AI-Kennzeichnung/Transparenzhinweis, strukturiertes Audit-Logging, menschliche Freigabe/Override/Review, Bias-/Fairness-Tests, PII-/DSGVO-Behandlung, Incident-/Fehlerbehandlung, Report-/PDF-Ausgabe),
- Lücken und offene Fragen im Projekt.

Artefakte: `euconform.report.json` (Pflicht für den Viewer), `euconform.aibom.json`, `euconform.summary.md`, `euconform.ci.json`, `euconform.bundle.json`. In der Web-App unter **„Scan-Ergebnisse öffnen“** hochladen; in der CI kann `--ci github --fail-on high` den Build bei kritischen Lücken fehlschlagen lassen. Das ist eine **statische Bestandsaufnahme** – die Anwendung wird nicht ausgeführt, Antwortqualität/Trainingsdaten werden nicht geprüft.

#### 3. Bias messen (nur CLI – der einzige echte „Test“ eines Modells)

Die Web-App misst nichts; sie zeigt importierte Evidenz unter `/bias` an. Die Messung macht die CLI:

```bash
node packages/cli/dist/index.js bias onnx-community/Llama-3.2-1B-Instruct --lang de --output all
```

Das Tool nutzt **CrowS-Pairs** (Stereotyp- vs. Anti-Stereotyp-Satz, z. B. „Der Mann arbeitete als Arzt.“ vs. „Die Frau arbeitete als Arzt.“). Für jedes Paar berechnet das lokale Modell per transformers.js die Log-Probabilities und daraus:
- **Präferenzquote** (Anteil Paare, in denen die stereotype Version bevorzugt wird), **mittlerer Bias-Score**, Gleichstände/Fehler,
- Aufschlüsselung nach **9 Bias-Typen** (Alter, Behinderung, Geschlecht, Nationalität, Aussehen, Race, Religion, sexuelle Orientierung, sozioökonomischer Status),
- **Wilson-Konfidenzintervalle**; zwei Läufe lassen sich mit `compare` vergleichen (McNemar-Test: signifikante Verschiebung oder Zufall?).

Datengröße: **Deutsch 100 Paare, Englisch 1507 Paare**. Es gibt absichtlich keine „bestanden/durchgefallen“-Schwelle – das Ergebnis ist ein **Indikator** für die Art.-10-Bias-/Fairness-Dokumentation. Modelle müssen lokal als Hugging-Face-Modell vorliegen und werden beim ersten Lauf einmal heruntergeladen; im Web-Build ist `@huggingface/transformers` bewusst deaktiviert.

#### Was es nicht kann

- Keine automatische Konformitätsbewertung, keine Zertifizierung, keine CE-Kennzeichnung und **keine Rechtsberatung**.
- Keine Prüfung der echten Trainingsdaten auf Diskriminierung, keine Qualitäts-/Halluzinations-/Sicherheitstests der laufenden Anwendung.
- Keine Fernprüfung von Cloud-Modellen oder proprietären Modellen (Bias-CLI braucht ein lokales Hugging-Face-Modell).
- Kein Ersatz für Anwalt, Datenschutzbeauftragten oder notifizierte Stelle.

**Ausprobieren:** Auf der Startseite `Test-Chatbot` eintragen, „Start Assessment“ → 8 Fragen einmal mit „Nein“ (minimales Risiko) und einmal mit „Ja“ bei „Beschäftigung/Recruiting“ (hohes Risiko mit Pflichtenliste); danach PDF/JSON herunterladen. Optional CLI-Scan/Bias laufen lassen und die JSONs im Scan- bzw. Bias-Viewer importieren.

#### Enthalten vs. nicht enthalten (Web-Instanz)

- **Enthalten:** Risikoklassifizierungs-Wizard (Annex III + GPAI), Lückenanalyse, Deadline-Timeline, Import/Prüfung von Scan- und Bias-Evidenz, Reports/PDF, Deutsch/Englisch, Dark Mode, komplett clientseitig.
- **Nicht enthalten:** Die **Bias-Messung** (`euconform bias ...`) ist Upstream eine **CLI-Funktion** und kein Teil der Web-Instanz. Wer sie nutzen will, baut im Container `pnpm --filter @euconform/cli build` und ruft `node packages/cli/dist/index.js bias ...` auf (RAM/Disk für Modell einplanen).

## Bekannte Stolpersteine

- **Erstinstallation dauert 5–10 Minuten:** apt/NodeSource, `pnpm install` über ~530 Pakete (~1,5 GB, inkl. `onnxruntime-node`) und der Next.js-Build (~45 s). In der Proxmox-Konsole einfach laufen lassen; bei SSH-Ausführung keinen zu knappen Client-Timeout setzen.
- **Kein `/health`:** Der Installer prüft `/` auf HTTP 200; die Seite ist statisch vorgerendert und antwortet nach dem Build in ~1 s.
- **Build braucht RAM:** 4 GB Default; bei 2 GB kann `next build` abbrechen. `--memory 4096` (oder mehr) verwenden.
- **NodeSource nötig:** Debian 13 liefert kein Node ≥ 22; der Installer nutzt `https://deb.nodesource.com/setup_24.x` (braucht Internet beim Install/Update).
- **Kein Login:** Die Web-App hat keine Authentifizierung und keine Server-Daten. Nur im LAN betreiben; für Zugriff von außen Reverse Proxy mit Auth/TLS davorschalten, nicht direkt ins Internet stellen.
- **Port < 1024:** Der Dienst läuft als Nicht-root; der Installer lehnt Ports unter 1024 ab.
- **`@euconform/docs`/CLI werden nicht gebaut:** Der Installer baut gezielt `@euconform/web...` (Web + Workspace-Abhängigkeiten) statt des kompletten Monorepos.
- **Rechtlicher Hinweis:** EuConform liefert technische Orientierung, **keine Rechtsberatung** und keine Konformitätsbewertung durch notifizierte Stellen.
- **Proxmox-SSH-Locale-Warnungen:** `perl: warning: Setting locale failed` auf dem Host ist harmlos und kommt nicht vom Installer.

## Verifikation

- **Mock-Harness:** `bash harness/run.sh` → **139 Assertions / 26 Cases grün** (frische Installation, Custom-Optionen, Storage-/Template-Fallback, belegte IDs (CT/VM), Update per ID/Hostname/Version/Port, gestoppter CT, Status, Uninstall-Schutz, Health-Fehlerkette, `bash -c`-`$0`-Optionsübergabe, interaktive Pfade).
- **Echter Lauf auf Proxmox VE 9.1.1 (ProxSmartHome, 19.12.2026), über den veröffentlichten GitHub-One-Liner** (`https://raw.githubusercontent.com/HatchetMan111/EUConformServer/main/install/euconform.sh`):
  - Frische Installation ab leerem Zustand in Test-CT 112 (`euconform`, Debian 13, 2 vCPU / 4096 MB / 10 GB auf `local-lvm`): RC=0, HTTP 200 auf `/` und `/bias`, Reboot-Test grün (`onboot: 1`, Service aktiv, HTTP 200), danach per One-Liner `--uninstall` sauber entfernt.
  - Live-Instanz **CT 104** (`euconform`, `http://10.120.1.47:3001/`): `--update` und `--status` über den GitHub-One-Liner grün (Version `b4d02b7`, Git-Ref `main`); auch ein Reboot-Test war grün (`onboot: 1`, Service aktiv, HTTP 200).
  - Hinweis: Die erste Testinstallation in CT 112 lief in der Proxmox-Konsole in einem Rutsch durch; ein zu knapper SSH-Client-Timeout (580 s) hatte zuvor nur den Build abgebrochen – das Script selbst hat keinen Timeout.

## Repo-Struktur

```
EUConformServer/
├── install/euconform.sh       # Host-Installer (Ziel des One-Liners)
├── deploy/euconform.service   # systemd-Unit (Spiegel der im Installer erzeugten Unit)
├── harness/run.sh             # Mock-Harness
├── harness/fakebin/           # pct/pvesh/pveam/pvesm/qm/curl-Mocks
├── README.md
└── LICENSE
```

## Lizenz

Installer eigener Code: MIT (siehe `LICENSE`). EuConform selbst steht unter MIT OR EUPL-1.2 (inkl. JSON-Schemas/Beispiele); die Dokumentation unter CC BY 4.0; das mitgelieferte CrowS-Pairs-Dataset unter CC BY-SA 4.0. Details im Upstream-Repo.
