# ADR-0020: The admin API — setting the server up from the app

- Status: accepted (TJ, 2026-12-26: connected from the app to the running server)
- Deciders: TJ

## Context

Until now accounts, folder selection and export rules stood in the deployment's configuration
file, passwords in a mounted secret (ADR-0015). Every change was a pull request and a restart, and
an app password for a family member would have been a commit. MailKeeper.app is to set the server up.

## Decision

1. **`mailkeeperd` itself answers**, when the configuration has an `admin` section. No second
   process: it owns the settings, and "fetch now" has to reach its loop. The small NIO listener of
   mailkeeper-mcp moves into a target of its own, `MailKeeperHTTP`; no web framework is added.
2. **Three gates, all needed:** the listener is on loopback only and reached through the Ziti
   sidecar, whose dial policy names the devices; a bearer token of its own (at least 32
   characters, compared in constant time), because every container of the pod shares loopback; and the
   `Host` must be one of the configured names, a request with an `Origin` is refused. The Ziti
   host does not pass the caller's identity on, so the API does not claim to know it.
3. **What moves, what stays.** Accounts (with `include`/`exclude`) and the export rules (`rule`,
   `extensions`, `minBytes`, `minImageBytes`) move. People, archive folders, every path, the Paperless
   address and token, `mode` and `since` stay with the deployment: the API can neither point the
   server at another folder or Paperless nor switch uploading on.
4. **State:** `<stateDirectory>/managed.json`, replaced atomically. The first start takes over what the
   file says, unchanged (same ledger fingerprint); from then on the file's accounts and rules are
   not asked again, and a difference is logged. A state that cannot be read ends the start —
   falling back to the file would bring removed accounts back. A person added to the file later is
   taken over once. Taking the `admin` section out returns to the file; putting it back returns to the
   state left behind. A lost state (an empty volume) takes the file over again, accounts removed since
   included — so empty the file's `accounts` once the server has them.
5. **Every change names its revision** (`If-Match`, a hash of the content). None → 428, a stale one →
   409. This holds for passwords too: it proves the caller saw which server the password goes to. A
   change is validated as a whole by the same `validate()` as the file, before anything is written.
6. **Passwords are set, never read.** Stored one file per mailbox, AES-256-GCM, under a key that is
   mounted and must lie outside the state directory: the volume or its backup alone gives nothing away. The mailbox' key
   (`user@host:port`) is authenticated with it. A stored password wins over the mounted one; one that
   does not open is reported (`unreadable`), not taken for "none", and no reason to use the mounted one;
   setting it again repairs it, which is why a replaced key does not end the start. An account moved to another
   server, or one whose server proves itself with another certificate pin or kind of TLS, does not take
   its password along; removing it deletes the password, at the latest with the next start. Honest limit: whoever runs code in the container has key and files.
7. **Setting up is not reading.** No call returns mail, subjects or addresses of correspondents. The
   folder list and error texts name folders; that much is needed to choose them.
   Reading has an interface and tokens of its own (ADR-0022); this API only lists and revokes the devices.
8. **An account id keeps its mailbox.** The id is a folder in the archive's journal. With history
   there, another user name or kind under it is refused, also after removing the account; host and
   port may change.
9. **Signing in from the app is held back:** not while the server waits after a refused login, not
   again for five minutes with a password just refused, one connection per account and four in all.
   "Fetch now" keeps a minute between two runs. An account cannot name this machine or a link-local
   address, and a failed test says only that it failed, the details are in the log. Honest limit: a DNS name
   may still point inside; the token's holder is an administrator.
10. **Changes count from the next run.** A run under way finishes with the settings it began with.
    `POST /v1/run` ends the pause; no change starts a run by itself.

The calls are listed at `AdminAPI`; the app decodes the same types (`AdminSnapshot`).

## Consequences

- The backup now holds `stateDirectory`. Restore needs the key as well; without it the passwords are
  set again.
- Loosening an export rule hands over more documents from `since` on with the next run (at most
  `maxPerPass` each). `POST /v1/export/preview` counts them first, the app shows the numbers and asks.
- **Found on the way:** the wait after a refused login never held. The status file keeps whole
  seconds, a secret file's time has fractions, so every reload looked like a new password and a wrong
  one was tried again every interval. Compared in whole seconds now.

## Addendum: the app's side (Phase 5b, 2026-12-24)

- **A test before saving.** `folders` and `certificate` also take an account that is not saved yet
  (`{"settings", "password"}`), under the same rules for hosts and refused passwords. Otherwise the first
  run could fetch every folder before any was chosen. The stored password goes along only if mailbox,
  host, port and the way the server proves itself are those it was set for; the typed one is not kept.
- **A preview of export rules** decides the archive with the old and the new rules and returns numbers per
  person. It writes nothing, stops after 20 seconds (then the numbers cover the oldest part only, and the app says so) and leaves out messages
  over 16 MB, because it runs beside the fetch.
  An archive that cannot be read is said for that person; the rules can still be saved.
- **`AdminClient` lives in `MailKeeperServer`,** next to the types it decodes, and the app links that target.
  One definition for both ends, tested against the real API on Linux too; the app starts nothing of it.
- **The token goes to one address:** plain http only for this Mac and Ziti names, as for the AI
  endpoint; no redirects, no cookies, no cache. It lies in the keychain under host and port.
- **A change starts from the state of this moment:** the app reads the state, compares the entry with the one
  the form was opened from, and only then sends the revision. Another entry's change does not get in the way,
  the same entry's is not written over.

## Review (code-review-fable, 2026-12-23)

No blocker. Fixed: a missing folder of mounted passwords broke every answer; a crash between a change
and its clean-up left an old password behind; connection tests echoed what a port said; "fetch now"
had no limit; a wrong key was not said at the start; missing tests for each. Also taken: the changed pin,
the strict password body, binding before the first run, a bounded log for callers without a token.
Left: `--check-config` and `--secret-names` look at the file only; a rotated token needs a restart.

## Review of the app's side (code-review-fable, 2026-12-24)

No blocker in the product. Fixed: one person's unreadable archive kept everybody's rules from being changed; a taken
account id was only refused on saving, with a misleading reason; a late answer could show the state before a
change; a confirmed certificate of an IMAP server got lost and could not be renewed; the preview took every mail apart
twice. Left on purpose: whoever holds the token can use the connection test to see which addresses the server
reaches; and between the check of a stored password and its use, the same administrator could swap it.
