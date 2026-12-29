# ADR-0022: The server's archive in the app — a copy that is only read

- Status: proposed (design approved by TJ, 2026-12-29; stage 1 of 5, reading, in the development build)
- Deciders: TJ

## Context

Since 0.4.0 the app sets a MailKeeper server up (ADR-0020), but does not show its mails. Whoever uses
both has two archives, two fetches and two states. With a server connected there is to be *one*
archive: the server keeps it, the app shows it. The whole way there is in the
[design](../superpowers/specs/2026-12-29-server-archiv-in-der-app-design.md). This ADR covers stage 1:
the Mac reads. Deciding from the Mac comes in stage 2, moving a local archive over in stage 3.

## Decision

1. **A full copy, not a window.** The Mac holds an ordinary archive (ADR-0001) with one more file,
   `copy.json` (server, person, date). Journal and mails arrive byte for byte as the server has them; the
   index is the Mac's own, made from them. So lists, search and the reader work as before, also without a
   connection. It lies in the app's Application Support folder under
   `MailKeeper/ServerArchives/<person>@<host>_<port>`; the archive used before is not touched.
2. **Only `mailkeeperd` writes.** `copy.json` locks the journal, and every decision goes through the
   journal first. Import and an ordinary rebuild are refused as well, in `mkctl` too. A `copy.json`
   that cannot be read keeps the archive closed: a damaged copy must not become writable. In the app,
   whatever decides about a mail is grey and says that it comes with the next stage.
3. **The server says which message a file is.** Two mails can share a Message-ID, and which of them
   gets the plain identity depends on the order they came in. The copy loads the newest first and would
   judge differently, so it takes the identity from the server and never guesses.
4. **An interface of its own, `access`,** beside the admin API: another listener, other tokens. Without
   the section in the configuration there is no listener and nothing changes. It returns an overview,
   pieces of the journal and mails, and takes "fetch now", which fetches this person's accounts only
   and does not delay the others' regular run. The gates are those of ADR-0020: loopback, configured
   `Host` names, no request with an `Origin`.
5. **A token is for one device and one person.** The Mac makes it (32 random bytes) and keeps it in the
   keychain; the server stores only its SHA-256. It is looked up on every request, so a revoked device
   is out at once. Plain http goes only to this Mac and Ziti names, as in ADR-0020. No call takes a
   person as an argument. What belongs to someone else is answered like something that does not exist.
6. **The person approves the device, not the app and not the administrator.** The app shows a code of
   eight letters and offers to open `/geraete` on the server. The person signs in there, compares name and
   code, and approves. The app names no person: it learns from the server whose archive it gets. A
   code works once and for five minutes; ten wrong ones in a minute are the limit per person, 20
   devices the most a person can have.
7. **Signing in is that of the web view (ADR-0018).** The sign-in proxy proves itself with its secret
   and names the person in a header; without the secret no header is believed. Opening the page changes
   nothing. Each button that changes something needs this page's `Origin` and a form token made for this
   user, action and device.
8. **The admin token reads no mail and approves nothing.** It lists devices (`GET /v1/devices`) and
   revokes them (`DELETE /v1/devices/{id}`). The app has no page for that yet. People revoke their own
   devices at `/geraete`.
9. **One port, two names.** The same listener serves the page and the device interface; the `Host`
   decides which. The configuration refuses one name for both.
10. **The log names device, action and numbers,** for the page also the person's id. Never a subject, an
    address, a path, a code or a mail's checksum.

Honest limit: whoever runs the server has the files, and whoever manages the sign-in can sign in as
someone else.

## When something goes wrong

- **The line breaks, or the Mac sleeps:** what has arrived stays, and the next run goes on from there.
  The app looks every minute; until then the status line says how old the state is.
- **A mail is damaged or unreadable on the server:** it is asked for twice, then left out, and the
  others go on. About every ten minutes the app tries again. Three mails the server answers with an error
  (5xx) end the run, because then it is the server's trouble. The app does not name the mail: it says
  above search results that the copy is incomplete, and does not offer to keep the copy when disconnecting.
- **A mail on the Mac is damaged:** "Kopie prüfen" reads every mail and loads the damaged ones again.
- **The server's archive is older than the copy, or has another history** (restored from a backup): the
  app compares checksums of what it has already read. The copy's journal is set aside as `journal-<time>`
  in the copy's folder, never deleted, and the server's is read from the start. Mails that are on this disk
  are not loaded again. The app says how many mails exist only here. Their files stay, but no list shows
  them, and sending them back is not built yet. As long as no run gets through, this happens at most
  once in 6 hours, so that a server in disorder does not empty the copy again and again.
- **The disk is too small:** checked before the first load. Needed is the size of the archive, a quarter
  more, and 1 GiB.
- **App and server speak different versions:** nothing is loaded, the copy stays readable, and the app
  says which of the two to update.

## What a revoked person keeps

Revoking ends the access, not the copy. Everything loaded until then stays on the Mac and can be read
there; nothing new arrives. The server cannot delete it. Only the person can: "Trennen" deletes the
copy or, if it is complete, keeps it as an ordinary archive. It also revokes the device. If the server does
not answer, the app says that the device stays approved there.

## For operators

```json
"access": {
  "listen": "127.0.0.1:8110",
  "allowedHosts": ["access.example.ziti:8729"],
  "devicesFile": "/state/access/devices.json"
}
```

- All three keys are required. `listen` is loopback, with a port no other listener uses. `allowedHosts` are
  the names with port under which the app reaches it. `devicesFile` lies outside every archive,
  `secretsDirectory`, `paperless.ledgerDirectory` and the admin API's `secrets` folder.
- `access` needs `mcp.web`: `host` (the page is `https://<host>/geraete`), `userHeader` and
  `proxySecretFile`. The people come from `mcp.users`, the times shown from `mcp.timeZone`. The container of
  `mailkeeperd` must be able to read the proxy secret, too. Without it, or without `mcp.web`,
  `mailkeeperd` does not start.
- **The sign-in proxy must send `/geraete` and everything below it to the port of `access`;** the rest of
  that name still goes to `mailkeeper-mcp`. It must pass the `Host` on. The conditions in ADR-0018 hold
  here as well.
- **Size:** at most 32 connections, and no answer above 8 MiB: 256 MiB of answers at once. Each is copied
  once for sending, so allow for up to 512 MiB on top of what `mailkeeperd` needs itself. This is worked
  out from the code, not measured. A Mac loads four pieces at a time. A silent connection is closed after 15
  minutes, which leaves slow lines enough time.
- `devicesFile` belongs in the backup. If it cannot be read, `mailkeeperd` does not start. If it is missing,
  the list starts empty and everyone approves their devices again.

## Known limits

- **Ten devices can wait for approval at a time, for all people together.** Someone inside the network
  can use these up and delay others; nobody gets in that way.
- **A restored `devices.json` makes revoked devices valid again.** After a restore, check the list.
- **After the server's index was rebuilt, make the copies anew:** disconnect, delete the copy, connect
  again. "Kopie neu aufbauen" is not enough. It keeps what the server said before about which message a
  file is.
- **Rebuilding an index drops a mail whose Message-ID a purged mail had before.** Every ordinary
  archive does this today, the server's too. File and journal stay, but lists and search no longer have
  the mail.
- When a mail was first seen (`first_seen`), and which version is shown of a mail that is there several
  times, may differ between Mac and server: the copy loads in another order.
- A place known only by a provider id that held one mail and then another keeps showing the first if
  the second was purged. An ordinary rebuild does the same.
- A single purge of a mail with more than about 150,000 places makes a journal line above 8 MiB. It cannot
  be transferred, and the copy stops there.
- **The code stands in the page's address.** An access log of the sign-in proxy holds it. It is valid for five
  minutes and useless without signing in.
- **An app from before this change does not know `copy.json`.** It would take the copy for an ordinary
  archive and write into it. To be settled before stage 3 releases this; until then only builds whose
  bundle id ends in `.dev` can connect.
- "Kopie neu aufbauen" and a journal set aside also lose what this Mac worked out itself (AI
  categories, vectors, text from PDFs). It has to be worked out again.
- Saved searches and the trash period do not come along yet (stage 2). Spam, sent and trash folders do.

## Alternatives considered

- **Only a window onto the server:** no space needed and no first load. But every view would have to go
  over the network, and without a connection nothing works.
- **A partial copy** (search index here, contents on opening): less space, but AI and export
  would need special cases. Still possible later.
