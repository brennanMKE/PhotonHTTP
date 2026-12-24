# Sign in with any identity provider: middleware for PhotonHTTP

> **Status: started 2026-12-23** as milestone M22 (#0284 to #0290). Written by the PhotonMail agent at Brennan's request, then reviewed against PhotonHTTP's code. The open questions at the end are still Brennan's to answer.

**Goal:** people sign in to any PhotonHTTP app through a provider that supports OpenID Connect, such as Portiko, Google, Microsoft, Apple, Okta or Keycloak. Passkeys come from the provider, so we don't build them.

## Where it lives
- A new library in PhotonHTTP's own package, `OpenIDConnect`, beside `Auth`. Apps that don't import it pay nothing.
- Not a separate package in a subfolder: SwiftPM can't use one from a git URL, so PhotonMail couldn't depend on it.
- PhotonMail keeps its rule of having PhotonHTTP as its only dependency.

## What it does
- Reads a provider's settings from its issuer address, and caches its public keys with limits.
- Signs in with the authorization code flow, always with PKCE (Portiko requires it), `state` and `nonce`.
- Checks the ID token strictly: issuer, audience, expiry, nonce, and only the ES256 or RS256 signatures we allow.
- Keeps a session in a secure cookie, handles sign-out, and refuses requests forged by other sites.
- Passes the person on as issuer plus subject, never by email, because an email can change hands.
- Supports several providers at once. Apple needs a signed client secret. GitHub isn't OpenID Connect, so it comes later, if at all.
- **Left to each app:** who may join and what they may do. A valid Google account alone never gives access.

## Review: how it fits PhotonHTTP
- **Signatures:** new code in `OpenIDConnect`. On Linux, `ACME` can sign but has no function to verify. Both platforms already have the system libraries we need.
- **Outgoing requests:** `HTTPClient` has no TLS on Linux, so the default is `URLSession` with the system's trusted roots, as `ACME` does.
- **Sessions:** nothing to reuse, and no separate library yet. The session is in a signed cookie, because sessions stored on the server would be shared between connections (`docs/PRIORITY.md`). The price: a stolen cookie works until it expires.
- **Reused from `Auth`:** the JSON and base64 readers, HMAC and constant-time comparison.

## Approving a message in PhotonMail
- PhotonMail shows the message, then asks the provider for a fresh sign-in, with a nonce tied to that exact message.
- It accepts only a token with that nonce and a recent sign-in time. Providers that can't prove a fresh sign-in can't be used for approvals.
- **Trade-off:** this trusts the provider. Whoever controls it, or the person's account there, can approve mail.

## Steps
1. Share signature checking: the ACME library already checks ES256 with CryptoKit. Confirm what Linux has, and add RS256.
2. Token checks and key cache, tested with invented keys and hostile tokens.
3. Sign-in flow, sessions and sign-out, tested against a fake provider on loopback.
4. Try it with a local Portiko, then write setup guides for the other providers.
5. PhotonMail adds invitations, people and approvals on top.

## Open questions for Brennan
- Is a library inside PhotonHTTP right, or should it be a separate repository? (Built inside for now; it only depends on public parts and `Auth`, so it can move.)
- Which providers come first? Suggested: Portiko, then Google.
- Is a fresh sign-in at the provider good enough to approve mail in PhotonMail?
