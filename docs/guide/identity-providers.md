# Identity providers and passkeys

An identity provider signs people in, so that your app doesn't have to. The person proves who
they are to the provider, usually with a passkey, and the provider sends your app a signed
statement that says who signed in. Your app never sees the passkey.

This guide explains how that works, what a provider does and doesn't promise, and how to choose
one.

> PhotonHTTP's side of this is the `OpenIDConnect` library and its `SignIn` middleware. It is in
> development (milestone M22) and not in a release yet. So far it has been tested with a fake
> provider, not with the real ones named here.

## The three parts

| Part | Example | What it does |
|---|---|---|
| The person's device | A phone, a laptop, a security key | Holds the passkey and unlocks it with a face, a fingerprint or a PIN |
| The identity provider | Portiko, Google, Microsoft Entra ID, Keycloak | Has the accounts, checks the passkey, and vouches for the person |
| Your app | PhotonMail | Trusts the provider's statement, and decides what this person may do |

Two different standards connect them:

- **WebAuthn**, between the device and the provider. This is the passkey part.
- **OpenID Connect**, between the provider and your app. It works the same whether the person
  used a passkey, a password or something else.

## How a passkey works

A passkey is a pair of keys made for one website. The device keeps the private key. The website
stores only the public key.

1. The website sends a random challenge.
2. The device asks the person to unlock it.
3. The device signs the challenge with the private key.
4. The website checks the signature with the public key it stored.

What this gives you:

- **Nothing worth stealing on the server.** A public key can't be used to sign in.
- **Phishing doesn't work the usual way.** The browser offers a passkey only to the domain it was
  made for. On a lookalike site there is nothing for the person to type or give away.
- **Biometrics stay private.** The face or fingerprint only unlocks the device and is never sent
  to a server.

### Synced or tied to one device

| Kind | Where it lives | If the device is lost |
|---|---|---|
| Synced | A password manager's cloud, such as iCloud Keychain or Google Password Manager | The person's other devices still have it |
| Device-bound | One device or security key, which it never leaves | It's gone, so register a second one in advance |

Synced passkeys suit most people. Device-bound ones suit accounts where a copy in a cloud service
is not acceptable. Which kinds are accepted is a setting at the provider, not in your app.

### A passkey belongs to a domain

A passkey made for `id.example.com` works only there, or on a wider domain the provider chose when
the passkey was made, such as `example.com`. That has consequences if you run your own provider:

- **Choose its domain name carefully.** After a move to another domain, existing passkeys no
  longer work and everyone has to register again.
- **It needs a real name and HTTPS.** An IP address doesn't work. `localhost` is allowed without
  HTTPS, for development.

Your app has no such limits. Its own domain can change, and people keep their passkeys, because
these belong to the provider. You only have to register the new address there.

## How sign-in works

```text
 Browser                      Your app                     Provider
    |  1. opens a page           |                             |
    |--------------------------->|                             |
    |  2. redirect to provider   |                             |
    |<---------------------------|                             |
    |  3. signs in with a passkey                              |
    |--------------------------------------------------------->|
    |  4. redirect back with a one-time code                   |
    |<---------------------------------------------------------|
    |  5. code                   |  6. code                    |
    |--------------------------->|---------------------------->|
    |                            |  7. signed ID token         |
    |                            |<----------------------------|
    |  8. session cookie         |                             |
    |<---------------------------|                             |
```

The passkey is used in step 3 only. If the person is already signed in at the provider, step 3 may
need no action at all. This is single sign-on: one sign-in, many apps.

**The ID token** in step 7 is a short document signed by the provider. The important parts are:

| Claim | Meaning |
|---|---|
| `iss` | The issuer: which provider this is |
| `sub` | The subject: the provider's permanent ID for this person |
| `aud` | Which app the token is for |
| `exp` | When the token stops being valid |
| `nonce` | A value from your app that ties the token to this one sign-in |
| `auth_time` | When the person last really signed in. Not every provider sends it |
| `amr` | How they signed in. Optional, and it has no value that means "passkey" |

`SignIn` checks the signature, issuer, audience, times and nonce before it believes any of it.
It doesn't use `amr`.

**Which connections are needed.** The browser must reach both your app and the provider. Your app
must reach the provider over HTTPS. The provider never connects to your app, so an app on a private
network or a tailnet can use a public provider, if that provider accepts the app's address.

## What the provider doesn't do for you

### It doesn't decide who may use your app

A valid token means "this is person 1234 at this provider", not "let them in". Anyone can have a
Google account. `SignIn` therefore has no default that lets everyone in: your app passes a function,
`admits`, that decides.

### An email address is not an identity

Recognize people by issuer and subject together. An email address can change, or be given to
someone else later. Two providers can also use the same subject for different people, so the
subject alone isn't enough.

Email is fine for showing on a page. If you invite people by email, check that the provider marked
it as verified, then store the issuer and subject at the first sign-in and use those from then on.

### It doesn't promise a passkey was used

Most providers offer other ways to sign in, such as a password or a code by email, and account
recovery. An account is only as strong as its weakest way in. If only passkeys should count, set
that at the provider. Your app can't reliably tell from the token.

### Signing out there doesn't sign out here

Your app has its own session, 8 hours by default in `SignIn`. Closing the account at the provider,
or signing out there, doesn't end it. To shut someone out at once, refuse their session in
`accepts`, which `SignIn` calls for every request with a session.

## Asking again for something important

For a sensitive action, such as approving an email, an existing session isn't enough: the person
may have walked away from the screen. The app can ask the provider for a fresh sign-in
(`prompt=login` and `max_age=0`), and then checks `auth_time` in the new token.

`SignIn.requestApproval` does this. It ties the new sign-in to one action, and refuses the answer
if `auth_time` is missing or too old, or if it's another person.

Two limits to know:

- **The provider has to support it.** See the table below.
- **It proves a fresh sign-in, not a passkey, and not what was on the screen.** The provider asks
  "sign in again", not "approve this message", so your app must show what is being approved first.
  Whoever controls the provider can approve anything.

## Choosing a provider

"Fresh sign-in" is what approvals need. This is from each provider's published settings and
documentation, or Portiko's source code, as of December 2026. None has been tried with PhotonHTTP
yet.

| Provider | Issuer address | Fresh sign-in | Notes |
|---|---|---|---|
| Portiko | Your own address | Yes, in its code | Self-hosted and built around passkeys. Passwords are off unless you allow them |
| Google | `https://accounts.google.com` | **Doubtful** | Sends `auth_time` only when it's enabled and asked for in a way `SignIn` doesn't use yet, and doesn't document `prompt=login` |
| Microsoft Entra ID | `https://login.microsoftonline.com/TENANT-ID/v2.0` | Likely | Documents `prompt=login` and lists `auth_time`. Use your tenant ID: `SignIn` refuses the shared `common` address, because its issuer isn't a fixed name |
| Keycloak | `https://HOST/realms/REALM` | Not checked | Self-hosted, supports passkeys |
| Okta | Your Okta address | Not checked | Supports passkeys and can block synced ones |
| Apple | `https://appleid.apple.com` | No: doesn't list `auth_time` | Needs a client secret that you sign and renew yourself, which `SignIn` doesn't do |

GitHub's sign-in for apps is OAuth without ID tokens, so it doesn't work with `SignIn`.

**Your own provider or a public one?**

- **A public one** is less work, and people already have accounts. You depend on that company, and
  your app must keep its own list of who may come in.
- **Your own** keeps accounts and rules in your hands and can work on a private network. You also
  take on its backups, updates and account recovery. If it's down, nobody can sign in; people who
  already have a session can keep working until it ends.

## Setting it up

At any provider, you register your app once:

1. Create an application, often called a "client", of the type "web application".
2. Enter the address people come back to. For `SignIn` this is
   `https://YOUR-APP/sign-in/NAME/callback`, where `NAME` is the name you give the provider in your
   code. It has to match exactly.
3. Copy the client ID and the client secret. Keep the secret out of your repository.

Then in your app:

```swift
import OpenIDConnect

let provider = try ProviderConfiguration(
    name: "home",
    displayName: "Home",
    issuer: "https://id.example.com",       // exactly as the provider writes it
    clientID: "photon-mail",
    clientSecret: clientSecret,             // from the environment or a private file
    scopes: ["email"])

let signIn = try SignIn(
    origin: "https://mail.example.com",     // your app's address, as browsers see it
    providers: [provider],
    keys: cookieKeys,                       // CookieKeys: random secrets, 32 bytes or more
    accepts: { session in !blocked.contains(session.identity) }
) { token, providerName in
    members.contains(token.identity)        // issuer and subject, not email
}
```

Put `signIn` before the app in the middleware chain. Handlers read the person from
`context.session`.

## Common problems

| What you see | Likely cause |
|---|---|
| The provider says the redirect address is wrong | The registered address differs from the real one, for example in the port or a `/` at the end |
| `issuerMismatch` in the `log` line | The issuer isn't written exactly as in the provider's `/.well-known/openid-configuration` |
| Signing in works, but the app refuses the person | `admits` returned `false`: the provider knows them, your app doesn't |
| Approvals always fail | The provider doesn't send `auth_time` |
| Passkeys stopped working for everyone | The provider's domain changed |
| Tokens are "not valid yet" or "expired" | A clock is wrong. `SignIn` allows 60 seconds of difference |
| The app can't reach a private provider | Its certificate must come from an authority the system trusts, such as Let's Encrypt |

## Passkeys without a provider

An app can also check passkeys itself. It then has to store the public keys and handle sign-up,
lost devices, recovery and several devices per person, and its passkeys work only for that app's
domain. PhotonHTTP doesn't include this. With several apps, one provider means doing that work once.

## Sources

- [Web Authentication, Level 3](https://www.w3.org/TR/webauthn-3/) (W3C)
- [Passkeys](https://fidoalliance.org/passkeys/) (FIDO Alliance)
- [OpenID Connect Core 1.0](https://openid.net/specs/openid-connect-core-1_0.html)
- [RFC 8176, Authentication Method Reference Values](https://www.rfc-editor.org/rfc/rfc8176)
- [Google: OpenID Connect](https://developers.google.com/identity/openid-connect/openid-connect)
- Microsoft Entra ID: [OpenID Connect](https://learn.microsoft.com/en-us/entra/identity-platform/v2-protocols-oidc),
  [passkeys](https://learn.microsoft.com/en-us/entra/identity/authentication/concept-authentication-passkeys-fido2)
- [Keycloak: server administration](https://www.keycloak.org/docs/latest/server_admin/)
- [Okta: FIDO2 (WebAuthn)](https://help.okta.com/en-us/content/topics/security/mfa-webauthn.htm)
