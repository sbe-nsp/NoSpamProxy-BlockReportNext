## [Unreleased]

### Lizenz
- Das Projekt steht ab sofort unter der Apache License 2.0 (`Apache-2.0`) statt der GPL-3.0. `LICENSE`, README und alle SPDX-Header wurden angepasst.

## [0.10.2] - Build 20261202.5 - 2026-12-02

### URL-Aufrufe: langsamere und fehlschlagende Abfrage ersetzt
- Für die Kennzahl „Klicks mit bösartiger Bewertung“ zählt die API jetzt ausschließlich Aufrufe mit `IsMalicious eq true`. Die bisherige Gruppierung aller URL-Aufrufstatus einschließlich nicht angezeigter Werte entfällt.
- Die Zählung bleibt vollständig serverseitig. Zeitgrenzen gelten unverändert für `UrlVisits.VisitedOn`, Start inklusive und Ende exklusive; nur Klicks mit einem zugeordneten Inbound-Track (`Url/MessageTrackSummary/WasReceivedFromRelayServer eq false`) werden berücksichtigt.
- Die Änderung gilt sowohl für `-Hours` und `-NoComparison` als auch für Tagesberichte mit Vergleich. Die angezeigte Kennzahl und die Abgrenzung zu gesehenen URLs bleiben unverändert; eine fehlschlagende Abfrage wird nicht durch Nullwerte ersetzt.
- Auf dem betroffenen Testsystem ließ sich der HTTP-500-Fehler der bisherigen 14-Tage-Gruppierung reproduzieren, auch nach Wiederholungen. Im 22-Stunden-Vergleich sank die Abfragezeit von rund 25 Sekunden auf 0,3 Sekunden bei identischem Ergebnis. Die neue Zählung wurde zusätzlich für aktuelle und vorherige Zeiträume anhand einzeln abgefragter relevanter Klicks geprüft. Laufzeiten hängen weiterhin von Datenmenge und API-Server ab.

### Umgang mit vorübergehenden Serverfehlern
- OData-Datenabfragen mit HTTP 500 werden nach 2 und gegebenenfalls 4 Sekunden wiederholt. Es wird exakt dieselbe lesende Abfrage erneut gesendet, ohne den Zeitraum zu verschieben oder eine Seite doppelt zu übernehmen.
- Jede Wiederholung erzeugt eine sichtbare Warnung. Auch Warnungen aus der Fortschrittsanzeige werden an die aufrufende Konsole weitergegeben, einschließlich Warnungen vor einem abschließenden Fehler.
- Nach drei fehlgeschlagenen Serverversuchen wird weiterhin mit Fehler abgebrochen. Die einmalige Token-Erneuerung bei HTTP 401 ist unabhängig davon begrenzt; andere HTTP-Fehler und ungültige JSON-Antworten werden nicht auf diese Weise wiederholt.

### Prüfung und Update
- Regressionstests prüfen die direkte serverseitige Klickzählung, die unveränderten Inbound- und Zeitraumfilter, erfolgreiche und ausgeschöpfte Wiederholungen, Token-Erneuerung sowie die Weitergabe von Warnungen.
- Die DeepFile-/Sandbox-Optimierung und die Einbindung eigener Logos bleiben erhalten. Keine neuen Aufrufparameter oder zusätzlichen Pakete erforderlich.
- Beide PowerShell-Dateien und alle drei HTML-Vorlagen gemeinsam aus dem neuen Anwenderpaket übernehmen.

## [0.10.1] - Build 20261202.4 - 2026-12-02

### Schnellerer Abruf von DeepFile- und Sandbox-Analysen
- Die Detailabfragen verwenden einen absteigenden ID-Cursor (`Id desc` und `Id lt ...`) statt immer größerer Offsets mit einer zusätzlichen Datumssortierung. Spätere Seiten müssen dadurch nicht erneut alle vorhergehenden Treffer überspringen.
- Über `$select` und eine eingeschränkte `Operation`-Erweiterung werden nur die für Zuordnung, Zeitprüfung und Analyse benötigten Felder übertragen. Die Seitengröße bleibt bei maximal 500 Vorgängen; es gibt weiterhin keine feste Seitenzahlbegrenzung.
- Zeitraum und Inbound-Filter (`WasReceivedFromRelayServer eq false`) gelten unverändert bereits auf dem Server. Die JSON-Analyseergebnisse werden weiterhin lokal vollständig ausgewertet; dies ist keine Umstellung auf serverseitige JSON-Aggregation.
- Alle bisherigen Kennzahlen bleiben erhalten, einschließlich mehrfacher Vorgänge pro Nachrichtentrack, bestätigter Befunde und Dateistatus. An der Berichtsdarstellung, den eigenen Logos und anderen Aggregationen ändert sich nichts.

### Zuverlässigkeit und Prüfung
- Fehlende oder ungültige Cursor-IDs, falsche Sortierung und nicht fortschreitende Seiten führen zu einem ausdrücklichen Fehler statt zu einem unvollständigen oder doppelt gezählten Bericht.
- Serverseitige Fortsetzungslinks werden weiterhin berücksichtigt. Nach einer Fortsetzung kann der Abruf bei Bedarf am letzten erhaltenen ID-Wert weiterlaufen.
- Regressionstests decken ID-Lücken, vollständig und teilweise gefüllte Abschlussseiten, Fortsetzungslinks sowie fehlerhafte Cursor-Antworten ab. Die Prüfungen für Inbound-Filter, Zeitgrenzen und Analyseergebnisse bleiben bestehen.
- Im einmaligen Live-Vergleich unter PowerShell 7 sank der DeepFile-Teil von rund 61 auf 31 Sekunden, der Sandbox-Teil von rund 29 auf 17 Sekunden. Datensätze und sämtliche Analysekennzahlen wurden für aktuellen und vorherigen Zeitraum verglichen und stimmten exakt überein. Diese Messwerte sind keine allgemeine Laufzeitgarantie; Datenmenge und Serverauslastung bleiben maßgeblich.

### Update
- Keine neuen Aufrufparameter oder zusätzlichen Pakete erforderlich. Beide PowerShell-Dateien und alle drei HTML-Vorlagen gemeinsam aus dem neuen Anwenderpaket übernehmen.

## [0.10.0] - Build 20261202.3 - 2026-12-02

### Eigenes Berichtslogo
- Der neue Parameter `-Logo` akzeptiert einen lokalen Dateipfad zu PNG-, JPG-, JPEG- oder SVG-Dateien und ersetzt das eingebettete Standardlogo.
- Eigene Logos werden als Daten-URI in die HTML-Datei eingebettet. Nach der Erstellung ist kein Zugriff auf die Originaldatei nötig; das Logo wird auch in der PDF-Ausgabe verwendet.
- Alle drei Vorlagen begrenzen Breite und Höhe auf die Abmessungen ihres jeweiligen Standardlogos. Das Seitenverhältnis bleibt erhalten, auch bei besonders hohen oder breiten Bildern; die kleinere mobile Darstellung der klassischen Vorlage wird berücksichtigt.
- Ohne `-Logo` bleibt das bisherige Logo unverändert. Fehlende Dateien, nicht unterstützte Formate und ungültige Bilddateien werden vor der Datenabfrage zurückgewiesen. SVG-Dateien mit DTD sind nicht zulässig.

### Aufruf
- Beispiel: `.\Get-PermanentlyBlocked.ps1 -ODataBaseUrl $odataBaseUrl -Logo 'C:\Bilder\Firmenlogo.png' -NoSend -OutputPath "$env:TEMP\NoSpamProxy-Report.html"`.
- SVG-Dateien sollten ohne externe Ressourcen darstellbar sein. Zum Aktualisieren die beiden PowerShell-Dateien und die drei HTML-Vorlagen gemeinsam aus dem Anwenderpaket übernehmen.

## [0.9.2] - Build 20261202.2 - 2026-12-02

### Stabilität der Aktionsauswertung
- Die Zahlen der Engine-Aktionen werden einschließlich eindeutiger MailIds und Ereignissen ohne MailId in einer gemeinsamen serverseitigen OData-Abfrage ermittelt. Ein Vergleich zweier zeitlich versetzter Abfragen entfällt.
- Dadurch wird eine mögliche Ursache für den Abbruch „OData returned inconsistent action aggregates“ bei sich während der Berichtserstellung ändernden Daten beseitigt. Ungültige oder widersprüchliche Werte innerhalb einer Abfrage werden weiterhin als Fehler gemeldet.
- Die Zählweisen, der Inbound-Filter sowie Berichte mit und ohne Vergleich bleiben unverändert. Die Aktionsauswertung benötigt Unterstützung für OData-`compute` und `groupby`.

## [0.9.1] - Build 20261202.1 - 2026-12-02

### Berichtsdarstellung
- Im Bereich „32Guards DeepFile Analyzer“ entfallen die Zeilen „Unvollständige / nicht eindeutige Ergebnisse“ und „DeepFile-Status: FilesSkipped“. Andere Status, Analysevorgänge und bestätigte Befunde bleiben sichtbar.
- Im Bereich „Engine-Aktionen“ entfallen für `ContentFiltering / RejectPermanent` die Zeilen „eindeutige MailIds“ und „Ereignisse ohne MailId“. Die zugehörige Ereigniszahl und die Detailzeilen anderer Aktionen bleiben erhalten.
- Die Änderung betrifft die Darstellung in allen Vorlagen, mit und ohne Vergleich; Datenerhebung und übrige Kennzahlen bleiben unverändert.

## [0.9.0] - Build 20261201.4 - 2026-12-01

### Geändert: ausschließlich Inbound
- Alle Berichtsauswertungen berücksichtigen nur Nachrichtentracks mit `WasReceivedFromRelayServer eq false`. Tracks mit `true` oder fehlendem Wert und nicht zuordenbare Datensätze sind ausgeschlossen.
- Der Filter gilt auch für Vergleichszeiträume, Empfänger, Aktionen, Filter, Anhänge, Analysen, URL-Aufrufe und die optionale TLS-Auswertung. Die Einschränkung erfolgt bereits in den OData-Abfragen.
- Die Standardüberschrift und der Browser-Titel lauten „NoSpamProxy Inbound Analyse“; `-ReportName` bleibt individuell einstellbar.

### Geändert: Blockierungen und Anhänge
- Dauerhaft und temporär blockierte Nachrichtentracks werden getrennt angezeigt. Die doppelte Kennzahlenbox „Blockierungen gesamt“ entfällt.
- Blockierungsgründe, deren Anteile und die Empfängerrangliste beziehen sich ausschließlich auf dauerhaft blockierte Inbound-Nachrichten. Temporäre Blockierungen und zugehörige Aktionen bleiben separat sichtbar.
- Statt der zehn werden bis zu 15 häufigste MIME-Typen angezeigt. Sortiert wird weiterhin nach dem aktuellen Zeitraum; wenn dieser keine Anhangsdaten enthält, nach dem Vergleichszeitraum.

### Geändert: deutsche Ortszeit
- Berichtszeiten werden in deutscher Ortszeit mit automatischer Umstellung zwischen MEZ und MESZ angezeigt.
- `-Days` verwendet vollständige deutsche Kalendertage ohne den laufenden Tag. `-Hours` umfasst weiterhin die angegebenen vergangenen Stunden bis zum aktuellen Zeitpunkt.
- OData-Zeitfenster werden weiterhin in UTC abgefragt; Startgrenzen sind inklusiv, Endgrenzen exklusiv. Der Vergleich schließt unmittelbar an den aktuellen Zeitraum an.
- Im hellen Design können längere Zeitraumangaben umbrechen, statt abgeschnitten zu werden.

### Hinweise zum Update
- Zahlen und Tagesgrenzen können sich gegenüber älteren Releases ändern, weil ausgehende bzw. nicht eindeutig zuordenbare Tracks entfallen und Kalendertage nun anhand der deutschen Ortszeit bestimmt werden.
- Beide PowerShell-Dateien und alle drei Vorlagen gemeinsam aus dem neuen Anwenderpaket aktualisieren.

## [0.8.0] - Build 20261201.3 - 2026-12-01

### Neu
- `-Hours` erstellt einen Bericht für die angegebenen Stunden bis zum aktuellen UTC-Zeitpunkt; der Vergleich umfasst standardmäßig die unmittelbar davorliegenden Stunden.
- `-NoComparison` und `-ComparisonDays` sind auch für Stundenberichte verfügbar. `-Hours` und `-Days` können nicht kombiniert werden.

### Behoben
- Bei typisierten lokalen API-Zeitstempeln werden Zeitzone und Sekundenbruchteile beim Abgleich mit dem Berichtszeitraum korrekt berücksichtigt.

## [0.7.4] - Build 20261201.2 - 2026-12-01

### Geändert
- TLS-Protokollgruppen werden in Empfang und Zustellung absteigend nach Version angezeigt; unbekannte Angaben bleiben sichtbar (#5).

## [0.7.3] - Build 20261201.1 - 2026-12-01

### Geändert
- Die Überschrift lautet standardmäßig „NoSpamProxy Analyse“ und kann mit `-ReportName` für alle Vorlagen angepasst werden; der Browser-Titel übernimmt den Namen.

## [0.7.2] - Build 20261130.6 - 2026-11-30

### Geändert
- TLS-Cipher-Suites werden grob nach Stärke sortiert; im HTML sind Stärke und aktuelle Anzahl jeweils auf- oder absteigend wählbar (#4).

## [0.7.1] - Build 20261130.5 - 2026-11-30

### Geändert
- `-NoSend` kann nicht mehr mit ausdrücklich angegebenen SMTP- oder E-Mail-Parametern kombiniert werden (#2).
- Die TLS-Auswertung schließt Nachrichtentracks mit der Quell-IP `127.0.0.1` und deren Zustellversuche aus.

## [0.7.0] - Build 20261130.4 - 2026-11-30

### Geändert
- Die TLS-Auswertung ist standardmäßig deaktiviert und kann mit `-tlsReport` eingeschaltet werden. Ohne den Schalter entfallen TLS-Abfragen und TLS-Bereiche im Bericht.

### Optimiert
- TLS-Protokolle und Cipher Suites werden auf dem OData-Server gruppiert statt einzeln übertragen; Cipher-Codes werden anhand der OData-Metadaten aufgelöst.

## [0.6.2] - Build 20261130.3 - 2026-11-30

### Verbessert
- Im HTML-Bericht mit `NSP-dark` bleibt die seitliche Navigation beim Scrollen sichtbar.
- Bei geringer Fensterhöhe kann die Navigation unabhängig vom Bericht gescrollt werden. Bei schmalen Fenstern und im PDF bleibt sie ausgeblendet.

## [0.6.1] - Build 20261130.2 - 2026-11-30

### Lizenz
- Das Projekt steht unter der GNU General Public License Version 3 (GPL-3.0-only).
- Der vollständige Lizenztext ist im Repository, im Anwenderpaket und in den Quellarchiven enthalten.

## [0.6.0] - Build 20261130.1 - 2026-11-30

### Neu
- TLS-Versionen und zugehörige Cipher Suites werden getrennt für Empfang und erfolgreiche Zustellung im Bericht ausgewiesen (#1).
- Die Protokollgruppen sind im HTML aufklappbar und im PDF geöffnet; alle drei Vorlagen und die Vergleichsoptionen werden unterstützt.

### Hinweise
- Gezählt werden Nachrichtentracks beim Empfang und erfolgreiche Zustellversuche, nicht eindeutig identifizierte SMTP-Verbindungen. Fehlende TLS-Angaben werden nicht als unverschlüsselte Verbindungen interpretiert.
- TLS-Daten werden vollständig und seitenweise gelesen; dies kann die Laufzeit bei großen Datenmengen erhöhen. Eine Sicherheitsbewertung der Cipher Suites erfolgt nicht.

## [0.5.0] - Build 20261127.6 - 2026-11-27

### Neu
- `-ComparisonDays` legt die Länge des unmittelbar vorhergehenden Vergleichszeitraums unabhängig vom aktuellen Zeitraum fest.
- `-NoComparison` deaktiviert die Vergleichsabfrage und entfernt Vergleichswerte, Differenzen und Änderungen aus allen drei Berichtsvorlagen.
- Ohne zusätzliche Parameter bleibt der Vergleich aktiviert und genauso lang wie der mit `-Days` gewählte aktuelle Zeitraum.

### Hinweise
- Unterschiedlich lange Zeiträume werden anhand ihrer Gesamtzahlen verglichen, nicht auf Tagesdurchschnitte normiert.
- `-NoComparison` und `-ComparisonDays` können nicht gleichzeitig angegeben werden.

## [0.4.2] - Build 20261127.5 - 2026-11-27

### Optimiert
- Filter- und Aktionszahlen werden serverseitig aggregiert, wodurch bei großen Datenmengen deutlich weniger Einzelzeilen übertragen werden.
- Analyseoperationen werden mit größeren OData-Seiten abgerufen und zusammen mit Recall- und Malware-Daten fortlaufend verarbeitet.
- Die Empfängerrangliste berücksichtigt relevante Top-10-Gruppen und Gleichstände, ohne grundsätzlich alle Ergebnisse im Speicher zu sortieren.

## [0.4.1] - Build 20261127.4 - 2026-11-27

### Behoben
- Große OData-Ergebnisse werden nicht mehr nach 200 Seiten abgebrochen. Filter- und Aktionsdaten werden seitenweise ausgewertet.
- Wiederholte Fortsetzungslinks und erkennbare wiederholte Seiten werden weiterhin als Fehler gemeldet, statt einen unvollständigen Bericht zu erzeugen.

## [0.4.0] - Build 20261127.3 - 2026-11-27

### Neu
- `-Template` wählt zwischen `NSP-dark` (Standard), `NSP-light` und der bisherigen Vorlage `NSP-Classic`.
- Eine PowerShell-Fortschrittsanzeige zeigt den aktuellen Arbeitsschritt und die verstrichene Laufzeit, auch während längerer OData-Abfragen.
- Die README zeigt alle drei Berichtsvorlagen mit fiktiven Beispieldaten.

### Überarbeitet
- NSP-dark und NSP-light bieten überarbeitete Übersichten, gleich breite Detailboxen und neutrale Vergleichswerte.
- Die Überschriften der Berichtsbereiche sind nicht mehr nummeriert.
- E-Mails enthalten einen Klartext mit dem aktuellen Berichtszeitraum; HTML und PDF werden je nach Auswahl angehängt.

## [0.3.0] - Build 20261127.2 - 2026-11-27

### Neu
- `-Days` legt die Anzahl vollständiger UTC-Tage für den aktuellen und den unmittelbar vorhergehenden Vergleichszeitraum fest; ohne Angabe bleiben es jeweils 14 Tage.
- Die vier Kennzahlen im Berichtskopf zeigen den Vergleichszeitraum sowie die absolute und relative Veränderung mit Vorzeichen.

### Überarbeitet
- „Zustellung ausstehend“ ist in der Nachrichtenübersicht ausgeblendet; fehlende oder nicht berechenbare Werte erscheinen als `-`.
- Prozentanteile bei den Blockierungsgründen zeigen in den Spalten „Differenz“ und „Änderung“ die relative Veränderung in Prozent.
- Die Sandbox-Auswertung weist auf möglicherweise gelöschte Tracking-Details und dadurch fehlende Funde hin.
- Die Dokumentation erklärt die Web-App-Adresse für `-ODataBaseUrl`; die Berichtsvorschau zeigt fiktive Daten im aktuellen Design.

## [0.2.0] - Build 20261127.1 - 2026-11-27

### Neu
- MIME-Typen im HTML-Bericht einzeln auf- und zuklappbar; die Details sind zunächst geschlossen und im PDF geöffnet.
- Aktualisierte Berichtsvorschau mit ausschließlich fiktiven Beispieldaten.

### Überarbeitet
- Verständlichere Status-, Engine-, Filter-, Malware- und Recall-Bezeichnungen sowie eine Erläuterung der API-Blockierungsgründe.
- Einheitliche Schriftfarbe für die Kennzahlen im Berichtskopf; doppelte Gesamtzahl und nicht benötigte Quarantäne- und Sandbox-Zeilen entfernt.
- DeepFile-Werte bleiben fachlich korrekt als Analysevorgänge und Nachrichtentracks bezeichnet.
- API-Zugang und wöchentliche Ausführung über die Windows-Aufgabenplanung sind in der README beschrieben.

## [0.1.0] - Build 20261126.5 - 2026-11-26

### Neu
- Erste Veröffentlichung von NoSpamProxy BlockReport Next mit neun OData-basierten Analysebereichen und einem Vergleich zweier vollständiger 14-Tage-Zeiträume.
- Kompakte Übersicht über Nachrichten, Blockierungen, Filter- und Engine-Ereignisse, Malware, Sandbox, URL Safeguard und Anhänge.
- HTML-Bericht mit eingebettetem Logo und Versionsanzeige; optionaler PDF- und SMTP-Versand sowie `-NoSend` zur lokalen Prüfung.
- Die eigene HTTPS-Basis-URL ist mit `-ODataBaseUrl` anzugeben; der PAT wird über `NSP_API_KEY` bereitgestellt.
- Die Projektvorschau enthält ausschließlich fiktive Beispieldaten.
- Das Anwenderpaket und die automatisch erzeugten Quellarchive enthalten die drei benötigten Reportdateien und die README.

### Dokumentation aktualisiert - 2026-11-26
- Schritt-für-Schritt-Anleitung zum Erstellen eines API-Schlüssels mit den benötigten Leserechten und zur Ausgabe des Tokenwerts ergänzt.
- Einrichtung einer wöchentlichen Windows-Aufgabe mit geschützter Schlüsseldatei und SMTP-Versand beschrieben.
- Das Anwenderpaket enthält die aktualisierte README; die automatisch erzeugten Quellarchive zeigen weiterhin den ursprünglichen Release-Tag.
