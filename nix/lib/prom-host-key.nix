# prom's pinned SSH host key (Proxmox hypervisor, not a Nix host, so it is not in
# hosts.nix). ECDSA P-384 since the PQ migration: prom's Debian OpenSSH 10.0 has
# no ML-DSA hybrid, and it serves only P-384 + RSA
# (/etc/ssh/sshd_config.d/10-pq-hostkeys.conf on prom).
# SHA256:4TiE5qUPR6n1GR/DQdc1gwlkA2n4m6yOPzAeyrCbm1k
# docs/wiki/infrastructure/post-quantum-crypto-migration.md
"ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBAZlfBCeAgrW495X7jY0Ub9A7Oixm8tzTDdAQS3Q/Y9Ti9HLMS31ijC3yuSE0pm4xVSArA7IZCWczQA8YRJPjqZjveq18ZYXIhiCv845KoFkAB5bAwYdldiqO7ypXQqJXg=="
