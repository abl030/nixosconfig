# Every sops secret key is classified in scripts/secret-rotation/inventory.json:
# a rotation recipe, a reason it is exempt, or an explicit todo. Adding a secret
# without classifying it fails here (run inventory.py --update). Key names only;
# values stay encrypted. docs/wiki/infrastructure/secret-rotation.md
{
  self,
  pkgs,
}: {
  secretRotationInventory = pkgs.runCommand "secret-rotation-inventory" {nativeBuildInputs = [pkgs.python3];} ''
    python3 ${self}/scripts/secret-rotation/inventory.py --check ${self}
    touch $out
  '';
}
