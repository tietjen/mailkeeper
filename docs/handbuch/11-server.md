# Einen MailKeeper-Server einrichten

Dieses Kapitel brauchst du nur, wenn du selbst einen MailKeeper-Server (`mailkeeperd`) betreibst.
Er ruft Postfächer rund um die Uhr ab, in ein Archiv je Person, und übergibt auf Wunsch Anhänge an
Paperless. Die App richtet ihn ein; die Mails auf dem Server zeigt sie nicht.

## Voraussetzungen

In der Konfiguration des Servers steht ein Abschnitt `admin`
([ADR-0020](../adr/0020-admin-api.md)). Er nennt den Namen, unter dem der Server erreichbar ist
(`allowedHosts`), und die Datei mit dem **Token**. Die Schnittstelle lauscht nur auf dem Server
selbst; gedacht ist der Zugang über OpenZiti. Unverschlüsseltes `http` nimmt die App deshalb nur
für Ziti-Namen (`….ziti`) und diesen Mac, für alles andere verlangt sie `https`.

## Verbinden

**Einstellungen › Server**: Adresse (etwa `http://server.example.ziti:8728`) und Token eintragen,
**Verbinden**. Gespeichert wird erst, wenn der Server geantwortet hat – die Adresse in den
Einstellungen der App, das Token im Schlüsselbund. **Trennen …** löscht beides auf diesem Mac;
der Server läuft weiter.

## Konten

Unter jeder Person stehen ihre Konten mit dem Ergebnis des letzten Abrufs. **Konto hinzufügen …**:

1. **Kürzel** wählen. Es benennt die Ordner im Archiv und lässt sich später nicht ändern.
2. Benutzer und Passwort eintragen, bei Gmail ein App-Passwort. Mit „Proton Mail Bridge“ ist die
   Bridge neben dem *Server* gemeint; ihren Fingerabdruck bestätigst du einmal.
3. **Verbinden und prüfen:** Der Server meldet sich an und nennt die Ordner.
4. Ordner wählen: **Alle, auch künftige** – dann schaltest du einzelne ab –, oder **Nur
   ausgewählte**. Spam und Papierkorb ruft er nie ab.
5. **Sichern.** Bis hierhin ist nichts gespeichert und nichts abgerufen.

Das Passwort speichert der Server verschlüsselt. Auslesen kann es niemand über die App, nur neu
setzen. Zieht ein Konto auf einen anderen Server um, trägst du es neu ein.

Änderungen gelten ab dem nächsten Abruf; **Jetzt abrufen** zieht ihn vor. **Entfernen** beendet den
Abruf und löscht das Passwort, die archivierten Mails bleiben.

## Anhänge an Paperless

Nur sichtbar, wenn der Server dafür eingerichtet ist. Eine Suche begrenzt die Mails (die
[Suchsprache](03-abrufen-und-suchen.md) ist dieselbe), dazu kommen Dateiendungen und
Mindestgrößen. Vor dem Sichern zählt der Server, wie viele Dokumente je Person dazukämen und wie
viele nicht mehr mitkämen. Lockerst du eine Regel, gilt das auch für ältere Mails ab dem
eingestellten Datum. Was schon in Paperless liegt, bleibt dort.

Personen, Speicherorte, das Ziel in Paperless und der Wechsel vom Trockenlauf zur Übergabe stehen
mit Absicht nur in der Konfiguration des Servers.

## Wenn etwas klemmt

| Meldung | Ursache |
|---|---|
| „Der Server antwortet nicht“ | Ziti-Verbindung aus, Adresse oder Port falsch, Server steht |
| „Der Server nimmt das Token nicht an“ | anderes Token; nach einem Wechsel braucht der Server einen Neustart |
| „Der Server kennt sich unter dieser Adresse nicht“ | Name und Port fehlen in `allowedHosts` |
| „kein passender MailKeeper-Server“ | falscher Dienst unter der Adresse, oder App und Server sind verschieden alt |
| „Der Mailserver hat die Anmeldung abgelehnt“ | Passwort falsch; dasselbe nimmt der Server fünf Minuten lang nicht noch einmal |
| „Das wurde inzwischen an anderer Stelle geändert“ | ein zweiter Mac war schneller – Eingabe verwerfen und neu ansehen |

## Weiter

- [Kapitel 9 — Sicherheit und Datenschutz](09-sicherheit-und-datenschutz.md)
