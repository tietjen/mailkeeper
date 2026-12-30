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
4. **An interface of its own, `access`,** beside the admin API: listeners of its own, other tokens. Without
   the section in the configuration there is none of them and nothing changes. It returns an overview,
   pieces of the journal and mails, and takes "fetch now", which fetches this person's accounts only
   and does not delay the others' regular run. The gates are those of ADR-0020: loopback, configured
   `Host` names, no request with an `Origin`.
5. **A token is for one device and one person.** The Mac makes it (32 random bytes) and keeps it in the
   keychain; the server stores only its SHA-256. It is looked up on every request, so a revoked device
   is out at once. Plain http goes only to this Mac and Ziti names, as in ADR-0020. No call takes a
   person as an argument. What belongs to someone else is answered like something that does not exist.
6. **The person approves the device, not the app and not the administrator.** The app shows a code of
   eight letters and offers to open `/geraete` on the server. The person signs in there, compares name and
   code, ticks "the code is on my device" and approves; the server insists on the tick, so that a link
   someone sent is not one click away from an approval. The app names no person: it learns from the
   server whose archive it gets, says so and loads nothing before a yes, because the browser may be
   signed in as someone else. A no, or ten minutes without an answer, gives the access back. If the
   server cannot be reached then, or the app quits while it asks, the device stays in the list at
   `/geraete` until it is revoked, but nobody has its token any more. A
   code works once and for five minutes; ten wrong ones in a minute are the limit per person, 20
   devices the most a person can have.
7. **Signing in is that of the web view (ADR-0018).** The sign-in proxy proves itself with its secret
   and names the person in a header; without the secret no header is believed. Opening the page changes
   nothing. Each button that changes something needs this page's `Origin` and a form token made for this
   user, action and device.
8. **The admin token reads no mail and approves nothing.** It lists devices (`GET /v1/devices`) and
   revokes them (`DELETE /v1/devices/{id}`). The app has no page for that yet. People revoke their own
   devices at `/geraete`.
9. **Two ports.** `listen` serves the device interface, `pagesListen` the page where people approve
   devices. The overlay forwards the port of `listen` as it is, and whoever calls writes the `Host`
   header. At first both shared that port and the `Host` decided: then anyone who may dial the service
   and learns the proxy's secret could approve a device for anybody. Now only the sign-in proxy reaches
   the page. On the port of the devices `/geraete` is answered like any path that does not exist,
   whatever `Host`, secret or header comes along, and `/v1/…` does not exist on the page's port. Both
   still check the `Host`, and the configuration still refuses one name for both.
10. **The log names device, action and numbers,** for the page also the person's id. Never a subject, an
    address, a path, a code or a mail's checksum.

Honest limit: whoever runs the server has the files, and whoever manages the sign-in can sign in as
someone else.

## When something goes wrong

- **The line breaks, or the Mac sleeps:** what has arrived stays, and the next run goes on from there.
  The app looks every minute; until then the status line says how old the state is.
- **A mail is damaged or unreadable on the server:** it is asked for twice, then left out, and the
  others go on. About every ten minutes the app tries again. Three mails the server answers with an error
  (5xx) end the run, because then it is the server's trouble. The status line says how many are missing
  ("Stand 14:05 · 1 Mail fehlt"), its help text that the app goes on asking. It does not name the mails.
  Above search results it says that the copy is incomplete, and it does not offer to keep the copy when
  disconnecting.
- **A mail on the Mac is damaged:** "Kopie prüfen" reads every mail and loads the damaged ones again.
  Damaged is only what was read to its end and is something else. The app moves such a file aside, to
  `<sha256>.eml.damaged` beside its old place, and removes it when the server has sent a good one or the
  mail was deleted there for good: if the server no longer has it, this is all there is of it. Aside,
  and not left in place, because everything else takes a file in place for the mail.
- **A mail on the Mac cannot be read** (the disk, a permission, too many open files): that says nothing
  about the mail. It stays as it is, is not loaded again, and the result of the check says how many there are.
- **The server's archive is older than the copy, or has another history** (restored from a backup): the
  app compares checksums of what it has already read. The copy's journal is set aside as `journal-<time>`
  in the copy's folder, never deleted, and the server's is read from the start. Mails that are on this disk
  are not loaded again. The app says how many mails exist only here, counted anew after each run from all
  journals set aside: a mail that is back on the server no longer counts. Their files stay, but no list
  shows them, and sending them back is not built yet. As long as no run gets through, this happens at most
  once in 6 hours, so that a server in disorder does not empty the copy again and again.
- **The disk is too small:** checked before the first load. Needed is the size of the archive, a quarter
  more, and 1 GiB.
- **App and server speak different versions:** nothing is loaded, the copy stays readable, and the app
  says which of the two to update.

## What a revoked person keeps

Revoking ends the access, not the copy. Everything loaded until then stays on the Mac and can be read
there; nothing new arrives. The server cannot delete it. Only the person can: "Trennen" deletes the
copy or, if it is complete, keeps it as an ordinary archive. Before deleting, the app names what exists
only here, and looks once more when the person has agreed. If more would be lost than the dialog said, it
deletes nothing and asks a second time with the new number. Disconnecting also revokes the device. If the
server does not answer, the app says that the device stays approved there.

## For operators

```json
"access": {
  "listen": "127.0.0.1:8110",
  "pagesListen": "127.0.0.1:8111",
  "allowedHosts": ["access.example.ziti:8729"],
  "devicesFile": "/state/access/devices.json"
}
```

- All four keys are required. `listen` (devices) and `pagesListen` (the page) are loopback, each with a port
  no other listener uses. The overlay gets the port of `listen` and never that of `pagesListen`.
  `allowedHosts` are the names with port under which the app reaches `listen`. `devicesFile` lies outside
  every archive, `secretsDirectory`, `paperless.ledgerDirectory` and the admin API's `secrets` folder.
- `access` needs `mcp.web`: `host` (the page is `https://<host>/geraete`), `userHeader` and
  `proxySecretFile`. The people come from `mcp.users`, the times shown from `mcp.timeZone`. The container of
  `mailkeeperd` must be able to read the proxy secret, too. Without it, or without `mcp.web`,
  `mailkeeperd` does not start.
- **Roll out `mailkeeperd` and `mailkeeper-mcp` together.** Both read this file and refuse keys they do not
  know: one from before this change does not start with a configuration that has `access`.
- **The sign-in proxy must send `/geraete` and everything below it to the port of `pagesListen`;** the rest
  of that name still goes to `mailkeeper-mcp`. It must pass the `Host` on. The conditions in ADR-0018 hold
  here as well.
- **Size:** on `listen` at most 32 connections, and no answer above 8 MiB: 256 MiB of answers at once. Each
  is copied once for sending, so allow for up to 512 MiB on top of what `mailkeeperd` needs itself. This is
  worked out from the code, not measured. A Mac loads four pieces at a time. A silent connection is closed after 15
  minutes, which leaves most slow lines enough time (see the limits below). `pagesListen` takes at most 8
  connections and forms of 4 KiB, and closes a silent connection after one minute.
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
- **A very slow line does not get past large mails.** The app asks for four pieces of up to 8 MiB at a time,
  and all four must arrive within 15 minutes (900 s). That takes about 300 kbit/s. On a slower line they are
  cut off, the run ends, and the next one starts these mails over. Older mails, which come after them, do
  not arrive either.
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
