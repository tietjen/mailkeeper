# ADR-0019: Uploading attachments to Paperless — and the way back

- Status: proposed (TJ, 2026-12-05: "Mach mit Phase 4 weiter"; decisions below)
- Deciders: TJ

## Context

ADR-0016 decides, per attachment, what would go to Paperless and writes it into a ledger; two
weeks of dry run covered every attachment Paperless' own mail rules imported (35 of 35). Phase 4
of mailkeeper-server switches over: mailkeeperd uploads, Paperless' rules for personal mailboxes
(W3a–d, P3a–c) go off in the same step, and Paperless keeps attachments only, each with a
clickable link to the mail it came from (TJ, 2026-11-15). ADR-0016 left three things for this
step: a record of what Paperless accepted, a content check before anything is uploaded, and how
a rescued message counts.

TJ decided on 2026-12-05:
- **only new mail at first** — the upload starts on the day it is switched on (`since`); older
  attachments that never reached Paperless are a later step with its own list;
- **W3/P3 off in the same step** — both running would race for every attachment;
- **existing documents get the link field only** — a one-off job outside this code, by checksum.

## Decision

1. **`mode: upload`** with an `upload` section: `url` (the API's base inside the cluster),
   `tokenFile`, `sourceMailField` + `sourceMailHost` (a custom field of type URL and the web
   view's host, ADR-0018), `maxPerPass` (50), `taskWaitSeconds` (300). The section is refused
   without the mode and the mode without the section; `since` is required in this mode — switching
   on must not hand over the whole history by accident. The token file must not lie inside an
   archive.
2. **The decisions stay as they are** (ADR-0016): the upload works through the ledger's `upload`
   decisions in the order they were made, after each pass, under the archive's lock, reading the
   archive only. The file is taken from the stored message again and matched by SHA-256.
3. **A content check before deciding `upload`:** the first bytes must fit the extension
   (`PaperlessContent`: PDF, OOXML/ODF, old Office, RTF, PNG, JPEG, GIF, TIFF, BMP, WebP,
   HEIC/AVIF; text without NUL bytes). A `rechnung.pdf` that is an HTML page stays out with the
   reason `content`. Unknown extensions pass. This changes decisions, so the fingerprint's version
   goes to 2: every deployment starts a new ledger once (a first pass over the archive, ~100 s for
   4 300 messages); the old ledgers stay as records.
4. **The upload user** is its own Paperless user with an API token: it may add documents and
   correspondents, see tags, storage paths, custom fields and users, and see and change what it
   owns — Paperless shows a user its own documents, those shared with it and those without owner;
   there are none without owner (checked, and the bootstrap refuses to run otherwise).
   Paperless' `post_document` has no owner field — the uploading user owns the document. So each
   document is handed to the person's owner (`PATCH owner`) right after Paperless made it; from
   then on the upload user no longer sees it. Until then it is visible to that user and to
   superusers only (fail-closed). Not the admin's token: whoever reads the pod's secret would hold
   every document of the family.
5. **One file at a time:** `post_document` with title (file name), created (the mail's day),
   tags, storage path, correspondent (the sender's address, found or created without owner like
   the mail rules do; none for sent mail), and the link field `https://<host>/m/<id>` — the
   identity in base64url, the form the web view reads (`PaperlessLink`, held to `MailWebView.link`
   by a test). Then the task is polled: a new document (`created`), a duplicate (Paperless refuses
   bytes it has — `CONSUMER_DELETE_DUPLICATES` — and names its document), or a failure (`failed`,
   final, the text kept). A duplicate the upload user can see that carries this mail's link is
   **ours** — an earlier upload whose answer was lost — and is handed over like a new one; any
   other is `duplicate` and left alone (one in Paperless' trash is noted and not linked).
   The correspondent is trimmed and at most 128 code points; one Paperless will not take (or two
   of the same name) means uploading without correspondent, never a stopped export. Titles are
   NFC and cut at 128 code points, as Django counts.
6. **The upload record** `<ledgerDirectory>/<person>-uploads.jsonl`: one line per step — handed
   over (task id), what Paperless made of it (document id), handed to the owner. Written and
   flushed before the next step; for a file the last line counts. A kill between two steps costs
   nothing: a task is looked at again next pass, a document not yet handed over is handed over next
   pass, and a file handed over twice comes back as a duplicate naming the document.
7. **Stopping:** Paperless unreachable, a 5xx, a refused token (401/403), or any 4xx that is a
   moment (408, 409, 423, 429 …) ends the pass — the next run carries on. 400, 413, 415 and 422 for
   one upload mark that file `failed` and the pass goes on — but the same refusal (status, call and
   Paperless' text, as a digest) for files of three different mails in a row ends it, also across
   passes (one file per pass at switch-on): that is the request, not the files. Several files of one
   mail never trip it. If it is the files after all, the way out is to take their extension out of
   `paperless.extensions` (the error says so). Refusals are held back until the series breaks, so the stop marks no
   file; at most two are marked before it. A task still running after `taskWaitSeconds` ends the
   pass too (Paperless' queue is backed up); one still unknown or pending after 24 hours is handed
   over again (Paperless names the document if it has it). A copy that is missing, damaged or
   unreadable now waits for the next pass; only an intact message without these bytes is final. A
   handover answered 404 (the document deleted, or handed over before and the answer lost — Paperless
   hides what a user may not see) is final for that document and it is not linked; a 403 (seen but
   not allowed: a missing permission) stops the pass and the document stays open. A pass ends after 30 minutes — the archive's lock is held meanwhile.
8. **The way back:** the web view (ADR-0018) shows "in Paperless" next to an attachment Paperless
   holds — ours or the one it had — linking to `<mcp.web.paperlessURL>/documents/<id>/details`. It
   reads the upload record (read-only, cached by modification time). `paperlessURL` needs the
   paperless section.
9. **Counts, not content,** in the log (Paperless' answer texts only in the upload record) (`Paperless-Upload, bisher insgesamt: … angelegt, … hatte
   Paperless schon, … fehlgeschlagen · … in Arbeit · … noch nicht beim Besitzer · … warten`) and as
   `uploads` in the export's status.

## Review (code-review-fable, 2026-12-05)

Two blockers: a lost answer after `post_document` made our own document a "duplicate" that was
never handed over (now recognised by owner and link and handed over); a sender address Paperless
would not take as correspondent stopped the export at that file every run (now uploaded without).
Should-fix, all taken: a forgotten task waited forever (24 h, then again); a lost handover answer
kept "not with the owner" up for good (404/403 final); every 4xx was final (only 400/413/415/422,
three in a row stop); no redirect test for the token-carrying client (loopback test); a missing
copy became final (next pass); `sourceMailHost` and `mcp.web.host` unchecked (must match). Also:
titles by code points, exact user names, a filter that is ignored detected, duplicates in the
trash, server texts out of log and status, token characters, filename fallback, a pass budget,
UTF-16 text, RTF as .doc, HTML/CSV as .xls, BigTIFF.
Round 2: one blocker, made by the S2 fix — a 403 at the handover counted as handed over (now only
404 is final, 403 stops; the same for recognising our own duplicate). Should-fix: the refusal guard
marked two files per pass and never fired with one file per pass (now held back, counted across
passes). Also: a forgotten task of a mail no longer listed ends after a day, a refused
resubmission leaves the earlier one standing, documents gone at the handover are not linked, copies
not readable now are counted.
Round 3: no blocker. Taken: the series could not be left when the files were at fault (now by mail,
with the text's digest, and the way out named); a forgotten task was given up before asking
Paperless once more.

## Consequences

- Paperless decides duplicates across all owners. The second person with the same file gets a
  `duplicate` pointing at the first person's document — fine for Jan alone; before the family's
  accounts (Phase 6) this needs a decision (ADR-0016 named it).
- `failed` is final. A transient failure inside Paperless (OCR crashed) stays failed until its
  line is removed from the upload record by hand (the next pass then hands the file over again);
  the status file shows the count. Switching on starts with `maxPerPass: 1` against the real
  Paperless, then the default.
- Recognising our own duplicate needs the link field; without it such a document stays with the
  upload user (visible to superusers) and is counted as `duplicate`.
- The correspondent is the sender's address, like the mail rules. A correspondent Paperless shows
  under another name for the same address is not found — a new one is made.
- A message decided `upload` and trashed before its turn is not uploaded (it is not listed any
  more); it stays queued in the counts until the ledger changes.
- The first pass of a new ledger re-decides the whole archive, but with `since` only messages from
  that day on are decided `upload` — the history stays in the old dry-run ledger.
- What this code does not do: switch off Paperless' mail rules, remove the bridge from Paperless,
  link existing documents (one-off job), create the upload user and the field (a bootstrap in the
  deployment repository).
