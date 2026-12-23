**Download: [Potion-Zeitgeist-Mac.zip](https://github.com/SiggiJava/potion_zeitgeist/releases/download/mac-app/Potion-Zeitgeist-Mac.zip)** (English below)

## Potion Zeitgeist für den Mac

Potion Zeitgeist als eigenständige Mac-App: Doppelklick, und die Zeiterfassung öffnet sich im Browser. Die App bringt alles mit, auch ihre eigene Datenbank. Es muss nichts weiter installiert werden, und sie braucht keine Internetverbindung.

### Voraussetzungen

- Ein Mac mit Apple-Chip oder Intel-Prozessor
- macOS 15 (Sequoia) oder neuer
- Etwa 300 MB freier Speicherplatz

### Einrichten

1. Oben **Potion-Zeitgeist-Mac.zip** laden. Safari entpackt die Datei von selbst, sonst die Zip-Datei doppelt anklicken.
2. **Potion Zeitgeist** in den Ordner **Programme** ziehen.
3. Die App öffnen. Beim ersten Mal meldet macOS, dass es die App nicht überprüfen kann, weil sie nicht bei Apple notarisiert ist. Dann **Fertig** klicken, **Systemeinstellungen › Datenschutz & Sicherheit** öffnen, ganz unten bei „Potion Zeitgeist“ **Dennoch öffnen** klicken und die folgenden Rückfragen bestätigen (**Öffnen**, Passwort). Das ist nur einmal nötig.
4. Die App richtet sich ein (beim ersten Start dauert das etwa eine Minute) und öffnet Potion Zeitgeist im Browser. Dort beim ersten Besuch das Administrator-Konto anlegen.

### Benutzung

- **Öffnen:** die App starten. Sie zeigt ein kleines Fenster, solange sie startet, und öffnet dann den Browser. Ein Klick auf das Symbol im Dock öffnet den Browser erneut. Die Adresse ist http://localhost:4747 und kann als Lesezeichen gespeichert werden.
- **Beenden:** die App wie jede andere beenden (Rechtsklick auf das Symbol im Dock › Beenden, oder ⌘Q). Potion Zeitgeist ist nur erreichbar, solange die App läuft.
- **Nur auf diesem Mac:** Andere Geräte im Netzwerk können Potion Zeitgeist nicht öffnen.
- **Beim Anmelden starten (optional):** Systemeinstellungen › Allgemein › Anmeldeobjekte › „+“ › Potion Zeitgeist.

### Datensicherung

- Die App sichert die Daten von selbst: einmal pro Woche und vor jeder neuen Version. Jederzeit geht es über das Menü **Potion Zeitgeist › Datensicherung erstellen**.
- **Datensicherungen anzeigen** im selben Menü öffnet den Ordner. Jede Sicherung ist ein Ordner mit der Datenbank (`potion_zeitgeist.dump`) und den Schlüsseln (`secrets.env`). Beides gehört zusammen: Ohne die Schlüssel sind Namen und E-Mail-Adressen nicht lesbar.
- Bitte die Sicherungen zusätzlich an einem anderen Ort aufbewahren (z. B. USB-Stick), denn sie liegen auf demselben Mac wie die Daten. Time Machine sichert sie mit.
- **Wiederherstellen:** Menü **Potion Zeitgeist › Datensicherung wiederherstellen …** und den Ordner einer Sicherung wählen. Vorher sichert die App die jetzigen Daten, und sie prüft, ob die Schlüssel zur Sicherung passen. Sicherungen der Docker-Version von Potion Zeitgeist gehen auch (`backup.dump` und `secrets.env.backup` zusammen in einem Ordner).

### Neue Version

Die neue **Potion-Zeitgeist-Mac.zip** laden und die App im Ordner Programme ersetzen. Die Daten bleiben erhalten; beim ersten Start sichert die App sie vorher. Eventuell ist **Dennoch öffnen** noch einmal nötig.

### Wo liegen die Daten?

- Daten und Sicherungen: `~/Library/Application Support/Potion Zeitgeist` (im Finder: Gehe zu › Gehe zum Ordner …)
- Protokolle bei Problemen: Menü **Potion Zeitgeist › Protokolle anzeigen**
- **Deinstallieren:** die App beenden und in den Papierkorb legen. Wer auch die Daten löschen will, löscht zusätzlich die Ordner `~/Library/Application Support/Potion Zeitgeist` (Achtung: Darin liegen auch die Sicherungen) und `~/Library/Logs/Potion Zeitgeist`.

---

## Potion Zeitgeist for Mac

Potion Zeitgeist as a standalone Mac app: double-click it and the time tracking opens in your browser. It brings everything along, including its own database; there is nothing else to install and it needs no internet connection.

**Needs:** a Mac with Apple silicon or Intel, macOS 15 (Sequoia) or newer, about 300 MB of free disk space.

**Set up:** download **Potion-Zeitgeist-Mac.zip** above and drag **Potion Zeitgeist** into **Applications**. Open it. The first time, macOS says it cannot check the app because it is not notarized by Apple: click **Done**, open **System Settings › Privacy & Security**, click **Open Anyway** next to "Potion Zeitgeist" and confirm the questions that follow (**Open**, your password). This is needed once. The first start takes about a minute; then the app opens Potion Zeitgeist in the browser, where you create the administrator account.

**Use:** open the app; it shows a small window while it starts and then opens the browser (http://localhost:4747). Clicking the Dock icon opens the browser again. Quit the app like any other (Dock › Quit, or ⌘Q). Potion Zeitgeist is available while the app runs, and only on this Mac. To start it when you log in: System Settings › General › Login Items › "+".

**Backups:** weekly, before every new version and from the menu (**Create Backup**, **Show Backups**). Each backup is a folder with the database (`potion_zeitgeist.dump`) and the keys (`secrets.env`); both belong together. Keep copies somewhere else as well. **Restore Backup …** takes such a folder (or a backup of the Docker version: `backup.dump` with `secrets.env.backup` in one folder), saves the current data first and checks that the keys match the backup.

**New version:** download the new zip and replace the app in Applications; the data stays and is backed up on the first start.

**Data:** `~/Library/Application Support/Potion Zeitgeist` (data and backups); logs via **Show Logs** in the menu. To uninstall, quit the app and move it to the Trash; to delete the data too, delete `~/Library/Application Support/Potion Zeitgeist` (it holds the backups as well) and `~/Library/Logs/Potion Zeitgeist`.
