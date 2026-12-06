# Tailscale version floor: 1.106+ is the first release with the post-quantum
# (ML-KEM-768 + X25519) WireGuard handshake, used automatically when both peers
# run it. nixpkgs master has it (#596873, #597539) but the fleet's nixpkgs
# channel had not caught up on 2026-12-06.
#
# Self-expiring: the overlay in nix/overlay.nix only applies while nixpkgs'
# tailscale is older than `version`, so it can never downgrade. Once nixpkgs
# reaches the floor, `checks.tailscalePqFloorFresh` fails and the nightly
# rolling update warns and notifies: delete this file, the overlay entry, the
# check and the rolling-update hook.
# docs/wiki/infrastructure/self-expiring-workarounds.md
{
  version = "1.106.4";
  hash = "sha256-Mgi9NeM+U/Abkz1HCHg0vTrEOS4FJpASmJBGIvIVnPE=";
  vendorHash = "sha256-NCb6McDN52eo4QAeLyMTg7U7pNPeX91yy85LGv9sNJA=";
}
