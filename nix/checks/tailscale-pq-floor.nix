# Fails once nixpkgs' own tailscale reaches the post-quantum floor in
# nix/lib/tailscale-pq-floor.nix, so the overlay is deleted rather than left
# as dead code. populate_cache.sh skips this check and rolling_flake_update.sh
# warns instead: a no-op floor is cleanup, never a reason to hold nixpkgs.
# docs/wiki/infrastructure/self-expiring-workarounds.md
{
  lib,
  pkgs,
  inputs,
}: let
  floor = import ../lib/tailscale-pq-floor.nix;
  upstream = inputs.nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.tailscale.version;
in {
  tailscalePqFloorFresh =
    if !(lib.versionOlder upstream floor.version)
    then
      throw ''
        STALE TAILSCALE FLOOR: nixpkgs now ships tailscale ${upstream} (floor ${floor.version}).
        Delete nix/lib/tailscale-pq-floor.nix, its overlay in nix/overlay.nix,
        this check and its hooks in populate_cache.sh and rolling_flake_update.sh.
      ''
    else
      pkgs.runCommand "tailscale-pq-floor-fresh" {} ''
        echo "nixpkgs tailscale ${upstream} < floor ${floor.version}; overlay still needed"
        touch $out
      '';
}
