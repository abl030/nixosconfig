# sshd key-exchange methods, shared by the fleet ssh module and guests that run
# their own sshd: post-quantum hybrids first, P-384 as the only classical
# fallback. Finite-field DH and curve25519-only are left out, following the
# OpenSSH 10.7 deprecation notice.
# docs/wiki/infrastructure/pq-exposure-register.md
[
  "mlkem768x25519-sha256"
  "sntrup761x25519-sha512"
  "sntrup761x25519-sha512@openssh.com"
  "ecdh-sha2-nistp384"
]
