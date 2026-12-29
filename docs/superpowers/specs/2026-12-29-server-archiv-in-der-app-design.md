# Entwurf: Das Server-Archiv in der App

- Stand: 2026-12-29, freigegeben von TJ
- Entscheider: TJ
- Baut auf: ADR-0001 (Archivformat), 0002 (IMAP), 0006 (Löschen), 0011 (Ablage), 0015 (`mailkeeperd`),
  0017 (`mailkeeper-mcp`), 0019 (Paperless), 0020 (Admin-API)

## Worum es geht

Seit 0.4.0 richtet die App einen MailKeeper-Server ein, zeigt aber seine Mails nicht. Wer beides
benutzt, hat zwei Archive, zwei Abrufe und zwei Stände. TJ: „so wenig wie möglich doppelt tun und den
Benutzer nicht mit verschiedenen Datenständen (Lokal und Server) verwirren“.

**Ziel:** Ist ein Server verbunden, gibt es *ein* Archiv. Der Server führt es, die App zeigt es und
arbeitet damit wie mit einem lokalen.

## Ziele

1. Die App zeigt das Archiv des Servers mit allem, was sie heute kann: Listen, Suche, Leser, Aufräumen.
2. Nur der Server ruft ab. Jedes Passwort liegt nur dort.
3. Was du entscheidest (Art, Spam, Ablage, Papierkorb, Notizen, Regeln), gilt überall: auf jedem Mac,
   im MCP-Connector, in der Web-Ansicht.
4. Der Server löscht beim Mailanbieter, auf Bestätigung und nur, was geprüft im Archiv liegt.
5. Ein vorhandenes lokales Archiv zieht einmal um, mit seinen Entscheidungen.
6. Regeln, die auf dem Server wirken, werden in der App bearbeitet.

## Nicht-Ziele

- Mails schreiben oder beantworten. iPhone-App. Web-Oberfläche zum Bearbeiten.
- Ein Mischbetrieb, in dem ein Teil der Konten lokal und ein Teil auf dem Server läuft.
- Mehrere Personen in einer App nebeneinander.
- Änderungen für alle, die keinen Server betreiben. Dort bleibt alles, wie es ist.

## Was auf keinen Fall passieren darf

- Eine Mail ist weg, die niemand löschen wollte, im Archiv oder beim Anbieter.
- Der Server löscht von selbst, wegen einer Regel, eines Modells oder eines MCP-Aufrufs.
- Die App zeigt einen alten Stand, als wäre er der aktuelle.
- Wer das Verwaltungs-Token hat, liest damit Mails.

## Entscheidungen (TJ, 2026-12-29)

| Frage | Entscheidung |
|---|---|
| Wie kommt die App an die Mails? | Volle Kopie auf dem Mac |
| Darf der Server beim Anbieter löschen? | Ja, wenn es im Archiv eine Kopie gibt |
| Gelten bisherige Löschungen vom Mac auf dem Server? | Ja, übernehmen |
| Wo werden Inhalte für den MCP-Connector ausgewertet? | Nur auf dem Server |
| Regeln | Bestimmte Regeln des Servers sind aus der App änderbar |
| Wer gibt ein Gerät frei? | Die Person selbst, per Anmeldung |

## Ansätze

| | A: Volle Kopie | B: Nur Fenster | C: Teilkopie |
|---|---|---|---|
| Auf dem Mac | das ganze Archiv | nichts | Suchindex, Inhalte beim Öffnen |
| Ohne Verbindung | lesen und suchen wie heute | nichts | suchen, lesen nur Geöffnetes |
| Aufwand | am kleinsten, die Ansichten bleiben | am größten, jede Ansicht geht übers Netz | mittel, vieles muss nachladen können |
| Nachteil | Platz, großer erster Download | ohne Verbindung geht nichts | Sonderfälle bei KI und Export |

**Gewählt: A.** Fast alles in der App liest einen lokalen Index und lokale Dateien. Diese Teile
bleiben, neu ist nur, woher Änderungen kommen und wohin sie gehen. C bleibt später möglich.

## Der Entwurf

```
 Mac                                               Server
┌────────────────────────────┐   Journal, Mails   ┌─────────────────────────┐
│ Kopie (nur lesbar)         │ <───────────────── │ Archiv der Person       │
│ Suchindex, daraus gebaut   │                    │ einziger Schreiber:     │
│                            │   Entscheidungen   │ mailkeeperd             │ ──> Mailanbieter
│ Postausgang für            │ ─────────────────> │                         │     (abrufen; löschen
│ Entscheidungen             │   Löschpläne       │ Index für MCP und Web   │      nur auf Klick)
└────────────────────────────┘                    └─────────────────────────┘
```

### 1. Eine Richtung für Daten, eine für Entscheidungen

- Nur `mailkeeperd` schreibt ins Archiv. Die App schreibt nie ins Journal der Kopie. Zwei Schreiber
  gibt es damit nicht.
- **Zum Mac** fließt das Archiv: das Journal, das nur wächst, und die Mails, die sich nie ändern. Die
  App merkt sich je Journaldatei, bis wohin sie gelesen hat, und holt den Rest.
- **Zum Server** fließen Entscheidungen. Er prüft sie, schreibt sie ins Journal, und mit dem nächsten
  Abgleich kommen sie auf jedem Mac an.
- Der Index auf dem Mac entsteht aus der Kopie, mit demselben Code wie heute. Er wird nie übertragen.
- Neu nötig: Journaleinträge fortlaufend anwenden. Heute gibt es das nur als kompletten Neuaufbau.
  Beide Wege müssen denselben Index ergeben, das sichert ein Test.
- **Server aus einem Backup zurückgeholt:** Dann ist sein Journal kürzer oder anders als die Kopie. Die
  App erkennt das an einer Prüfsumme über den schon gelesenen Teil, baut die Kopie neu auf und sagt es.
  Mails und Entscheidungen, die nur noch die Kopie hat, wirft sie nicht weg: Das alte Journal bleibt, bis
  du entschieden hast, ob sie zurückgehen. Sonst kämen schon gelöschte Mails still wieder.
- **Was nicht im Journal steht:** Gespeicherte Suchen, die Frist des Papierkorbs und welche Ordner Spam,
  Gesendet und Papierkorb sind, gehören zum gemeinsamen Archiv. Der Server führt sie und schickt sie mit.
  Ohne die Ordnerrollen würden Mac und Server Spam verschieden erkennen. KI-Einstellungen und das Gold-Set
  bleiben je Mac.

### 2. Was man sieht

- **Zwei Verbindungen, zwei Zwecke.** Die Verwaltung aus 0.4.0 bleibt, wie sie ist, und blendet nichts aus.
  Neu ist „Archiv vom Server benutzen“ für eine Person. Nur das ist unten mit „verbunden“ gemeint, und
  nur auf ausdrücklichen Wunsch. Wer verwaltet, braucht kein eigenes Archiv, wer liest, keine Verwaltung.
- Verbunden zeigt die App nur das Server-Archiv. In der Seitenleiste steht kein „lokal“ und kein
  „Server“, sondern unten eine Zeile: „Stand 14:05“, „Lädt 3.200 von 50.000 Mails“ oder
  „Server nicht erreichbar, Stand 14:05“.
- „Abrufen“ bittet den Server um einen Abruf nur für diese Person und holt danach die Änderungen.
- Konten legt weiterhin an, wer den Server verwaltet.
- **Importieren** (mbox, Maildir, Takeout) bleibt: Die Mails gehen auf den Server, auf demselben Weg wie beim
  Umzug (Abschnitt 8). Zwischen mehreren Archiven wechseln geht verbunden nicht.
- Konten richtet man nur noch unter Einstellungen › Server ein. Einstellungen › Konten verweist dorthin.
- Neueste Mails werden zuerst geladen. Lesen geht ab der ersten Mail, die Suche sagt, solange die
  Kopie unvollständig ist.
- **Trennen** fragt, ob die Kopie als eigenständiges lokales Archiv bleiben oder gelöscht werden soll.
  Eine behaltene Kopie ruft nichts ab, bis man ihre Konten auf dem Mac einrichtet. Das sagt der Dialog.

### 3. Entscheidungen

- Art, Spam-Urteil, Ablage, Papierkorb des Archivs und zurück, Notizen, Beziehungen und Regeln wirken in
  der App sofort und gehen an den Server.
- **Ohne Verbindung** warten sie in einem Postausgang, der einen Neustart übersteht. Die Statuszeile
  nennt die Zahl. Jede Entscheidung trägt eine eigene Kennung, doppelt gesendet wirkt sie einmal.
- **Zwei Macs entscheiden verschieden:** Es gilt, was zuletzt beim Server ankam. Beides steht im Journal.
- Lehnt der Server eine Entscheidung ab, etwa weil es die Mail nicht mehr gibt, nimmt die App sie zurück
  und sagt warum.
- Endgültiges Löschen aus dem Archiv geht nur mit Verbindung und fragt nach Touch ID oder Passwort.
  Abgelaufenes im Papierkorb leert der Server nach der Frist, die je Archiv eingestellt ist.

### 4. Aufräumen beim Mailanbieter

- Der Ablauf bleibt Plan, Bestätigung, Ausführung, Prüfung (ADR-0006). Nur führt der Server aus. Der Mac
  darf danach schlafen, die App zeigt Fortschritt und Ergebnis.
- **Den Plan macht der Server** für genau die Mails, die die App gezeigt und du ausgewählt hast. Er sucht nicht
  selbst noch einmal. Die App bestätigt genau diesen Plan. Hat sich
  bis dahin etwas geändert, gilt für die Mail die Prüfung beim Ausführen, neue Mails kommen nie dazu.
- **Bedingungen je Mail,** alle nötig: Eine Kopie liegt im Archiv und wird unmittelbar vorher neu
  gelesen und geprüft. Es ist nachweislich dieselbe Mail. Die Schonfrist ist um. Sie ist nicht geschützt.
- Gelöscht wird in den Papierkorb des Anbieters. Dort endgültig zu löschen ist nicht Teil dieses
  Entwurfs, das kann auch die App heute nicht.
- Dazu gehören die anderen Schreibwege der App: zurückspielen, „Kein Spam“, „Ist Spam“, in einen Ordner
  verschieben, „Komplett entfernen“.
- Der Abruf bleibt nur lesend. Schreiben bekommt eine eigene Verbindung mit eigener Befehlsliste, wie in
  der App (ADR-0002).
- **Schalter:** In der Konfiguration des Servers steht, ob er beim Anbieter schreiben darf. Ohne Eintrag
  darf er es nicht. Die App kann den Schalter nicht umlegen.
- Regeln, die löschen oder verschieben, bereiten weiterhin nur einen Plan vor. Der MCP-Connector bekommt
  keinen Zugang zu Plänen oder Entscheidungen.
- Abruf und Aufräumen laufen je Person nacheinander, nie gleichzeitig.

### 5. Regeln auf dem Server

In der App änderbar, wirksam auf dem Server:

| Regeln | Heute | Neu |
|---|---|---|
| Übergabe an Paperless | in der App änderbar | unverändert |
| „Suche ergibt Art“ (Einstellungen › Regeln) | wirkt nur auf dem Mac | wirkt auf dem Server, damit auch im MCP-Connector |
| „nach N Tagen löschen“, „in den Spam-Ordner“ | bereitet in der App einen Plan vor | bereitet auf dem Server einen Plan vor, die App zeigt ihn an |
| Frist des Papierkorbs | je Archiv in der App | in der App, der Server wendet sie an |

**Das Ergebnis des Servers gilt.** Er wendet die Regeln an und schickt das Ergebnis mit, der Mac rechnet
verbunden nicht selbst nach. Sonst könnten beide verschieden urteilen, weil sie nicht dasselbe wissen: PDF-Texte
hat bis Stufe 5 nur der Mac, KI-Ergebnisse auch danach. Eine Regel, deren Suche so etwas braucht, lehnt der
Server mit Begründung ab. Freie Suchwörter in Regeln treffen dort nur Mailtext, die App weist darauf hin.

Die Regeln selbst stehen schon heute im Journal und reisen deshalb mit dem Archiv. Nicht aus der App änderbar
bleiben Personen, Speicherorte, das Ziel in Paperless und der Schalter aus Abschnitt 4.

### 6. Wer wertet was aus

- Alles, was der MCP-Connector und die Web-Ansicht brauchen, wertet nur der Server aus. Kein Mac lädt
  Auswertungen hoch.
- **Einordnung nach festen Regeln** (Art, Warnungen) führt künftig `mailkeeperd` nach jedem Abruf aus, heute tut
  das nur die App. Das Ergebnis geht an den Mac.
- **Text aus PDFs** liest heute nur die App, mit einem Dienst von macOS samt Texterkennung für Scans. Der
  Server bekommt in Stufe 5 einen eigenen, abgeschotteten Leser für PDFs mit Text. Bis dahin liest der Mac
  PDFs für seine eigene Suche.
- **KI-Einordnung und Bedeutungssuche** laufen zunächst weiter auf dem Mac, für seine Ansicht, und sind als
  Vorschlag erkennbar. Ob der Server sie übernimmt, entscheidet eine spätere Stufe. Deine eigene
  Entscheidung geht immer vor und gilt überall.

### 7. Zugang

- Lesen und Entscheiden bekommen eine **eigene Schnittstelle neben der Admin-API**, mit eigenem Token.
  ADR-0020 bleibt damit wahr: Einrichten ist nicht Lesen.
- **Ein Token gilt für ein Gerät und genau eine Person.** Der Server speichert nur seine Prüfsumme, nennt
  je Gerät Name und letzte Nutzung und kann es einzeln sperren.
- **Die Person gibt ihr Gerät selbst frei.** Die App zeigt einen kurzen Code und öffnet eine Seite des Servers.
  Dort meldet sich die Person an, sieht Gerätename und Code und bestätigt. Erst dann bekommt die App ihr Token,
  für genau die Person, die sich angemeldet hat. Der Code gilt wenige Minuten und einmal.
- Die Anmeldung ist die der Web-Ansicht (ADR-0018). Ist sie nicht eingerichtet, bleibt der Zugang zum Archiv aus.
- **Das Verwaltungs-Token kann kein Gerät freigeben** und keine Mails lesen. Es kann Geräte auflisten und sperren.
  Die Person kann das für ihre eigenen auch.
- Ehrliche Grenze: Wer den Server selbst betreibt, hat die Dateien, und wer die Anmeldung verwaltet, kann sich
  als jemand anderes anmelden.
- Sonst gelten die Tore von ADR-0020: nur Loopback, erreichbar über Ziti, erlaubte Hostnamen, keine Anfragen
  von Webseiten, begrenzte Größen und Verbindungen.
- *Nach dem Review geändert:* Freigabeseite und Geräte-Schnittstelle haben je einen eigenen Port statt eines
  Ports mit zwei Namen, siehe ADR-0022 (Entscheidung 9).
- *Vor dem Go-Live ergänzt (TJ):* Auf der Seite steht vor „Freigeben“ ein Pflicht-Häkchen „Der Code steht auf
  meinem Gerät“, und die App fragt, wessen Archiv sie laden soll, bevor sie etwas lädt.
- Protokolliert werden Gerät, Aktion und Anzahl, nie Betreff oder Adressen.

### 8. Umzug eines lokalen Archivs

Einmalig, als Assistent beim Verbinden, mit einem Plan vor dem ersten Schritt:

1. **Konten zuordnen.** Lokale Konten werden denen auf dem Server zugeordnet. Fehlt eines dort, muss es vorher
   eingerichtet werden, oder du bestätigst, dass es nur als Verlauf umzieht und **nichts Neues mehr abruft**. Das
   betrifft Gmail mit Google-Anmeldung (der Server braucht ein App-Passwort) und Proton (die Bridge muss neben dem
   Server laufen). Passwörter überträgt der Assistent nicht. Nach dem Umzug bietet er an, die auf dem Mac zu
   löschen. Bei mehreren lokalen Archiven wählst du eines, weitere kommen später als Import.
2. **Fehlende Mails** gehen auf den Server, der die Prüfsumme jeder Mail nachrechnet.
3. **Entscheidungen** zu Art, Spam, Ablage, Notizen und Regeln werden übernommen. Hat der Server zu
   derselben Mail schon eine, gilt die jüngere.
4. **Löschungen:** Was am Mac im Papierkorb liegt oder endgültig gelöscht ist, kommt auf dem Server in den
   Papierkorb, mit neuer Frist. Der Plan nennt Anzahl und Beispiele.
   - Die Frist kommt vom Mac mit, auch „nur von Hand“. Der Server leert heute gar keinen Papierkorb und fängt
     damit erst an, wenn eine Frist ausdrücklich gesetzt ist. Fehlt sie, löscht er nichts endgültig.
   - Es bleibt, was noch beim Anbieter liegt, denn das Archiv löscht nichts, was dort noch steht (ADR-0006).
   - Es bleibt, worauf ein Dokument in Paperless verweist, sonst liefe der Link ins Leere. Der Server
     kennt nur seine eigenen Übergaben. Für ältere Verweise nimmt er eine Liste an, die der Betreiber aus Paperless
     erzeugt. Ohne diese Liste sagt der Plan, dass ältere Verweise nicht geprüft sind.
   - Beides nennt der Plan mit Anzahl. Im Alltag warnt der Löschplan vor solchen Mails, verbietet es aber nicht.
5. **Beim Mailanbieter ändert der Umzug nichts.**
6. **Das alte lokale Archiv bleibt unangetastet liegen.** Die App zeigt es nicht mehr und bietet frühestens
   nach einem vollständigen Abgleich an, es zu löschen.

Ein abgebrochener Umzug lässt sich fortsetzen. Zweimal ausgeführt ergibt er dasselbe wie einmal.

### 9. Wenn etwas schiefgeht

| Fall | Verhalten |
|---|---|
| Server nicht erreichbar | Lesen und Suchen gehen weiter, Entscheidungen warten, Löschen ist gesperrt |
| Mac verloren | Gerät sperren. Auf dem neuen Mac verbinden, die Kopie lädt neu |
| Kopie beschädigt | Die betroffenen Mails neu laden, sonst neu aufbauen |
| Server aus Backup zurück | Siehe Abschnitt 1 |
| App und Server verschieden alt | Beide nennen ihre Version. Passt sie nicht, bleibt die Kopie lesbar und die App sagt, was zu aktualisieren ist |
| Zu wenig Platz auf dem Mac | Vor dem Laden prüfen und die nötige Größe nennen |

Die Kopie liegt im Container der App, nicht in iCloud Drive.

## Stufen

Jede Stufe ist für sich geprüft. Sichtbar für Benutzer wird das Ganze erst nach Stufe 3, damit niemand
zwischendurch zwei Stände hat. Vorher ist es nur im Entwicklungs-Build eingeschaltet.

1. **Lesen:** Schnittstelle mit Freigabe und Geräte-Token, volle Kopie, fortlaufender Abgleich, Statuszeile.
2. **Entscheiden:** Postausgang, Einordnung und Regeln auf dem Server.
3. **Umziehen:** Assistent für vorhandene Archive. Danach Release.
4. **Aufräumen beim Anbieter:** Pläne und Ausführung auf dem Server, hinter dem Schalter. Bis dahin sagt die
   App verbunden, dass das noch nicht geht.
5. **PDF-Text auf dem Server.**

Jede Stufe bekommt einen eigenen Umsetzungsplan, zuerst nur Stufe 1.

## Woran wir merken, dass es stimmt

- Kopie und Server haben nach dem Abgleich gleich viele Mails, Orte und Entscheidungen, und jede Prüfsumme
  stimmt.
- Fortlaufend angewendet und neu aufgebaut ergibt denselben Index.
- Abbruch an jeder Stelle von Abgleich, Postausgang, Umzug und Löschen verliert und verdoppelt nichts.
- Das Verwaltungs-Token kommt an keine Mail und kann kein Gerät freigeben.
- Ein Token von Person A sieht nichts von Person B, auch keine Fehlermeldung, die etwas verrät.
- Ohne geprüfte Kopie, ohne Bestätigung oder ohne Schalter erreicht kein ändernder Befehl den Mailserver.
- Der Umzug wird zuerst an einer Kopie eines echten Archivs geprobt.

## Meine Festlegungen (nicht von TJ entschieden)

Schalter für das Schreiben beim Anbieter, standardmäßig aus · Token je Gerät statt je Person · Postausgang nur
für umkehrbare Entscheidungen · zuletzt angekommen gilt · Paperless-Verweise schützen vor Löschung beim Umzug ·
KI bleibt vorerst auf dem Mac · KI-Einstellungen und Gold-Set je Mac, gespeicherte Suchen gemeinsam ·
Server leert den Papierkorb nur bei ausdrücklicher Frist · keine Google-Anmeldung auf dem Server · Release erst nach Stufe 3 · altes Archiv bleibt liegen

## Dem Umsetzer überlassen

Form der Schnittstelle, Blockgrößen, Aufbau des Postausgangs, wie die App die Statuszeile zeichnet, welcher
PDF-Leser unter Linux, Aufteilung in Module.
