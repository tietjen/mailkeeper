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
   `X-Forwarded-Preferred-Username`. That header is trustworthy **only because nothing but the
   sidecar can reach the listener** — which is why the configuration refuses a non-loopback
   address for it. Not the shared oauth2-proxy of status.dev: it admits `admins` and
   `status-viewer` for every host it guards, and adding `familie` there would open status.dev;
   a ForwardAuth header would also cross the cluster network, which has no NetworkPolicy.
   A user whose name is not in the map gets 403 ("no archive for your account"), a missing header
   401.
3. **Routes**, `GET` only, `Host` must be the configured name (DNS rebinding):
   - `/m/<identity>` — the mail: subject, from, to, cc, date, where it is filed, attachments,
     body. `<identity>` is the archive identity (stable across index rebuilds), every character
     outside the unreserved set percent-encoded. `?ansicht=text` shows the text part.
   - `/m/<identity>/a/<n>` — attachment `n` (index into the parsed attachments) as a download.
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
   GIF, WebP; at most 2 MiB each, 8 MiB together); SVG never. Links open in a new tab with no
   referrer (`<base target="_blank">`). HTML above 4 MiB is shown as text.
5. **Attachments are only downloads:** `Content-Type: application/octet-stream`,
   `Content-Disposition: attachment` with the sanitised name (`AttachmentSafety`), `CSP: sandbox`,
   `nosniff` — the browser never renders an HTML or SVG attachment on this origin. Risky ones
   (executables, web content) are marked on the page.
6. **`deep_link`:** with `mcp.web` set, the connector's items carry
   `https://<host>/m/<identity>` instead of `mid:` — Kastelain's links become clickable. Phase 4
   writes the same link into Paperless (`MailWebView.link`).
7. **Reach:** `mail.dev.paranoidsecurity.de` → Traefik (TLS, LE wildcard) → a Service on the
   sidecar's port. Blocky maps the name to Traefik in the LAN; a Ziti service `mail-web`
   (intercept `mail.dev.paranoidsecurity.de:443` → Traefik) is bound by the pod's `ziti-host`
   sidecar, dial `#dev`, `#mobile` — the family comes through IAM with Phase 6.
8. **Logging:** one line per request, `web: <view|attachment|home|-> user=<u> status=<n> ms=<n>
   result=<ok|code>`, values outside `[A-Za-z0-9._:@-]{1,80}` dropped. Never the path: it holds
   the Message-ID.

## Consequences

- The Message-ID stands in the URL, hence in browser history and in Traefik's access log, if one
  is kept. It names the sender's domain, never content. An opaque id would need a lookup table
  the index does not have; revisit if Traefik access logs are ever shipped somewhere wider.
- The listener trusts a header. Its protection is the loopback address and the configuration
  check, not the code of the proxy. A NetworkPolicy would not add to that (the CNI has none).
- One more Keycloak client (`mail-web`) and its secret; one more sidecar (≈ 32 MiB).
- The sandboxed frame has a fixed height (no script may measure the content); long mails scroll
  inside it.
- No search and no list here: the view answers links. A browsable archive is the app's job
  (Phase 5) or Kastelain's.
