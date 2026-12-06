# containers-backup — doc1-orchestrated weekly backup of /nvmeprom/containers to tower.
#
# Takes an atomic ZFS snapshot of nvmeprom/containers on prom, tars the
# snapshot contents (with opt-out exclusions), age-encrypts on doc1, and
# writes to a .tar.gz.age file on tower. New services under
# /nvmeprom/containers are included automatically — add to cfg.excludeDirs to
# explicitly skip.
#
# Steps:
#   1. zfs snapshot nvmeprom/containers@<tag>  (on prom — atomic, instantaneous)
#   2. tar snapshot | gzip | age -e → pipe through doc1 → .tar.gz.age.tmp on tower
#   3. mv tmp → final; sha256 sidecar  (age AEAD catches corruption at decrypt)
#   4. write status JSON  (locally on doc1)
#   5. zfs destroy <snapshot>  (on prom)
#   6. prune old .tar.gz.age files on tower (keep last <keepCount>)
#
# Encryption: archives are age-encrypted on doc1 before writing to tower.
#   Recipients: break-glass key (Bitwarden) + doc1 editor key (~/.config/sops/age/).
#   To decrypt: age -d -i ~/.config/sops/age/keys.txt <file>.tar.gz.age | tar -xzf -
#
# SSH keys:
#   prom  — reuses prom-rpool-backup/key (same sops secret, same from= auth on prom)
#   tower — doc1 root's fleet key (~/.ssh/id_ed25519); runs as root so picked up automatically
#
# Opt-out model: cfg.excludeDirs lists relative directory names to skip. Anything
# NOT in the list is backed up. Add large/regeneratable dirs here; new services
# are covered by default.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.services.containersBackup;
  # Reuse the prom root key that the rpool backup already has authorized on prom.
  sshKey = config.sops.secrets."prom-rpool-backup/key".path;

  excludeArgs = lib.concatMapStringsSep " " (d: "--exclude=${lib.escapeShellArg d}") cfg.excludeDirs;

  # Build age -r flags from the recipient key list at Nix eval time.
  ageArgs = lib.concatMapStringsSep " " (k: "-r ${lib.escapeShellArg k}") cfg.encryptTo;

  backupScript = pkgs.writeShellApplication {
    name = "containers-backup";
    runtimeInputs = with pkgs; [openssh coreutils jq util-linux age];
    text = ''
      set -uo pipefail

      PROM="${cfg.promHost}"
      TOWER="${cfg.towerHost}"
      TOWER_DIR="${cfg.towerDir}"
      KEY="${sshKey}"
      DATASET="${cfg.promDataset}"
      MOUNTPOINT="${cfg.promMountpoint}"
      STATUS_FILE="${cfg.statusDir}/.status.json"
      KEEP=${toString cfg.keepCount}
      KNOWN_HOSTS="${cfg.statusDir}/known_hosts"

      ssh_prom() {
        ssh -i "$KEY" \
          -o StrictHostKeyChecking=accept-new \
          -o UserKnownHostsFile="$KNOWN_HOSTS" \
          "$PROM" "$@"
      }
      ssh_tower() {
        ssh \
          -o StrictHostKeyChecking=accept-new \
          -o UserKnownHostsFile="$KNOWN_HOSTS" \
          "$TOWER" "$@"
      }

      SNAP_TAG="containers-backup-$(date +%F)"
      FILE="containers-backup-$(date +%F).tar.gz.age"
      SNAP_PATH="$MOUNTPOINT/.zfs/snapshot/$SNAP_TAG"

      START_EPOCH=$(date -u +%s)
      START_ISO=$(date -u -Iseconds)
      LAST_ERR=""
      RC=0

      logger -t containers-backup "begin: snapshot=$DATASET@$SNAP_TAG file=$FILE"

      # 1. Snapshot
      logger -t containers-backup "step 1/6: zfs snapshot $DATASET@$SNAP_TAG"
      ssh_prom "zfs snapshot $DATASET@$SNAP_TAG" || {
        LAST_ERR="zfs snapshot failed rc=$?"
        RC=1
        logger -t containers-backup "FAILED: $LAST_ERR"
      }

      # 2. tar snapshot | gzip | age-encrypt → pipe through doc1 → .tmp on tower
      # age encrypts in flight on doc1; recipients baked at build time.
      # --exclude=.zfs is a safety net in case snapdir is ever set to visible.
      if [ "$RC" -eq 0 ]; then
        logger -t containers-backup "step 2/6: tar snapshot | gzip | age-encrypt → tower"
        ssh_prom "tar -C $SNAP_PATH ${excludeArgs} --exclude=.zfs -czf - ." \
          | age -e ${ageArgs} \
          | ssh_tower "cat > $TOWER_DIR/$FILE.tmp" || {
          LAST_ERR="tar/encrypt/transfer failed rc=$?"
          RC=1
          logger -t containers-backup "FAILED: $LAST_ERR — cleaning .tmp"
          ssh_tower "rm -f $TOWER_DIR/$FILE.tmp" || true
        }
      fi

      # 3. Atomic rename + sha256 sidecar
      # age uses AEAD (ChaCha20-Poly1305) — corruption is caught at decrypt time.
      # The sha256 sidecar lets kopia and spot-checks detect bitrot independently.
      if [ "$RC" -eq 0 ]; then
        logger -t containers-backup "step 3/6: rename + sha256 sidecar"
        ssh_tower "mv $TOWER_DIR/$FILE.tmp $TOWER_DIR/$FILE \
          && sha256sum $TOWER_DIR/$FILE > $TOWER_DIR/$FILE.sha256" || {
          LAST_ERR="rename/sha256 failed rc=$?"
          RC=1
          logger -t containers-backup "FAILED: $LAST_ERR"
        }
      fi

      END_EPOCH=$(date -u +%s)
      END_ISO=$(date -u -Iseconds)
      DURATION=$((END_EPOCH - START_EPOCH))

      # 4. Write status JSON
      logger -t containers-backup "step 4/6: write status JSON"
      OK_BOOL=false
      [ "$RC" -eq 0 ] && OK_BOOL=true
      BACKUP_FILE=""
      [ "$RC" -eq 0 ] && BACKUP_FILE="$TOWER_DIR/$FILE"
      jq -n \
        --arg host "${config.networking.hostName}" \
        --arg unit "containers-backup" \
        --arg snapshot "$DATASET@$SNAP_TAG" \
        --arg backup_file "$BACKUP_FILE" \
        --arg started_at "$START_ISO" \
        --arg finished_at "$END_ISO" \
        --argjson duration_seconds "$DURATION" \
        --argjson exit_code "$RC" \
        --argjson ok "$OK_BOOL" \
        --arg last_error "$LAST_ERR" \
        '{host: $host, unit: $unit, snapshot: $snapshot, backup_file: $backup_file,
          started_at: $started_at, finished_at: $finished_at,
          duration_seconds: $duration_seconds, exit_code: $exit_code,
          ok: $ok, last_error: $last_error}' > "$STATUS_FILE"
      chmod 644 "$STATUS_FILE"

      # 5. Destroy the snapshot
      logger -t containers-backup "step 5/6: destroy snapshot $DATASET@$SNAP_TAG"
      ssh_prom "zfs destroy $DATASET@$SNAP_TAG" 2>&1 | logger -t containers-backup || {
        # Log but don't fail the job — backup succeeded, leftover snapshot is harmless
        logger -t containers-backup "WARNING: snapshot destroy failed — may need manual cleanup"
      }

      # 6. Prune old backups on tower (keep last KEEP by mtime)
      if [ "$RC" -eq 0 ]; then
        logger -t containers-backup "step 6/6: prune tower (keep $KEEP)"
        ssh_tower "cd $TOWER_DIR \
          && ls -t containers-backup-*.tar.gz.age 2>/dev/null \
          | tail -n +$((KEEP + 1)) \
          | xargs -r rm -v" 2>&1 | logger -t containers-backup || true
        # Remove .sha256 sidecars for deleted files and any stale .tmp files
        ssh_tower "cd $TOWER_DIR \
          && for sha in containers-backup-*.sha256; do \
               base=\"\''${sha%.sha256}\"; \
               [ -f \"\$base\" ] || rm -f \"\$sha\"; \
             done; \
          rm -f $TOWER_DIR/containers-backup-*.tmp" 2>&1 | logger -t containers-backup || true
      fi

      logger -t containers-backup "end rc=$RC duration=''${DURATION}s ok=$OK_BOOL"
      exit "$RC"
    '';
  };

  watchdogScript = pkgs.writeShellApplication {
    name = "containers-backup-check";
    runtimeInputs = with pkgs; [jq coreutils];
    text = ''
      set -u
      STATUS="${cfg.statusDir}/.status.json"
      MAX_AGE_SEC=$(( ${toString cfg.watchdogMaxAgeDays} * 86400 ))

      if [ ! -f "$STATUS" ]; then
        echo "CONTAINERS-BACKUP FAIL reason=status-file-missing path=$STATUS"
        exit 1
      fi

      AGE=$(( $(date +%s) - $(stat -c %Y "$STATUS") ))
      if [ "$AGE" -gt "$MAX_AGE_SEC" ]; then
        echo "CONTAINERS-BACKUP FAIL reason=status-file-stale age_seconds=$AGE max_seconds=$MAX_AGE_SEC"
        exit 1
      fi

      OK=$(jq -r '.ok // empty' "$STATUS")
      RC=$(jq -r '.exit_code // empty' "$STATUS")
      FINISHED=$(jq -r '.finished_at // "unknown"' "$STATUS")
      DURATION=$(jq -r '.duration_seconds // empty' "$STATUS")
      SNAPSHOT=$(jq -r '.snapshot // empty' "$STATUS")
      LAST_ERR=$(jq -r '.last_error // empty' "$STATUS")

      if [ -z "$OK" ] && [ -z "$RC" ]; then
        echo "CONTAINERS-BACKUP placeholder (no backup run yet) finished_at=$FINISHED"
        exit 0
      fi

      if [ "$OK" != "true" ] || [ "$RC" != "0" ]; then
        echo "CONTAINERS-BACKUP FAIL reason=last-run-failed exit_code=$RC last_error=\"$LAST_ERR\" finished_at=$FINISHED"
        exit 1
      fi

      echo "CONTAINERS-BACKUP OK snapshot=$SNAPSHOT finished_at=$FINISHED duration_seconds=$DURATION"
    '';
  };
in {
  options.homelab.services.containersBackup = {
    enable = lib.mkEnableOption "weekly off-box backup of /nvmeprom/containers to tower";

    promHost = lib.mkOption {
      type = lib.types.str;
      default = "root@192.168.1.12";
      description = "SSH target for prom.";
    };

    promDataset = lib.mkOption {
      type = lib.types.str;
      default = "nvmeprom/containers";
      description = "ZFS dataset to snapshot on prom.";
    };

    promMountpoint = lib.mkOption {
      type = lib.types.str;
      default = "/nvmeprom/containers";
      description = "Mountpoint of promDataset on prom (used to access .zfs/snapshot/).";
    };

    towerHost = lib.mkOption {
      type = lib.types.str;
      default = "root@tower";
      description = "SSH target for tower.";
    };

    towerDir = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/user/VMBackups/containers";
      description = "Directory on tower where backup archives are stored.";
    };

    statusDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/containers-backup";
      description = "Local directory on doc1 for state files (known_hosts, status JSON).";
    };

    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "Wed *-*-* 03:30:00";
      description = "systemd OnCalendar. Defaults to weekly Wednesday 03:30 (offset from rpool Monday run).";
    };

    keepCount = lib.mkOption {
      type = lib.types.int;
      default = 4;
      description = "Number of backup archives to keep on tower.";
    };

    excludeDirs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "Music" # NFS re-export from tower — not ours to back up
        "music" # Lidarr-managed library — large media, not config
        "kopia" # Kopia's own repo data — already backed up off-site
        "jellyfin" # Thumbnails/metadata cache — fully regeneratable
        "loki" # Log data — ephemeral, not worth backing up
      ];
      description = ''
        Directory names under promMountpoint to exclude from the backup.
        These are relative top-level names (e.g. "Music", not a full path).
        New services are included by default — add here to explicitly opt out.
      '';
    };

    encryptTo = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "age1pq1wcf4hg6cxjz4c6vwq694f9pll45pul0hpsyqygytqesrsjrukh4h6e9ykq3gq6zmyq9uz09t0qjy6zfnk3xpkatl7gp3mguxh0fnjdt28rztzjcesqv54qkf8l66vany8khzrtrcepl693t833cs7cz63fzdza2xczsxqztnaldjg0res75cs6x50jmn9schtzztw6usrkw2g5u0xmy9ajrz7t9nq2myxn5kju5uxsv4jymmj7cxtmg8v2vpfwuhs3zw55fa8dvxsvsevdtktsqt5zclj6nrg36g0ssekl5cdymfp262ygeku9shh2tkd6f4wnscx64f5yj3nm6sgthejje4qehmstpqxgycjhr36exvgu5p3phgqa9t4effemsh6us98xmfyghy74fhsd6f5cgkpg0h5q8y8r7mzzje4l98f2djn3kfn9jzy7z0tgfeeem6k479zvyysudyqemvs4qnkdygmp3v02ws3zdt20exxumdypdsp73g9dv2jt7jrgm5sgpkc6gvyyqxu9nf8dt4wq9glzugja2l6ypm84g5wzk5zyen62nepc9pnmm2mv4f4klqshxfvacqu56yv3cz7c7xv99sh068hwtdxyf8daf3fez6vyz256g4qadh34mmdqr39238h2jjs96eww0mrdvqugjsd0cx99vudym8zc2zvwjp8dvkwm7c80ztgf04c6qzsq7smj422qe5n9y833gjtvn55gggvjdkwafqn3cu2x2qy7tglxr2x2z3memk0z5g0gft8yff4k4vmkjeh8yggej2yz2khf5jl2fr279ewuqrf5d58quqldnd3wn58e4vuyn5erdfh9a48psju99h8eqm5w95426652r5q4u965p84fdfucyjhnjwed6xyjz945vr5s5r6zau4spcjw7s7zttf3623vyr2sx6eemp4f76npz5yjfqcnvv8mlhghu3qljtwfv2lg5pc6ze2vg2j356hdzjyexjzt956xdc6tjv9mrvyqmqcmyvpsc6ek39e2u2gnyred5te3yptyjdjnr24wvu2ec45hg42vlsndn6e6s45dmqyewdztrsuk8wx23vuxrpl2yfz7nntw7qvc8vdu68xr2yyargvtvljyy802usffy3kp4nf0q5d0ljhrl06pa0r3e225rsht4uy65mfqx4ykevmy4aghwp5wd99t4c5vxj02aystr2t7r2twmrjc7ygew0rdrz6pglknrv85avdlap0qa7j2ke5fnzm696u8ruf9k70f9fxdpmv3us6lzv9yc4w4hpj7scs4p44gemn2t3fmksjyyjtvafgwuleg9qe6727dw33ljcv6wh42jexer9lj7x4kwzd2rzv6ecav9rf6px4ayc6jzcjgrepwj4wdfs8xq9syfyfy29jegqrw55we3mrnxf3w5emmgqwag0dgk6rwlc2ak0p3wq8c32kwt2xt5vhs2g0gz6zmt8hnjf8zreypc7mjpvja6gd6dec3zxt5228j8tgc5geku5alc2jwlzfjx82vu2mx57ak2etqqmuu65x6lfkg0a66ul8ygjw0u9sxlhx5gtq5egxyphuxr54a2cuywn4hvzqf2eesnaeeap4mmj45ce0wcprtftfsh8r3vzqvuxggd98wu057q66hq2qpjj2r3cvp9fthss2hkuq3e8pczsqrkxm0ah08ruyhzv4ydwdk4q7yxxn33uvwn98qkazqv40j43vngmzz6586m2ksc5jy46pak8s8a4jn09capyfptet96jgkuey8ne2wtm25945p4qgxshydmvg7j2fcv6qazvxhcydvp7g5x9e623n3upy0nar5p2jazcy5sdc73n7sgxz4mfzzmrxrtpjeefrns6daj54j2cwwxg3yysfndxs3hu4arg7e5r5z43yj50q5mkx5ttzfl5" # break-glass (Bitwarden), PQ age1pq1
        "age1pq1pfqjzw0r5k942422ndu3qzj23xpvnjxgfev7ss7r8xgzy4y0jr5v54qvvf03c3mras92cseraswy35d2gx64vlj0xamx64mjvhnf5g2jj030zlc5ppagzy98x5jkehj9tsjcchp352y9hjxvv8z356enjtcg8pykdymn0dd2fqvzl9vuy5wv2g8pkjx2l9sdd46z4efx236s5hed6qq8uxqmm7vexl2nkxwswqayv22caykwuxx8cf39td8s0xevkzuk30y06uss5jntv0gsqy8xzza562s0klcpzd3kx4mmkdjt72mqsr9lyesrexqsngxlcjh5u3my3afx65uet68sctvwgmpy0daderpel3ctwjk88hsesh9zuk36lxx838wyxxzqq3h3pf9zxs62t3cd334ya8yzwg88sdna59fy32yywsa5tg9cjrlwgqcnz4p0wupepcfcupmrjuznhrpgf9ddwcjkn6a27dy2zdfvcdyp5uc9q2juhupfvcs6n59ehzz7pp9sdqak464julqknaqfznw439u03sre9pzz04dexjvtv7agrfmstmqt6eeesskz3n9mrsgrqepdfku7269jnc5t86kyenwevghk48zu4g7zmu58ke06ptm4c8rcz25w9mzjtsjyhfauzk82ux2yrqjc8attk3lyzzq0098eys4a825trrvy5unqx3z55ertwmr8hvuvpwjjcc4834k2xs5wag6hddzh4uz3p3cfrf23xvl0apu3642u56pmgchnjrh6zwsj6f53zc26mmufswzc8nj0ttr9twc8wqn6jsqrfuu4c8x2kaydxu8jydxxeuvj899xnp52g09ntd0jv7tc60s2grd4q4fd5z85xydw82224luh0p794jrtqh05c93tt4q6jzg97k46zhpktsp58weqwvgktezedhfsyysfvntt0rzhtazq8ypnj2rgytlxy2he2zl3yffkzypk7xxv43hspqmsc7ku9ew08r23p39n2s0evhqch3daw2xtfc7ty049r0sjnvqk7z2gwp6l0cuyevwn5tqhcqy5jv7ecavmhv3y70y3kul4ynsjkz9yswt4q5kfjrg4pzfgy855umqyd7kfv6kfkf86dk0lvsmlskvk3jcuzfgsmnt3x50qnxs7jga6d8qq6fzkdrwu056kywlw5phvaymwtr363vhus4pgsk9wffpyrv9f2mfmnjr8t3nqd2xhccrccwyxy7tyvqzn2njdyhwcezcznmrdr97t48nz20mx24sqs37lpavgdup4h3f49s3ck26ke94j632v74ghvlavhwhcc49ay2fpuuvtvx53hszvshhk4vy80jzfyqmsrmputsvremjwnp935pausdxpw0wzgyfccsv9w7945fkxxefyvjq6fuf45c7nhxk6urxf4we9mvegc9y9q3pkfvwkva52csxwy8y6ghptefm9cmfj89nwcde2e22gq8crey6w2amwejqr0qsxpfg40f3vf00hka3p3rxdhgd39h2gv95jslxlpqn8rf2nppq46zvmd9l4kgvs207vgyjqdfqugnczevy4px6r58qhv0zz4vu6rh3eprkkx9jysnafkxqddpatu3axzz6qyk9lf0khqvtmfs7q3mrkflyj8e83q0luvjzd379jhfcefxfcdfry3xpzsxjlvdzur94p86nxnfhkc86mmw5e9pehfag8tdsrcs5rk32lwgmg6j3ey33jzkv6zlfzkdzfrx756sq087x2w87cnupd56ug2y6sq3m3nepg2u6893xmd8y4jdqcu2aj0wscy2nhn6300ywwkvjl5g34e0u20n2fy3qjp7qa0aczq6pf5ws7fx4zzfqqky26rq72zkydv8qkqkd73l0rnugwf3nkcehmy0rpqstyxujywja8snfun5eyyqt77jta" # editor (doc1 ~/.config/sops/age), PQ age1pq1
      ];
      description = ''
        age public keys to encrypt backup archives to before writing to tower.
        Default: break-glass (Bitwarden) + doc1 editor key.
        Decrypt: age -d -i ~/.config/sops/age/keys.txt <file>.tar.gz.age | tar -xzf -
      '';
    };

    watchdogMaxAgeDays = lib.mkOption {
      type = lib.types.int;
      default = 9;
      description = ''
        Alert if status file is older than this many days. Weekly schedule +
        2-day grace = 9 days catches a missed run without false-positiving.
      '';
    };

    watchdogInterval = lib.mkOption {
      type = lib.types.str;
      default = "daily";
      description = "How often the watchdog runs.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Reuse the prom root SSH key that prom-rpool-backup already has authorized.
    # sops-nix deduplicates identical secret declarations from multiple modules.
    sops.secrets."prom-rpool-backup/key" = {
      sopsFile = config.homelab.secrets.sopsFile "prom-rpool-backup-key";
      format = "binary";
      owner = "root";
      group = "root";
      mode = "0400";
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.statusDir} 0700 root root - -"
    ];

    systemd.services.containers-backup = {
      description = "Weekly backup of /nvmeprom/containers snapshot to tower (age-encrypted)";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${backupScript}/bin/containers-backup";
        # ~10 GB tar over LAN + gzip + age. 3h is generous.
        TimeoutStartSec = "3h";
        Nice = 10;
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 5;
        NoNewPrivileges = true;
      };
    };

    systemd.timers.containers-backup = {
      description = "Weekly /nvmeprom/containers backup to tower";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
        RandomizedDelaySec = "15min";
        Unit = "containers-backup.service";
      };
    };

    systemd.services.containers-backup-watchdog = {
      description = "Check containers backup status file freshness";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${watchdogScript}/bin/containers-backup-check";
        StandardOutput = "journal";
        StandardError = "journal";
        NoNewPrivileges = true;
      };
    };

    systemd.timers.containers-backup-watchdog = {
      description = "Daily containers backup freshness check";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = cfg.watchdogInterval;
        Persistent = true;
        AccuracySec = "1m";
        RandomizedDelaySec = "10m";
      };
    };

    homelab.monitoring.errorPatterns = [
      {
        name = "containers backup failed";
        unit = "containers-backup.service";
        pattern = "Failed with result|Main process exited, code=exited, status=";
        severity = "critical";
        summary = "prom containers weekly backup to tower failed";
        threshold = 0;
        description = ''
          containers-backup.service on doc1 exited non-zero. Run
          `journalctl -u containers-backup.service -n 100` to see which step
          failed. Manual re-run: `sudo systemctl start containers-backup.service`.
          If a snapshot was left behind: `ssh root@192.168.1.12 "zfs list -t snapshot nvmeprom/containers"`.
        '';
      }
      {
        name = "containers backup watchdog";
        unit = "containers-backup-watchdog.service";
        pattern = "CONTAINERS-BACKUP FAIL";
        severity = "warning";
        summary = "prom containers backup is stale or failed";
        threshold = 0;
        description = ''
          The daily watchdog found ${cfg.statusDir}/.status.json missing, older
          than ${toString cfg.watchdogMaxAgeDays} days, or reporting a failed run.
          Check: `systemctl status containers-backup.timer containers-backup.service`
          and `cat ${cfg.statusDir}/.status.json`.
        '';
      }
    ];
  };
}
