**Download: [Potion-Zeitgeist-Mac.zip](https://github.com/SiggiJava/potion_zeitgeist/releases/download/mac-starter/Potion-Zeitgeist-Mac.zip)** (English below)

## Potion Zeitgeist für den Mac

Die Starter-App startet Potion Zeitgeist mit einem Doppelklick und öffnet es im Browser. Potion Zeitgeist läuft dabei in Docker Desktop, mit eigener Datenbank. Die Daten bleiben bei Updates erhalten.

### Voraussetzungen

- Ein Mac mit Apple-Chip oder Intel und macOS 15 (Sequoia) oder neuer, mindestens 4 GB Arbeitsspeicher. Docker Desktop unterstützt jeweils die aktuelle und die zwei vorherigen macOS-Versionen.
- [Docker Desktop](https://www.docker.com/products/docker-desktop/). Kostenlos für Privatleute und für Firmen mit weniger als 250 Mitarbeitenden und weniger als 10 Mio. $ Jahresumsatz, sonst ist ein Docker-Abo nötig ([Lizenz](https://docs.docker.com/subscription/desktop-license/)).
- Beim ersten Start eine Internetverbindung (etwa 200 MB werden geladen).

### Einrichten

1. Docker Desktop installieren und einmal öffnen, die Nutzungsbedingungen bestätigen. Tipp: In den Einstellungen von Docker Desktop „Start Docker Desktop when you sign in to your computer“ einschalten. Dann läuft Potion Zeitgeist nach jedem Neustart des Macs von selbst.
2. Oben **Potion-Zeitgeist-Mac.zip** laden und die App **Potion Zeitgeist** in den Ordner **Programme** ziehen.
3. Die App öffnen. Beim ersten Mal meldet macOS, dass es die App nicht überprüfen kann, weil sie nicht bei Apple notarisiert ist. Dann **Fertig** klicken, **Systemeinstellungen › Datenschutz & Sicherheit** öffnen, ganz unten bei „Potion Zeitgeist“ **Trotzdem öffnen** klicken und bestätigen. Das ist nur einmal nötig.
4. Die App lädt Potion Zeitgeist, startet es und öffnet es im Browser. Dort wird beim ersten Besuch das Administrator-Konto angelegt.

### Benutzung

- **Öffnen:** die App starten. Läuft Potion Zeitgeist schon, bietet sie an: *Im Browser öffnen*, *Datensicherung erstellen*, *Auf die neueste Version aktualisieren*, *Beenden*. Die Adresse ist http://localhost:4000 und kann auch als Lesezeichen gespeichert werden.
- **Datensicherung:** beim Öffnen über die App automatisch einmal pro Woche, vor jedem Update und jederzeit über das Menü. Die Sicherungen (Datenbank und Schlüssel) liegen unter **Dokumente › Potion Zeitgeist › Backups**. Beim ersten Mal fragt macOS, ob die App auf den Ordner Dokumente zugreifen darf. Bitte die Sicherungen zusätzlich an einem anderen Ort aufbewahren.
- **Wichtig:** Die Daten liegen in Docker Desktop. Docker Desktop zu deinstallieren oder auf Werkseinstellungen zurückzusetzen („Reset to factory defaults“) löscht sie.
- **Einstellungen** (selten nötig): eine Datei `.env` im Ordner `~/Library/Application Support/Potion Zeitgeist`, z. B. `APP_PORT=4001`, wenn Port 4000 schon belegt ist. Alle Einstellungen stehen im [README](https://github.com/SiggiJava/potion_zeitgeist#settings).
- **Probleme:** Das Protokoll steht in `~/Library/Logs/Potion Zeitgeist.log` (die Fehlermeldung der App hat dafür einen Knopf).
- **Sicherung zurückspielen:** mit den Befehlen im [README](https://github.com/SiggiJava/potion_zeitgeist#backup-and-restore), im Terminal im Ordner `~/Library/Application Support/Potion Zeitgeist`.

---

## Potion Zeitgeist for Mac

The starter app starts Potion Zeitgeist with a double click and opens it in the browser. Potion Zeitgeist runs in Docker Desktop, with its own database; the data survives updates.

**Needs:** a Mac with Apple silicon or Intel on macOS 15 (Sequoia) or newer (Docker Desktop supports the current and the two previous versions), at least 4 GB of memory, and [Docker Desktop](https://www.docker.com/products/docker-desktop/) (free for personal use and for companies with fewer than 250 employees and less than $10 million annual revenue, otherwise a paid subscription, see its [license](https://docs.docker.com/subscription/desktop-license/)). The first start downloads about 200 MB.

**Set up:** install Docker Desktop, open it once and accept its terms (tip: turn on "Start Docker Desktop when you sign in to your computer"). Download **Potion-Zeitgeist-Mac.zip** above and drag **Potion Zeitgeist** into **Applications**. Open it. The first time, macOS says it cannot check the app because it is not notarized by Apple: click **Done**, open **System Settings › Privacy & Security**, click **Open Anyway** next to "Potion Zeitgeist" and confirm. This is needed once. On the first visit in the browser you create the administrator account.

**Use:** open the app. When Potion Zeitgeist already runs, it offers to open it in the browser, back it up, update it or stop it. The address is http://localhost:4000. Backups (database and keys) are made weekly when the app is opened, before every update and from the menu, into **Documents › Potion Zeitgeist › Backups**; keep a copy somewhere else as well. The data lives in Docker Desktop: uninstalling it or resetting it to factory defaults deletes the data. Settings go into `~/Library/Application Support/Potion Zeitgeist/.env`, the log is `~/Library/Logs/Potion Zeitgeist.log`. See the [README](https://github.com/SiggiJava/potion_zeitgeist#mac-starter-app) for details.
