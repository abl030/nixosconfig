{lib}: let
  hasWhitespace = value:
    lib.any (needle: lib.hasInfix needle value) [" " "\t"];

  quotePrincipal = principal:
    if hasWhitespace principal || lib.hasInfix "\"" principal
    then "\"${lib.replaceStrings ["\\" "\""] ["\\\\" "\\\""] principal}\""
    else principal;

  hostEntries = hosts:
    lib.flatten (
      lib.mapAttrsToList (
        name: host:
          lib.map (entry: entry // {host = name;}) (host.signingKeys or [])
      )
      (lib.filterAttrs (name: _: !lib.hasPrefix "_" name) hosts)
    );

  serviceEntries = hosts:
    lib.map (entry: entry // {host = "_signingPrincipals";}) (hosts._signingPrincipals or []);

  entries = hosts: hostEntries hosts ++ serviceEntries hosts;

  renderAllowedSigner = entry: let
    principal = entry.principal or "";
    key = entry.key or "";
  in "${quotePrincipal principal} namespaces=\"git\" ${key}";

  # ECDSA P-384 is the fleet signing type since the post-quantum migration.
  # ssh-ed25519 is still accepted only for the two retiring keys kept until the
  # rolling bot re-anchors on a P-384 heartbeat (see hosts.nix gitSigningKeysRetiring).
  # docs/wiki/infrastructure/post-quantum-crypto-migration.md
  keyLooksValid = key:
    builtins.match "(ecdsa-sha2-nistp384|ssh-ed25519) [A-Za-z0-9+/=]+( .*)?" key != null;

  validationErrors = hosts: let
    allEntries = entries hosts;
    botPrincipal = "nix bot <acme@ablz.au>";
    forgejoPrincipal = "forgejo-merge@doc2";
    botEntries = lib.filter (entry: (entry.principal or "") == botPrincipal) allEntries;
    forgejoEntries = lib.filter (entry: (entry.principal or "") == forgejoPrincipal) allEntries;
    forgejoKeys = lib.map (entry: entry.key or "") forgejoEntries;
    forgejoKeyEntries = lib.filter (entry: lib.elem (entry.key or "") forgejoKeys) allEntries;
  in
    lib.flatten (
      lib.imap0 (
        index: entry:
          lib.optionals (!(entry ? principal) || entry.principal == "") [
            "signing entry ${toString index} is missing principal"
          ]
          ++ lib.optionals (!(entry ? key) || entry.key == "") [
            "signing entry ${toString index} is missing key"
          ]
          ++ lib.optionals (entry ? key && !keyLooksValid entry.key) [
            "signing entry ${toString index} has malformed key (want ecdsa-sha2-nistp384): ${entry.key}"
          ]
      )
      allEntries
    )
    ++ lib.optionals (botEntries == []) [
      "missing required nix bot <acme@ablz.au> signing principal"
    ]
    # A rotation may briefly carry an old+new pair; steady state is one key.
    ++ lib.optionals (lib.length botEntries > 2) [
      "nix bot <acme@ablz.au> signing principal may appear at most twice (rotation overlap)"
    ]
    ++ lib.optionals (forgejoEntries == []) [
      "missing required forgejo-merge@doc2 signing principal"
    ]
    ++ lib.optionals (lib.length forgejoEntries > 2) [
      "forgejo-merge@doc2 signing principal may appear at most twice (rotation overlap)"
    ]
    ++ lib.optionals (lib.length forgejoKeyEntries > lib.length forgejoEntries) [
      "forgejo-merge@doc2 signing key must not be reused by another principal"
    ];
in {
  inherit entries renderAllowedSigner validationErrors;

  allowedSignersText = hosts:
    lib.concatMapStringsSep "\n" renderAllowedSigner (entries hosts) + "\n";
}
