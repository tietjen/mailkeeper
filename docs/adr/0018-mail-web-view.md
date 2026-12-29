# ADR-0018: A web view of one mail — the target of clickable links

- Status: proposed (TJ, 2026-12-05: "Mach mit der HTTPS-Ansicht weiter"; ADR-0017 named a web view
  with a Keycloak login as its own step before Phase 4)
- Deciders: TJ

## Context

Phase 4 of the plan mailkeeper-server drops the mails from Paperless and keeps their attachments.
Each attachment is to carry a **clickable link to the mail it came from** (TJ, 2026-11-15). The
connector's `deep_link` is a `mid:` URL (RFC 2392): correct, but no browser opens it. Kastelain
shows `deep_link` as a link too. Both need an HTTPS address that shows one mail to the person it
belongs to, and to nobody else.

What is given: mails are personal (ADR-0017: a person reads only their own archive, the admin is
no exception), the archive is opened read-only by `mailkeeper-mcp`, logins in the homelab go
through Keycloak (realm `homelab`, users and groups only in LLDAP), and mail HTML is hostile
content (ADR-0003: the app shows it with no scripts and no network).

## Decision

1. **A third listener in `mailkeeper-mcp`** (`mcp.web`), on loopback only (`127.0.0.1:8090`).
   It reuses what the connector already has: the person map (`mcp.users`, LLDAP name → person),
   the read-only archive access, the parser. No new program, no write path.
2. **Login: an oauth2-proxy sidecar in the same pod**, with its own Keycloak client `mail-web`
   (confidential, PKCE S256, groups mapper), groups `familie` and `admins`. It listens on the pod
   address, logs the user in and forwards to `127.0.0.1:8090` with the LLDAP name in
   `X-Forwarded-Preferred-Username`. Loopback keeps the cluster out, **but not the other
   containers of the pod** (mailkeeperd, the Proton bridge, the Ziti tunnel share the network
   namespace; a Ziti service bound to the pod's identity could point at it too). So the header
   alone is not believed: the proxy also sends a secret as Basic password
   (`--pass-basic-auth`, `--basic-auth-password` from the SOPS secret; `mcp.web.proxySecretFile`
   on this side), compared in constant time before any header is read. A neighbour knows the
   header name, not the secret. The configuration still refuses a non-loopback address. Not the
   shared oauth2-proxy of status.dev: it admits `admins` and
   `status-viewer` for every host it guards, and adding `familie` there would open status.dev;
   a ForwardAuth header would also cross the cluster network, which has no NetworkPolicy.
   A user whose name is not in the map gets 403 ("no archive for your account"), a missing header
   401.
3. **Routes**, `GET` only, `Host` must be the configured name (DNS rebinding):
   - `/m/<id>` — the mail: subject, from, to, cc, date, where it is filed, attachments, body.
     `<id>` is the archive identity (stable across index rebuilds) as **base64url** without
     padding, only the canonical form accepted. Not percent-encoding: Message-IDs carry `/`, `%`,
     `+`, `;`, and Traefik, oauth2-proxy and Go's router treat encoded slashes and dots each in
     their own way (decode, clean, refuse) — the link written into Paperless must survive every
     hop unchanged. `?ansicht=text` shows the text part.
   - `/m/<id>/a/<n>` — attachment `n` (index into the parsed attachments) as a download.
   - `/` — who is logged in, a logout link; no search, no list (links come from Paperless and
     Kastelain).
   A mail of another person and a mail that does not exist give the same 404 ("does not exist or
   is not visible to you", ADR-0017 §3). Trashed mail does not exist.
4. **Showing hostile HTML:** the page has `Content-Security-Policy: default-src 'none';
   style-src 'unsafe-inline'; img-src data:; font-src data:; frame-ancestors 'none'; base-uri
   'none'; form-action 'none'`, plus `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`,
   `X-Content-Type-Options: nosniff`, COOP and CORP `same-origin`. The mail's HTML goes into an
   `iframe srcdoc` with `sandbox="allow-popups allow-popups-to-escape-sandbox"`: no scripts, no
   forms, no same origin — the frame cannot read the page or its cookies. A `srcdoc` document
   inherits the page's CSP, so a mail loads nothing from the network: no tracking pixels, no
   remote fonts. Inline images (`cid:`) are embedded from the mail as `data:` URLs (PNG, JPEG,
   GIF, WebP; an image at most 2 MiB, at most 8 MiB **put into the document** in all — the budget
   counts output, so a reference repeated a million times cannot multiply an image); SVG never.
   References are found in one pass and matched exactly up to their delimiter (`logo` is not
   `logo2`). An inline image that is not shown (too large, another type, the text view) is listed
   with the attachments. Links open in a new tab with no referrer (`<base target="_blank">`).
   HTML above 4 MiB is shown as text.
5. **Attachments are only downloads:** `Content-Type: application/octet-stream`,
   `Content-Disposition: attachment` with the sanitised name (`AttachmentSafety`), `CSP: sandbox`,
   `nosniff` — the browser never renders an HTML or SVG attachment on this origin. Risky ones
   (executables, web content) are marked on the page.
6. **`deep_link`:** with `mcp.web` set, the connector's items carry
   `https://<host>/m/<identity>` instead of `mid:` — Kastelain's links become clickable. Phase 4
   writes the same link into Paperless (`MailWebView.link`).
7. **Reach:** `mail.home-server.example.org` → Traefik (TLS, LE wildcard) → a Service on the
   sidecar's port. Blocky maps the name to Traefik in the LAN; a Ziti service `mail-web`
   (intercept `mail.home-server.example.org:443` → Traefik) is bound by the pod's `ziti-host`
   sidecar, dial `#dev`, `#mobile` — the family comes through IAM with Phase 6.
8. **Logging:** one line per request, `web: <view|attachment|home|-> user=<u> status=<n> ms=<n>
   result=<ok|code>`, values outside `[A-Za-z0-9._:@-]{1,80}` dropped. Never the path: it holds
   the Message-ID.

## Conditions outside this code (checked at go-live)

- oauth2-proxy replaces a client-sent `X-Forwarded-Preferred-Username` with its own (test:
  logged in, send a forged one, the own name must arrive).
- `preferred_username` comes only from LLDAP: in the realm, "edit username" and self-registration
  are off, and no local Keycloak user (break-glass) carries a name that `mcp.users` maps.
- The proxy logs no request paths (`--request-logging=false`): the path holds the mail's id.
- The proxy secret reaches oauth2-proxy as `OAUTH2_PROXY_BASIC_AUTH_PASSWORD` from the Secret
  (never as an argument, which would stand in the pod spec), without a trailing newline (the
  proxy does not trim, this side does — a newline locks everyone out). `--set-basic-auth` stays
  off (it would send the secret to the browser), `--pass-authorization-header` too (a second
  `Authorization` value locks everyone out), `--skip-auth-strip-headers` at its default (client
  headers of the same names are removed). With an alpha config instead of flags, the header is
  an `injectRequestHeaders` entry with `basicAuthPassword`. Basic user = the session's `sub`.

## Consequences

- The Message-ID stands (base64url, readable to anyone who decodes it) in the URL, hence in
  browser history, in Paperless documents (Phase 4) and in Traefik's access log, if one is kept.
  It names the sender's domain, never content. An opaque id would need a lookup table
  the index does not have; revisit if Traefik access logs are ever shipped somewhere wider.
- The listener trusts a header once the proxy secret matched. Whoever holds the secret (the
  proxy, root on the node, a reader of the SOPS file) can pass as anyone — the same trust as the
  direct token of the MCP path.
- An embeddable image counts as shown once `cid:<id>` appears anywhere in the HTML, also in a
  comment: such an image is neither visible nor listed. Raster images only, this view only.
- A relative link in a mail (`<a href="/oauth2/sign_out">`) resolves against this page: it can log
  the reader out or open another mail of theirs. Only GET, only reading; `<base href>` cannot fix
  it under `base-uri 'none'`, and the CSP forbids a script that could.
- One more Keycloak client (`mail-web`) and its secret; one more sidecar (≈ 32 MiB). The web
  listener takes 8 connections at a time: a download holds the mail, its parse and the attachment
  in memory at once.
- The sandboxed frame has a fixed height (no script may measure the content); long mails scroll
  inside it.
- The same sign-in, host name and proxy secret serve the page on which people approve their devices. That
  page (`/geraete`) is `mailkeeperd`'s and has a port of its own, `access.pagesListen`, so the proxy must
  send it there (ADR-0022).
- No search and no list here: the view answers links. A browsable archive is the app's job
  (Phase 5) or Kastelain's.

## Review (code-review-fable, 2026-12-05)

One blocker: the `cid:` budget counted each image once but inserted it at every reference — a
mail with a million references to a 2 MiB image would have taken the process down (OOM) on one
click. Now one pass, exact matching, output budget; a test with 10,000 references, which without
the budget took 95 s. Should-fix, all taken: loopback is shared by the pod (proxy secret added);
inline images not shown vanished (now listed); substring matching of cids (`logo`/`logo2`, empty
cid); quadratic work over large HTML (one pass); percent-encoded paths through proxies (base64url
now, before any link is written); test gaps (trash, HTML over 4 MiB, SVG, hostile HTML breaking
out of the attribute, file names with quotes and line breaks, error pages with the CSP, a test
over a real socket, the tautology in the path test). Also taken: `X-DNS-Prefetch-Control`, exact
query matching, DEL in file names, 8 connections, proxy request logging off.
