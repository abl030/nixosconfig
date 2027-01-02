# Family-history source archive viewer: the static site `fh build` generates
# from the catalogue in ~/family-history, plus the archived originals served
# read-only from their own disk. LAN-only: the archive holds certificates and
# papers of living people. The originals' working copy is that disk; `mirror`
# copies it to tower every night, which the off-site backup then picks up.
# The site directory only holds HTML and small derivatives, so it is
# regenerable and not backed up. See docs/wiki/services/family-archive.md.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.homelab.services.familyArchive;
  servedSite = "/run/family-archive-site";
  servedOriginals = "/run/family-archive-originals";
  servedTiles = "/run/family-archive-tiles";
  servedBasemap = "/run/family-archive-basemap";
  servedPublic = "/run/family-archive-public";

  # One step from doc1 after each export: snapshot the served preview with
  # hard links, leak-check exactly that snapshot, push it one way into the
  # public guest (doc2's familypub microVM) and make it live. The guest's
  # forced command allows only an rsync into staging, `activate` and
  # `status`. See docs/wiki/services/family-public-site.md.
  pub = cfg.publicSite;
  # tainsh.ablz.au: a second, separate public site for one family (Rosie
  # Tainsh's), kept off family.barrett-lennard.com. `--site tainsh` selects
  # it; while tainshSite.enable is false it refuses with exit 3, which fh
  # reads as "switched off". It has no LAN preview: siteDir is only the
  # tree fh exports into and the publisher snapshots.
  tpub = cfg.tainshSite;
  tainshSelect =
    if tpub.enable
    then ''
      default_site=${tpub.siteDir}
      remote_prefix="tainsh "
      check_args=(--family ${tpub.family})
      rsync_extra=(--rsync-path="tainsh rsync")
      purge_token=${config.sops.secrets."family-public/tainsh-cf-purge".path}
      purge_zone=${tpub.cloudflareZoneId}
      purge_body='{"hosts":["${tpub.fqdn}"]}'
    ''
    else ''
      echo "${tpub.fqdn} is not enabled (homelab.services.familyArchive.tainshSite.enable = false); nothing published" >&2
      exit 3
    '';
  # The nightly copy of the originals to tower. One way, deletions included,
  # and what lands is root's and read-only: the copy is never worked from.
  # It refuses an unmounted or near-empty source, and counts the deletions
  # in a dry run first: over the limit, nothing is touched (rsync's own
  # --max-delete deletes up to the limit before it stops).
  mirrorScript = pkgs.writeShellApplication {
    name = "family-archive-mirror";
    runtimeInputs = with pkgs; [rsync openssh coreutils findutils gnugrep util-linux];
    text = ''
      src=${cfg.originalsDir}
      target=${lib.escapeShellArg cfg.mirror.target}
      limit=${toString cfg.mirror.maxDelete}
      fail() {
        echo "FAMILY-ARCHIVE-MIRROR FAIL: $1" >&2
        exit 1
      }
      mountpoint -q ${lib.escapeShellArg cfg.originalsMount} || fail "${cfg.originalsMount} is not mounted"
      n=$(find "$src" -mindepth 1 -maxdepth 1 -type d -name 'S-*' | wc -l)
      [ "$n" -ge ${toString cfg.mirror.minFolders} ] || fail "only $n source folders in $src"

      opts=(-rltp -og --chown=root:root "--chmod=D755,F644" --delete -e "ssh -o BatchMode=yes")
      # 24: a file vanished mid-run (a source removed while it copied).
      rc=0
      plan=$(rsync "''${opts[@]}" --dry-run --itemize-changes "$src/" "$target") || rc=$?
      [ "$rc" -eq 0 ] || [ "$rc" -eq 24 ] || fail "the dry run exited $rc"
      doomed=$(grep -c '^\*deleting' <<<"$plan" || true)
      if [ "$doomed" -gt "$limit" ] && [ "''${1:-}" != --allow-deletes ]; then
        fail "the copy would lose $doomed files (limit $limit); nothing copied. If they are meant: family-archive-mirror --allow-deletes"
      fi
      rc=0
      rsync "''${opts[@]}" --stats "$src/" "$target" || rc=$?
      [ "$rc" -eq 0 ] || [ "$rc" -eq 24 ] || fail "rsync exited $rc"
      echo "FAMILY-ARCHIVE-MIRROR OK: $n source folders, $doomed deleted from the copy"
    '';
  };
  publishScript = pkgs.writeShellApplication {
    name = "family-public-publish";
    runtimeInputs = with pkgs; [rsync openssh coreutils util-linux curl];
    text = ''
      usage() {
        echo "usage: family-public-publish [--site family|tainsh] [status | DIR]" >&2
        exit 2
      }
      site_name=family
      if [[ "''${1:-}" == --site ]]; then
        [[ -n "''${2:-}" ]] || usage
        site_name=$2
        shift 2
      fi
      case "$site_name" in
        family)
          default_site=${cfg.publicPreview.siteDir}
          remote_prefix=""
          check_args=()
          rsync_extra=()
          purge_token=${config.sops.secrets."family-public/cf-purge".path}
          purge_zone=${pub.cloudflareZoneId}
          purge_body='{"tags":["site"]}'
          ;;
        tainsh)
          ${tainshSelect}
          ;;
        *) usage ;;
      esac

      site=''${1:-$default_site}
      ssh_cmd=(ssh -i ${config.sops.secrets."family-public/publish-key".path}
        -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes)
      if [[ "$site" == status ]]; then
        exec "''${ssh_cmd[@]}" publish@${pub.host} "''${remote_prefix}status"
      fi
      [[ -f "$site/index.html" ]] || {
        echo "no site at $site" >&2
        exit 1
      }

      exec 9>"''${XDG_RUNTIME_DIR:-/tmp}/family-public-publish.lock"
      flock -n 9 || {
        echo "another publish is running" >&2
        exit 1
      }
      mkdir -p "$HOME/.cache/fh"
      snap=$(mktemp -d "$HOME/.cache/fh/publish.XXXXXX")
      trap 'rm -rf "$snap"' EXIT
      # Same filesystem, so this is cheap, and a concurrent `fh export
      # --serve` can't change what is checked after the check.
      cp -al "$site" "$snap/site"

      echo "leak check: $snap/site"
      ${pub.fhCommand} export --check "$snap/site" "''${check_args[@]}"

      echo "upload to ${pub.host} ($site_name)"
      # For tainsh the remote command starts "tainsh rsync --server ...",
      # which the guest's forced command routes to that site's staging.
      rsync -a --delete --stats "''${rsync_extra[@]}" -e "''${ssh_cmd[*]}" "$snap/site/" publish@${pub.host}:
      "''${ssh_cmd[@]}" publish@${pub.host} "''${remote_prefix}activate"

      # Cloudflare holds pages a day at the edge and the asset URLs carry no
      # version, so a new release purges the site: on barrett-lennard.com
      # what the guest tags "site", which is all but the versioned map tiles;
      # on ablz.au the tainsh host. The tokens can only purge.
      echo "purge Cloudflare cache"
      curl -fsS -X POST -H 'Content-Type: application/json' \
        -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$purge_token")") \
        --data "$purge_body" \
        "https://api.cloudflare.com/client/v4/zones/$purge_zone/purge_cache" >/dev/null
      echo "purged"
    '';
  };

  # report@barrett-lennard.com: the family-reports Email Worker
  # (scripts/family-reports/worker.js) forwards approved senders to the
  # user's +familyreports address and everyone else to +familystaging. This
  # edits the approved list (a Workers KV namespace). The token can only touch
  # KV. See docs/wiki/services/family-public-site.md.
  reportsScript = pkgs.writeShellApplication {
    name = "family-reports";
    runtimeInputs = with pkgs; [curl jq coreutils];
    text = ''
      kv=https://api.cloudflare.com/client/v4/accounts/${pub.cloudflareAccountId}/storage/kv/namespaces/${pub.reports.approvedNamespace}
      cf() {
        curl -fsS -H @<(printf 'Authorization: Bearer %s\n' "$(cat ${config.sops.secrets."family-public/reports-kv".path})") "$@"
      }
      usage() {
        echo "usage: family-reports approve ADDRESS [NOTE] | remove ADDRESS | list" >&2
        exit 2
      }
      case "''${1:-}" in
        approve)
          [[ -n "''${2:-}" ]] || usage
          addr=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
          [[ "$addr" == *@*.* ]] || usage
          cf -X PUT -H 'Content-Type: text/plain' \
            --data "$(jq -cn --arg n "''${3:-}" '{approved: (now | todate), note: $n}')" \
            "$kv/values/$(jq -rn --arg a "$addr" '$a | @uri')" >/dev/null
          echo "approved: $addr (their next message goes straight to +familyreports)"
          ;;
        remove)
          [[ -n "''${2:-}" ]] || usage
          addr=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
          cf -X DELETE "$kv/values/$(jq -rn --arg a "$addr" '$a | @uri')" >/dev/null
          echo "removed: $addr"
          ;;
        list)
          cf "$kv/keys?limit=1000" | jq -r '.result[].name'
          ;;
        *) usage ;;
      esac
    '';
  };
in {
  options.homelab.services.familyArchive = {
    enable = lib.mkEnableOption "family-history source archive viewer";

    siteDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/family-archive/site";
      description = "Output of `fh build` (abl030-writable, local disk, regenerable).";
    };

    originalsDir = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/family-archive/Archive";
      description = "The archive: one folder of originals per source ID. Read-only to nginx.";
    };

    originalsMount = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/family-archive";
      description = ''
        The mount originalsDir sits on (the host declares it). nginx is
        ordered after it, never requires it; the mirror refuses to run
        without it.
      '';
    };

    nightly = {
      enable = lib.mkEnableOption "the nightly full build and publish of the viewer and the public sites";

      onCalendar = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 04:30:00";
        description = "When to run it: after the originals' mirror and the nightly system update.";
      };

      script = lib.mkOption {
        type = lib.types.str;
        default = "/home/abl030/family-history/bin/fh-nightly";
        description = "Fast-forwards the main checkout to master, then builds and publishes.";
      };
    };

    mirror = {
      enable = lib.mkEnableOption "the nightly one-way copy of the originals to tower";

      target = lib.mkOption {
        type = lib.types.str;
        default = "root@192.168.1.2:/mnt/user/data/Life/Andy/Genealogy/Archive/";
        description = ''
          rsync destination. Written over SSH with the user's fleet key, not
          over NFS: 30,000 folders listed through tower's NFS export stalled
          its other shares.
        '';
      };

      user = lib.mkOption {
        type = lib.types.str;
        default = "abl030";
        description = "Who runs it: owns the originals and holds the fleet key tower trusts.";
      };

      onCalendar = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 01:30:00";
        description = "When. Before the 03:00 VM backup loads tower's disks and the off-site backup reads the share at 06:00.";
      };

      maxDelete = lib.mkOption {
        type = lib.types.int;
        default = 200;
        description = "A run that would delete more files than this from the copy deletes and copies nothing.";
      };

      minFolders = lib.mkOption {
        type = lib.types.int;
        default = 20000;
        description = "The run refuses a source with fewer source folders than this.";
      };
    };

    tilesDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/family-map/tiles";
      description = ''
        Aerial photograph tiles for the site's map, on local disk (built by the
        family-history repo's maps/tools/build_tiles.py from local copies of the
        masters; regenerable, not backed up). Served at /tiles/. Landgate years
        are a private research copy: this host stays LAN-only.
      '';
    };

    basemapDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/family-archive/basemap";
      description = ''
        The map's self-hosted street map: OpenStreetMap vector tiles in two
        PMTiles files (world, detail) cut by `fh basemap` from a Protomaps
        build, on local disk; regenerable, not backed up. Served at /basemap/
        so the map never streams from OpenStreetMap's servers.
      '';
    };

    fqdn = lib.mkOption {
      type = lib.types.str;
      default = "sources.ablz.au";
      description = "LAN HTTPS hostname served by homelab.localProxy.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8854;
      description = "Loopback HTTP port of the static nginx server behind localProxy.";
    };

    # The public site (`fh export --public`, family-history issue #137): the
    # catalogue scrubbed of living people and of what can't be published,
    # downscaled images inside it. Previewed here on the LAN before it is
    # hosted publicly from an isolated VM; nothing else is mounted.
    publicPreview = {
      enable = lib.mkEnableOption "LAN preview of the public family-history site";

      siteDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/family-archive/public-site";
        description = "The cleared site `fh export --serve` writes (abl030-writable, regenerable).";
      };

      fqdn = lib.mkOption {
        type = lib.types.str;
        default = "public-preview.ablz.au";
        description = "LAN HTTPS hostname served by homelab.localProxy.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 8855;
        description = "Loopback HTTP port of the preview's static nginx server.";
      };
    };

    # Publishing to family.barrett-lennard.com (nixosconfig #250); the guest
    # is defined in hosts/doc2/family-public-microvm.nix.
    publicSite = {
      enable = lib.mkEnableOption "the `family-public-publish` command for the public site";

      host = lib.mkOption {
        type = lib.types.str;
        default = "192.168.22.2";
        description = "The public guest on FAMILY_DMZ; pfSense admits SSH to it from doc1 only.";
      };

      hostKey = lib.mkOption {
        type = lib.types.str;
        description = "The guest's SSH host key (kept on its site volume), pinned here.";
      };

      fhCommand = lib.mkOption {
        type = lib.types.str;
        default = "/home/abl030/family-history/bin/fh";
        description = "The family-history CLI whose `export --check` gates every publish.";
      };

      cloudflareZoneId = lib.mkOption {
        type = lib.types.str;
        default = "3312c076271b9036adcbd0ec5df55dda";
        description = "The barrett-lennard.com zone, purged after each publish.";
      };

      cloudflareAccountId = lib.mkOption {
        type = lib.types.str;
        default = "50e4b91849779897b003ddaddf5d10eb";
        description = "The Cloudflare account holding the tunnel, zone and family-reports Worker.";
      };

      reports = {
        enable = lib.mkEnableOption "the `family-reports` command (approve senders to report@barrett-lennard.com)";

        approvedNamespace = lib.mkOption {
          type = lib.types.str;
          default = "8efb90cb651440c7b7172ba38ce01979";
          description = "Workers KV namespace `family-reports-approved` (created by scripts/family-reports/deploy.sh).";
        };
      };
    };

    # tainsh.ablz.au: Rosie Tainsh's family on a site of its own, never on
    # family.barrett-lennard.com. Also needs the guest side on doc2
    # (homelab.familyPublic.tainsh.enable), the purge token in sops and the
    # Cloudflare DNS route: docs/wiki/services/family-public-site.md. While
    # off, `family-public-publish --site tainsh` refuses with exit 3.
    tainshSite = {
      enable = lib.mkEnableOption "publishing tainsh.ablz.au with `family-public-publish --site tainsh`";

      siteDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/family-archive/tainsh-site";
        description = "The tainsh export fh writes into and the publisher snapshots (abl030-writable, regenerable, not served on the LAN).";
      };

      fqdn = lib.mkOption {
        type = lib.types.str;
        default = "tainsh.ablz.au";
        description = "The public hostname (a proxied CNAME to the familypub tunnel).";
      };

      family = lib.mkOption {
        type = lib.types.str;
        default = "rosemary-tainsh-1962";
        description = "The catalogue family the site exports; passed to `fh export --check --family`.";
      };

      cloudflareZoneId = lib.mkOption {
        type = lib.types.str;
        default = "6e11ebc2413104f2220565ccb9c0417e";
        description = "The ablz.au zone; each publish purges only the tainsh host in it.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = pub.enable -> cfg.publicPreview.enable;
        message = "familyArchive.publicSite publishes the public preview; enable publicPreview";
      }
      {
        assertion = tpub.enable -> pub.enable;
        message = "familyArchive.tainshSite publishes through family-public-publish; enable publicSite";
      }
    ];

    # Purge-only Cloudflare token for the ablz.au zone (tainsh.ablz.au).
    sops.secrets."family-public/tainsh-cf-purge" = lib.mkIf tpub.enable {
      sopsFile = config.homelab.secrets.sopsFile "tainsh-cf-purge";
      format = "binary";
      owner = "abl030";
      mode = "0400";
    };

    sops.secrets."family-public/publish-key" = lib.mkIf pub.enable {
      sopsFile = config.homelab.secrets.sopsFile "family-public-publish-key";
      format = "binary";
      owner = "abl030";
      mode = "0400";
    };
    # Purge-only Cloudflare token for barrett-lennard.com (no other scope).
    sops.secrets."family-public/cf-purge" = lib.mkIf pub.enable {
      sopsFile = config.homelab.secrets.sopsFile "family-public-cf-purge";
      format = "binary";
      owner = "abl030";
      mode = "0400";
    };
    programs.ssh.knownHosts.family-public = lib.mkIf pub.enable {
      hostNames = [pub.host];
      publicKey = pub.hostKey;
    };
    sops.secrets."family-public/reports-kv" = lib.mkIf pub.reports.enable {
      sopsFile = config.homelab.secrets.sopsFile "family-reports-kv";
      format = "binary";
      owner = "abl030";
      mode = "0400";
    };
    environment.systemPackages =
      lib.optional pub.enable publishScript
      ++ lib.optional pub.reports.enable reportsScript
      ++ lib.optional cfg.mirror.enable mirrorScript;

    systemd.tmpfiles.rules =
      [
        "d /var/lib/family-archive 0755 abl030 users - -"
        "d ${cfg.siteDir} 0755 abl030 users - -"
      ]
      ++ lib.optional (cfg.publicPreview.enable && lib.hasPrefix "/var/lib/family-archive/" cfg.publicPreview.siteDir) "d ${cfg.publicPreview.siteDir} 0755 abl030 users - -"
      ++ lib.optional (tpub.enable && lib.hasPrefix "/var/lib/family-archive/" tpub.siteDir) "d ${tpub.siteDir} 0755 abl030 users - -";

    # Read-only directory binds; "-" keeps nginx starting if a source is
    # missing (the Kuma monitor on an original then fails instead).
    systemd.services.nginx.serviceConfig.BindReadOnlyPaths =
      [
        "-${cfg.siteDir}:${servedSite}"
        "-${cfg.originalsDir}:${servedOriginals}"
        "-${cfg.tilesDir}:${servedTiles}"
        "-${cfg.basemapDir}:${servedBasemap}"
      ]
      ++ lib.optional cfg.publicPreview.enable "-${cfg.publicPreview.siteDir}:${servedPublic}";

    # The public preview: only the cleared site, none of the originals. The
    # same headers the public host will send, so the preview behaves like it.
    services.nginx.virtualHosts."family-public-preview" = lib.mkIf cfg.publicPreview.enable {
      listen = [
        {
          addr = "127.0.0.1";
          inherit (cfg.publicPreview) port;
        }
      ];
      root = servedPublic;
      locations."/" = {
        tryFiles = "$uri $uri/index.html =404";
        extraConfig = ''
          add_header Cache-Control "no-cache" always;
          add_header X-Content-Type-Options nosniff always;
          add_header Referrer-Policy same-origin always;
          add_header X-Robots-Tag "noindex" always;
        '';
      };
    };
    # Ordering only, never Requires: on a normal boot let the originals'
    # mount land before nginx builds its namespace so their bind isn't
    # skipped; if the disk is missing nginx starts anyway.
    systemd.services.nginx.after = ["${utils.escapeSystemdPath cfg.originalsMount}.mount"];

    systemd.services.family-archive-mirror = lib.mkIf cfg.mirror.enable {
      description = "Copy the family-history originals to tower";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.mirror.user;
        ExecStart = "${mirrorScript}/bin/family-archive-mirror";
        TimeoutStartSec = "6h";
        Nice = 10;
        IOSchedulingClass = "idle";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        PrivateTmp = true;
      };
    };

    systemd.timers.family-archive-mirror = lib.mkIf cfg.mirror.enable {
      description = "Nightly copy of the family-history originals to tower";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = cfg.mirror.onCalendar;
        Persistent = true;
        RandomizedDelaySec = "10min";
      };
    };

    # The only scheduled publisher: sessions build just the pages they
    # changed. Runs as the checkout's owner, who holds the publish key and the
    # caches. Start it by hand to publish now. A failure stays failed until the
    # next run, so the fleet's unit-health alert (alerting.nix) reports it.
    systemd.services.family-site-nightly = lib.mkIf cfg.nightly.enable {
      description = "Build the family-history viewer in full and publish the public sites";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      unitConfig.RequiresMountsFor = [cfg.originalsMount];
      # A system switch must not cut a publish short.
      restartIfChanged = false;
      path = ["/run/current-system/sw"];
      serviceConfig = {
        Type = "oneshot";
        User = "abl030";
        ExecStart = cfg.nightly.script;
        TimeoutStartSec = "2h";
        Nice = 10;
        IOSchedulingClass = "idle";
        NoNewPrivileges = true;
      };
    };

    systemd.timers.family-site-nightly = lib.mkIf cfg.nightly.enable {
      description = "Nightly build and publish of the family-history sites";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = cfg.nightly.onCalendar;
        Persistent = true;
      };
    };

    services.nginx.virtualHosts."family-archive-static" = {
      listen = [
        {
          addr = "127.0.0.1";
          inherit (cfg) port;
        }
      ];
      root = servedSite;
      # Headers are set per location: a nested add_header drops the parent's.
      locations = {
        "/" = {
          tryFiles = "$uri $uri/index.html =404";
          extraConfig = ''
            add_header Cache-Control "no-cache" always;
            add_header X-Content-Type-Options nosniff always;
            add_header Referrer-Policy same-origin always;
          '';
        };
        # Revalidated on every load (a 304 on the LAN): the asset URLs carry
        # no version, and an hour's cache kept a fixed map.js broken.
        "/assets/".extraConfig = ''
          add_header Cache-Control "no-cache" always;
          add_header X-Content-Type-Options nosniff always;
          add_header Referrer-Policy same-origin always;
        '';
        # Originals, straight from their disk. Source IDs are S- plus six
        # Crockford base32 characters; nothing else under the archive is
        # reachable. Quoted: nginx (and the config formatter) split an
        # unquoted regex at its {6}.
        "~ \"^/o/(?<sid>S-[0-9A-HJKMNP-TV-Z]{6})/(?<file>[^/]+)$\"" = {
          alias = "${servedOriginals}/$sid/$file";
          extraConfig = ''
            add_header Cache-Control "public, max-age=86400" always;
            add_header X-Content-Type-Options nosniff always;
            add_header Referrer-Policy same-origin always;
            # Saved web pages are third-party HTML: render them with no
            # scripts, forms or same-origin access.
            add_header Content-Security-Policy "sandbox; default-src 'none'; img-src data: 'self'; style-src 'unsafe-inline' data:; font-src data:; media-src 'self'" always;
          '';
        };
        "/o/".return = "404";
        # The map's aerial tiles, from local disk: the manifest and
        # <year>/<z>/<x>/<y> images only (no listings, no build scratch).
        "= /tiles/manifest.json" = {
          alias = "${servedTiles}/manifest.json";
          extraConfig = ''
            add_header Cache-Control "no-cache" always;
            add_header X-Content-Type-Options nosniff always;
          '';
        };
        # Tiles are rebuilt occasionally; a day's cache keeps panning cheap.
        "~ ^/tiles/(?<tile>[0-9]+/[0-9]+/[0-9]+/[0-9]+\\.(?:png|jpg|webp))$" = {
          alias = "${servedTiles}/$tile";
          extraConfig = ''
            add_header Cache-Control "public, max-age=86400" always;
            add_header X-Content-Type-Options nosniff always;
          '';
        };
        "/tiles/".return = "404";
        # The street map: two PMTiles archives the browser reads by byte range
        # (nginx answers Range on static files). Re-cut about yearly.
        "~ ^/basemap/(?<pmtiles>(?:world|detail)\\.pmtiles)$" = {
          alias = "${servedBasemap}/$pmtiles";
          extraConfig = ''
            add_header Cache-Control "public, max-age=86400" always;
            add_header X-Content-Type-Options nosniff always;
          '';
        };
        "/basemap/".return = "404";
      };
    };

    homelab.localProxy.hosts =
      [
        {
          host = cfg.fqdn;
          inherit (cfg) port;
        }
      ]
      ++ lib.optional cfg.publicPreview.enable {
        host = cfg.publicPreview.fqdn;
        inherit (cfg.publicPreview) port;
      };

    homelab.monitoring = {
      monitors =
        [
          {
            name = "Family sources";
            url = "https://${cfg.fqdn}/";
          }
          {
            name = "Family sources map tiles";
            url = "https://${cfg.fqdn}/tiles/manifest.json";
          }
        ]
        ++ lib.optional cfg.publicPreview.enable {
          name = "Family public preview";
          url = "https://${cfg.publicPreview.fqdn}/";
        }
        # The public site end to end: Cloudflare, the tunnel, the guest.
        ++ lib.optional pub.enable {
          name = "Family public site";
          url = "https://family.barrett-lennard.com/api/index.json";
        }
        # Behind Cloudflare Access, this would need an Access service token.
        ++ lib.optional tpub.enable {
          name = "Family tainsh site";
          url = "https://${tpub.fqdn}/api/index.json";
        };
      errorPatterns = lib.optional cfg.mirror.enable {
        name = "Family archive mirror failed";
        unit = "family-archive-mirror.service";
        pattern = "Failed with result|Main process exited, code=exited, status=|FAMILY-ARCHIVE-MIRROR FAIL";
        severity = "warning";
        summary = "the nightly copy of the family-history originals to tower failed";
        threshold = 0;
        description = ''
          family-archive-mirror.service on doc1 exited non-zero: the tower
          copy (and so the off-site backup) is a day or more behind.
          `journalctl -u family-archive-mirror.service -n 50` says why:
          the disk not mounted, tower unreachable, or more deletions than
          ${toString cfg.mirror.maxDelete} in one night (it then copies
          nothing; check they are meant, then run `family-archive-mirror
          --allow-deletes` as ${cfg.mirror.user}). Re-run: `sudo systemctl
          start family-archive-mirror.service`.
        '';
      };
    };
  };
}
