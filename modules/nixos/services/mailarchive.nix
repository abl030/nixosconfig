# Mail archival via mbsync + cyrus-sasl-xoauth2 + a small Python OAuth helper.
#
# Replaces the Win10 MailStore VM with a NixOS-native fetcher that pulls
# Gmail and O365 (cullenwines.com.au) into Maildir under
# /mnt/data/Life/Andy/Email/<account>/. Backup-of-record posture:
# Sync Pull, Create Near, Remove None, Expunge None — server-side
# deletions never propagate to the local archive.
#
# Runbook: docs/wiki/services/mailarchive.md
# Plan:    docs/plans/2026-05-04-001-feat-mailarchive-mailstore-retirement-plan.md
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.services.mailarchive;

  # Accounts that own an OAuth credential; the rest borrow one via tokenAccount.
  tokenOwners = lib.filterAttrs (name: acct: acct.tokenAccount == name) cfg.accounts;

  # OAuth2 helper — same definition exported by nix/devshell.nix as the
  # `oauth2-helper` flake app, so the bootstrap and runtime refresh paths
  # share one binary.
  oauth2Helper = import ../../../nix/pkgs/oauth2-helper.nix {inherit pkgs;};

  # Heartbeat HTTP server. Reads /var/lib/mailarchive/<account>.heartbeat
  # mtimes and computes freshness server-side, returning HTTP 200 when fresh
  # and 503 when stale. Uptime Kuma polls it with a plain status-code HTTP
  # monitor. (We deliberately avoid json-query: the pinned uptime-kuma-api
  # 1.2.1 cannot send Kuma 2.x's required jsonPathOperator and crashes the
  # whole monitor-sync. See docs/wiki/services/mailarchive.md.)
  healthServer =
    pkgs.writers.writePython3Bin "mailarchive-health" {
      flakeIgnore = ["E501"];
    } ''
      """Tiny HTTP server reporting per-account fetcher freshness."""

      import datetime
      import json
      import os
      import sys
      from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

      HOST = os.environ.get("BIND_HOST", "127.0.0.1")
      PORT = int(os.environ.get("BIND_PORT", "9877"))
      HEARTBEAT_DIR = os.environ.get("HEARTBEAT_DIR", "/var/lib/mailarchive")
      THRESHOLD = int(os.environ.get("STALE_THRESHOLD_SEC", "600"))
      ACCOUNTS = set(filter(None, os.environ.get("ACCOUNTS", "").split(",")))


      def health_for(account):
          path = os.path.join(HEARTBEAT_DIR, f"{account}.heartbeat")
          try:
              mtime = os.path.getmtime(path)
          except FileNotFoundError:
              return {"healthy": False, "stale_seconds": None, "last_sync": None}
          import time
          stale = int(time.time() - mtime)
          return {
              "healthy": stale < THRESHOLD,
              "stale_seconds": stale,
              "last_sync": datetime.datetime.fromtimestamp(mtime, datetime.timezone.utc).isoformat(),
          }


      class Handler(BaseHTTPRequestHandler):
          def log_message(self, *_args):  # quiet
              return

          def do_GET(self):
              parts = self.path.strip("/").split("/")
              if len(parts) == 2 and parts[0] == "health":
                  account = parts[1]
                  if account not in ACCOUNTS:
                      self.send_response(404)
                      self.send_header("Content-Type", "application/json")
                      self.end_headers()
                      self.wfile.write(json.dumps({"error": "unknown account"}).encode())
                      return
                  status = health_for(account)
                  body = json.dumps(status).encode()
                  # 200 when the fetcher is fresh, 503 when stale — so a plain
                  # status-code Kuma HTTP monitor goes DOWN on staleness. We do
                  # NOT use json-query: the pinned uptime-kuma-api 1.2.1 cannot
                  # send Kuma 2.x's required jsonPathOperator (it crashes the
                  # whole monitor-sync). See docs/wiki/services/mailarchive.md.
                  self.send_response(200 if status["healthy"] else 503)
                  self.send_header("Content-Type", "application/json")
                  self.send_header("Content-Length", str(len(body)))
                  self.end_headers()
                  self.wfile.write(body)
                  return
              self.send_response(404)
              self.end_headers()


      def main():
          srv = ThreadingHTTPServer((HOST, PORT), Handler)
          sys.stderr.write(f"mailarchive-health: listening on {HOST}:{PORT}, accounts={sorted(ACCOUNTS)}\n")
          srv.serve_forever()


      if __name__ == "__main__":
          main()
    '';

  # Sibling of each account's Maildir that holds set-aside boxes. It must sit
  # outside mbsync's Path so the copies are never listed as near-side boxes;
  # it stays under the Email root so mailsearch still indexes them (notmuch
  # folds duplicate Message-IDs into one result).
  resetSuffix = ".uidvalidity-reset";

  # mbsync wrapper with a UIDVALIDITY self-heal. A server can reset a
  # folder's UIDVALIDITY (Exchange did so for "Junk Email" on 2026-12-06);
  # when isync cannot re-pair messages by Message-ID it fails that box on
  # every run, forever. On such an error we set the box's local mail and
  # sync state aside, never deleting anything, and resync it from scratch.
  # Rationale: docs/wiki/services/mailarchive.md, UIDVALIDITY changes.
  mkSyncScript = name:
    pkgs.writeShellApplication {
      name = "mailarchive-sync-${name}";
      runtimeInputs = with pkgs; [isync coreutils findutils];
      text = ''
        rc=/etc/mailarchive/mbsync-${name}.rc
        acct_dir=${lib.escapeShellArg "${cfg.dataDir}/${name}"}
        reset_dir=${lib.escapeShellArg "${cfg.dataDir}/${name}${resetSuffix}"}
        log=$(mktemp)
        trap 'rm -f "$log"' EXIT

        run_mbsync() {
          mbsync -c "$rc" -a 2>&1 | tee "$log"
          return "''${PIPESTATUS[0]}"
        }

        # Prints far-side boxes whose UIDVALIDITY change mbsync gave up on.
        # Message texts: isync src/sync.c (1.5.x). Near-side changes are not
        # handled: the local archive's UIDVALIDITY should never change.
        changed_boxes() {
          local prefix="Error: channel ${name}, far side box " line rest box
          local both=": Unable to recover from both-sided UIDVALIDITY change, as it is genuine on at least one side."
          while IFS= read -r line; do
            [[ $line == "$prefix"* ]] || continue
            rest=''${line#"$prefix"}
            case $rest in
              *": Unable to recover from UIDVALIDITY change.")
                box=''${rest%": Unable to recover from UIDVALIDITY change."} ;;
              *": UIDVALIDITY genuinely changed.")
                box=''${rest%": UIDVALIDITY genuinely changed."}
                box=''${box%" (at UID "*")"} ;;
              *"$both")
                box=''${rest%"$both"}
                box=''${box%" (at UID "*")"} ;;
              *) continue ;;
            esac
            printf '%s\n' "$box"
          done <"$log" | sort -u
        }

        # Move one box's mail and sync state (not its subfolders) aside.
        # Mail moves first and state last: an interrupted move leaves the
        # stale state behind, so the next run errors and retries rather than
        # pairing old state with an emptied folder.
        set_aside() {
          local box=$1 src real root dest entry count
          case "/$box/" in
            //* | */./* | */../*)
              echo "<3>mailarchive: ${name}: refusing to set aside unsafe box name '$box'"
              return 1 ;;
          esac
          src="$acct_dir/$box"
          root=$(realpath -e -- "$acct_dir")
          if ! real=$(realpath -e -- "$src") || [[ $real != "$root"/* || ! -d $real/cur ]]; then
            echo "<3>mailarchive: ${name}: '$src' is not a Maildir inside $acct_dir"
            return 1
          fi
          dest="$reset_dir/$box@$(date +%Y%m%dT%H%M%S)"
          mkdir -p -- "$dest"
          for entry in cur new tmp .uidvalidity .mbsyncstate .mbsyncstate.journal .mbsyncstate.new .mbsyncstate.lock; do
            if [[ -e $real/$entry ]]; then
              mv -n -- "$real/$entry" "$dest/$entry"
            fi
          done
          count=$({ find "$dest/cur" "$dest/new" -type f 2>/dev/null || true; } | wc -l)
          echo "<4>mailarchive: ${name}: server changed UIDVALIDITY of far side box '$box'; set aside the local copy ($count messages) as '$dest' and resyncing the box from scratch"
        }

        status=0
        run_mbsync || status=$?
        [[ $status -eq 0 ]] && exit 0

        mapfile -t boxes < <(changed_boxes)
        [[ ''${#boxes[@]} -gt 0 ]] || exit "$status"

        for box in "''${boxes[@]}"; do
          set_aside "$box" || exit "$status"
        done
        echo "<4>mailarchive: ${name}: rerunning mbsync after a UIDVALIDITY reset of ''${#boxes[@]} box(es)"
        run_mbsync
      '';
    };

  defaultGmailFolders = ["[Gmail]/All Mail"];
  defaultO365Folders = [
    "INBOX*"
    "Sent Items*"
    "Archive"
    "Archives*"
    "Drafts"
    # Do not recurse Deleted Items: Exchange can expose inaccessible repair
    # subfolders (for example "Deleted Items/Repairs (2)"), and mbsync fails
    # the whole channel when a matched far-side box cannot be opened. Keep the
    # top-level folder, then explicitly exclude descendants; existing sync
    # state can otherwise keep the stale subfolder selected.
    "Deleted Items"
    "!Deleted Items/*"
    "Junk Email"
  ];

  # IMAP host per provider.
  imapHostFor = provider: let
    hosts = {
      gmail = "imap.gmail.com";
      o365 = "outlook.office365.com";
    };
  in
    hosts.${provider};

  # Render an mbsync rc for a single account. Backup-of-record posture:
  # `Sync Pull` (one-way, server → local), `Create Near` (don't pollute the
  # remote with locally-created folders), `Remove None` + `Expunge None`
  # (server-side deletions never propagate locally — deletion-resistance).
  # Timeout 180: mbsync is single-threaded and fires expired timers before it
  # reads waiting replies, so a Maildir call stuck on NFS for longer than the
  # default 20 s is misreported as a DNS or socket timeout. Tower stalls run to
  # about 160 s. See docs/wiki/infrastructure/tower-overnight-nfs-stalls.md.
  mkMbsyncRc = name: acct: let
    quotedPatterns =
      lib.concatStringsSep " " (map (p: "\"${p}\"") acct.folderPatterns);
  in ''
    IMAPAccount ${name}
    Host ${imapHostFor acct.provider}
    User ${acct.remoteUser}
    AuthMechs XOAUTH2
    PassCmd "${oauth2Helper}/bin/oauth2-helper refresh --provider=${acct.provider}"
    SSLType IMAPS
    PipelineDepth 1
    Timeout 180

    IMAPStore ${name}-remote
    Account ${name}

    MaildirStore ${name}-local
    Path ${cfg.dataDir}/${name}/
    Inbox ${cfg.dataDir}/${name}/INBOX
    SubFolders Verbatim

    Channel ${name}
    Far :${name}-remote:
    Near :${name}-local:
    Patterns ${quotedPatterns}
    Sync Pull
    Create Near
    Remove None
    Expunge None
    SyncState *
  '';

  accountModule = lib.types.submodule ({
    name,
    config,
    ...
  }: {
    options = {
      provider = lib.mkOption {
        type = lib.types.enum ["gmail" "o365"];
        description = "Mail provider — drives OAuth flow specifics and folder defaults.";
      };

      remoteUser = lib.mkOption {
        type = lib.types.str;
        description = "Remote IMAP user (full email address).";
      };

      syncIntervalSec = lib.mkOption {
        type = lib.types.int;
        default =
          if config.provider == "o365"
          then 60
          else 120;
        defaultText = lib.literalExpression "60 for o365, 120 for gmail";
        description = "Seconds between mbsync runs.";
      };

      tokenAccount = lib.mkOption {
        type = lib.types.str;
        default = name;
        defaultText = lib.literalExpression "<account>";
        description = ''
          Account whose OAuth credential (sops dotenv) and rotating
          refresh-token state this account uses. Set it to another account
          to IMAP a shared/delegated mailbox: `remoteUser` is the shared
          mailbox address (the XOAUTH2 user field) and the access token is the
          delegate's. Both accounts then share one token state file, whose
          lock serialises every exchange, so rotations cannot clobber each
          other. See docs/wiki/services/mailarchive.md, shared mailboxes.
        '';
      };

      credentialSecret = lib.mkOption {
        type = lib.types.str;
        default = "mailarchive/${name}";
        defaultText = lib.literalExpression "mailarchive/<account>";
        description = ''
          sops secret name. Defaults to "mailarchive/<account>" — the
          per-account dotenv must contain OAUTH_REFRESH_TOKEN, OAUTH_CLIENT_ID,
          and (Gmail only) OAUTH_CLIENT_SECRET.
        '';
      };

      folderPatterns = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default =
          if config.provider == "gmail"
          then defaultGmailFolders
          else defaultO365Folders;
        defaultText = lib.literalExpression ''
          gmail → ["[Gmail]/All Mail"]
          o365  → ["INBOX*" "Sent Items*" "Archive" "Archives*" "Drafts" "Deleted Items" "!Deleted Items/*" "Junk Email"]
        '';
        description = ''
          mbsync Patterns directive — list of patterns to fetch. Trailing `*`
          makes a pattern recursive. Gmail's default fetches All Mail only
          (Gmail labels-as-folders multiplies messages per label, so the
          canonical backup target is `[Gmail]/All Mail`).
        '';
      };
    };
  });
in {
  options.homelab.services.mailarchive = {
    enable = lib.mkEnableOption "Mail archival via mbsync + XOAUTH2";

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/data/Life/Andy/Email";
      description = "Base directory for per-account Maildir trees.";
    };

    healthPort = lib.mkOption {
      type = lib.types.port;
      # 9877: 9876 is taken by alert-bridge on doc2 (homelab.services.alertBridge).
      default = 9877;
      description = "Localhost port for the mailarchive-health server.";
    };

    staleThresholdSec = lib.mkOption {
      type = lib.types.int;
      default = 600;
      description = ''
        Seconds since last successful sync before /health/<account> reports
        healthy=false. Pairs with Uptime Kuma's maxretries × interval to give
        ~10-20 min total page latency for a stuck fetcher.
      '';
    };

    accounts = lib.mkOption {
      type = lib.types.attrsOf accountModule;
      default = {};
      description = "Per-account fetcher configuration.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Static system user — needs NFS write access to /mnt/data via users group.
    users.users.mailarchive = {
      isSystemUser = true;
      group = "mailarchive";
      home = "/var/lib/mailarchive";
      createHome = false;
      extraGroups = ["users"];
    };
    users.groups.mailarchive = {};

    assertions =
      lib.mapAttrsToList (name: acct: {
        assertion =
          acct.tokenAccount
          == name
          || (cfg.accounts ? ${acct.tokenAccount}
            && cfg.accounts.${acct.tokenAccount}.tokenAccount == acct.tokenAccount
            && cfg.accounts.${acct.tokenAccount}.provider == acct.provider);
        message = "mailarchive.accounts.${name}.tokenAccount must name a token-owning account with the same provider.";
      })
      cfg.accounts;

    sops.secrets =
      lib.mapAttrs' (
        name: _:
          lib.nameValuePair "mailarchive/${name}" {
            sopsFile = config.homelab.secrets.sopsFile "mailarchive-${name}.env";
            format = "dotenv";
            owner = "mailarchive";
            mode = "0400";
          }
      )
      tokenOwners;

    # mbsync rc files. mbsync runs PassCmd via popen() so the rendered string
    # is shell-evaluated — Nix store paths and the provider enum are safe.
    environment.etc =
      lib.mapAttrs' (
        name: acct:
          lib.nameValuePair "mailarchive/mbsync-${name}.rc" {
            text = mkMbsyncRc name acct;
            mode = "0400";
            user = "mailarchive";
            group = "mailarchive";
          }
      )
      cfg.accounts;

    systemd = {
      tmpfiles.rules =
        [
          "d /var/lib/mailarchive 0700 mailarchive mailarchive - -"
        ]
        ++ (lib.mapAttrsToList (
            name: _: "d ${cfg.dataDir}/${name} 0700 mailarchive mailarchive - -"
          )
          cfg.accounts)
        ++ (lib.mapAttrsToList (
            name: _: "d ${cfg.dataDir}/${name}${resetSuffix} 0700 mailarchive mailarchive - -"
          )
          cfg.accounts)
        ++ (lib.mapAttrsToList (
            name: _: "d /var/lib/mailarchive/oauth-${name} 0700 mailarchive mailarchive - -"
          )
          (lib.filterAttrs (_: acct: acct.provider == "o365") tokenOwners));

      services =
        (lib.mapAttrs' (
            name: acct:
              lib.nameValuePair "mailarchive-${name}" {
                description = "Mail archival fetcher (${name})";
                after = ["network-online.target" "mnt-data.mount"];
                requires = ["mnt-data.mount"];
                wants = ["network-online.target"];

                # mbsync is a long oneshot (initial/large syncs run for hours).
                # With the default restartIfChanged=true, every deploy restarts
                # it and switch-to-configuration blocks on the oneshot until it
                # finishes — wedging activation. Keep deploys off a running
                # sync; the interval timer re-runs it on the new derivation.
                restartIfChanged = false;

                # Runtime rotation stays local; SOPS remains the bootstrap seed.
                # See docs/wiki/services/mailarchive.md, refresh-token rotation.
                environment = lib.optionalAttrs (acct.provider == "o365") {
                  OAUTH_TOKEN_STATE_FILE = "/var/lib/mailarchive/oauth-${acct.tokenAccount}/token.json";
                };
                serviceConfig = {
                  Type = "oneshot";
                  # Backstop only — restartIfChanged=false already decouples
                  # this from deploys. Bound a genuinely hung mbsync.
                  TimeoutStartSec = "6h";
                  User = "mailarchive";
                  Group = "mailarchive";
                  # libsasl2 finds plugins via SASL_PATH; PATH alone is not enough.
                  Environment = "SASL_PATH=${pkgs.cyrus-sasl-xoauth2}/lib/sasl2";
                  EnvironmentFile = config.sops.secrets."mailarchive/${acct.tokenAccount}".path;
                  ExecStart = "${mkSyncScript name}/bin/mailarchive-sync-${name}";
                  # ExecStartPost only runs on ExecStart success — heartbeat
                  # therefore reflects last successful sync.
                  ExecStartPost = "${pkgs.coreutils}/bin/touch /var/lib/mailarchive/${name}.heartbeat";
                  Nice = 10;

                  # Least-privilege sandbox. Mirrors gwm-archiver's block,
                  # which is proven against /mnt/data NFS writes. The fetcher
                  # holds OAuth refresh tokens (via EnvironmentFile) and writes
                  # ONLY its own Maildir tree + heartbeat — everything else is
                  # read-only. AddressFamilies left unrestricted: mbsync needs
                  # IMAPS + DNS. See docs/wiki/nixos-service-modules.md.
                  NoNewPrivileges = true;
                  ProtectSystem = "strict";
                  ReadWritePaths = ["${cfg.dataDir}/${name}" "${cfg.dataDir}/${name}${resetSuffix}" "/var/lib/mailarchive"];
                  ProtectHome = true;
                  PrivateTmp = true;
                  PrivateDevices = true;
                  ProtectKernelTunables = true;
                  ProtectControlGroups = true;
                  RestrictSUIDSGID = true;
                  RestrictNamespaces = true;
                  LockPersonality = true;
                  SystemCallArchitectures = "native";
                };
              }
          )
          cfg.accounts)
        // lib.optionalAttrs (cfg.accounts != {}) {
          # Long-running heartbeat HTTP server, polled by Uptime Kuma.
          mailarchive-health = {
            description = "Mail archival heartbeat HTTP server";
            wantedBy = ["multi-user.target"];
            after = ["network-online.target"];
            wants = ["network-online.target"];
            environment = {
              BIND_HOST = "127.0.0.1";
              BIND_PORT = toString cfg.healthPort;
              HEARTBEAT_DIR = "/var/lib/mailarchive";
              STALE_THRESHOLD_SEC = toString cfg.staleThresholdSec;
              ACCOUNTS = lib.concatStringsSep "," (lib.attrNames cfg.accounts);
            };
            serviceConfig = {
              Type = "simple";
              User = "mailarchive";
              Group = "mailarchive";
              ExecStart = "${healthServer}/bin/mailarchive-health";
              Restart = "on-failure";
              RestartSec = 5;

              # Read-only sentinel: only reads heartbeat mtimes, binds
              # 127.0.0.1. No ReadWritePaths needed (ProtectSystem=strict
              # blocks writes, not reads). IPv4 loopback only.
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              ProtectKernelTunables = true;
              ProtectControlGroups = true;
              RestrictSUIDSGID = true;
              RestrictNamespaces = true;
              LockPersonality = true;
              SystemCallArchitectures = "native";
              RestrictAddressFamilies = ["AF_INET" "AF_INET6"];
            };
          };
        };

      timers =
        lib.mapAttrs' (
          name: acct:
            lib.nameValuePair "mailarchive-${name}" {
              description = "Mail archival timer (${name})";
              wantedBy = ["timers.target"];
              timerConfig = {
                OnBootSec = "2min";
                OnUnitActiveSec = "${toString acct.syncIntervalSec}s";
                AccuracySec = "10s";
                Unit = "mailarchive-${name}.service";
              };
            }
        )
        cfg.accounts;
    };

    homelab = {
      # Per-account Uptime Kuma monitors. Plain HTTP status-code monitors: the
      # health endpoint returns 200 when fresh and 503 when stale (the
      # server-side threshold flips it in ~10 min, then Kuma's interval=60s ×
      # maxretries=10 adds ~10 min before paging Gotify). We avoid json-query
      # on purpose — see the healthServer comment and issue #278: Kuma 2.4.0
      # needs jsonPathOperator but the pinned uptime-kuma-api 1.2.1 cannot send
      # it, which crashes the whole monitor-sync.
      monitoring.monitors =
        lib.mapAttrsToList (name: _: {
          name = "Mailarchive: ${name}";
          url = "http://localhost:${toString cfg.healthPort}/health/${name}";
        })
        cfg.accounts;

      # NOTE: deliberately NOT wired to homelab.nfsWatchdog. The watchdog is
      # built for long-running daemons (immich, paperless, *arr): if the NFS
      # mount goes stale it restarts them. mailarchive is a Type=oneshot timer
      # sync, so the watchdog only ever reached its `is-failed` recovery branch
      # — and it cannot distinguish "failed because NFS died" from "failed
      # because Gmail/O365 IMAP timed out" (the common case: transient socket
      # timeouts, unexpected BYE, brief DNS blips). The result was a stream of
      # false "NFS watchdog tripped" pages manufactured from ordinary IMAP
      # flakiness, plus a needless extra sync each tick. A failed run already
      # self-heals on the next timer tick, and genuine stalls are caught by the
      # mailarchive-health heartbeat + Uptime Kuma monitors above — a better
      # signal than per-tick watchdog noise. See triage 2026-06-23. Do NOT
      # re-add the watchdog here.
    };
  };
}
