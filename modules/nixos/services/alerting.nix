# Grafana-driven alerting → Gotify push notifications.
#
# Lives on the host that runs the LGTM stack (Grafana is the alerting engine,
# Mimir is the datasource). Provisions:
#   - "Gotify" webhook contact point (token injected at startup, never in store)
#   - Alert rules (e.g. unexpected host reboot via node_boot_time_seconds)
#   - Notification policy routing all alerts to Gotify
#
# Issue: #201 — alert on unexpected Proxmox host reboot.
# See docs/wiki/services/lgtm-stack.md "Alerting" section for the manual
# Gotify app/token setup and Grafana → Gotify body-format gotcha.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.services.alerting;

  # Contact-point YAML template. The Gotify token is a placeholder filled at
  # startup by the prestart unit so it never lands in the Nix store.
  #
  # Why this works: Gotify's POST /message endpoint accepts JSON bodies and
  # picks up the top-level `title` and `message` fields, ignoring everything
  # else. Grafana's default webhook payload happens to put both fields at the
  # top level, so no body-template override is needed — the payload's extra
  # alertmanager-style metadata is silently discarded by Gotify.
  # When alertBridge is enabled, Grafana posts to the bridge instead of
  # straight to Gotify — the bridge re-queries Loki for matching lines and
  # forwards the raw context to Gotify itself (no LLM; removed 2026-06-22).
  # The URL has no `?token=` because the bridge holds the token.
  # See docs/wiki/services/lgtm-stack.md "alert-bridge" section.
  bridgeEnabled = config.homelab.services.alertBridge.enable or false;
  bridgePort = config.homelab.services.alertBridge.listenPort or 9876;
  webhookUrl =
    if bridgeEnabled
    then "http://127.0.0.1:${toString bridgePort}/alert"
    else "${cfg.gotifyUrl}/message?token=__GOTIFY_TOKEN__";

  contactPointsTemplate = pkgs.writeText "grafana-contact-points.yaml" ''
    apiVersion: 1
    contactPoints:
      - orgId: 1
        name: Gotify
        receivers:
          - uid: gotify-default
            type: webhook
            disableResolveMessage: false
            settings:
              url: ${webhookUrl}
              httpMethod: POST
              maxAlerts: 0
  '';

  # Alert rule DAG: query → reduce → threshold. Grafana 10+ requires this
  # explicit shape (vs Prometheus' single-PromQL alert form). Each step has a
  # refId; the rule's `condition` names the final boolean refId.
  rebootAlerts = lib.optionals cfg.rebootAlert.enable (map (instance: {
      uid = "homelab-reboot-${instance}";
      title = "${instance} unexpected reboot";
      condition = "C";
      # Fire after a single positive evaluation. Reboot-detection is binary —
      # there's no flapping to suppress, and `for: 0s` minimises notification
      # latency. The alert auto-resolves once uptime crosses the threshold.
      "for" = "0s";
      # When Mimir is briefly unreachable (network blip, server restart),
      # treat that as "no event" rather than firing a spurious alert. The host
      # reboot signal is what we care about, not query-pipeline health.
      noDataState = "OK";
      execErrState = "OK";
      data = [
        {
          refId = "A";
          queryType = "";
          relativeTimeRange = {
            from = 600;
            to = 0;
          };
          # UID matches the pinned datasource in loki-server.nix.
          datasourceUid = "Prometheus";
          model = {
            refId = "A";
            # Uptime in seconds. Filtered to this instance only — the alert
            # rule itself is per-instance so we never need to demux by label.
            expr = ''time() - node_boot_time_seconds{instance="${instance}"}'';
            instant = true;
            intervalMs = 60000;
            maxDataPoints = 43200;
            datasource = {
              type = "prometheus";
              uid = "Prometheus";
            };
          };
        }
        {
          refId = "B";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "B";
            type = "reduce";
            expression = "A";
            reducer = "last";
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
        {
          refId = "C";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "C";
            type = "threshold";
            expression = "B";
            conditions = [
              {
                evaluator = {
                  params = [cfg.rebootAlert.uptimeThresholdSeconds];
                  type = "lt";
                };
                operator.type = "and";
                query.params = ["C"];
                reducer = {
                  params = [];
                  type = "last";
                };
                type = "query";
              }
            ];
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
      ];
      annotations = {
        summary = "${instance} rebooted recently";
        description = ''
          Host ${instance} has uptime < ${toString cfg.rebootAlert.uptimeThresholdSeconds}s.
          If this is outside a planned maintenance window, investigate (power
          transient, kernel panic, OOM, hardware fault). The 2026-02-22 prom
          crash that motivated this alert (#201) is the canonical example.
        '';
      };
      labels = {
        severity = "warning";
        host = instance;
      };
    })
    cfg.rebootAlert.instances);

  # pfSense gateway groups provide the actual failover; these alerts report
  # that an AirVPN path is unavailable. Descriptions stay conditional because
  # the reciprocal backup can also be down, in which case kill switches block
  # traffic instead of completing a failover. The loss metric is essential:
  # WireGuard can keep
  # handshaking while its decrypted data plane is dead, which leaves
  # pfsense_gateway_up=1 until dpinger's state transition completes.
  mkVpnGatewayAlert = {
    uid,
    title,
    gateway,
    summary,
    description,
  }: {
    inherit uid title;
    condition = "C";
    "for" = cfg.vpnGatewayAlert.forDuration;
    # Exporter/scrape failure has its own monitoring. Preserve the last VPN
    # state so telemetry loss cannot emit a false recovery notification.
    noDataState = "KeepLast";
    execErrState = "KeepLast";
    data = [
      {
        refId = "A";
        queryType = "";
        relativeTimeRange = {
          from = 600;
          to = 0;
        };
        datasourceUid = "Prometheus";
        model = {
          refId = "A";
          # Aggregate each family, give the two scalar signals distinct labels
          # so `or` retains both, then collapse them with max. If either family
          # reports failure the result is 1; if both disappear the result stays
          # empty so Grafana reaches KeepLast instead of manufacturing recovery.
          expr = ''max(label_replace(max(pfsense_gateway_loss_ratio{host="192.168.1.1",name="${gateway}"} >= bool ${toString cfg.vpnGatewayAlert.lossRatioThreshold}), "signal", "loss", "", ".*") or label_replace(max(pfsense_gateway_up{host="192.168.1.1",name="${gateway}"} == bool 0), "signal", "up", "", ".*"))'';
          instant = true;
          intervalMs = 60000;
          maxDataPoints = 43200;
          datasource = {
            type = "prometheus";
            uid = "Prometheus";
          };
        };
      }
      {
        refId = "B";
        queryType = "";
        relativeTimeRange = {
          from = 0;
          to = 0;
        };
        datasourceUid = "__expr__";
        model = {
          refId = "B";
          type = "reduce";
          expression = "A";
          reducer = "last";
          datasource = {
            type = "__expr__";
            uid = "__expr__";
          };
        };
      }
      {
        refId = "C";
        queryType = "";
        relativeTimeRange = {
          from = 0;
          to = 0;
        };
        datasourceUid = "__expr__";
        model = {
          refId = "C";
          type = "threshold";
          expression = "B";
          conditions = [
            {
              evaluator = {
                params = [0.5];
                type = "gt";
              };
              operator.type = "and";
              query.params = ["C"];
              reducer = {
                params = [];
                type = "last";
              };
              type = "query";
            }
          ];
          datasource = {
            type = "__expr__";
            uid = "__expr__";
          };
        };
      }
    ];
    annotations = {inherit summary description;};
    labels = {
      severity = "warning";
      category = "vpn";
      # A known failover is self-healing state, not an RCA job. This mode is
      # also what makes alert-bridge deliver Grafana's resolved webhook.
      notification_mode = "status-only";
      inherit gateway;
    };
  };

  vpnGatewayAlerts = lib.optionals cfg.vpnGatewayAlert.enable [
    (mkVpnGatewayAlert {
      uid = "homelab-vpn-usa-failover";
      title = "AirVPN USA gateway failure";
      gateway = "AirVPN";
      summary = "The USA AirVPN data plane is unhealthy. Protected cohorts use Netherlands if it is healthy, otherwise their kill switches block traffic; USA-only inbound ports are unavailable.";
      description = ''
        pfSense excluded the USA AirVPN gateway after sustained data-plane
        failure. MV_VPN_IPS, Apollo, TORRENT_DMZ, and the Docker VLAN use the
        Netherlands backup when it is healthy; if both VPN gateways are down,
        their following kill-switch rules block traffic instead. The
        USA-only inbound port 45727 (slskd) is unavailable.
        Grafana sends a resolved notification only when USA is healthy again.
      '';
    })
    (mkVpnGatewayAlert {
      uid = "homelab-vpn-nl-failover";
      title = "AirVPN Netherlands gateway failure";
      gateway = "AirVPN_SG";
      summary = "The Netherlands AirVPN data plane is unhealthy. NZBGet uses USA if it is healthy, otherwise its kill switch blocks traffic.";
      description = ''
        pfSense excluded the Netherlands AirVPN gateway after sustained
        data-plane failure. NZBGet uses the USA backup when it is healthy; if
        both VPN gateways are down, NZBGet's following kill-switch rule blocks
        traffic instead. Grafana sends a resolved notification only when the
        Netherlands gateway is healthy again.
      '';
    })
  ];

  # Helper: build a Loki-backed alert rule with the same A/B/C DAG shape
  # as the Prometheus reboot rule above.
  #   uid, title, summary, description, severity — alert identity + body
  #   logql — the LogQL expression (must produce numeric series via
  #     count_over_time/sum/etc.) that is > 0 when the alert should fire
  mkLokiAlert = {
    uid,
    title,
    summary,
    description,
    severity,
    logql,
    # Raw stream-selector form of the query, no aggregation wrapper.
    # Used by alert-bridge to fetch actual matching log lines rather
    # than scalar counts.
    lokiLines ? null,
    # count_over_time threshold to fire. Default 0 = ANY match in the
    # window pages. Bump for noisy patterns where the underlying
    # service emits the matching string during startup/restart cascades
    # — e.g. Solr proxy 500s while replica peers reconnect. A bigger
    # number turns the alert into "sustained failure" not "any blip".
    threshold ? 0,
    # Grafana pending period: the threshold condition must hold true for
    # this long (across consecutive 1m evals) before the alert fires.
    # Default "0s" = page on the first positive eval (the historic
    # behaviour). Set this to require *persistence* and so suppress
    # self-healing transient bursts: with a 5m count_over_time window a
    # one-off burst keeps the count elevated for ~5m then decays, so a
    # forDuration safely above the window (e.g. "10m") never fires on it,
    # while a sustained failure keeps erroring and trips it. Threshold
    # filters by *volume in a window*; forDuration filters by *duration*.
    forDuration ? "0s",
  }: {
    inherit uid title;
    condition = "C";
    # See the forDuration arg above. Default "0s" fires on first positive
    # eval; the 5m count_over_time window already absorbs sub-window
    # flapping. Patterns that need to ignore self-healing multi-minute
    # bursts opt into a pending period > the count_over_time window.
    "for" = forDuration;
    # Loki transient unreachability shouldn't page; treat as no event.
    noDataState = "OK";
    execErrState = "OK";
    data = [
      {
        refId = "A";
        queryType = "instant";
        relativeTimeRange = {
          from = 600;
          to = 0;
        };
        datasourceUid = cfg.dbAuditAlert.lokiDatasourceUid;
        model = {
          refId = "A";
          # Evaluate only at the rule's current timestamp. A range query can
          # return an earlier positive sample but omit later zero samples; the
          # `last` reducer then keeps that stale positive alive for this outer
          # 10m query range in addition to the count_over_time window. That
          # defeats forDuration (a one-off [6m] NFS event survived for ~16m and
          # passed a 15m pending period). The count_over_time window inside the
          # expression is the sole intended lookback.
          expr = logql;
          instant = true;
          queryType = "instant";
          intervalMs = 60000;
          maxDataPoints = 43200;
          datasource = {
            type = "loki";
            uid = cfg.dbAuditAlert.lokiDatasourceUid;
          };
        };
      }
      {
        refId = "B";
        queryType = "";
        relativeTimeRange = {
          from = 0;
          to = 0;
        };
        datasourceUid = "__expr__";
        model = {
          refId = "B";
          type = "reduce";
          expression = "A";
          reducer = "last";
          datasource = {
            type = "__expr__";
            uid = "__expr__";
          };
        };
      }
      {
        refId = "C";
        queryType = "";
        relativeTimeRange = {
          from = 0;
          to = 0;
        };
        datasourceUid = "__expr__";
        model = {
          refId = "C";
          type = "threshold";
          expression = "B";
          conditions = [
            {
              evaluator = {
                params = [threshold];
                type = "gt";
              };
              operator.type = "and";
              query.params = ["C"];
              reducer = {
                params = [];
                type = "last";
              };
              type = "query";
            }
          ];
          datasource = {
            type = "__expr__";
            uid = "__expr__";
          };
        };
      }
    ];
    annotations = {
      inherit summary description;
    };
    # `loki_lines` is read by alert-bridge (services/alert-bridge.nix).
    # The bridge runs THIS raw stream-selector query (not the aggregated
    # `logql` used for the alert condition) to fetch actual matching log
    # lines, then pipes them through claude -p for a summary before
    # forwarding to Gotify. `loki_query` is the aggregated form, kept
    # for reference in the alert payload; Prometheus-based rules set
    # neither and the bridge handles them with metadata only.
    labels =
      {
        inherit severity;
        loki_query = logql;
      }
      // (lib.optionalAttrs (lokiLines != null) {loki_lines = lokiLines;});
  };

  dbAuditAlerts = lib.optionals cfg.dbAuditAlert.enable [
    (mkLokiAlert {
      uid = "homelab-pg-superuser-ddl";
      title = "Unexpected postgres-superuser DDL in *-db container";
      severity = "warning";
      summary = "postgres-role DDL outside mk-pg-container startup";
      description = ''
        A nspawn *-db container's journal logged a CREATE/ALTER/DROP/etc.
        statement issued as the `postgres` superuser, NOT tagged with
        application_name=mk-pg-container-startup. This is the signature
        of either a legitimate operator shell session (machinectl shell
        + psql) OR drift like the asset_edit_audit incident (#250). Worth
        a glance either way — the journal entry has user, db, pid, client.

        Query in Grafana Explore (Loki):
          {host=~".+", unit=~"container@.+-db\\.service"}
            |~ "postgres@[^ ]+ from .+ LOG: +statement: (?i)(CREATE|ALTER|DROP|TRUNCATE|GRANT|REVOKE)"
            !~ "mk-pg-container-startup"
      '';
      # `LOG:  statement:` is what postgres emits when log_statement=ddl
      # is on. log_line_prefix gives us the `<user>@<db>/<app> from <host>:`
      # block we filter on. We exclude our own setup tag so boot-time
      # extension SQL doesn't fire.
      logql = ''sum(count_over_time({host=~".+", unit=~"container@.+-db\\.service"} |~ "postgres@[^ ]+ from .+ LOG: +statement: (?i)(CREATE|ALTER|DROP|TRUNCATE|GRANT|REVOKE)" !~ "mk-pg-container-startup" [5m]))'';
      lokiLines = ''{host=~".+", unit=~"container@.+-db\\.service"} |~ "postgres@[^ ]+ from .+ LOG: +statement: (?i)(CREATE|ALTER|DROP|TRUNCATE|GRANT|REVOKE)" !~ "mk-pg-container-startup"'';
    })
    (mkLokiAlert {
      uid = "homelab-mariadb-audit-ddl";
      title = "MariaDB audit: DDL from non-excluded user";
      severity = "warning";
      summary = "mariadb DDL via TCP — server_audit caught it";
      description = ''
        A nspawn *-db container running MariaDB logged a server_audit
        QUERY_DDL event from a user not in server_audit_excl_users
        (i.e. not local root/mysql). That means external TCP DDL, which
        we don't expect under normal app traffic. Investigate the
        session — server_audit's syslog line includes user, host, query.

        Query in Grafana Explore (Loki):
          {host=~".+", unit=~"container@.+-db\\.service"}
            |~ ",QUERY,.*,'(?i)(CREATE|ALTER|DROP|TRUNCATE|GRANT|REVOKE) "
      '';
      logql = ''sum(count_over_time({host=~".+", unit=~"container@.+-db\\.service"} |~ ",QUERY,.*,'(?i)(CREATE|ALTER|DROP|TRUNCATE|GRANT|REVOKE) " [5m]))'';
      lokiLines = ''{host=~".+", unit=~"container@.+-db\\.service"} |~ ",QUERY,.*,'(?i)(CREATE|ALTER|DROP|TRUNCATE|GRANT|REVOKE) "'';
    })
    (mkLokiAlert {
      uid = "homelab-pg-collation-heal-failed";
      title = "PostgreSQL collation heal failed";
      severity = "critical";
      summary = "Indexes still in the old collation order after a glibc/ICU change";
      description = ''
        postgresql-collation-heal (modules/nixos/lib/pg-collation-heal.sh)
        could not rebuild every collation-dependent index after the OS
        collation version changed, so that database still serves lookups,
        paging and UNIQUE checks from indexes in the old text order. Its
        recorded version was left unrefreshed and the unit failed; it
        retries on the next PostgreSQL start.

        Usual cause: a UNIQUE index now holds duplicates the stale index let
        through. The ERROR line names the database and index. Remove the
        duplicates, then `systemctl restart postgresql-collation-heal`
        (inside nspawn: `sudo machinectl shell <name>-db`). See
        docs/wiki/nixos-service-modules.md "Collation drift heal".

        Query in Grafana Explore (Loki):
          {host=~".+", unit=~"container@.+-db\\.service|postgresql-collation-heal\\.service"}
            |~ "\\[pg-collation-heal\\] ERROR"
      '';
      # nspawn instances log through the bound /dev/log, so the host journal
      # attributes the line to container@<name>-db.service; native instances
      # (the MusicBrainz LXC) attribute it to the heal unit itself.
      logql = ''sum(count_over_time({host=~".+", unit=~"container@.+-db\\.service|postgresql-collation-heal\\.service"} |~ "\\[pg-collation-heal\\] ERROR" [5m]))'';
      lokiLines = ''{host=~".+", unit=~"container@.+-db\\.service|postgresql-collation-heal\\.service"} |~ "\\[pg-collation-heal\\] ERROR"'';
    })
    (mkLokiAlert {
      uid = "homelab-mb-materialized-failed";
      title = "MusicBrainz materialized tables build failed";
      severity = "critical";
      summary = "MusicBrainz artist_release / artist_release_group not built";
      description = ''
        admin/BuildMaterializedTables failed on the MusicBrainz mirror, so at
        least one materialized table is still empty. With artist_release
        empty, every /ws/2/release?artist= browse falls back to a query with
        no unique sort tiebreaker and can return a release twice while never
        returning a tied sibling pressing (2026-10-16, Stevie Wonder).

        Journal: `sudo journalctl -u musicbrainz-materialized-tables.service -e`
        on the musicbrainz host. Retry:
        `sudo systemctl restart musicbrainz-materialized-tables`.
        See docs/wiki/services/musicbrainz.md "Materialized tables".

        Query in Grafana Explore (Loki):
          {host="musicbrainz", unit="musicbrainz-materialized-tables.service"}
            |~ "\\[mb-materialized\\] ERROR"
      '';
      # Defined here, not as a musicbrainz errorPatterns entry: Grafana runs
      # on doc2 and builds errorPattern rules from doc2's config only.
      logql = ''sum(count_over_time({host="musicbrainz", unit="musicbrainz-materialized-tables.service"} |~ "\\[mb-materialized\\] ERROR" [5m]))'';
      lokiLines = ''{host="musicbrainz", unit="musicbrainz-materialized-tables.service"} |~ "\\[mb-materialized\\] ERROR"'';
    })
  ];

  # Per-service errorPatterns from `homelab.monitoring.errorPatterns`.
  # Each entry becomes a Loki alert rule with both `loki_query` (aggregated
  # count, used as the alert condition) and `loki_lines` (raw stream
  # selector, used by the alert-bridge to fetch actual log lines for
  # claude). See #253 and the rules-doc "Per-service errorPatterns"
  # section for the per-service audit methodology.
  # Grafana enforces a hard 40-char limit on alert rule UIDs. Our prefix
  # "homelab-err-" is 12, so the slug part must be ≤28. To stay
  # deterministic and collision-free across long pattern names, derive
  # the slug from a sha256 of the name: first 16 hex chars. Trade-off:
  # less readable in the Grafana UI (slug is opaque), but the rule
  # `title` (= ep.name) is the human-friendly field everywhere else.
  errorPatternSlug = name: builtins.substring 0 16 (builtins.hashString "sha256" name);

  # Compose the LogQL stream selector for an errorPattern entry.
  # Note: `unit` regexes also need logqlEscape applied — same backslash
  # double-escape requirement as patterns.
  errorPatternSelector = ep: let
    hostPart =
      if ep.host == null
      then ''host=~".+"''
      else ''host="${ep.host}"'';
    unitPart =
      if ep.unitIsRegex
      then ''unit=~"${logqlEscape ep.unit}"''
      else ''unit="${ep.unit}"'';
    containerPart =
      pkgs.lib.optionalString (ep.container != null)
      '', container="${ep.container}"'';
  in "{${hostPart}, ${unitPart}${containerPart}}";

  # LogQL string literals require backslashes to be doubled (`\\`) — the
  # parser otherwise rejects regex metacharacters like `\d`, `\.`, `\[`
  # with "invalid char escape" before the regex engine ever sees them.
  # Double quotes must also be backslash-escaped, otherwise a pattern
  # containing a literal `"` (e.g. `user "paperless"`) terminates the
  # LogQL string mid-regex and the rule fails to evaluate.
  # Users write patterns the way they'd type them in Grafana Explore
  # (`\d+`, `\.`, `"foo"`); we escape here at framework level so the
  # final LogQL query string is well-formed.
  logqlEscape = s: builtins.replaceStrings ["\\" "\""] ["\\\\" "\\\""] s;

  errorPatternAlerts =
    map (ep: let
      slug = errorPatternSlug ep.name;
      selector = errorPatternSelector ep;
      pattern = logqlEscape ep.pattern;
      desc =
        (
          if ep.description == ""
          then ""
          else ep.description + "\n\n"
        )
        + ''
          Query in Grafana Explore (Loki):
            ${selector} |~ "${pattern}"
        '';
    in
      mkLokiAlert {
        uid = "homelab-err-${slug}";
        title = ep.name;
        inherit (ep) severity;
        inherit (ep) summary;
        description = desc;
        logql =
          if ep.recoveryPattern == null
          then ''sum(count_over_time(${selector} |~ "${pattern}" [${ep.window}]))''
          else ''sum(sum by (host, unit) (count_over_time(${selector} |~ "${pattern}" [${ep.window}])) unless sum by (host, unit) (count_over_time(${selector} |~ "${logqlEscape ep.recoveryPattern}" [${ep.window}]) > 0)) or vector(0)'';
        lokiLines = ''${selector} |~ "${pattern}"'';
        inherit (ep) threshold;
        inherit (ep) forDuration;
      })
    config.homelab.monitoring.errorPatterns;

  # Log alerts for services on other hosts. Grafana builds errorPattern rules
  # from doc2's config only, so a `homelab.monitoring.errorPatterns` entry in a
  # module enabled elsewhere never becomes a rule; declare those here.
  # (The per-reset "Whisper GPU device lost" rule was retired 2026-12-06: a
  # self-healing GPU reset must not page. A whisper backend that keeps failing
  # pages via unitHealthAlert.restartBudgets and the Kuma deep probe. See
  # docs/wiki/services/whisper-gpu-reset.md.)
  crossHostErrorAlerts = [];

  # Fleet-wide OOM alert. Reuses mkLokiAlert so the alert-bridge can
  # fetch the actual oom-kill log line and feed it to claude for a useful
  # Gotify body ("oom-killed: postgres pid 12345 ..." instead of just a
  # count).
  #
  # CRITICAL: scope to transport="kernel" — alloy promotes the journald
  # _TRANSPORT field to a stream label, so `transport="kernel"` matches
  # only the actual kernel ring buffer (which is where oom_kill emits).
  # An earlier version of this rule used just `{source="journald"}` and
  # immediately self-triggered: Grafana's scheduler logs the alert query
  # string to journald, alloy ships it back to Loki, next eval matches
  # the regex inside the logged query. transport="kernel" cuts off the
  # feedback loop because no userland app logs under that transport.
  #
  # Tower (Unraid) ships via syslog, not journald — its OOMs would slip
  # past this rule. Acceptable for now; document when/if it bites.
  oomAlerts = lib.optionals cfg.oomAlert.enable [
    (mkLokiAlert {
      uid = "homelab-oom-fleet";
      title = "Kernel OOM killer fired";
      severity = "warning";
      summary = "OOM kill detected in kernel log — see line for the victim";
      description = ''
        The Linux OOM killer ran on a fleet host within the last 5 minutes.
        Check the matched log line (delivered via alert-bridge) for the
        process that died, or query Grafana Explore:
          {source="journald", transport="kernel"} |~ "(?i)^(out of memory:|oom-kill:|memory cgroup out of memory:)"
      '';
      # Match only complete OOM event prefixes, not symbols such as oom_reaper
      # and oom_kill_process that appear in unrelated SysRq task dumps.
      # Covers classic global OOMs, newer oom-kill records, and cgroup OOMs.
      logql = ''sum(count_over_time({source="journald", transport="kernel"} |~ "(?i)^(out of memory:|oom-kill:|memory cgroup out of memory:)" [5m]))'';
      lokiLines = ''{source="journald", transport="kernel"} |~ "(?i)^(out of memory:|oom-kill:|memory cgroup out of memory:)"'';
    })
  ];

  # Fleet-wide "a service couldn't start" alert (storm de-collide 2026-06-26).
  # Replaces the 16 per-service `Failed at step NAMESPACE` errorPatterns that
  # each used to fire independently — so a single stale NFS/virtiofs mount pages
  # ONCE here, not N times. systemd emits this exact line when a unit fails its
  # sandbox/namespace setup (a BindPaths/BindReadOnlyPaths source missing or
  # stale → "Stale file handle"; a fail-loud #257 bind). The alert-bridge fetches
  # the matching lines, which name every affected unit and its failing path.
  #
  # Feedback-loop guard (same trap the OOM alert documents): Grafana/Loki log the
  # alert's own query string to journald, alloy ships it back to Loki, and a bare
  # token would self-trigger. Two defences: (1) anchor on "spawning" — the REAL
  # systemd line is `<unit>: Failed at step NAMESPACE spawning <path>: <reason>`,
  # whereas the logged query echo has no "spawning"; (2) exclude the querier
  # units (grafana/loki) whose streams carry that echo.
  namespaceFailAlerts = lib.optionals cfg.namespaceFailAlert.enable [
    (mkLokiAlert {
      uid = "homelab-namespace-fail-fleet";
      title = "Service failed to start (sandbox/namespace)";
      severity = "critical";
      summary = "A unit failed its systemd sandbox setup — a bind/NFS/virtiofs mount is likely missing or stale.";
      description = ''
        One or more units failed at the systemd NAMESPACE step in the last 5
        minutes — usually a BindPaths/BindReadOnlyPaths source that is missing
        or stale (an NFS/virtiofs mount went stale → "Stale file handle"). The
        matched log lines (delivered via alert-bridge) name every affected unit
        and the failing path. This single fleet alert replaces the old
        per-service NAMESPACE errorPatterns (storm de-collide 2026-06-26).

        Query in Grafana Explore:
          {source="journald", unit!="grafana.service", unit!="loki.service"} |~ "Failed at step NAMESPACE spawning"
      '';
      logql = ''sum(count_over_time({source="journald", unit!="grafana.service", unit!="loki.service"} |~ "Failed at step NAMESPACE spawning" [5m]))'';
      lokiLines = ''{source="journald", unit!="grafana.service", unit!="loki.service"} |~ "Failed at step NAMESPACE spawning"'';
    })
  ];

  # ACME certificate alerts (#233). The 2026-09 lego 5 flag rename broke
  # every renewal fleet-wide for six days without a page, because NixOS's
  # renew script logs "Ignoring failed renewal because expiration isn't due
  # yet" and exits 0 until a third of the cert lifetime is left. Two
  # independent layers; see docs/wiki/services/acme-certificates.md.
  #
  # 1. Renewal failing: per (host, unit), at least two lego ERROR lines in
  #    50h and no successful run ("Skip renewal" = checked and not due,
  #    "Server responded with a certificate" = renewed) in the last 26h.
  #    Renewals run daily, so this fires on the second consecutive failed
  #    day (or within ~30m for a first order, which retries every 15m).
  #    A single fleet-wide blip — LE's directory unreachable on 2026-11-16 —
  #    gives one line per unit and does not page. Matches both lego 5.5
  #    (`level=ERROR msg=Error`) and current (`ERROR Error error=`) formats.
  #    Scoped by unit, so Loki's own query echo cannot self-trigger it.
  # 2. Expiry: acme-monitor.nix logs EXPIRING/MISSING hourly on every ACME
  #    host for certs under 21 days, from the cert actually served on :443.
  #    That is independent of how renewal works or fails.
  acmeFailSelector = ''{unit=~"acme-order-renew-.+"}'';
  acmeFailPattern = "ERROR +Error error=|level=ERROR msg=Error";
  acmeOkPattern = "Skip renewal|Server responded with a certificate";
  acmeExpirySelector = ''{unit="acme-expiry-check.service"}'';
  acmeExpiryPattern = "acme-expiry-check: (EXPIRING|MISSING)";
  acmeAlerts = lib.optionals cfg.acmeAlert.enable [
    (mkLokiAlert {
      uid = "homelab-acme-renewal-failing";
      title = "ACME renewal failing";
      severity = "warning";
      summary = "A certificate renewal has failed on two runs with no success since — NixOS hides this until ~30 days before expiry.";
      description = ''
        An acme-order-renew-* unit logged lego errors on at least two runs in
        the last 50h and has not completed a run since. Existing certs keep
        serving until they expire, so this is the early warning (#233).

        Journal: `journalctl -u acme-order-renew-<cert>.service -e` on the host.
        Retry: `systemctl start acme-order-renew-<cert>.service`.

        Query in Grafana Explore (Loki):
          ${acmeFailSelector} |~ "${acmeFailPattern}"
      '';
      logql = ''max(sum by (host, unit) (count_over_time(${acmeFailSelector} |~ "${acmeFailPattern}" [50h])) unless sum by (host, unit) (count_over_time(${acmeFailSelector} |~ "${acmeOkPattern}" [26h])))'';
      lokiLines = ''${acmeFailSelector} |~ "${acmeFailPattern}"'';
      threshold = 1;
    })
    (mkLokiAlert {
      uid = "homelab-acme-cert-expiring";
      title = "TLS certificate expiring";
      severity = "critical";
      summary = "A served ACME certificate has under ${toString cfg.acmeAlert.warnDays} days left (or is missing) — renewal is not working.";
      description = ''
        acme-expiry-check on a fleet host found a certificate with fewer than
        ${toString cfg.acmeAlert.warnDays} days left, or none at all. Healthy
        Let's Encrypt certs renew with ~30 days left, so renewal for this cert
        has been failing for over a week. The matched lines name the cert,
        days left and whether that was the served cert or the file.

        Query in Grafana Explore (Loki):
          ${acmeExpirySelector} |~ "${acmeExpiryPattern}"
      '';
      logql = ''sum(count_over_time(${acmeExpirySelector} |~ "${acmeExpiryPattern}" [2h]))'';
      lokiLines = ''${acmeExpirySelector} |~ "${acmeExpiryPattern}"'';
    })
  ];

  # Mimir-backed instant rule with the same A/B/C DAG as the disk rule. The
  # expression should return only the offending series (filter with a
  # comparison), so Grafana tracks a handful of instances rather than one
  # per unit on every host.
  mkMimirAlert = {
    uid,
    title,
    expr,
    forDuration,
    annotations,
    labels,
  }: {
    inherit uid title annotations labels;
    condition = "C";
    "for" = forDuration;
    noDataState = "OK";
    execErrState = "OK";
    data = [
      {
        refId = "A";
        queryType = "";
        relativeTimeRange = {
          from = 600;
          to = 0;
        };
        datasourceUid = "Prometheus";
        model = {
          refId = "A";
          datasource = {
            type = "prometheus";
            uid = "Prometheus";
          };
          inherit expr;
          instant = true;
          intervalMs = 60000;
          maxDataPoints = 43200;
        };
      }
      {
        refId = "B";
        queryType = "";
        relativeTimeRange = {
          from = 0;
          to = 0;
        };
        datasourceUid = "__expr__";
        model = {
          refId = "B";
          type = "reduce";
          expression = "A";
          reducer = "last";
          datasource = {
            type = "__expr__";
            uid = "__expr__";
          };
        };
      }
      {
        refId = "C";
        queryType = "";
        relativeTimeRange = {
          from = 0;
          to = 0;
        };
        datasourceUid = "__expr__";
        model = {
          refId = "C";
          type = "threshold";
          expression = "B";
          conditions = [
            {
              evaluator = {
                params = [0];
                type = "gt";
              };
              operator.type = "and";
              query.params = ["C"];
              reducer = {
                params = [];
                type = "last";
              };
              type = "query";
            }
          ];
          datasource = {
            type = "__expr__";
            uid = "__expr__";
          };
        };
      }
    ];
  };

  # Unit health (#233). Two shapes systemd failures hide in:
  #   - `failed` and staying failed: a oneshot timer job stays failed until
  #     its next run, so "failed for 3h" means it is still broken, not a
  #     blip. (Measured 2026-11-21: 15m/1h holds caught dozens of
  #     self-healing timer runs a week; 3h keeps the ones that matter.)
  #   - restart-looping: Restart=on-failure keeps the unit `activating` and
  #     never `failed` — how the stuck ACME renewals hid in 2026-09. Needs
  #     node_exporter's --collector.systemd.enable-restarts-metrics
  #     (prometheus.nix).
  # Backtick (raw) PromQL strings: the regexes carry backslashes
  # (`openipmi\.service`), which inside "..." are PromQL escape sequences, and
  # `\.` is an invalid one. That parse error kept both rules from ever
  # evaluating from 2026-11-21 to 2026-12-05; mimirExprCheck below now fails
  # the build on any unparsable Mimir expression.
  unitSelector = "host!~`${cfg.unitHealthAlert.excludeHostsRegex}`, name!~`${cfg.unitHealthAlert.excludeUnitsRegex}`";
  # Units with a restart budget leave the generic restart-loop rule and get a
  # rule of their own with a higher threshold.
  budgetedUnitsRegex = lib.concatMapStringsSep "|" (b: "(?:${b.unitsRegex})") (lib.attrValues cfg.unitHealthAlert.restartBudgets);
  restartLoopSelector =
    unitSelector
    + lib.optionalString (cfg.unitHealthAlert.restartBudgets != {}) ", name!~`${budgetedUnitsRegex}`";
  restartBudgetAlerts =
    lib.mapAttrsToList (bname: b:
      mkMimirAlert {
        uid = "homelab-unit-restart-${bname}";
        title = "systemd unit restart-looping (${bname})";
        expr = ''sum by (host, name) (increase(node_systemd_service_restart_total{host!~`${cfg.unitHealthAlert.excludeHostsRegex}`, name=~`${b.unitsRegex}`}[1h])) > ${toString b.restartsPerHour}'';
        forDuration = "10m";
        annotations = {
          summary = "{{ $labels.host }}: {{ $labels.name }} restarted {{ $value | printf \"%.0f\" }} times in the last hour (budget ${toString b.restartsPerHour})";
          description = ''
            {{ $labels.name }} on {{ $labels.host }} restarted more than
            ${toString b.restartsPerHour} times in an hour. Occasional restarts
            of this unit are expected and do not page: ${b.reason}
            This many means it keeps failing. Look at
            `journalctl -u {{ $labels.name }} -e` on the host.
          '';
        };
        labels = {
          severity = "warning";
          category = "systemd";
        };
      })
    cfg.unitHealthAlert.restartBudgets;
  unitHealthAlerts =
    lib.optionals cfg.unitHealthAlert.enable [
      (mkMimirAlert {
        uid = "homelab-unit-failed";
        title = "systemd unit failed";
        expr = ''max by (host, name) (node_systemd_unit_state{state="failed", ${unitSelector}}) == 1'';
        forDuration = cfg.unitHealthAlert.failedFor;
        annotations = {
          summary = "{{ $labels.host }}: {{ $labels.name }} has been failed for ${cfg.unitHealthAlert.failedFor}";
          description = ''
            {{ $labels.name }} on {{ $labels.host }} is in the failed state and
            has been for at least ${cfg.unitHealthAlert.failedFor}. Look at
            `journalctl -u {{ $labels.name }} -e` on the host; a timer job stays
            failed until its next run succeeds or `systemctl reset-failed`.
          '';
        };
        labels = {
          severity = "warning";
          category = "systemd";
        };
      })
      (mkMimirAlert {
        uid = "homelab-unit-restart-loop";
        title = "systemd unit restart-looping";
        expr = ''sum by (host, name) (increase(node_systemd_service_restart_total{${restartLoopSelector}}[1h])) > ${toString cfg.unitHealthAlert.restartsPerHour}'';
        forDuration = "10m";
        annotations = {
          summary = "{{ $labels.host }}: {{ $labels.name }} restarted {{ $value | printf \"%.0f\" }} times in the last hour";
          description = ''
            {{ $labels.name }} on {{ $labels.host }} keeps restarting
            (Restart=on-failure). Units in this state never show as failed, so
            nothing else notices. Look at `journalctl -u {{ $labels.name }} -e`.
          '';
        };
        labels = {
          severity = "warning";
          category = "systemd";
        };
      })
    ]
    ++ lib.optionals cfg.unitHealthAlert.enable restartBudgetAlerts;

  # Meta-alert: a rule that keeps failing to evaluate. Every rule here sets
  # execErrState = OK so a Loki/Mimir blip doesn't page, which also means a
  # rule that can NEVER evaluate (the unit-health PromQL escape bug,
  # 2026-11-21..12-05) sits silently at Normal. Grafana logs each failed
  # attempt (2/min for a broken rule, measured; healthy rules logged at most
  # one in 14 days), so >20 in 30m held for 30m is a persistent failure, not
  # a datasource restart. Self-trigger guard: Grafana also logs this query's
  # own text under msg="Response received from loki", so filter on the parsed
  # msg field, not just the substring.
  ruleEvalSelector = ''{unit="grafana.service"} |= "Failed to evaluate rule" | logfmt | msg="Failed to evaluate rule"'';
  ruleEvalAlerts = lib.optionals cfg.ruleEvalAlert.enable [
    (mkLokiAlert {
      uid = "homelab-rule-eval-failing";
      title = "Grafana alert rule failing to evaluate";
      severity = "warning";
      summary = "Alert rule {{ $labels.rule_uid }} has been failing to evaluate for 30m+ and cannot fire.";
      description = ''
        Grafana keeps failing to evaluate an alert rule (bad query, missing
        datasource, wrong metric type). Rules map evaluation errors to OK, so
        until this is fixed the rule is blind. The matched lines carry the
        error. Journal: `journalctl -u grafana -e | grep 'Failed to evaluate'`
        on doc2.

        Query in Grafana Explore (Loki):
          ${ruleEvalSelector}
      '';
      logql = ''sum by (rule_uid) (count_over_time(${ruleEvalSelector} [30m]))'';
      lokiLines = ruleEvalSelector;
      threshold = 20;
      forDuration = "30m";
    })
  ];

  # Per-host log-ingestion silence alert. Fires when a fleet host that
  # should always be shipping logs to Loki has sent zero lines in the
  # past `window`. Closes the silent-log-loss gap that hid prom's
  # broken alloy for weeks (2026-05-24 stale-TCP-connection trap —
  # see docs/wiki/services/lgtm-stack.md "Alloy holds stale TCP
  # connections across vhost migrations").
  #
  # CRITICAL settings vs the rest of the alert family:
  #   - noDataState = Alerting: if the host has been silent long
  #     enough that even its `host` label has aged out of Loki's
  #     cache, the query returns no data — we still want that to fire.
  #   - threshold "lt": fires when count < 1 (i.e. 0 log lines).
  #     The default mkLokiAlert uses "gt" which is the opposite shape.
  ingestionSilenceAlerts = lib.optionals cfg.ingestionSilenceAlert.enable (
    lib.mapAttrsToList (host: hostCfg: let
      window =
        if hostCfg.window != null
        then hostCfg.window
        else cfg.ingestionSilenceAlert.defaultWindow;
      forDuration =
        if hostCfg.forDuration != null
        then hostCfg.forDuration
        else cfg.ingestionSilenceAlert.defaultForDuration;
    in {
      uid = "homelab-loki-silent-${host}";
      title = "${host} stopped shipping logs to Loki";
      condition = "C";
      "for" = forDuration;
      noDataState = "Alerting";
      execErrState = "OK";
      data = [
        {
          refId = "A";
          queryType = "range";
          relativeTimeRange = {
            from = 900;
            to = 0;
          };
          datasourceUid = cfg.dbAuditAlert.lokiDatasourceUid;
          model = {
            refId = "A";
            expr = ''sum(count_over_time({host="${host}"}[${window}]))'';
            queryType = "range";
            intervalMs = 60000;
            maxDataPoints = 43200;
            datasource = {
              type = "loki";
              uid = cfg.dbAuditAlert.lokiDatasourceUid;
            };
          };
        }
        {
          refId = "B";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "B";
            type = "reduce";
            expression = "A";
            reducer = "last";
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
        {
          refId = "C";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "C";
            type = "threshold";
            expression = "B";
            conditions = [
              {
                evaluator = {
                  params = [1];
                  type = "lt";
                };
                operator.type = "and";
                query.params = ["C"];
                reducer = {
                  params = [];
                  type = "last";
                };
                type = "query";
              }
            ];
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
      ];
      annotations = {
        summary = "Loki received 0 log lines from ${host} in the last ${window}.";
        description = ''
          Either ${host} is genuinely offline OR its log shipper has
          stopped sending. Common causes:

          - alloy holding a stale TCP connection to a migrated vhost
            (2026-05-24 incident on prom). Fix: `ssh ${host}
            systemctl restart alloy`.
          - alloy config error after a NixOS rebuild. Check:
            `ssh ${host} journalctl -u alloy -n 50`.
          - Host actually down. Check Tailscale + the relevant
            hypervisor (prom for VMs, tower for VMs on tower).
          - For tower/pfsense: syslog forwarder broken. Check syslog
            config on the box.

          See docs/wiki/services/lgtm-stack.md "Alloy holds stale TCP
          connections across vhost migrations" for the 2026-05-24
          incident that motivated this alert.
        '';
      };
      labels = {
        severity = "warning";
        category = "ingestion";
        notification_mode = hostCfg.notificationMode;
        inherit host;
      };
    })
    cfg.ingestionSilenceAlert.hosts
  );

  # Fleet-wide disk-pressure alert. Prometheus rule — the alerting query
  # returns one series per host/mountpoint/fstype, so the alert fires
  # independently per filesystem and the labels carry through to the
  # Gotify body. Excludes ephemeral and pseudo filesystems where
  # "fullness" is either expected or meaningless.
  diskAlerts = lib.optionals cfg.diskPressureAlert.enable [
    {
      uid = "homelab-disk-pressure-fleet";
      title = "Filesystem capacity threshold exceeded";
      condition = "C";
      "for" = cfg.diskPressureAlert.forDuration;
      noDataState = "OK";
      execErrState = "OK";
      data = [
        {
          refId = "A";
          queryType = "";
          relativeTimeRange = {
            from = 600;
            to = 0;
          };
          datasourceUid = "Prometheus";
          model = {
            refId = "A";
            datasource = {
              type = "prometheus";
              uid = "Prometheus";
            };
            # Percent used per filesystem. Using avail rather than (size -
            # free) because ext4/xfs reserve ~5% for root and avail
            # accounts for that — matches what `df` shows.
            #
            # Tower's shares are mounted over NFS by most hosts, and its own
            # exporter does not report the array, so they are collapsed to one
            # series per share, labelled host=tower. Per-mount alerts sent
            # about 80 pings in a day for one full array (2026-12-31).
            expr = ''
              100 * (1 - (
                node_filesystem_avail_bytes{
                  fstype!~"${cfg.diskPressureAlert.fstypeExcludeRegex}",
                  mountpoint!~"${cfg.diskPressureAlert.mountpointExcludeRegex}",
                  device!~"192\\.168\\.1\\.2:/mnt/user/.+"
                }
                /
                node_filesystem_size_bytes{
                  fstype!~"${cfg.diskPressureAlert.fstypeExcludeRegex}",
                  mountpoint!~"${cfg.diskPressureAlert.mountpointExcludeRegex}",
                  device!~"192\\.168\\.1\\.2:/mnt/user/.+"
                }
              ))
              or
              max by (host, mountpoint, fstype) (
                label_replace(
                  label_replace(
                    100 * (1 - (
                      node_filesystem_avail_bytes{device=~"192\\.168\\.1\\.2:/mnt/user/.+"}
                      /
                      node_filesystem_size_bytes{device=~"192\\.168\\.1\\.2:/mnt/user/.+"}
                    )),
                    "mountpoint", "/mnt/user/$1", "device", "192\\.168\\.1\\.2:/mnt/user/([^/]+).*"
                  ),
                  "host", "tower", "", ""
                )
              )
            '';
            instant = true;
            intervalMs = 60000;
            maxDataPoints = 43200;
          };
        }
        {
          refId = "B";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "B";
            type = "reduce";
            expression = "A";
            reducer = "last";
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
        {
          refId = "C";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "C";
            type = "threshold";
            expression = "B";
            conditions = [
              {
                evaluator = {
                  params = [cfg.diskPressureAlert.thresholdPercent];
                  type = "gt";
                };
                operator.type = "and";
                query.params = ["C"];
                reducer = {
                  params = [];
                  type = "last";
                };
                type = "query";
              }
            ];
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
      ];
      annotations = {
        summary = "{{ $labels.host }} {{ $labels.mountpoint }} capacity threshold exceeded";
        description = ''
          Filesystem {{ $labels.mountpoint }} on host {{ $labels.host }}
          ({{ $labels.fstype }}) crossed its configured usage threshold and
          stayed there for ${cfg.diskPressureAlert.forDuration}. The fleet-wide
          threshold is ${toString cfg.diskPressureAlert.thresholdPercent}%.
          Free space, prune snapshots, or grow the volume — at our nightly
          ingest rates a filesystem hitting 100% will block kopia backups
          and likely take services offline.
        '';
      };
      labels = {
        severity = "warning";
        category = "disk";
      };
    }
  ];

  # Fan-stall alerts. Motivated by epi (2026-09-07): its CPU fan stalled and
  # nothing noticed, because lm-sensors could not see the board's fans at all
  # until the out-of-tree it87 driver landed. The box sat at 105.9 C throttled
  # to its 562 MHz floor for an unknown number of weeks.
  #
  # Deliberately an explicit per-fan list rather than a blanket
  # `node_hwmon_fan_rpm == 0`. Plenty of channels legitimately read zero
  # forever — unpopulated headers, and GPU fans with zero-RPM idle modes — so
  # a blanket rule pages constantly and gets muted, which is worse than no
  # alert. Name the fans that are supposed to be turning.
  # See docs/wiki/infrastructure/epi-thermals.md.
  fanStallAlerts = lib.optionals cfg.fanStallAlert.enable (map (fan: {
      uid = "homelab-fan-stall-${fan.host}-${fan.sensor}";
      title = "${fan.host} ${fan.label} stopped";
      condition = "C";
      "for" = cfg.fanStallAlert.forDuration;
      # A host that is down or not scraping is covered by the reboot and
      # log-ingestion-silence alerts; don't double-page from here.
      noDataState = "OK";
      execErrState = "OK";
      data = [
        {
          refId = "A";
          queryType = "";
          relativeTimeRange = {
            from = 600;
            to = 0;
          };
          datasourceUid = "Prometheus";
          model = {
            refId = "A";
            datasource = {
              type = "prometheus";
              uid = "Prometheus";
            };
            expr = ''node_hwmon_fan_rpm{host="${fan.host}",chip="${fan.chip}",sensor="${fan.sensor}"}'';
            instant = true;
            intervalMs = 60000;
            maxDataPoints = 43200;
          };
        }
        {
          refId = "B";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "B";
            type = "reduce";
            expression = "A";
            reducer = "last";
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
        {
          refId = "C";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "C";
            type = "threshold";
            expression = "B";
            conditions = [
              {
                evaluator = {
                  params = [fan.minRpm];
                  type = "lt";
                };
                operator.type = "and";
                query.params = ["C"];
                reducer = {
                  params = [];
                  type = "last";
                };
                type = "query";
              }
            ];
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
      ];
      annotations = {
        summary = "${fan.host}: ${fan.label} below ${toString fan.minRpm} RPM";
        description = ''
          ${fan.label} on ${fan.host} (${fan.chip}/${fan.sensor}) has read
          under ${toString fan.minRpm} RPM for ${cfg.fanStallAlert.forDuration}.
          Treat as a stalled or disconnected fan and check the host's
          temperatures now — the CPU will throttle to protect itself, so the
          symptom is silent slowness rather than a crash. epi ran for weeks at
          Tjmax this way before anyone noticed (2026-09-07).
        '';
      };
      labels = {
        severity = "critical";
        category = "thermal";
        inherit (fan) host;
      };
    })
    cfg.fanStallAlert.fans);

  # Mimir silently failing to write. On 2026-08-26 the nightly bumped Mimir
  # 3.1.4 -> 3.2.0; 3.2.0 writes a `user.thanos.objstore.sha256sum` xattr on
  # every uploaded object, /mnt/virtio (virtiofs) had xattrs disabled, and every
  # write returned EOPNOTSUPP. Nothing shipped or compacted for 12 days.
  #
  # It went unnoticed because Mimir's /ready returns 200 throughout — the Kuma
  # probe cannot see this class of failure, and the symptom (long-range queries
  # failing with err-mimir-bucket-index-too-old) only shows up when someone asks
  # a historical question. This is the direct precursor and would have fired
  # within the hour.
  #
  # Bootstrap note: this alerts on Mimir using Mimir. That works because the
  # signal is ingester-fresh — the failure mode is the *write* path to object
  # storage, while recent-range reads keep working. A total Mimir outage is
  # covered by the Kuma probe and the log-ingestion-silence alerts instead.
  mimirWriteStallAlerts = lib.optionals cfg.mimirWriteStallAlert.enable [
    {
      uid = "homelab-mimir-bucket-index-stale";
      title = "Mimir bucket index is stale";
      condition = "C";
      "for" = "10m";
      noDataState = "OK";
      execErrState = "OK";
      data = [
        {
          refId = "A";
          queryType = "";
          relativeTimeRange = {
            from = 600;
            to = 0;
          };
          datasourceUid = "Prometheus";
          model = {
            refId = "A";
            datasource = {
              type = "prometheus";
              uid = "Prometheus";
            };
            expr = ''time() - cortex_bucket_index_last_successful_update_timestamp_seconds'';
            instant = true;
            intervalMs = 60000;
            maxDataPoints = 43200;
          };
        }
        {
          refId = "B";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "B";
            type = "reduce";
            expression = "A";
            reducer = "last";
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
        {
          refId = "C";
          queryType = "";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "C";
            type = "threshold";
            expression = "B";
            conditions = [
              {
                evaluator = {
                  params = [cfg.mimirWriteStallAlert.stalenessSeconds];
                  type = "gt";
                };
                operator.type = "and";
                query.params = ["C"];
                reducer = {
                  params = [];
                  type = "last";
                };
                type = "query";
              }
            ];
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
      ];
      annotations = {
        summary = "Mimir has not written its bucket index for over ${toString cfg.mimirWriteStallAlert.stalenessSeconds}s";
        description = ''
          Mimir's compactor/shipper is not writing to object storage. Recent
          queries keep working from ingesters, so this is invisible until
          someone asks for history and gets err-mimir-bucket-index-too-old.

          Check: journalctl -u mimir -n 100 on the LGTM host, and
          `cortex_ingester_shipper_upload_failures_total`. The 2026-08-26
          instance was an xattr-unsupported filesystem under the blocks store
          after a version bump — see docs/wiki/services/lgtm-stack.md.

          Metrics are not lost while this is broken; unshipped blocks stay on
          the ingester's disk and drain once writes work again.
        '';
      };
      labels = {
        severity = "warning";
        category = "observability";
      };
    }
  ];

  rules = {
    apiVersion = 1;
    # Grafana's alert provisioning does not prune rules that disappear from the
    # file. Delete known retired/noisy rules explicitly so old per-service
    # patterns don't keep paging after this repo removed them.
    deleteRules =
      map (uid: {
        orgId = 1;
        inherit uid;
      }) [
        "homelab-err-6bce2be0d07f947b" # Audiobookshelf namespace failure
        # Per-reset whisper alert, retired 2026-12-06: a self-healing GPU
        # reset must not page (restartBudgets covers a backend that keeps failing).
        "homelab-whisper-gpu-lost" # Whisper GPU device lost
        # ComfyUI (imagegen-gpu): declared for ~12 minutes on 2026-09-09 and
        # withdrawn -- the appliance is ephemeral and unmonitored by design.
        # Without these entries Grafana keeps evaluating the orphaned rules from
        # its DB; "workflows failing" would page on three bad model files.
        "homelab-err-393dad003de513e2" # ComfyUI GPU unusable
        "homelab-err-c8b3e699a952ab9c" # ComfyUI workflows failing
        "homelab-err-06aa974947672f73" # Cratedigger importer namespace failure
        "homelab-err-a0a027172d357965" # Cratedigger web namespace failure
        "homelab-err-ce7ed950f3e6daff" # Fava namespace failure
        "homelab-err-bd8da5c73c6b3fb6" # Fleet update freshness stale
        "homelab-err-0bdcb8feee5bbf0e" # Forgejo NFS/namespace failure
        "homelab-err-dc4f3db8da2699eb" # Forgejo dump namespace failure
        "homelab-err-1fe5abe2bdf7dde1" # Jellystat DB pool timeout
        "homelab-err-caaad7cd92e87b31" # Jellystat DB unreachable
        "homelab-err-fdb7d8bc97d96bdb" # Komga bind-mount failure
        "homelab-err-d04f6b0da7669290" # Mailsearch namespace setup failure
        "homelab-err-50ec45304613cb00" # Paperless consumer NFS/auth failure
        "homelab-err-67cea775058e73ce" # Paperless scheduler NFS/degraded
        "homelab-err-60ff574b40aadc0f" # Paperless task queue NFS/worker dead
        "homelab-err-652bdfbd1169fa4b" # Paperless web NFS/auth failure
        "homelab-err-b12081ac7486bad1" # Seerr NFS/namespace failure
        "homelab-err-9a171aaf47116174" # Synthetic 253 test trigger
        "homelab-err-d1407f61d7734b50" # Tautulli namespace failure
        "homelab-err-401f4858d8ec48cd" # WebDAV namespace failure
        "homelab-err-c591598c3246ade8" # gtk-gnutella-gui
        "homelab-err-ad883dfa8507ecc8" # gtk-gnutella-listener
        "homelab-err-7666ab8dea979afb" # slskd namespace failure
      ];
    groups =
      lib.optionals (rebootAlerts != []) [
        {
          orgId = 1;
          name = "host-health";
          folder = "Homelab";
          # 1m matches the alloy scrape interval; finer eval is wasted work.
          interval = "1m";
          rules = rebootAlerts;
        }
      ]
      ++ lib.optionals (vpnGatewayAlerts != []) [
        {
          orgId = 1;
          name = "vpn-gateways";
          folder = "Homelab";
          interval = "1m";
          rules = vpnGatewayAlerts;
        }
      ]
      ++ lib.optionals (dbAuditAlerts != []) [
        {
          orgId = 1;
          name = "db-audit";
          folder = "Homelab";
          interval = "1m";
          rules = dbAuditAlerts;
        }
      ]
      ++ lib.optionals (errorPatternAlerts ++ crossHostErrorAlerts != []) [
        {
          orgId = 1;
          name = "service-errors";
          folder = "Homelab";
          interval = "1m";
          rules = errorPatternAlerts ++ crossHostErrorAlerts;
        }
      ]
      ++ lib.optionals (oomAlerts != []) [
        {
          orgId = 1;
          name = "memory-pressure";
          folder = "Homelab";
          interval = "1m";
          rules = oomAlerts;
        }
      ]
      ++ lib.optionals (namespaceFailAlerts != []) [
        {
          orgId = 1;
          name = "service-start-failures";
          folder = "Homelab";
          interval = "1m";
          rules = namespaceFailAlerts;
        }
      ]
      ++ lib.optionals (diskAlerts != []) [
        {
          orgId = 1;
          name = "disk-pressure";
          folder = "Homelab";
          interval = "1m";
          rules = diskAlerts;
        }
      ]
      ++ lib.optionals (fanStallAlerts != []) [
        {
          orgId = 1;
          name = "fan-stall";
          folder = "Homelab";
          interval = "1m";
          rules = fanStallAlerts;
        }
      ]
      ++ lib.optionals (mimirWriteStallAlerts != []) [
        {
          orgId = 1;
          name = "observability-self";
          folder = "Homelab";
          interval = "1m";
          rules = mimirWriteStallAlerts;
        }
      ]
      ++ lib.optionals (acmeAlerts != []) [
        {
          orgId = 1;
          name = "acme-certificates";
          folder = "Homelab";
          interval = "1m";
          rules = acmeAlerts;
        }
      ]
      ++ lib.optionals (unitHealthAlerts != []) [
        {
          orgId = 1;
          name = "systemd-units";
          folder = "Homelab";
          interval = "1m";
          rules = unitHealthAlerts;
        }
      ]
      ++ lib.optionals (ingestionSilenceAlerts != []) [
        {
          orgId = 1;
          name = "log-ingestion-silence";
          folder = "Homelab";
          interval = "1m";
          rules = ingestionSilenceAlerts;
        }
      ]
      ++ lib.optionals (ruleEvalAlerts != []) [
        {
          orgId = 1;
          name = "alerting-health";
          folder = "Homelab";
          interval = "1m";
          rules = ruleEvalAlerts;
        }
      ];
  };

  # Build-time guard: every PromQL expression sent to the Mimir datasource
  # must parse. Grafana only finds out at evaluation, and every rule maps
  # execution errors to OK, so a parse error is otherwise silent forever.
  mimirExprs =
    lib.concatMap (
      group:
        lib.concatMap (
          rule:
            map (d: {
              alert = rule.uid;
              inherit (d.model) expr;
            }) (lib.filter (d: d.datasourceUid == "Prometheus") rule.data)
        )
        group.rules
    )
    rules.groups;
  mimirExprCheck =
    pkgs.runCommand "grafana-mimir-expr-check" {
      nativeBuildInputs = [pkgs.prometheus.cli];
      rulesJson = builtins.toJSON {
        groups = [
          {
            name = "grafana-mimir-exprs";
            rules = mimirExprs;
          }
        ];
      };
      passAsFile = ["rulesJson"];
    } ''
      # JSON is valid YAML; promtool parses each expr and fails on errors.
      cp "$rulesJsonPath" rules.yaml
      promtool check rules --lint=none rules.yaml
      touch "$out"
    '';

  policies = {
    apiVersion = 1;
    policies = [
      {
        orgId = 1;
        receiver = "Gotify";
        # Group by alertname so multiple per-host reboot alerts (if we ever
        # alarm a fleet of hosts at once after a power blip) collapse into
        # one notification per alert family.
        group_by = ["alertname"];
        group_wait = "30s";
        group_interval = "5m";
        # 12h re-page if still firing — a permanently-firing alert without
        # auto-resolve would otherwise stay silent after the first page.
        # 24h re-page cadence (2026-05-20 operator preference). Lower
        # than this gets spammy on long-lived alerts (e.g. a deepProbe
        # red because a downstream service is being repaired); higher
        # risks forgetting the alert exists.
        repeat_interval = "24h";
        routes = [
          {
            # One group per unit. Grafana re-sends every firing alert in a
            # group whenever one starts or clears, and alert-bridge pages per
            # alert, so grouping units together repeated old pages
            # (2026-12-29: 4 pages for 2 failed units).
            receiver = "Gotify";
            object_matchers = [["category" "=" "systemd"]];
            group_by = ["alertname" "host" "name"];
          }
          {
            # Same reason: one group per filesystem, so a change in one does
            # not re-send every other full filesystem.
            receiver = "Gotify";
            object_matchers = [["category" "=" "disk"]];
            group_by = ["alertname" "host" "mountpoint"];
          }
        ];
      }
    ];
  };
in {
  options.homelab.services.alerting = {
    enable = lib.mkEnableOption "Grafana alerting → Gotify push notifications";

    gotifyUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://gotify.ablz.au";
      description = "Base URL of the Gotify server (no trailing slash).";
    };

    gotifyTokenSopsFile = lib.mkOption {
      type = lib.types.path;
      default = config.homelab.secrets.sopsFile "gotify.env";
      description = ''
        Sops file containing GOTIFY_TOKEN. Reuses the existing agent-ping
        token by default — operationally that means agent pings and Grafana
        alerts share one Gotify "application" stream. Split into a dedicated
        token if/when you want independently-revocable credentials.
      '';
    };

    dbAuditAlert = {
      enable =
        lib.mkEnableOption "Alert on unexpected DB DDL (mk-pg-container superuser, mk-mariadb non-excluded user)"
        // {default = true;};

      lokiDatasourceUid = lib.mkOption {
        type = lib.types.str;
        default = "P8E80F9AEF21F6940";
        description = ''
          UID of the Loki datasource in Grafana, used by the DDL audit
          alert rules. See docs/wiki/services/lgtm-stack.md "Loki
          datasource UID auto-generation gotcha" for full context and
          the lookup command if this needs to change.
        '';
      };
    };

    rebootAlert = {
      enable = lib.mkEnableOption "Alert when monitored hosts reboot unexpectedly" // {default = true;};

      instances = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["prom"];
        description = ''
          List of `instance` label values from node_exporter to alert on.
          One alert rule is generated per instance. Prom is the canonical
          target — the 2026-02-22 hard crash is what motivated #201.
        '';
        example = ["prom" "doc1"];
      };

      uptimeThresholdSeconds = lib.mkOption {
        type = lib.types.int;
        default = 600;
        description = ''
          Fire when (time() - node_boot_time_seconds) is below this many
          seconds. 600s = 10 minutes — long enough to survive a missed
          eval after boot, short enough that the alert doesn't linger.
        '';
      };
    };

    vpnGatewayAlert = {
      enable = lib.mkEnableOption "Alert on sustained AirVPN data-plane failover and recovery";

      forDuration = lib.mkOption {
        type = lib.types.str;
        default = "3m";
        description = "How long a VPN gateway must remain failed/high-loss before notifying.";
      };

      lossRatioThreshold = lib.mkOption {
        type = lib.types.addCheck lib.types.float (value: value >= 0.0 && value <= 1.0);
        default = 0.8;
        description = "Packet-loss ratio from 0.0 through 1.0 that constitutes a failed VPN data plane.";
      };
    };

    oomAlert = {
      enable = lib.mkEnableOption "Alert when the kernel OOM killer fires on any fleet host" // {default = true;};
    };

    namespaceFailAlert = {
      enable = lib.mkEnableOption "Fleet-wide alert when any unit fails its systemd sandbox/namespace setup (replaces the per-service NAMESPACE errorPatterns; one stale mount → one page)" // {default = true;};
    };

    acmeAlert = {
      enable = lib.mkEnableOption "Fleet-wide alerts on failing ACME renewals and expiring certificates (#233)" // {default = true;};
      warnDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 21;
        description = "Days-left threshold shown in the expiry alert text; keep in step with homelab.acmeMonitor.warnDays (the per-host check that applies it).";
      };
    };

    unitHealthAlert = {
      enable = lib.mkEnableOption "Fleet-wide alerts on failed and restart-looping systemd units (#233)" // {default = true;};
      failedFor = lib.mkOption {
        type = lib.types.str;
        default = "3h";
        description = "How long a unit must stay failed before it pages.";
      };
      restartsPerHour = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "Page when a unit restarts more than this many times in an hour.";
      };
      excludeHostsRegex = lib.mkOption {
        type = lib.types.str;
        # Roaming workstations: suspend/resume and off-LAN mounts fail units
        # routinely and nobody is waiting on them.
        default = "framework|epimetheus";
        description = "Hosts (regex on the `host` label) left out of the unit health rules.";
      };
      excludeUnitsRegex = lib.mkOption {
        type = lib.types.str;
        # openipmi.service: failed permanently on prom (not flake-managed,
        # Debian/Proxmox defaults) since before this rule existed.
        # run-p<PID>-i<ID>.service: systemd-run's autogenerated names belong to
        # ad-hoc probes, not declarative workloads. An uncollected failed probe
        # otherwise remains failed forever and cannot recover on a timer.
        # deep-probe-*: each probe's Kuma push monitor pages when it fails.
        # cratedigger-daily-checks and cratedigger-beets-tip-canary: their
        # OnFailure units report each failed run. A second page 3h later said
        # nothing new (2026-12-29).
        default = "openipmi\\.service|run-p[0-9]+-i[0-9]+\\.service|deep-probe-.+\\.service|cratedigger-(daily-checks|beets-tip-canary)\\.service";
        description = "Units (regex on the `name` label) left out of the unit health rules.";
      };
      restartBudgets = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule {
          options = {
            unitsRegex = lib.mkOption {
              type = lib.types.str;
              description = "Units (regex on the `name` label) that restart on purpose and get this budget instead of `restartsPerHour`.";
            };
            restartsPerHour = lib.mkOption {
              type = lib.types.ints.positive;
              description = "Page when one of these units restarts more than this many times in an hour.";
            };
            reason = lib.mkOption {
              type = lib.types.str;
              description = "Why these units restart on purpose; shown in the alert text.";
            };
          };
        });
        # whisper-gpu-guard exits on purpose after an amdgpu reset so systemd
        # restarts the backend; one reset costs ~2 restarts. A broken backend
        # (RestartSteps backoff tops out at 60s) restarts dozens of times an
        # hour. See docs/wiki/services/whisper-gpu-reset.md.
        default = {
          whisper-gpu-reset = {
            unitsRegex = "whisper-server-.+\\.service";
            restartsPerHour = 10;
            reason = ''
              whisper-gpu-guard stops the backend after an amdgpu reset on prom
              (Vulkan device lost) so systemd restarts it with a fresh GPU
              context; one reset costs about two restarts.
            '';
          };
        };
        description = ''
          Per-unit restart-loop thresholds, keyed by a short name used in the
          rule uid (`homelab-unit-restart-<name>`, at most 40 characters
          total). Matching units are left out of the generic restart-loop rule.
        '';
      };
    };

    ruleEvalAlert.enable = lib.mkEnableOption "Alert when a Grafana alert rule keeps failing to evaluate" // {default = true;};

    ingestionSilenceAlert = {
      enable = lib.mkEnableOption "Alert when a monitored fleet host stops shipping logs to Loki" // {default = true;};

      defaultWindow = lib.mkOption {
        type = lib.types.str;
        default = "15m";
        description = ''
          Default LogQL `count_over_time` lookback window when a host
          entry doesn't override `window`. 15m absorbs nightly
          maintenance reboots (typically 5-10 min) without firing
          while still catching real silent-failure inside one cycle.
        '';
      };

      defaultForDuration = lib.mkOption {
        type = lib.types.str;
        default = "5m";
        description = ''
          Default for-duration when a host entry doesn't override
          `forDuration`. 5m + the 15m default window = ~20 min
          minimum time-to-fire.
        '';
      };

      hosts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule {
          options = {
            window = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Override the default count_over_time window for this host.";
            };
            forDuration = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Override the default for-duration for this host.";
            };
            notificationMode = lib.mkOption {
              type = lib.types.enum ["rca" "status-only"];
              default = "rca";
              description = ''
                `rca` sends the firing alert through Hermes investigation.
                `status-only` sends direct firing and recovery pings without
                consuming RCA agent time or tokens.
              '';
            };
          };
        });
        # Tier 1 (critical infra: firewall, hypervisor, NAS) — page
        # quickly only for chatty hosts. Low-volume hosts need longer
        # windows so ordinary quiet periods don't look identical to a
        # dead log shipper.
        #
        # Tier 2 (defaults: 15m window + 5m for = ~20min time-to-fire)
        # for VMs that DO have nightly auto-reboots.
        default = {
          # Tier 1: critical, page fast.
          tower = {
            window = "30m";
            forDuration = "5m";
          };
          prom = {
            window = "45m";
            forDuration = "5m";
          };
          pfsense = {
            window = "5m";
            forDuration = "1m";
          };
          # Tier 2: services that auto-reboot overnight (use defaults).
          doc2 = {};
          proxmox-vm = {};
          igpu = {};
          # Tier 3: low-volume hosts (~30-400 lines/h) need long windows so
          # quiet stretches don't page. Added after the 2026-10-26 Alloy 1.21
          # outage left all five dark for hours with no alert.
          servarr.window = "1h";
          caddy.window = "1h";
          musicbrainz.window = "1h";
          discogs.window = "2h";
          kopia.window = "2h";
          # WSL is expected to stay up for the internal work dashboard, but an
          # outage is normally caused by Windows lifecycle events and cannot be
          # remediated from this repository. Page on stop/resume without RCA.
          wsl.notificationMode = "status-only";
        };
        description = ''
          `host` label values that should always be sending logs.
          Each key generates one alert rule; values can override
          `window` and/or `forDuration` independently of the fleet
          defaults. An empty `{}` uses both defaults.

          Excludes legitimately-offline hosts:
          - framework, epimetheus (workstations that sleep)
          - dev (development VM, off most of the time)
          - caddy, cache (Home Manager-only; no alloy/journald to ship)

          WSL is monitored as always-on, but uses `status-only` delivery because
          Windows/WSL lifecycle outages are not actionable by automated RCA.

          Background: alloy can silently drop every batch with HTTP 421
          if it holds a stale TCP connection to a migrated vhost IP.
          This happened to prom from the LGTM migration through
          2026-05-24 — nobody noticed because alloy itself reported
          healthy. The per-host silence alert closes that gap. See
          docs/wiki/services/lgtm-stack.md "Alloy holds stale TCP
          connections across vhost migrations".
        '';
        example = lib.literalExpression ''
          {
            tower = { window = "5m"; forDuration = "1m"; };
            doc2 = {};  # use defaults
          }
        '';
      };
    };

    mimirWriteStallAlert = {
      enable = lib.mkEnableOption "Alert when Mimir stops writing its bucket index" // {default = true;};

      stalenessSeconds = lib.mkOption {
        type = lib.types.int;
        default = 3600;
        description = ''
          Fire when the bucket index has not been written for this long. 3600
          matches Mimir's own `-blocks-storage.bucket-store.bucket-index
          .max-stale-period`, i.e. the point at which it starts rejecting
          long-range queries — so the alert fires exactly when the failure
          becomes user-visible, not before.

          Requires the LGTM host to scrape Mimir's own /metrics; see
          `homelab.loki.extraScrapeTargets` on that host. Without it this rule
          sits on no data forever and quietly protects nothing.
        '';
      };
    };

    fanStallAlert = {
      enable = lib.mkEnableOption "Alert when a named fan stops turning" // {default = true;};

      forDuration = lib.mkOption {
        type = lib.types.str;
        default = "5m";
        description = ''
          How long the fan must read below its threshold before firing. 5m
          rides through a missed scrape or a brief PWM dip without pinging,
          and costs nothing in practice: a CPU throttles itself long before a
          stalled fan becomes dangerous, so the alert is about noticing at
          all rather than reacting within seconds.
        '';
      };

      fans = lib.mkOption {
        default = [];
        description = ''
          Fans that are expected to be turning. Explicit rather than a blanket
          `node_hwmon_fan_rpm == 0` because unpopulated headers and zero-RPM
          idle GPU fans read zero forever — a blanket rule pages constantly
          and gets muted.

          Find the labels with:
            curl -s localhost:9100/metrics | grep node_hwmon_fan_rpm
        '';
        example = lib.literalExpression ''
          [
            {
              host = "epimetheus";
              chip = "platform_it87_2624";
              sensor = "fan1";
              label = "CPU fan";
            }
          ]
        '';
        type = lib.types.listOf (lib.types.submodule {
          options = {
            host = lib.mkOption {
              type = lib.types.str;
              description = "Value of the `host` label in node_exporter metrics.";
            };
            chip = lib.mkOption {
              type = lib.types.str;
              description = ''
                Value of the `chip` label, e.g. `platform_it87_2624`. The
                numeric suffix is the Super I/O EC base address in decimal
                (2624 = 0x0a40), so it is stable across reboots.
              '';
            };
            sensor = lib.mkOption {
              type = lib.types.str;
              description = "Value of the `sensor` label, e.g. `fan1`.";
            };
            label = lib.mkOption {
              type = lib.types.str;
              default = "fan";
              description = "Human name used in the alert title and body, e.g. \"CPU fan\".";
            };
            minRpm = lib.mkOption {
              type = lib.types.int;
              default = 100;
              description = ''
                Fire when RPM drops below this. 100 is comfortably under any
                real fan's minimum while staying clear of a stopped fan's 0.
              '';
            };
          };
        });
      };
    };

    diskPressureAlert = {
      enable = lib.mkEnableOption "Alert when any filesystem crosses a usage threshold" // {default = true;};

      thresholdPercent = lib.mkOption {
        type = lib.types.int;
        default = 95;
        description = ''
          Fire when filesystem usage (1 - avail/size) exceeds this many
          percent. 95% avoids paging on intentionally full large storage while
          retaining a sustained warning before a filesystem reaches 100%.
        '';
      };

      forDuration = lib.mkOption {
        type = lib.types.str;
        default = "15m";
        description = ''
          How long the threshold must be exceeded before firing. 15m rides
          through nightly backup spikes and large transient writes; shorter
          values pager-bomb during kopia/borg snapshot churn.
        '';
      };

      fstypeExcludeRegex = lib.mkOption {
        type = lib.types.str;
        # Escape depth: this string is emitted into a PromQL string literal,
        # which uses Go-style escapes. `\.` is "unknown escape" — to land a
        # literal backslash inside the PromQL string we need `\\`, which
        # requires `\\\\` in Nix source. The regex engine then reads `\\.`
        # → literal `.`. Same chain as the ntopng dashboard escapes in
        # loki-server.nix vpnClientIPRegex.
        default = "tmpfs|devtmpfs|overlay|squashfs|fuse\\\\..*|nsfs|tracefs|debugfs|cgroup.*|proc|sysfs|configfs|autofs|mqueue|pstore|bpf|securityfs|ramfs|hugetlbfs";
        description = ''
          fstype label values to exclude from the disk-pressure query.
          Strips ephemeral/pseudo filesystems where "fullness" is either
          expected or meaningless.
        '';
      };

      mountpointExcludeRegex = lib.mkOption {
        type = lib.types.str;
        default = "/nix/store|/run(/.*)?|/proc(/.*)?|/sys(/.*)?|/dev(/.*)?|/snap(/.*)?|/var/lib/docker/.*|/var/lib/containers/.*|/var/lib/nspawn/.*|/var/lib/machines/.*";
        description = ''
          mountpoint label values to exclude from the disk-pressure query.
          Strips read-only Nix store views, ephemeral /run, and container/
          nspawn-internal overlays whose backing filesystem is alerted on
          via its real mountpoint.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions =
      [
        {
          assertion = config.homelab.services.loki.enable or false;
          message = ''
            homelab.services.alerting requires homelab.services.loki to be
            enabled on the same host — Grafana lives in the LGTM stack module
            and is the alerting engine.
          '';
        }
      ]
      ++ lib.mapAttrsToList (bname: _: {
        # Grafana rejects rule uids longer than 40 characters.
        assertion = lib.stringLength "homelab-unit-restart-${bname}" <= 40;
        message = "homelab.services.alerting.unitHealthAlert.restartBudgets.${bname}: name too long for a Grafana rule uid (max 19 characters).";
      })
      cfg.unitHealthAlert.restartBudgets;

    # Grafana reads provisioning files at startup. The contact-point YAML
    # is rendered into this directory by the prestart unit below, with the
    # Gotify token sed-substituted in (so the secret never hits the store).
    systemd = {
      tmpfiles.rules = [
        "d /var/lib/grafana-alerting 0750 grafana grafana - -"
      ];

      services = {
        grafana-alerting-prestart = {
          description = "Render Grafana contact-points YAML with Gotify token";
          wantedBy = ["multi-user.target"];
          # Order after sops so /run/secrets/gotify-alerting/token exists.
          # We read /run/secrets directly (not via EnvironmentFile=), so
          # sops-nix can't infer the ordering for us.
          after = ["sops-install-secrets.service"];
          wants = ["sops-install-secrets.service"];
          before = ["grafana.service"];
          requiredBy = ["grafana.service"];
          path = with pkgs; [coreutils gnused];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "grafana";
            Group = "grafana";
            NoNewPrivileges = true; # cat/sed token render; no setuid exec (#232)
          };
          script = ''
            set -euo pipefail
            token_file="/run/secrets/gotify-alerting/token"
            if [[ ! -r "$token_file" ]]; then
              echo "grafana-alerting: token file not readable: $token_file" >&2
              exit 1
            fi
            raw=$(cat "$token_file")
            token="''${raw#GOTIFY_TOKEN=}"
            token=$(printf '%s' "$token" | tr -d '\r\n')
            if [[ -z "$token" ]]; then
              echo "grafana-alerting: empty token after strip" >&2
              exit 1
            fi
            out="/var/lib/grafana-alerting/contactPoints.yaml"
            sed "s|__GOTIFY_TOKEN__|$token|" \
              ${contactPointsTemplate} > "$out"
            chmod 0640 "$out"
          '';
        };

        # Force grafana to restart whenever our prestart unit's derivation
        # changes (e.g. URL change, token-extraction logic change). Without
        # this, switch-to-configuration would update the prestart unit but
        # leave grafana running with the old contact-points file in memory.
        # See docs/wiki/nixos-service-modules.md "restartTriggers" for the
        # general pattern (originally for nspawn DB containers; same lesson
        # applies to any prestart-materialized config).
        grafana = {
          restartTriggers = [
            config.systemd.units."grafana-alerting-prestart.service".unit
          ];
          # #257 /mnt sandbox for grafana lives in loki-server.nix (which owns
          # services.grafana.dataDir) so the bind path stays co-located.
        };
      };
    };

    sops.secrets."gotify-alerting/token" = {
      sopsFile = cfg.gotifyTokenSopsFile;
      format = "dotenv";
      key = "GOTIFY_TOKEN";
      owner = "grafana";
      mode = "0400";
    };

    system.checks = [mimirExprCheck];

    services.grafana.provision.alerting = {
      contactPoints.path = "/var/lib/grafana-alerting/contactPoints.yaml";
      rules.settings = rules;
      policies.settings = policies;
    };
  };
}
