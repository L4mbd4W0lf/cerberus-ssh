/// Encrypted OpenSSH keys generated with `ssh-keygen`; the passphrase is `correct horse`
/// (ChaCha is protected by `x`). Each `publicKey` is the matching `.pub` line.
enum EncryptedKeyFixtures {
    static let passphrase = "correct horse"

    static let ed25519AES256CTR = (
        private: """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABDbi38vup
r/lCZNT/lB5p7uAAAAEAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIEeRd8XBh+44JbFq
/h3fRcEA+DVjKjbc9g2hXXLBFlyuAAAAoKL+jqOOLhjPhrP/GSsQWhf6D1pM3ewrnp5BnW
s1aepQ0+UuLC0nUKP1bG9bi26g1NcgFaFpuiQFFBaYZXoUzoZUL+JLTddpsGxIQlz1amNW
rpCSdmpr4BE4XrxYsNsAntteej5dSePcuNN9vAFF8zhrf1s7jdyRdcrp2VwsKxkuva5HgM
b3m74VvWyt5LM9dqqektSpGRTET24q6+k6/m0=
-----END OPENSSH PRIVATE KEY-----
""",
        publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEeRd8XBh+44JbFq/h3fRcEA+DVjKjbc9g2hXXLBFlyu"
    )

    static let ed25519AES128CTR = (
        private: """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAACmFlczEyOC1jdHIAAAAGYmNyeXB0AAAAGAAAABBKEBujCD
/srQM3QYB0fcHOAAAAEAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIDUfgkgS2dMWpkft
Npq/1DvWYNCfG9qkWjZtrqqdxxrRAAAAkMcgTOAKJJFr6t3fit8tZQ+kAv+8xjqvpU8zUU
lVDIrva4znwaFK/bmdh4HBwmVNbWALM9ISeDqxXHW0uYZA2fgzvboZBy309O0kQAFWSKUw
kQcws2QqCsOc9IacCATqaBv9PwYC85k9/sMHOf5Uwow27OxzIBkco/LiVxpYRi2zgd7+cg
yOaxu9ZFtfHPOErA==
-----END OPENSSH PRIVATE KEY-----
""",
        publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUfgkgS2dMWpkftNpq/1DvWYNCfG9qkWjZtrqqdxxrR"
    )

    static let ed25519AES256CBC = (
        private: """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jYmMAAAAGYmNyeXB0AAAAGAAAABDoMdY4Xz
GblXiW8holUx/+AAAAEAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIKH57b+gTXvmeJa0
p97iKEZP0G+jeukFvjusjif4Yy5TAAAAoONhpGFEI9LKruduMXJC+mlmfZ69yM/eO8H9zq
WHV2SlQXoMOOR0qpSgKzS/z10OA94k5jZS/j/i/62CiPki1BgHI8TMMe70XJpiDqwAwfFg
oC3xAB1jxQcP2tAiCDApd9YUXBslKrLkM/7hrrrCBgMgDmTRanxAuVnwDGBW1XzrMx6obq
j/iPgLIdAkTeMQLO8jiT/PRwPmVY2gTiSVe+o=
-----END OPENSSH PRIVATE KEY-----
""",
        publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKH57b+gTXvmeJa0p97iKEZP0G+jeukFvjusjif4Yy5T"
    )

    static let ecdsaP256AES256CTR = (
        private: """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABCRh2NMeb
TVoYP/S8FQcWyWAAAACAAAAAEAAABoAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlz
dHAyNTYAAABBBCUyu5Cv6GAhdnu63dWVNRgzsj8kL5NtWFrsdmELqEEtfqm2xPLGXyqjJ1
iEQTlt6Xzm29XmFeFDpDqHSd8zrN8AAACw7MJ/dCimWQnYRk7IfeU0oHRzSjhRklmrjUXy
yIvB18iowfkA/bzgN+STetslu288GIkBlhvZtCO/17fcrxJ2kX0YVwdYmDR8EA7fdQlbjd
UmGpbsq+XojZj6g6Z1xlAkCagfWyum7eCBW/pdGfj44pz3R9UOuSqProudo0NpZXs9K9ub
dWFVJmbObEccgZ5fmwISqp1Kq04JufD/22CluyF5b/eXwP+sk2/+yzVN1UA=
-----END OPENSSH PRIVATE KEY-----
""",
        publicKey: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCUyu5Cv6GAhdnu63dWVNRgzsj8kL5NtWFrsdmELqEEtfqm2xPLGXyqjJ1iEQTlt6Xzm29XmFeFDpDqHSd8zrN8="
    )

    static let ed25519ChaCha = (
        private: """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAAHWNoYWNoYTIwLXBvbHkxMzA1QG9wZW5zc2guY29tAAAABm
JjcnlwdAAAABgAAAAQgsNebYWXgPPiD0kKoj/GpgAAABgAAAABAAAAMwAAAAtzc2gtZWQy
NTUxOQAAACDgURhwgTPXu2HBUg4sOr6NpA3kkJSC7ZReXv6naIAkRQAAAKjfUEtCawtNrc
I4lHhdsOo1RHyxZni+KF/Hn1hhuLPcSMCf/tn92CPqIRG18fvCquvXU8oUDxTlvDzx5Dm5
iRi+HPKT2MEpipQuInnM1DMm+EWtIoYX/ylW09io54zcVj0k8LU6FnPMuI+C6Rf0OIao8M
6OjRxp+FUx2uwFPlaCr1o8pvrP3JLs8YkN+xi5D+LBvQQ/cY2MWhNzClFW/go7TbZCUiFV
fvrwQEw5T99Yxe9yrseZRVzf
-----END OPENSSH PRIVATE KEY-----
""",
        publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOBRGHCBM9e7YcFSDiw6vo2kDeSQlILtlF5e/qdogCRF"
    )
}
