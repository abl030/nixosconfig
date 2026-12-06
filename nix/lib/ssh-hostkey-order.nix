# Client host-key preference, shared by the system ssh_config (root jobs) and
# Home Manager (users): post-quantum hybrid, then P-521/P-384, then RSA, and
# the 256-bit curves (Ed25519, P-256) last. An explicit list disables ssh's
# "prefer the type already in known_hosts", so a host's stronger key must be
# recorded before this reaches a machine.
# docs/wiki/infrastructure/pq-exposure-register.md
[
  "ssh-mldsa44-ed25519"
  "ecdsa-sha2-nistp521"
  "ecdsa-sha2-nistp384"
  "rsa-sha2-512"
  "rsa-sha2-256"
  "ssh-ed25519"
  "ecdsa-sha2-nistp256"
]
