# Fundus 2 nach der Projektprüfung

Stand vom 22. Dezember 2026 im lokalen Arbeitsverzeichnis. Die Änderungen betreffen den aktiven Flutter-Workspace.

## Vor dem Update und beim Gerätewechsel

1. Sichere die vorhandene Bibliothek vor dem ersten Öffnen mit der neuen Version. Bewahre die Medien separat und mit ihren relativen Pfaden auf. Aktualisiere alle beteiligten Apps gemeinsam. Ältere Versionen können den Index nach der Migration auf Schema 29 nicht mehr öffnen.
2. Öffne **Einstellungen → Geräte & Abgleich** im Standardprofil. Vergleiche je Bibliothek den letzten vollständigen Erfolg, offene Änderungen, Fehler und den Zeitpunkt der geprüften Sicherung. Ein fehlgeschlagener Abruf zählt als Versuch. Du kannst einen fehlenden Index neu abrufen oder gezielt fehlgeschlagene Übertragungen wiederholen.
3. Prüfe das Journal des gewünschten Geräts. Bei neuen Konflikten bewahrt Fundus beide Positionen samt Datei und Revision auf. Die Alternative lässt sich übernehmen, solange keine neuere Änderung dagegen spricht. Alte Einträge ohne eindeutige Version dienen als Verlauf.
4. Erstelle unter **Einstellungen → Serverwartung** eine aktuelle Sicherung auf einem anderen Datenträger. Stelle sie auf dem Ziel in einen neuen Ordner wieder her. Übertrage die Medien separat und prüfe wichtige Lesestände, Notizen und Bewertungen vor dem Löschen des Originals.

Der Abgleich verarbeitet alle eingebundenen Bibliotheken je Gerät. Der Hintergrundabruf arbeitet aufsteigend mit Änderungsnummern und bestätigt nur verarbeitete Einträge. Bewertungen werden auch ohne Wiedergabestand berücksichtigt. Beim Löschen bleibt der Zeitpunkt für andere Geräte erhalten. Schema 29 behält bei doppelten Werkbewertungen je Profil die jüngste Stimme. Freie Werknotizen haben eigene Identitäten und werden ebenfalls abgeglichen.

## Sichern und schützen

- Die ZIP-Sicherung enthält einen SQLite-Schnappschuss, Fundus-Metadaten, Bilder und Begleitdateien aller Profile. Dazu gehören auch geschützte Inhalte in den Metadaten. Medien und Geräteschlüssel bleiben separat. Fundus prüft vor der Übernahme eine Testwiederherstellung mit Dateiinhalten, Pfaden und Datenbank. Namen mit `#` und Prozentzeichen bleiben erhalten.
- **Automatische Sicherung** prüft bei geöffneter App und beim erneuten Öffnen, ob der Termin fällig ist. Du kannst einen Abstand von 1, 7 oder 30 Tagen einstellen. Erst nach erfolgreicher Prüfung entfernt Fundus überzählige Sicherungen, die der Plan selbst angelegt hat. Bei geschlossener App läuft kein Systemdienst.
- **Passwortschutz** verschlüsselt das Sicherungsarchiv einschließlich der ursprünglichen Dateinamen. Verwende mindestens zwölf Zeichen und verwahre das Passwort separat. Automatische Pläne verwenden den sicheren Gerätespeicher. Die Schutz-PIN ersetzt das Passwort nicht.
- **Weitergabekopie** kopiert ausgewählte ungeschützte lokale Medien ohne persönliche Fundus-Daten. Originaldateinamen und eingebettete Metadaten bleiben erhalten.
- **Einstellungen → Schutzmodus** bietet eine Sperrfrist bei Inaktivität und eine Sperre beim Wechsel in den Hintergrund. Diese Optionen schützen die Anzeige in der App. Sie verschlüsseln die Medien im Bibliotheksordner nicht.
- **Einstellungen → Bibliotheken** verwaltet lokale Profile mit getrennten Ständen, Favoriten, Bewertungen, Notizen und Statistiken. Fundus startet im Standardprofil. Persönlicher Geräteabgleich und Fernwiedergabe verwenden weiterhin das Standardprofil. Zusätzliche Profile sind keine eigenständigen Serverkonten.

## Bestände prüfen und Inhalte finden

**Serverwartung → Bibliotheksprüfung** zeigt Lücken in Reihen, fehlende Dateien und verwaiste Indexeinträge, mögliche Dubletten und Metadatenkonflikte. Die Vorschau verändert die Bibliothek nicht. Der ausführliche Vergleich prüft gleich große Dateien nach Inhalt und kontrolliert unterstützte Archive innerhalb festgelegter Größenlimits. Er kann keine lückenlose Dekodierprüfung jeder Audio- oder Videodatei leisten.

**Suche → Inhalte durchsuchen** findet Notizen, Markierungen, Kapitel und Buchtext. Treffer mit Positionsangabe springen zur Textstelle oder Spielzeit. Die Suche berücksichtigt die Sichtbarkeit im Schutzmodus. Sie liest lokal verfügbare EPUB-, Text-, Markdown- und HTML-Dateien bis 128 MiB und liefert höchstens 200 Treffer. Für gescannte Dokumente und PDF-Inhalte gibt es keine Texterkennung.

## Startseite, Medienwelten und TV

Öffne **Regale, Medienwelten & TV** auf der Startseite oder in den Einstellungen. Die Konfiguration bleibt je Bibliothek und Profil auf diesem Gerät.

- Kombiniere für ein Regal Regeln mit **alle** oder **mindestens eine**. Für eine Fahrt kannst du beispielsweise Favoriten und ungehörte Folgen wählen, je Werk drei Dateien einstellen und für alle Offline-Regeln des Geräts zusammen 2 GB vorgeben. Die Vorschau zeigt Downloads, Platzbedarf und mögliche Bereinigungen vor der Ausführung.
- Verbinde Bücher, Hörbücher, Filme und weitere Werke in einer Medienwelt. Wähle die Reihenfolge nach Veröffentlichung, Handlung oder eigener Sortierung. Hefte Gruppen auf der Startseite an und ordne die Bereiche nach Wunsch.
- Lokale Empfehlungen verwenden unter anderem Nutzung, Favoriten und Bewertungen. Die Oberfläche zeigt den Grund für einen Vorschlag und erlaubt das Ausblenden.
- Ein Sender erstellt aus Videos mit bekannter Laufzeit ein fortlaufendes Programm. Du kannst zur aktuellen Position einsteigen oder die Sendung von vorne beginnen. Videos ohne ermittelbare Dauer bleiben aus dem Zeitplan.

**Serverwartung** zeigt den Zustand des Hosts, Geräte mit Zugriff in den letzten zwei Minuten, laufende Streams, übertragene Daten und Abgleichaktivität. Bei SMB-Freigaben weiterhin einen schreibenden Host je Bibliothek verwenden und weitere Geräte über die API verbinden.

## Technik und Prüfung

Der Katalogaufbau, umfangreiche Spiegelaktualisierungen und Bestandsprüfungen laufen im Hintergrund. Die Oberfläche schlägt Werke über einen Index nach. Das Journal lädt die Titel in Gruppen von bis zu 400 IDs und kopiert Ergebnislisten einmal zum Abschluss. Einzelne SQLite-Zugriffe bleiben synchron. Datenbankschema, Migrationen, Sicherungen, Bestandsprüfung und mehrere Einstellungsbereiche sind in eigene Dateien aufgeteilt.

Der Android-Standardbuild verwendet für lokale Importe die System-Ordnerauswahl und kopiert die Auswahl in den App-Speicher. Streaming und interne Downloads benötigen keine pauschale Dateifreigabe. Der Direktzugriff ist ein separater Build. Unter Windows prüft CMake die festgelegten mpv- und ANGLE-Archive mit SHA-256. Der Windows-Workflow erfasst die ausgelieferten Bibliotheken und prüft die Audio- und Videodekodierung. Der Abgleich der öffentlichen Pub-Abhängigkeiten mit OSV ist wöchentlich und bei Änderungen der Lockdatei vorgesehen.

### Lokaler Prüfstand

Mit Flutter 3.41.4 und Dart 3.11.1 auf macOS meldete die statische Analyse keine Probleme. Die Formatprüfung aller 405 Dart-Dateien ergab keine Abweichungen. Die Tests liefen mit folgendem Ergebnis.

| Bereich | Bestanden | Übersprungen |
| --- | ---: | ---: |
| Core | 391 | 0 |
| Server | 63 | 0 |
| Client | 50 | 0 |
| Design | 3 | 0 |
| App | 624 | 10 |
| **Gesamt** | **1.131** | **10** |

Zu den Regressionstests gehören Ordnernamen mit Sonderzeichen, externe Ordnerverweise, parallele Änderungen am Sicherungsplan, Abbrüche beim Geräteabgleich, gleiche Zeitstempel, große Änderungsseiten, die Rücknahme von Konflikten und gelöschte Bewertungen. Die übersprungenen Tests umfassen Windows-spezifische Prüfungen.

Für die Messung mit `cd packages/core && dart run tool/catalogue_benchmark.dart` wurden 12.000 künstliche Werke inklusive je einer Videodatei in einem temporären Katalog angelegt. Auf dem Test-Mac dauerte das Lesen des Katalogs im Hintergrund 107 ms. Währenddessen wurde ein 10-ms-Timer auf dem Haupt-Isolate zehnmal ausgeführt. 50 einzelne Titelabfragen dauerten 3 ms, die Sammelabfrage aller 12.000 Titel 16 ms. Dieser Einzelversuch misst weder einen vollständigen Abgleich noch Netzwerkzugriffe.

Die lokalen Prüfungen schließen die YAML-Syntax der geänderten Workflows, beide Android-Manifeste und die SHA-256-Prüfsummen der beiden Windows-Archive ein. Beim OSV-Abgleich der 160 öffentlichen Pub-Pakete aus der Lockdatei gab es keine gemeldeten Treffer. Die Aussage gilt nur für diese Paketversionen und die zum Prüfzeitpunkt bekannten Meldungen.

### Noch auf den Zielsystemen zu prüfen

- Windows-Vorschau mit dem neuen mpv-Paket bauen und im Workflow die Dekodierung nach einem Sprachwechsel prüfen. Danach Wiedergabe mit echter Videoausgabe und Ton testen.
- Android-Standardvariante mit Systemauswahl, Streaming und Downloads testen. Den optionalen Direktzugriff in der gesonderten Variante prüfen.
- macOS-Vorschau mit Schlüsselbund, Ordnerfreigaben und Hintergrundwechsel testen.
- Mit zwei Geräten, vertauschter Bibliotheksreihenfolge und einer langsamen SMB-Freigabe arbeiten. Verbindung unterbrechen, Änderungen erneut abgleichen und Stände sowie Sicherungen am Ziel kontrollieren. Für die Abnahme eine Testkopie verwenden.
