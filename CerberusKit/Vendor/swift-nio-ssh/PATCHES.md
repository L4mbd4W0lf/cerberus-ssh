# CerberusSSH patches to swift-nio-ssh

This is a vendored copy of [swift-nio-ssh](https://github.com/apple/swift-nio-ssh) **0.15.0**
(commit `3ec2814`), Apache-2.0 (see `LICENSE.txt`). Only the `NIOSSH` library target is kept.

## Why

The upstream library implements the `publickey` and `password` login methods only. Many servers
protect logins with a one-time code (TOTP, Duo, PAM) delivered through **keyboard-interactive**
authentication (RFC 4256), which upstream cannot perform. Without it, CerberusSSH could not sign
in to those servers at all, including as a jump host.

## What changed (client side only)

| File | Change |
|---|---|
| `SSHMessages.swift` | New `userAuthInfoRequest` (60) and `userAuthInfoResponse` (61) messages with parsers and writers; `keyboardInteractive` request method. Message number 60 is shared with `PK_OK`, so the parser tells them apart by shape (PK_OK is exactly two strings). Prompt and response counts are capped at 64. |
| `UserAuthenticationMethod.swift` | `NIOSSHAvailableUserAuthenticationMethods.keyboardInteractive` (parsed from and written to the method list, included in `.all`); `NIOSSHUserAuthenticationOffer.Offer.keyboardInteractive`; the matching server-side request case. |
| `ClientUserAuthenticationDelegate.swift` | `NIOSSHKeyboardInteractiveRequest`, and a `respond(to:responsePromise:)` delegate requirement with a failing default, so existing delegates are unaffected. |
| `UserAuthenticationStateMachine.swift` | `receiveUserAuthInfoRequest` / `sendUserAuthInfoResponse`; the answer count must equal the prompt count. |
| `AcceptsUserAuthMessages.swift`, `SendsUserAuthMessages.swift`, `SSHConnectionStateMachine.swift` | Plumbing for the two new messages in the user-auth state. |

Server-side keyboard-interactive is **not** implemented (the server role cannot send info requests);
only the message layer round-trips so it can be tested.

## RSA (second patch)

Upstream has no RSA at all: not as a user key, and not as a server host key. Many legacy servers
have nothing else, so this patch adds it, using `_CryptoExtras` (swift-crypto) for the maths.
It is additive and touches both roles' parsing, but only the client role signs or verifies.

| File | Change |
|---|---|
| `Package.swift` | Depends on the `_CryptoExtras` product of swift-crypto. |
| `RSAKeys.swift` (new) | `NIOSSHRSASignatureAlgorithm` (`rsa-sha2-512`, `rsa-sha2-256`, and SHA-1 `ssh-rsa`), the RSA public-key value (modulus and exponent, size-limited to 1024–16384 bits), signing and verification with PKCS#1 v1.5, the wire reader and writer for the key blob, and `NIOSSHPrivateKey(rsaKey:signatureAlgorithm:)`, `withRSASignatureAlgorithm(_:)` and `isRSA`. |
| `NIOSSHPublicKey.swift` | A `.rsa` case: equality and hashing on the numbers only; read and write as `ssh-rsa`; signature checks for the three kinds of input. `keyPrefix` for an RSA key is the *signature algorithm's* name, because that is what a user-auth request must call it (RFC 8332), while the blob still says `ssh-rsa`. `goesBy(_:)` and `isKnownAlgorithm(_:)` accept all three names. `String(openSSHPublicKey:)` always says `ssh-rsa`. |
| `NIOSSHPrivateKey.swift`, `NIOSSHSignature.swift` | `.rsa` cases: sign, host-key algorithm list, derive the public key; a signature is its algorithm's name then the bytes. |
| `NIOSSHCertifiedPublicKey.swift` | Only enough to keep a `switch` complete. Certified RSA keys are not supported. |
| `SSHKeyExchangeStateMachine.swift` | The client offers `rsa-sha2-512`, `rsa-sha2-256`, `ssh-rsa` as host-key algorithms **after** the others, so a server with any other kind of key keeps using it. An RSA host key is `ssh-rsa` in the blob whichever hash signed, so the check that the key matches the negotiated algorithm accepts all three names, and the signature must carry exactly the negotiated one, so a server cannot answer a SHA-2 offer with a SHA-1 signature. |
| `SSHMessages.swift` | The user-auth request and PK_OK parsers accept the RSA signature names as the key's algorithm. |

SHA-1 (`ssh-rsa`) signatures are weak. They are offered last, only to servers that refuse SHA-2 (the
app retries the login with `ssh-rsa` after `rsa-sha2-512` fails), and a host key signed with SHA-1 is
accepted only when the server has nothing newer.

## Older key exchange (third patch)

Servers older than about OpenSSH 6.5 offer no curve25519 or ECDH key exchange, only finite-field
Diffie-Hellman. This patch adds the client side of `diffie-hellman-group14-sha256` and
`diffie-hellman-group14-sha1` (the 2048-bit MODP group of RFC 3526). They are offered after the
elliptic-curve methods, so a server that has those still uses them.

| File | Change |
|---|---|
| `BigUInt.swift` (new) | A small unsigned big integer (32-bit limbs): bytes in and out, multiply, long division (Knuth D), modular exponentiation. Not constant-time; the exponent is a fresh random value used once. Checked against Python's integers (`BigUIntTests`, 87 cases including the group-14 prime and 512-bit exponents). |
| `DiffieHellmanKeyExchange.swift` (new) | The client side of the exchange for a given group and hash: a random 512-bit exponent, `e = 2^x mod p`; checks the server's `f` and the shared secret are strictly between 1 and p-1; builds the exchange hash (`K_S`, `e`, `f` and `K`, the last three as mpints); verifies the host-key signature; derives the keys. The server side is not implemented (it fails the negotiation). Message numbers 30 and 31 and the length-prefixed framing are the same as ECDH's, so the existing ECDH message types carry `e` and `f`. |
| `SSHKeyDerivation.swift` (new) | RFC 4253 §7.2 key derivation that can produce more bytes than one hash output: each further block hashes `K || H ||` everything produced so far. Needed for AES-256 keys with SHA-1, and for an HMAC-SHA-512 key (64 bytes) from SHA-256. |
| `EllipticCurveKeyExchange.swift` | The six key generators now use `SSHKeyDerivation`, with the same results for sizes that fit in one hash (so existing connections are unchanged). |
| `SSHKeyExchangeStateMachine.swift` | The two DH methods are added to the supported key exchanges, last. |

Ciphers and MACs are not in the library: `NIOSSHTransportProtection` is a public extension point, so
AES-128/192/256 in CTR and CBC modes with HMAC-SHA-2 and HMAC-SHA-1, in both "encrypt-and-MAC" and
"encrypt-then-MAC" forms, are implemented in `CerberusSSHCore/LegacyTransportProtection.swift` and added
to the client configuration there. Remote (`-R`) forwarding likewise uses only NIOSSH's public API
(`sendTCPForwardingRequest` and an inbound channel initializer).

**Still not supported:** `diffie-hellman-group-exchange-*` (a different message exchange), group 1 and
the 4096-bit groups, DSA host keys, 3DES, `chacha20-poly1305`, and `hmac-md5`. Servers that offer
nothing else are reported before the trust prompt.

## Keys held elsewhere: ssh-agent (fourth patch)

Upstream can only sign with a private key it holds. An ssh-agent keeps the key and signs on request, so
this patch adds a private key whose signing is done by a closure, for user authentication.

| File | Change |
|---|---|
| `NIOSSHPrivateKey.swift` | `NIOSSHPrivateKey(publicKey:externalSigner:)` and an `.external` backing key. `NIOSSHExternalSigner` receives the bytes to sign and returns the signature blob as the agent produced it. It signs only user-auth payloads: asked to sign a key exchange (a host key's job) it throws. It is called on the connection's event loop, so it must answer promptly; the agent client in `CerberusSSHCore` has a time limit. |
| `NIOSSHSignature.swift` | A `.wire(Data)` signature: already in wire form (the algorithm name and the signature, each an SSH string), written as it is and never read back or verified. |
| `RSAKeys.swift` | `NIOSSHPublicKey.isRSA` and `NIOSSHPublicKey.withRSASignatureAlgorithm(_:)`, so an RSA key from an agent can be offered with `rsa-sha2-512` and then `ssh-rsa` as a private key can. |

The agent protocol itself (`SSHAgentClient`) is in `CerberusSSHCore`, not here. Agent **forwarding**
(`auth-agent-req@openssh.com`) is not done and is not part of this patch.

## Keeping up with upstream

Diff against the 0.15.0 tag: every change above is additive. If upstream gains RSA, drop the second patch; if it gains finite-field Diffie-Hellman, drop the third. If upstream gains
keyboard-interactive support, drop this directory and point `CerberusKit/Package.swift` back at
the upstream package.
