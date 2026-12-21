{
  self,
  lib,
  pkgs,
}: let
  # Lightweight text-based check: every service module declaring
  # `homelab.localProxy.hosts` must also declare
  # `homelab.monitoring.errorPatterns` (or an explicit empty list
  # with a justifying comment). Catches the omission introduced
  # in #253 — without an errorPatterns declaration the service's
  # real failure logs are invisible to alerting.
  errorPatternsCheck = pkgs.runCommand "errorPatterns-coverage" {} ''
    fail=0
    for f in ${../../modules/nixos/services}/*.nix; do
      base=$(basename "$f")
      if ${pkgs.gnugrep}/bin/grep -q "localProxy.hosts" "$f"; then
        if ! ${pkgs.gnugrep}/bin/grep -q "errorPatterns" "$f"; then
          echo "MISSING errorPatterns: $base declares localProxy.hosts but not homelab.monitoring.errorPatterns"
          fail=1
        fi
      fi
    done
    if [ $fail -ne 0 ]; then
      echo ""
      echo "Each module declaring localProxy.hosts must also declare"
      echo "homelab.monitoring.errorPatterns. Use \`errorPatterns = [];\`"
      echo "with a one-line justifying comment for services whose"
      echo "failure modes are genuinely covered by the Kuma HTTP"
      echo "monitor alone. See docs/wiki/nixos-service-modules.md"
      echo "\"Per-service errorPatterns\" section."
      exit 1
    fi
    echo "All service modules with localProxy.hosts declare errorPatterns."
    touch $out
  '';

  # All-interface bind audit (#232 Tier-3). A service that binds 0.0.0.0
  # is reachable, unauthenticated, by the WHOLE TAILNET — tailscale0 is a
  # trusted firewall interface (modules/nixos/services/tailscale), so an
  # all-interfaces bind sails past the localProxy nginx that's supposed to
  # front it (auth, rate-limit, ACL) and past any LAN-scoped firewalling.
  # Empirically verified 2026-06-19: doc2:8888/2283/3001 answered over the
  # tailnet IP. Default is 127.0.0.1 + homelab.localProxy.hosts. A
  # genuinely off-host endpoint (ingest, scrape target, fleet write root)
  # must carry a `BIND-ALL-INTERFACES-OK` marker comment saying why and how
  # exposure is otherwise scoped. The detector ignores comment lines (so a
  # comment that merely mentions 0.0.0.0 is fine) and CIDRs (…/0).
  hostBindAuditCheck = pkgs.runCommand "host-bind-audit" {} ''
    fail=0
    for f in $(${pkgs.findutils}/bin/find ${../../modules/nixos/services} -name '*.nix' | sort); do
      if ${pkgs.gnugrep}/bin/grep -vE '^[[:space:]]*#' "$f" \
           | ${pkgs.gnugrep}/bin/grep -oE '0\.0\.0\.0[^/]' >/dev/null 2>&1; then
        if ! ${pkgs.gnugrep}/bin/grep -q 'BIND-ALL-INTERFACES-OK' "$f"; then
          echo "UNJUSTIFIED all-interface bind: $(basename "$f")"
          fail=1
        fi
      fi
    done
    if [ $fail -ne 0 ]; then
      echo ""
      echo "A service module binds 0.0.0.0 (all interfaces). Because tailscale0"
      echo "is a trusted firewall interface, that exposes the service to the"
      echo "whole tailnet, unauthenticated, bypassing the localProxy nginx."
      echo "Fix: bind 127.0.0.1 and surface via homelab.localProxy.hosts."
      echo "If it genuinely must be reached off-host (ingest/scrape target,"
      echo "fleet write root), add a 'BIND-ALL-INTERFACES-OK' marker comment"
      echo "stating why and how exposure is scoped (firewall/auth)."
      echo "See docs/wiki/nixos-service-modules.md \"Host binding\" section."
      exit 1
    fi
    echo "All service-module 0.0.0.0 binds are justified (BIND-ALL-INTERFACES-OK)."
    touch $out
  '';

  # Per-unit NoNewPrivileges baseline (#232 host-hardening). NNP is a
  # PER-UNIT serviceConfig flag, so — unlike the centralized sysctl/sshd
  # baseline in base.nix — a brand-new service module silently skips it
  # unless something forces the decision. This check is that forcing
  # function: any module under modules/nixos/services/ that AUTHORS a unit
  # (an `ExecStart`/`script`/`preStart =` it owns) must either set
  # `NoNewPrivileges` (= true on every unit it can) or carry a
  # `# NNP-OK:` marker explaining why a unit legitimately needs to gain
  # privileges (e.g. tailscaled = privileged net daemon; OCI containers
  # already get no-new-privileges via homelab.podman hardenOptions; a unit
  # that activates the system / execs a setuid helper). File-level (like
  # the bind/network checks): catches the new unit that ships with no NNP
  # decision at all. lib/ + autoupdate/ infra units are out of scope (not
  # a growth surface); they carry markers for documentation only.
  unitHardeningAuditCheck = pkgs.runCommand "unit-hardening-audit" {} ''
    fail=0
    for f in $(${pkgs.findutils}/bin/find ${../../modules/nixos/services} -name '*.nix' | sort); do
      # Only units we AUTHOR (`ExecStart =`/`script =`). A bare
      # ExecStartPre/preStart usually just augments an UPSTREAM unit whose
      # serviceConfig (incl. NNP) we don't own — don't force a decision there.
      if ${pkgs.gnugrep}/bin/grep -vE '^[[:space:]]*#' "$f" \
           | ${pkgs.gnugrep}/bin/grep -qE '(ExecStart[[:space:]]*=|^[[:space:]]*script[[:space:]]*=)' ; then
        if ! ${pkgs.gnugrep}/bin/grep -q 'NoNewPrivileges' "$f" \
           && ! ${pkgs.gnugrep}/bin/grep -q 'NNP-OK' "$f"; then
          echo "unit without NoNewPrivileges decision: $(basename "$f")"
          fail=1
        fi
      fi
    done
    if [ $fail -ne 0 ]; then
      echo ""
      echo "A service module authors a systemd unit but makes no"
      echo "NoNewPrivileges decision. NNP is per-unit, so new units silently"
      echo "skip it as the fleet grows. Fix: set"
      echo "  serviceConfig.NoNewPrivileges = true;"
      echo "on every unit that doesn't legitimately need to gain privileges."
      echo "If a unit MUST (privileged daemon, system activation, setuid"
      echo "helper, or an OCI container hardened at the podman layer), add a"
      echo "'# NNP-OK: <reason>' marker comment. See"
      echo "docs/wiki/nixos-service-modules.md \"NoNewPrivileges\" section."
      exit 1
    fi
    echo "All unit-authoring service modules set NoNewPrivileges or are marked."
    touch $out
  '';

  # Per-service container network isolation (#232). Standalone OCI
  # containers must NOT share the default podman bridge (where every
  # container can L3-reach + DNS-resolve every other on 10.88.0.0/16, a
  # lateral-movement surface). The cure is structural: register the
  # container in `homelab.podman.containers`, which auto-assigns it a
  # dedicated `isolated-<name>` bridge (see modules/nixos/homelab/podman.nix)
  # AND gives it auto-update + autoheal. So every module that defines a
  # `virtualisation.oci-containers.containers` must either register it, or
  # carry a `CONTAINER-NETWORK-OK` marker documenting a deliberate bespoke
  # model (e.g. tailscale-share's shared-netns sidecars, hermes' single-
  # tenant VM). Catches a new container silently landing on the default bridge.
  containerNetworkAuditCheck = pkgs.runCommand "container-network-audit" {} ''
    fail=0
    for f in $(${pkgs.findutils}/bin/find ${../../modules/nixos/services} -name '*.nix' | sort); do
      if ${pkgs.gnugrep}/bin/grep -q 'oci-containers\.containers' "$f"; then
        if ! ${pkgs.gnugrep}/bin/grep -qE 'podman\.containers = \[' "$f" \
           && ! ${pkgs.gnugrep}/bin/grep -q 'CONTAINER-NETWORK-OK' "$f"; then
          echo "OCI container not isolated: $(basename "$f")"
          fail=1
        fi
      fi
    done
    if [ $fail -ne 0 ]; then
      echo ""
      echo "A module defines an OCI container that neither registers in"
      echo "homelab.podman.containers (which auto-assigns a dedicated"
      echo "isolated-<name> bridge + auto-update + autoheal) nor declares a"
      echo "bespoke network model. On the shared default podman bridge a"
      echo "compromised container can L3-pivot to every sibling. Fix: add the"
      echo "container to homelab.podman.containers. If it genuinely needs a"
      echo "custom network model, add a 'CONTAINER-NETWORK-OK' marker comment"
      echo "explaining it. See docs/wiki/nixos-service-modules.md \"Host binding\""
      echo "/ Podman section."
      exit 1
    fi
    echo "All OCI-container modules are registered (auto-isolated) or marked."
    touch $out
  '';

  # No OCI container may reach host root or host UID 1000 / abl030 (#140,
  # forgejo#2). Evaluates every NixOS host's real container definitions, so a
  # new container fails `nix flake check` unless it either:
  #   - has a homelab.podman.userns remap (container root -> high host range;
  #     passing UID 1000 through is refused), or
  #   - runs under an explicit non-root, non-1000 user (`user` or --user), or
  #   - is listed in homelab.podman.rootAllowed with a reason.
  # LXC hosts (boot.isContainer) are skipped: their container root is already
  # an unprivileged ID on the hypervisor. See docs/wiki/nixos-service-modules.md
  # "No container ever runs as host UID 1000".
  containerRootAuditCheck = let
    userOf = ctr: let
      opts = ctr.extraOptions;
      eqForm = lib.findFirst (o: lib.hasPrefix "--user=" o) null opts;
      idx = lib.lists.findFirstIndex (o: o == "--user" || o == "-u") null opts;
    in
      if ctr.user != null
      then ctr.user
      else if eqForm != null
      then lib.removePrefix "--user=" eqForm
      else if idx != null && idx + 1 < lib.length opts
      then lib.elemAt opts (idx + 1)
      else null;
    badUser = u: let
      uid = lib.head (lib.splitString ":" u);
    in
      lib.elem uid ["0" "root" "1000" "abl030"];
    hostViolations = host: c: let
      cfg = c.config;
      userns = cfg.homelab.podman.userns or {};
      allowed = cfg.homelab.podman.rootAllowed or {};
      check = name: ctr: let
        u = userOf ctr;
      in
        if allowed ? ${name}
        then []
        else if userns ? ${name}
        then lib.optional (lib.elem 1000 userns.${name}.uids) "${host}/${name}: userns passes host UID 1000 through"
        else if u == null
        then ["${host}/${name}: runs as the image's default user (usually root) with no userns remap"]
        else lib.optional (badUser u) "${host}/${name}: --user ${u} is root or host UID 1000";
    in
      if cfg.boot.isContainer
      then []
      else lib.concatLists (lib.mapAttrsToList check cfg.virtualisation.oci-containers.containers);
    violations = lib.concatLists (lib.mapAttrsToList hostViolations self.nixosConfigurations);
    skipped = lib.attrNames (lib.filterAttrs (_: c: c.config.boot.isContainer) self.nixosConfigurations);
    report = pkgs.writeText "container-root-violations" (lib.concatStringsSep "\n" violations);
  in
    pkgs.runCommand "container-root-audit" {} ''
      if [ -s ${report} ]; then
        cat ${report}
        echo ""
        echo "These OCI containers could run as host root or host UID 1000"
        echo "(abl030, passwordless sudo). Fix one of:"
        echo "  - homelab.podman.userns.<name> = { base = <unused 65536-ID range>; ... };"
        echo "    (pass the app's PUID/GIDs through with uids/gids if it drops to one)"
        echo "  - user = \"<dedicated non-root uid>:<gid>\";  for images that honour it"
        echo "  - homelab.podman.rootAllowed.<name> = \"<reason>\";  last resort"
        echo "See docs/wiki/nixos-service-modules.md \"No container ever runs as host UID 1000\"."
        exit 1
      fi
      echo "No OCI container can reach host root or UID 1000 (LXC hosts skipped: ${lib.concatStringsSep ", " skipped})."
      touch $out
    '';

  # Least-privilege sops invariant (#234): every secret under
  # secrets/hosts/<H>/ must be encrypted to EXACTLY {that host's age key,
  # editor, break-glass} — never a sibling host key. Grep over the
  # plaintext age-recipient stanzas (works for dotenv/yaml/binary alike;
  # no decryption needed). Catches a re-key that strands a host (missing
  # own key) or leaks a host-dir secret to a sibling. The recipient↔host
  # map below mirrors secrets/.sops.yaml.
  sopsRecipientScopeCheck = pkgs.runCommand "sops-recipient-scope" {} ''
    grep=${pkgs.gnugrep}/bin/grep
    # Post-quantum (age1pq1, ML-KEM-768+X25519) recipients — see
    # docs/wiki/infrastructure/post-quantum-crypto-migration.md
    ed=age1pq1pfqjzw0r5k942422ndu3qzj23xpvnjxgfev7ss7r8xgzy4y0jr5v54qvvf03c3mras92cseraswy35d2gx64vlj0xamx64mjvhnf5g2jj030zlc5ppagzy98x5jkehj9tsjcchp352y9hjxvv8z356enjtcg8pykdymn0dd2fqvzl9vuy5wv2g8pkjx2l9sdd46z4efx236s5hed6qq8uxqmm7vexl2nkxwswqayv22caykwuxx8cf39td8s0xevkzuk30y06uss5jntv0gsqy8xzza562s0klcpzd3kx4mmkdjt72mqsr9lyesrexqsngxlcjh5u3my3afx65uet68sctvwgmpy0daderpel3ctwjk88hsesh9zuk36lxx838wyxxzqq3h3pf9zxs62t3cd334ya8yzwg88sdna59fy32yywsa5tg9cjrlwgqcnz4p0wupepcfcupmrjuznhrpgf9ddwcjkn6a27dy2zdfvcdyp5uc9q2juhupfvcs6n59ehzz7pp9sdqak464julqknaqfznw439u03sre9pzz04dexjvtv7agrfmstmqt6eeesskz3n9mrsgrqepdfku7269jnc5t86kyenwevghk48zu4g7zmu58ke06ptm4c8rcz25w9mzjtsjyhfauzk82ux2yrqjc8attk3lyzzq0098eys4a825trrvy5unqx3z55ertwmr8hvuvpwjjcc4834k2xs5wag6hddzh4uz3p3cfrf23xvl0apu3642u56pmgchnjrh6zwsj6f53zc26mmufswzc8nj0ttr9twc8wqn6jsqrfuu4c8x2kaydxu8jydxxeuvj899xnp52g09ntd0jv7tc60s2grd4q4fd5z85xydw82224luh0p794jrtqh05c93tt4q6jzg97k46zhpktsp58weqwvgktezedhfsyysfvntt0rzhtazq8ypnj2rgytlxy2he2zl3yffkzypk7xxv43hspqmsc7ku9ew08r23p39n2s0evhqch3daw2xtfc7ty049r0sjnvqk7z2gwp6l0cuyevwn5tqhcqy5jv7ecavmhv3y70y3kul4ynsjkz9yswt4q5kfjrg4pzfgy855umqyd7kfv6kfkf86dk0lvsmlskvk3jcuzfgsmnt3x50qnxs7jga6d8qq6fzkdrwu056kywlw5phvaymwtr363vhus4pgsk9wffpyrv9f2mfmnjr8t3nqd2xhccrccwyxy7tyvqzn2njdyhwcezcznmrdr97t48nz20mx24sqs37lpavgdup4h3f49s3ck26ke94j632v74ghvlavhwhcc49ay2fpuuvtvx53hszvshhk4vy80jzfyqmsrmputsvremjwnp935pausdxpw0wzgyfccsv9w7945fkxxefyvjq6fuf45c7nhxk6urxf4we9mvegc9y9q3pkfvwkva52csxwy8y6ghptefm9cmfj89nwcde2e22gq8crey6w2amwejqr0qsxpfg40f3vf00hka3p3rxdhgd39h2gv95jslxlpqn8rf2nppq46zvmd9l4kgvs207vgyjqdfqugnczevy4px6r58qhv0zz4vu6rh3eprkkx9jysnafkxqddpatu3axzz6qyk9lf0khqvtmfs7q3mrkflyj8e83q0luvjzd379jhfcefxfcdfry3xpzsxjlvdzur94p86nxnfhkc86mmw5e9pehfag8tdsrcs5rk32lwgmg6j3ey33jzkv6zlfzkdzfrx756sq087x2w87cnupd56ug2y6sq3m3nepg2u6893xmd8y4jdqcu2aj0wscy2nhn6300ywwkvjl5g34e0u20n2fy3qjp7qa0aczq6pf5ws7fx4zzfqqky26rq72zkydv8qkqkd73l0rnugwf3nkcehmy0rpqstyxujywja8snfun5eyyqt77jta
    bg=age1pq1wcf4hg6cxjz4c6vwq694f9pll45pul0hpsyqygytqesrsjrukh4h6e9ykq3gq6zmyq9uz09t0qjy6zfnk3xpkatl7gp3mguxh0fnjdt28rztzjcesqv54qkf8l66vany8khzrtrcepl693t833cs7cz63fzdza2xczsxqztnaldjg0res75cs6x50jmn9schtzztw6usrkw2g5u0xmy9ajrz7t9nq2myxn5kju5uxsv4jymmj7cxtmg8v2vpfwuhs3zw55fa8dvxsvsevdtktsqt5zclj6nrg36g0ssekl5cdymfp262ygeku9shh2tkd6f4wnscx64f5yj3nm6sgthejje4qehmstpqxgycjhr36exvgu5p3phgqa9t4effemsh6us98xmfyghy74fhsd6f5cgkpg0h5q8y8r7mzzje4l98f2djn3kfn9jzy7z0tgfeeem6k479zvyysudyqemvs4qnkdygmp3v02ws3zdt20exxumdypdsp73g9dv2jt7jrgm5sgpkc6gvyyqxu9nf8dt4wq9glzugja2l6ypm84g5wzk5zyen62nepc9pnmm2mv4f4klqshxfvacqu56yv3cz7c7xv99sh068hwtdxyf8daf3fez6vyz256g4qadh34mmdqr39238h2jjs96eww0mrdvqugjsd0cx99vudym8zc2zvwjp8dvkwm7c80ztgf04c6qzsq7smj422qe5n9y833gjtvn55gggvjdkwafqn3cu2x2qy7tglxr2x2z3memk0z5g0gft8yff4k4vmkjeh8yggej2yz2khf5jl2fr279ewuqrf5d58quqldnd3wn58e4vuyn5erdfh9a48psju99h8eqm5w95426652r5q4u965p84fdfucyjhnjwed6xyjz945vr5s5r6zau4spcjw7s7zttf3623vyr2sx6eemp4f76npz5yjfqcnvv8mlhghu3qljtwfv2lg5pc6ze2vg2j356hdzjyexjzt956xdc6tjv9mrvyqmqcmyvpsc6ek39e2u2gnyred5te3yptyjdjnr24wvu2ec45hg42vlsndn6e6s45dmqyewdztrsuk8wx23vuxrpl2yfz7nntw7qvc8vdu68xr2yyargvtvljyy802usffy3kp4nf0q5d0ljhrl06pa0r3e225rsht4uy65mfqx4ykevmy4aghwp5wd99t4c5vxj02aystr2t7r2twmrjc7ygew0rdrz6pglknrv85avdlap0qa7j2ke5fnzm696u8ruf9k70f9fxdpmv3us6lzv9yc4w4hpj7scs4p44gemn2t3fmksjyyjtvafgwuleg9qe6727dw33ljcv6wh42jexer9lj7x4kwzd2rzv6ecav9rf6px4ayc6jzcjgrepwj4wdfs8xq9syfyfy29jegqrw55we3mrnxf3w5emmgqwag0dgk6rwlc2ak0p3wq8c32kwt2xt5vhs2g0gz6zmt8hnjf8zreypc7mjpvja6gd6dec3zxt5228j8tgc5geku5alc2jwlzfjx82vu2mx57ak2etqqmuu65x6lfkg0a66ul8ygjw0u9sxlhx5gtq5egxyphuxr54a2cuywn4hvzqf2eesnaeeap4mmj45ce0wcprtftfsh8r3vzqvuxggd98wu057q66hq2qpjj2r3cvp9fthss2hkuq3e8pczsqrkxm0ah08ruyhzv4ydwdk4q7yxxn33uvwn98qkazqv40j43vngmzz6586m2ksc5jy46pak8s8a4jn09capyfptet96jgkuey8ne2wtm25945p4qgxshydmvg7j2fcv6qazvxhcydvp7g5x9e623n3upy0nar5p2jazcy5sdc73n7sgxz4mfzzmrxrtpjeefrns6daj54j2cwwxg3yysfndxs3hu4arg7e5r5z43yj50q5mkx5ttzfl5
    doc1=age1pq10r46ne0s94q7qxj2vu64dspqdmfnfr2t4t7khgkjmgf6agufx8k8l4gsnzfwrj32x4u6e4jds3cshjkcsc6wchjgjpa8gv399kkxgl6rwewqf2lwywm9xk5mr0nqr85kyjja92duryr3csf2z229xynnrue0w0w7wmykuhpe5estadgxrux5spky5v703zvc4wuvm56ts78mh28a59m62qqvdgj5hfqz3v2lvdk8k2f3ycfu42sez5m9yzp9sqj6hwlly6zvsnqyfdsrc06phnjut3792kmrpys6up8en4hz4n5egfufzvmr6kp2se6p8amre2vm025cuy6k0q5n8g0sfw9rnytg4zv294phal5rqq9jgstyntjuk5mkmyjxcp425pc8rnw4fv882d959jcgwjr9mqm9rmrzd2xys30n3evfa6ue8xe5qvelcpgfx7nvuwezhat2unrsd07rgh2qfwk0dxrze9gtkx55rnhw8d9r73r6sdvtcnsy472m53m2pprgx45rmjjwrz9eegc3svc63qtpzpsl7s522zz336fqkfaxnduvtdhwtzsn0eek4pnr0grug9eygatk2kj9amrpnjvsv5dcq96g7whppkpq8me2ahue9lgehy2fmfz0asm2srrg58qhf39jjdg7fqrynxxfaz9fss052wyrp84shzh9l3yvsjufjzhr5sqh3zjng70e0v3qclf2kppuv2etywgj8ymtzjt6nugjc0jgysvlgtpqze3ny59p5kzjl9mzsc2gwe44594wh9q0j0pkp3amvqelp8adetxslx40n72yxmsyrf6medfsypyxsvn76jr440ttrry3nfeyc9va5trncnrhfkfjvgeynj3fvzzljy3ey93nqr2q8kryrf6v7s4d0vd8qq9z5kytd6ry0g00sjksd9sfyaxrv5dtend3n9cmkdkjdenmfcy428kv8c20yhz67e5z4zfchj3yw0zn33e3se5yd2w7ww63vljfjstp9evnhp94h2n309sdake2ma2htg875388sfdv67e72r5z72vmg59u8dfsvavqsat3w8smjzjexjsfvensguct9kzvplnzvvvtzrxsy4jz8ymwqj7vjdt8m2nj40gz0rfgcx59za3cndt4k0wcelz8xy2lcwu3p6sg3ax22untcpj6xexrgwuhvvd8actnurqqsyy3edmth0y05sdgxgf4crc5rmlnrsspqyrw92gcpep856nt39euy9yesxpug4cywsjyz0z2jggtntl067r6us9ahku64nrzqd5zkll45y3xzpyfv925pp9mzq5yga8yv6qwmzq4nx552uycf25p2varhymky7xtk6kyyq7e3jpdvh62zxrujddhj0yvwxx3pd2dd06ny9kc3sxtgkzh0mf68gp8qyetysdlm6efzlpne6s4tar5fswra9y2uaun6mnxcyw9yp28f2hwyerhmwg4mnj4svsmkjl0v5qla2hehzz99rc6ad554cckk0kmcyywhc46zhfm94yptjvegpmt579rnapmz5a582a5hgvjhrpha9tzkpzv46k980l4xmst5mjlfnx9lae0xegvu0v3rml89y4tw7eneyaa5kdp48d3zcmhdy2esjgn5j52qtd2pmugzknk2x3n0zl349yehvtgcnuqjfxdhssupyng9c354364t95q068uhzsqnsq59vq7pgcr24er5wrzyls8wdqcd9yayd299c79gkfxdy06q4pclv3gwrdnf3lg8wzaqd974yvccj92qn5cw6tyg0a65gcmldmyrvc0mpm5snmudvd8vmnm229y9jns8v3rmzf62nep3v9j68dclnqqn27smd00jacnrrg04pgntarrrqwx22s30ys9a9ewck0w8cg4m45rsp8jj267ysrv94f3qfc48s2m9hq6
    doc2=age1pq18c5z6u83rhuehjca2wzu86r489cvumyst5xuzv3jz278jwk9efyunykpeugajy494ps00mxxvy5zq6lthl8hx3sa6jjg462k8nr3x5g5rdhk3v7gvvxz38zftq6ukmhq9yls2mvfmzxs34dmvh2tj5rc2jt9hf44uaeyl9sqfhfm3rdg9q0s4zpw63wjne6z2w38xwjejf28nr6ftf2wfe64w7dtqmf8erndh9tzxcmw6e6rpmerzq3q0rv0tpx7a0qts53pactkphhe3eteqnkc92ksdl9nuex22vfu8hgxzlc7c6an2vdnshexm0hhrrz0nvj7499x36a6c84qa9xrzt9ctxc6j7hecvkzvnzt2elmpds8gjjqjdxmygqmhnc5hf2v3rjswqu7s962552jfen2q7h5rw9fssysz9vwtuqq4mez6a2fcpcyf2kdjk36d6n2ykrq48pe42cafdf3m23rdzj4v3ftcqmqr0d35hhjpjlr7p6ly8quxdsmf028zcxewg6tkryhlryppje2ykd2kaghas430gz3tqeprt4j8hqzn9nzpdsh8ugevh3fgg7r3ymg4rqa8q8t73znfhqe3rtpfqevsw4y5d0cw7rh24kf9gh6rpf6kxu0agzt0mr9l4fjw3ykvu30nskucqxwxsdgu8yn5fr2pz5ncj2acd857z5r4y3cc3z2v5wpv9v7ujvkusm9sl263v79kcp7epk0djvg6q9qjatr4d3sxsr4nwv23r9e60r6dn56klx34exrs3w7gjkuwkqutjxp4x8gv7z7y4qz02p9x4n4q535p23tkzt0tv2pu3njkx65rnz2gcyuc6y7y982s2gr539ztug9920xwjdlj0hky37fn5s7fpnzjlrksa7fp3nut35u3gmdjvjjfh2z97knwka0ytz73s6xp2c9lggxqka7svd02x046478kek2zxx8kw37gkyz9v4hwa5udrdgmxwje4kfe98z83ea7ggxs3qjhttrv93cn9z2j9w0k5e9mz9pxtgkfgumzt8fn2t4835u70g37h5vte0lzwj25526nyqdx9uugcmextf9xk8jjwzs8kuz7jzg4xaj52af0tjkjfdxts7qsjdtyyuts3075zee3fmr6ufux45qvmn9pw7yg70q0pw9ujdjqjvx8e7urwn5hd29vs4uyr9fgspsad2fhhj7zm8tc43akjv0mav6p34gkqfzdyn0wqdh3cvsj2j2x5qsv2tkyt6gksqzck5f35f5f5qq3sz04273yfnjf9eh3rp8ggu6zq00q5kdxs9lfgxqh9d5ver9hx43v585m9y9fd5qmmcscjlnpucpy5749pyen5juyps5yszk439qyzqdr2wwxmrn7jvy9f6rfgg4scyny69pqz2uf5uyzucp3kzf5jk9su8sp3m2k0zy2e0jx2ffslr5g78zcq2yewvma5u9p253hts7vj6jxf5n4p56yldrymvnrnyu7a4l0gjhdp79y5xgwk8m9naem92vrqy5n8urjyu80r7dhxllrpd446awugjucdmn8sqlw34a49yx2tpzkzv24qwz4rtnfg7nzv2qaucscceysysndkysw226ly3ag5v9muj97ed8ecgvgmm420x7dfw0dfptzvnxw583caw509sfd9aedjfculkxkzdljmvs7drsdytp66aymhrewft95f0pkdgswjt7try5xu9nx2xrzrqqqqwzs9ckny9p8cgxdha0jy0lqcj7lrqtdy34h2nn9llr9du2t0qkye4cutd3v8gmkkgnck6sdx4gtjzmszdmjutc5qs23ngex45djwygptx78dgtu053zzltzm5tt6unujsdyzczapwktg2gsmc70lvvam6fwk9w536vnaweskaker693r8z7ux0kuwuv3qu0ceu90fvfywpwww9
    igpu=age1pq1a9n8pasvjdxuj79z3zeghfvcw26zasdxrsze8syv00xu2mrjyrdgl3e3803lymku6jhrwvnq4yxt05zk3vxve9p55djhf8xq9cuvu0mzpaxl28vdqvjahdar3ljn92drtafh5cpms3vprvy50z7gnc28yeqrz9s8ljug49fd8cwrry64wv96jfan03jvljvr6ukg93kxrxrrj5464fzz654lufpgcyv49zfvxy47wxtsa39eyx2x6snmwpveqpdju63hyl9a72ry5ez4etmcrv7aupuqf29mwdnta0vusq5hx3asyyjnqxcpsnvqz8pyng4mpps87j06fq2t8gnnrph2ejlgsuhyzxrv9dmh96rc53q9v6xxx9khva0r94qh7xfqx7cpt0a5qy89x904j3jsldaf94yfkvdyc67su22akecz93meu5ur8fsgzjqz03cs246vaf3jg9cpk0grdwjaxuzga8qzw6ru673c3ly9wuhe896g3c5c8wyv8gcnfhmpf2zzudazxdt6yj7xcact3za3q369q4t4l746ad4psaqhqzweqjd8wqdfzc58wn6hn26zx4ncpt4ec6x8uw9ltdu2a6d698wngy0wdf36yg68ypfnv666d9klgxggyw5anu4wsm49e5yyd0dlwnzrsqlqupj802efksr53cqxwe6cz4n4svnl7xzzuqx6h0gayzwzypds574mvq34tfw5fh86ff396s0kmfc3jct8wyce074dj24lzws76nzwttjk6u949lq626p4u728qccltyxg9gtvt3uks6razca729g6mudkles6z8gvhnny6zna7kszn7sta0sqtr769nwa3xklc4436aapqak30wws900j4dzqh4xfv6c8hhxesff343u6tnrze9u05f7flkhgeszqfgxqs5cvtzewakpqwcc48hpy57n55wtezawfqvrj8ln4r9rwwvw0mw9um4m44k4mtq0yel5csvvnyyavu0x8demjpdar558swwp277cquktxc4d8fk2ngvv2tqm0ksmkjtqy49fzs3lgpl7jkj0vyw5scyys8zve94txnue2cc67m2e5y44s03kqyxeyk0fyg9mn38x5t995shatkjjyfsplglgsy55u08zetsqj488fxvu7dtrdjcg87pxg6x9x4mk8wyq42mluksg5ua65wpcpn5nt8cgcg8xdj7pp7k52enrnhect5muwsjdvds8mgduy9k3u2gpr8eam3jetl36zms3va6mtz3ppep9njz3npzfkl9eulcsgmump366dgm8nzkh2h9mns3t37pu8wtt8y7pwuzp2mxe5rksqgpa2rq8vq7gfugnxtgrm0439na8q45h6kxaslwh5ddg3zum32rrx2gntks8kk4yen7wdmgazqr2tc85hv8fqw73ym8yx43zuzqhectalguuz6ajkfqgaq2thjqf6q07zz632xjd34dfls4jyxmhg03zs9wel9wtav3d232fnj85fcy6ujpun0wy3c4pn57z9s5h9g4me9p3smxy5jqmutfnz69k2n8qk22xyxvx2w4e5xdc4g0n99nvjcthjtqt4vwqqk2jch7vczn2a2neqzn8vc6z7gjas5gat25rgqj708xn8sj4um4ucnvcf4vkk8xx6we3kzfe8gcpc33t8jn2m9nka6rx8tzs2qetck84npudaqnldd2rjn56cyv4v8kf99zfws3r324hddewy3f3vp4eqtqu00f492yl2563u8kk9gx4vxan9je8uhyzr3amtdrc88zfywdd3qwwxpj875agczy6jmd8c46y65r8h256hvzy3sn7s6larce4lg7jexu7784vf2mmdtlmux5swpr7ty6f6aezm8wllyk4zawut6y2pu4zvdw68h8eyzn5ae29smlkkmd309623pupfl442
    epi=age1pq1dqn8xyled8ggkdac4yyzj7cqu4dnyzz80udvkflwnwz98a3tyz7zymykhc96v9e67kvgjxjrankx3suekqx0t2mvgzxrm3f5azty3f0pf9ajyfa8gcr05qfxam956mm98j0tw8hkwjzdfu6jh3uq53eh4jskfsdgw20h94nqu8d5lhpq9e95q65gw4xq0pe0rsuewwue42cg4fqdrqg9mzmzvspkw9kg8nslnsqt8jfk5j262mm4ujftgmgdepjdv59j9j4u0xds2ddnxdsys2688gm9wq6xzfapkkw2np83cydg9jzpg7ccg3qv8v3gysqygazkk2pvtc3r0cusy3ntsnvwka5fsx0tca6twrj8y573zkcu2ca0kfjnvhqrzhz9sv25shg9rr0mqe20qymutwugg6smx4lnwz864fg62zcv8vw834gfdu0vxteaaw4y0a2n65kx0ssn2cdegl0z8svdr7ejexfk966rjuhp2qmqtdv4y5tk8q2chl0v9ktmdr6c8fqsgg3e39zrdypgp706x8s0ux44duz736jg4xe5suuggr2x6ju53y9x9tashwcjp4hj5vqwcgcpu4tsguxvnq0ekqwmcxlgedgx7cf2pnd3esfu4xjuscpskjtcm7jk53pn2d3qt3hwedyyhz0l5ayryru986qyz6r8kgw0mw22cly6fxtxj5dk5t4828c283j9cczv4565fzxvs3fky6r7c9kphly49fmnvw8krk365r5r0sppu6qamtpfz3h5p5sns8kqxcelsftazzjjdez222dynvuyx5n8x4xp9r7rsdzz59zx9n3emqekmny73dm3v84z059h4q4ukfsfj623l37g7alrzuk3pw6zka3rtjskdrnmnk8vpz2jqsyahzt5uu5fxz293p0cpxrqt8hyp282msrd4kp2v0q4pt9zxhhnxcmv7udafhqkc0seshy2pw5csdt9wacxdlr4vl598ujsfjgwuq400zp6mufvcd5kyyuctqqzrzwsm5w889ncwleh2a90k5ctyynu76yq4lv2kazfgtr9q23nhj66d6vu9tmhzwup40wpf8lfs4ngvsg5dqynkac3v2d9v7jn5q0hzxma4c52kg5j40nwwp8f9gll8rrthdserfwuyll94vegsymg99wpqdrrgffsd7xy5g9sjvf8jz2xu5m5nxcpxecn9xnhvajr8wwtafwg6626se7t42yuz3rlpmp8jzyjjn6n4pftw5tvka9894p253pprtz2d2mu2paut34a88x8gh4y46nkr8eh22k9xs45t344mnk8xe09472xy0yfrv0gpu23lwa8ttgr97k0ntcn9p7z3pg9gquh78ck3z9dk47vnqqj09fuzty85j9y4r48v02s9xuylc5auajvr6lxsvrnf2wdzscxqpcl6g6s9pk9nfaf4pyg829h0ct7jndr8e8jqm0tkthtxyd62ffcfkqh7lsn85e538xgx36z0ku48pjue246wm0svr37aw8k8z5nqq9x27jmyghhvzjf2s3zypjcgn4eczk5kl4t2hkqycc32uu86q2mq0xpzkettjeddpmsj4nu7e3tj8phjf623t0yhpe0dgwyc4axcq939ku2xy5znp2jfj6muwpur5rrxve60ype7fn70nprs8w9tgrn3tc2krjs6yfw6km3lf6jssutrer3prs63stuest7c84ge6hs4r5w088fnge6cs3ysqat3py2htnj5as90fpzmazlspneg3jjngjtg8zp0sw2ssyr4amn0y5u3pdvyqx26kpzpuny4lc57rt3vrtzjwz4tz0cqaenv73rpwra9w6gyd2mmmhdjuqgswy6q67zt7249vdnmyq7jlf0za85cllgx237h990dks2xnegz47xhqyhtm48u8x92k5el4nlrc23pvyu
    fw=age1pq1xzqpcmk68wmyfsqlc8p7xxc2xz4fu4qmprz72aj26puzg57z5rjzyjs4rq6z5nsek2x24fu9esxpr6u2jlsss2kzj5u99xycnxyryymu9f5c53tdyzryj2t44qtyu38vsf5rfxgnxfdelvf09ymjn3kkcpzzcmfnz78na735jfs3cfdgj5x889xtvsjrfyglgpv3xwv4crzly4vpuk9k2pegqn4ffsth4pyhpz49pdj7wcag6l6rzx848x9wckkneskjj8ptrl7q7xlhzljfg4u2cr859a69eu7zu2jrvt74n9yk7qw7cfv3gljhwfsknj0nxzekjjymzkalydrzh9etdm6hh0nay6h6nxtdj4egxmucwj4sfrkfw7ga8a6gqympy8w4n967jf3ef98nl3zjwnn6zj9tvek3n84m7zufck6v60zja94mjxu40v0c3d4vgu37zvythgntv5t0xk4zqfw7p3dsdjqggf3cphs938n4uz42suua272888a9y2k8st7lavk79tx0r6dvan46909gv4k5spcqrfz0tnnt97sx9mx23nc392n8rkr433y35jzpph9hgrut4xkwlceul7qs508kk4xfqcpfvr8vn5jkekzt624r3yneqpflfzlhsd38trj84hkx92p4rtnfcvsnlar0e8aqlgtv0yn303huk4q03226lrmznylg0y64ydhmkxxyxpn08kyvykeksnjjpj66uzfepw4vytfvh2gzcaza555vxqfyzprr98re23q2h2kwc6c34v5n3ue63pvruaeuku5hw04e4ydrw4svcqcyh8d5y0umy2d3y3avqu94p2wyanwejmx52fsvu692v7uygn5rz7a885m58d574vw4k4yn7wf89n89k3dwjamn90z077p6gm9fxy3qcepw0pxcaz6zgsz6k3qt54cjwyj9qcukeg7u8wftrjantc59cdzvps9pryceak6xneeeys0x4wa3p0339przwyshvdr2lr53wga5nvvrlqu85knxff2fcatry76nzwskwxde6s9ll665nmqqdex2gkqf6f9zuus9jw3mr709hv93wef8q2thw5sv09sjaanfdgg5z7u4g290lfzqgafelkv6tvdve0yhyqe0lvz8sc5xr665jcpz8zmjq92yx690z8mpea962dn524duaf36y6mdyw49z9ryq44qs48qxq0f6vrpz0yqlruty5kjk27dymr6sezdnjjvzv4tq6atwcctw7zpt93dayegl4fjew4n2ckjyfdntvd7s3mzvrdj39rxnsyg0j4ld65hz8trpvdnr8hw2nlfykmzrcmhaq652pfksg4gpwhccygsrwpp6mxzrhj3dugux552z9zh9xv8rtqpvv694ctlccat6vu7qu2dk69h8uafyut7zr303g6alm9gh2a90rhye6fqpqt6c2sg49ewf8nga4qfjsu4zc4arxlu4fprmhqc9fk6w39w5wa93pupdpuwjer5l0vqrw5r57r25ph2sctvn3zu8sk83yjadq6mgag5lee8yenywp6fg0mve940yuc48sqdqlzrqq9s039hxyrwpgsxwv2ea4ttgme3s8nwvv8hnzrwa56axutcd06t2kjajdgfcf8whf79p03402mspqvwges4q52xj9649tfrrdssh2z23xedypps9wz57fvmtd28z44f09wqjhxug9enq0v47anqtkdztqf2q23xkusze34mqnekdfs893k7skdrvete47nstvhz35cu9xux42mcerp0yceupuk2sdpnzj9zx3th5stzmqph0p2nywckyeycnj9eedqx6nj6fljdqlnzelp49n2phcxcnenca6pcmdgcqaxud7cqzm7uglsa6df4mt6hkwkwf9qrrug6m7xvsw3pppcs2z84gkfthrqf2sjsngxe
    wsl=age1pq180z6gcurkaq433xc5eehnxeeuuauadg9s0uyx8n4m0rhex7fdew2jegfqjm0w7669wtz58psq6e96wgptl89v6sh80y4se3lje3939ghjgk6j8t9trr875jt44rnm5x5detjzgzuwq0j74s8pjrtl58yxp5wczl8v5j4qmp82469r0fpsfkw5csp75h0phrrtyp5tveg45d8vejng5p2w64cguzefa3g4f24q5h8nwaad97pu96c0gtcwdk0vq2zw2y0tcnsqf2cev7kp2akssu9w2pt2u9gr379gwfxdn00vjzrk9ez0g6n9fz4jfug0rfmsg3k9drudayjstzzeprfwl5hya55mfngjkznqaapwwpcsu4qgqrekx8p93vav3jp082c4ajmrxam83zzk7fnr85ejc9g0jdaz70uqx6etkcdq4ucgqf90086j6xlryuxfvfelpphzh5skcuxy0xts0xrxaaq82ne40yt42efgsq5xe7al6quw6ytgh3ewe85qpjqw9mw94qlf7u9e5c4ks6l8znmgsnd5c3cepzmxz53repctwz9j5y08cx0dssutemj9cx9n0q2lyk2m6zw4s6e4vtj29wgkadn73hel69lzekpqkcv0ckn0ff62s6xmee6cxysjdcm4cgr2992gvt2djamhtakjf8geny5xegj7gddf56jxue2atl8q29kqeukczkqkfs4phrj982tgx53zdj2c9wswzjneaeuq3um0flzpzr8dj0a7dfzz06yy9c3t0n9hwf0cew7fcfa82me0mj3dt0fva3jkjvxc5pshlgpxs9ch9knc5hlzqxhl62fganpk2jcdfff40er3ge0xvxfqkpcyfv4fn26wy64pgc8s646dxpyh9a6q6rq532twck83ujkuxahtr5jxfgrcecmlxm564arjqrg78ervlqn88ztyhpnjsq852tjxdc8vc8jrj7envsc769t4mn2c0u9y9fsk6xzx76s9fawqsze8u7ts4jzt8n2v4m7u79h4xyeugspjtvfhpz72ryx3xfqsmtcl4cu40p6hwdj8yjrs6uyjhnu4t7j2yc2y88f02h2deqkq59z4ez8gzvdz746n3saxr95e4y5pnuprqd9gdm4jgl0d449y6yfg05kxzxjhxvlqg0kvwe5q8s4gtzedcyxngycn2z02gcfkvmx788ygtj62fs0rqt48fnkrx5h58wydhfcjwsumstck4upnjaz3mne8kcpc2hq09c6t9s8ukszt9csty0jgkvct32mvx729sg2ueps5ps43shs49rg24cwmn63uhn8prw24t79hd0cmyytw5d3qxh8cv6mjlxjfprnne5gjxuqep9ffcwxs6lw24d33554c79xstk3g5a7st9y8wc9tgvh8wdxs30yyrv4sg9w9y9t4ys8ejnf3pnzh67fh2kq3qr72az9e3uvh9s3xmnqkxvugfpx97dst79yjl49n7y8qds3ewcwplqjhejfrngzdaftgprcrgs22g5lytpnexc4cf8ux85jqaruzucm4drrcdw9deywhvp36jpkq9rgt2j5zx0t9ntydzxprgu46v56rdgzhtzurwqnc6crg79gluuq74tr3q2nrdhp5exvucxa0kw25l9vxahz4u8f89cqqzzlmud72nxrluse0vgyzpn57f8q5n9r4pxqg6y62rlhhn5wk240yetmqa72rm04xyfsfyfrdv2ndyc6s0c4acwkw37z8smptxs0qp6pwjmjs58yxa47f33vufeas6vxwe7rfmt3v353qnh63d7rzemlmryy83tc85z6pg0yazvca88cuj9y97hh6u53a889s453k55z7w0p3mrdckmzxyst70ympq5zrm95s2d9gxg2gt42am808f9reh03cdnmnhayd6sjsd5zgtw0dsjavu3g
    servarr=age1pq1dqr30phhzk43kxtr74zr4equ7lpqtfuh8t8czxxjafmq475vg8c9nzy2e0at8xgq5aha6wuvy5psaztkcue4q2v9txgmn49wqj9x4hkey29x5rt3vkwtnwpd964ewfnz47mq0smcvu5etk9xxdd8dwpggku0xqvtzqegnpq20nn2h7g5t4nmg7rxzgxrhxjms8vg8jkvyx2vd3p565vqx54nnmfkp0zy9w0egw8tu46gwszg8ln9mr4yx0earrnthglx7atrxwx2xndjh42308yt4xapvw7zxmzsayp8rme2k2m3u47udf7demvezygprarl9psxs4jcz7rdq5tuvaagqlr2esamvxflr6z99uqnl5dhdqrm27zzns3rqkdyzqgn7djtx3pn09ht9dslmz3h2gyn8hx84epwzchhfwx6fxu85xaxm8h4kdj5jusdz53k85e5ul4tn2gfk3gxq2y4tzq8cw50d7px0x622xc6pjs0rqqxgw6224tyy83p2548hfv2xvxcgwykknmpz7q6numq4rn22a9t34mjtqyzl5ajhd4ewchxykwfwsj3thn5cldper8l8z3jgs07tdz5cqmvd4d4y7exesu973y4m7w223tf6eq5yv2hqhchdvhttg3ah5qulycx95mtpgmyhyytcsfx7gjuwhxq48a5dt5yp2xr5eqhrrnx6txnx9tkyanvhd6fj3m2ygpp20vgshmd33ka2ujjpxtrgvtukq4s8wpywnqddxpm02980nfr6rdk5z4ed2qwdd2ryd3q5zqyzf5g0vk9zlmsss7uf7c7pt3psc6snm89rqhcjkar3a3ac94kh90m2gn7tsdeh38a496wea94w8cts225xq58ke0jyeqz262mecktn87d89vhws9gaj3xkjmsud8qehwxy0vduyf8drpfepynffru82w4y0p5gqxnp52dqftu5n46kqzm3jf9ckc0m5cdrjrh2hyknqrv8p4fjf7gwj40kaakxjprgxf7zuvnpfchgp29gspgpgkskfmynsp46nyxqjfjag6pfw8fwrpkyqfa7aqkj2ptmh5yj5dpqeukhs37927mh8rmkumztl2xg8sw4g5rxdzrgp4qxxne3x7u309tcjgxav5q56qhjt7zxl8vc73kc8renp4yrdft9zvszk66rvflfg44j22fwcnc3fatpgetry36vhuaeqx0hjj3ad6ex6jze6mg5gfpndwn07dt79ur3tvu2a7sx3h5l2ztj7tl0yfq84sg074hwzm9jw7f5ceyqr2q0qh4pstg0stra36a7cr2qt5rj5r2pavsnfwef27kmye2y85qpqvtt9ht2khctjggcy2mwdjup6p4qfqzcddlkzmztw5klhyx0zvycadqf38zyqlq9pk8nrynaccuqmxvcefxu6sn9ctvaqvmz0n6qyduvl9nmzrnlcqs9r4qthrekskevxjy74d4tnpkntq8x3qn8ttepd986q4phxwykcfxpydvn5qd60rpq9adepq2msmhksa5367y48cajuldnepwf22g4ns6g3rw0xcu0pkpx6u8v3gf4h5cxz64cj28qwnxuzjj8e34lppgkx9v3gdgd93fu224d7q4sfvud708rga4tyynqsg7c09zl9hzhff2w5f5ytq8ttrswy5yr2wurks6ccyl02s3yxgzrnm3xjg2839qxep9exvrcvnsl29cc6ck3uc75xs2kqr6hpgttkqt79jxhsfxrrcwv52j5pf905r9w7zk922kj2udzcsfdmpr2zvvt4m6x3mcxtpvxaj5lf7pyhc2hdfr3d8wv5t3z8rklrwyc977quxj67q3u32hw2kvjguj093xamw4sc52fplfty0a3m8lzjzhwllc3dsku9ah7crk4sx6yqwrywmnv3t657f6ggy5wwx0xvyv5j9w
    musicbrainz=age1pq1cze9e5nvz90nwfxdv7dmfsdxant4h88rw7jszr2xxg9hv92sxzs6n30y48ywv5gwzqe9nxgd5tggtr65qmf83wv4ysy9gm9f7lp2x0s2nty2whfgxmrt5efzeeecdtgmg9pm4syzq33jggakrunvzvmknfl9q5jlr226yc70w9zuefqncysjttfylfj8nqycwsc6zfx9eddg2vq9kxext93qswgg7zh2d3macamrqa9mjcercz5kphr9n4wgpzl4js83zfrj6vnq3cxrwzjgcwg84jzpf69lt39hfzqp4g6fxge7dfmkv69fqktufp7xn8lus8ckgvfpgymzy4kqer6t9kxhyrlv2y57qd9536tzvh8z4t7lwuhhufmhq6zth9fpaue305rky3x4nscxlq6y6q5xal3ucf06d9zkuz0zuhp0k8g3yq4hx880e8jpgp03wrrfaa9ut6cfqm5s8tw6pd7t6zfpfmyvq3tkhfnnxyt2uy28lapsh854378s4wuut3pmqwnl9j2j2unc49pnfd5fhsj4cph6e3a80c3ehjdv8sl5gszcudck52rd5tfhrrut0jmfr8g7msk95yjfx52kc0hc5xn6ys7f5w2k245f2lrve4dmnf8p8denlp2zv7vpplctemwktyjsgqv0vwdues62uxr9x3mxr5h3q9ax7v2x8d5qpftvpw56d62hj09ktfq3pjmrzfs6vkar9nx04wxfqjwpadnvxyxtu8vej97q8xdcmdyqrejpmccsw7f2vgtawc0umpdnk44cywd55maurgvqzynnszgj9zxfe0fclh5j8r4anrtuj6uy8q7ft86ytrwzqtycsfug5kylvmpqq45qmp5tdfdtqtuly4579sd5hnjj8jhqkt9e3yulzmz5hs5cmudczl0nr8srjnansumnx3sq3rp69mh6rr770vhqmgmkulpxa8xyjwfmrjvt3jf0v9w0mu5ufgs3kp7sz52agqq7pz876kgl2w9rdv4h4f449grhx67tngpg6q6zuc6sw9zj3804qsael3r7c0ptd5c4g2sachsmqat2a67ttc5h4ky94vaufyped9t5wwagagwg5lqy0jkk5czqmyz0hszpfpgngpmhr4sf0zp96ptkjkqw84eg05qu2rpk30jqtrx577rmudzysjqete55qglxlsddvnydpfkxvsf5s7q98qas6cq5syvlatsgckdg2a5vz4py8srfw66hhwq8efwmnhw94ynjlwxxryrhhtp6ufrfv86n9g89qgrsw6z2m3uzpc06se3tnwzv2z77629z5qd9u68uraghe8n7gpk8efgjacneyucsf2vckac7c44gp9gf4z5cu7cgezmd2wyhavynkwyd5uzy0jhhckzlr896nw2jl9m4u9yhtqg2e20zrs6vnz4eff7rfsq82wxknmgjwknh6mx0x2jgvjpem0hqc68w58kf6zc89vv7jdjy7cwu2dlnrzjwh2v09srjc7ux8jf4vdf0dpvvcyarq39wun9gv4nsca6z5mrj5wd2k6jvtwzmjc940rq4t8n4wgdqv7mcrg9rqs2y5lgqn37d0g5acs72qr5nrerqqs7rgh63nq9y7fpx2vd26ys38433krlt7w7cqq23wwqz23vr2efdv6vdkq3uf4xqmmetssy3psl9t8sgkj0ulv45tvec5ysg2t62xaf0t884u9etnmavwkg2nlun40q4mj0h4g93xe62kl3k2hsahv5n4tp6c4s9gkqvvujuhagzsyz7xeladx38m4q4h5wp42ttxcdusxjnd0ynacguvkfu3slr5tk920z3hq0wls3djdnc87yly8kf0jnuppy6446ezd7ygw6zn06wdhegxxwd9gc3t978x8s75n7px00gxu82fs7h6fnggs7cj09way6vjwf9dv8fks9c
    discogs=age1pq150wy6xjn0c4ud959psy58u6k4yr29sh64kdnjat3mq3sdgnwrrdmpcqg4jw6d3t2hwe6vpxfr5se569kn7lkd2cvqj77wg9nmnqy4fsekqa75r3m6jn9mg2cmk22thvuqejtexkkt253f7qye2698hj8dhgv5nzg23r6s7y4s62fuys6vrsvjl0yr30p095dkdmvxh63pu7zhwrvwu5hu5d88rrmzxlt88k4nseffj5etgc3944yhhu8jgkdyknuccuyrf34phmqpz5uq0dkyzukwtrkxfs0kqvrvlhvpj0dhzwyj2tahd3d307t0czx55sv8nzkx7ug4jv04cyz3cy4grfm3gdx0d8xvyy865ux8svmphf9qr3ukcn64dsztrfpctgeve8nymut7zw22pf3ffz85vncvtqps8lu0wanuufjl7qkqt080mgv32rc5qdevces8r6kc259c060h8myxvy3uwves3v2fluhc5fdxlhadf0era584mnjgnpq4fwavs6g0j2tdkrdendxhytq5dw2en7ggzs9ugqqrkre2qhfgktf3xxpxp5z4krjeqs6g2u8850lye7l25m8ccjrwavmglc5xh4ky8xy6zme5v6leszjeryzz85qxf5xnpp0cvpjuyny8te8qsgz57ym5xqxapd9p8e2enstgy62z7ajzxuwsgdq4aut6r6u00khr8045un6c5xp8vd82zqr83ulc3xw5tpj8as0zld3eg0k53gf3jjnnsv3672clevf65289uyapwh6lnxtx6u06a3jnr46p2jqpx90myl4hcfcm0fsajlpyg28fw3u7ze6edmx7vzpz89fq3enxlsl3wm50edwd4d425l4w0smsvm5gjggpdn3r8ut9q3py7f9f3l5gzg8sjrjde9cshyc59zxyc3q8xvj9qagk8d6nt9mt0a8wmk2gya90zd7w0z9ls7xy8gz20z69vzuv9mhnnd5nxzzgzguzxec9drxsevqw069g89k2whhc8u763zl9qkzte9pnftxdtee48089g6rk5f4guan3kz85l3h547plfxrq3jq3pwyc54fdg2mhw7xp97el5n5rjyfys0xr70zswk04gpcwgr2pqdgmxgxtcsj8qpgg6gtaqjh8wdzrk2rwlx9vdtcvaqakgxd8l9u9stezw6w4w9jgpvp9zawrdf5e6atew84ewh8avv2w4t3k0uzap85kl99zgmhf2gvm9y0ehdedjlpya6azlzfpwakjzq5m7txquprqtwwtpdhxcv5ljutvkrydn4q33fx4rufk7xg63sxm0tyeagqv9pmdnm9xnr6jvskmawxe3uhscsf40qwajk5fjzqqqxyg00tdswp4nmelzujzwk2j6kfaj8vctsxqvx0cg9mys7xkngf2x8y0m7qv45kcpamtuwf8kpkep9qr3a8z8qcpfghfw4k8y44d8w4598r40elcgtf72uxqprx96u2wnpehypt4qtq96yl5kahn87egaa4c94c4g5c6pwr8lejdxvg905wcz3mywf34vqu0kuyxxt6j9w7x96npv9s0ee4tqscwy7zgezyrs6qcpts8ka9ldpjwkgq2cnavkj5zvxh67d9n0c2uarxnrus2k8s9qqge2ygs46fxnrhym6aqxcs2jd6lfdch3qy57pq88psxvz3svx8n6fmdq4sfw6g2wydfq0dmgehr57vlujyq53t0c0ws93j0ppgmw2l0hyrlslpds5mwfvwyqtk0v39rc5nscr9409mpzsmjxu4jz9asjjg3eh35qmqgujnexxj7kez4pnpter8qtp3yhqx2d0ellfzd2l93cwccyq3zhpdp2e3x6zngpj2sacxfd67mqkm3kxcetgtz4wj888py72ehz3wsuttzefpenu0uk06hwaqlx2p6qgqy4lg0ukktj9k
    kopia=age1pq10h24g0e8eqqqn8aqsfw5zzt2yp63wfrp5d8z9q64ty42efpexy4rgeg85s46ywj8nprges9qlgn4pl2xt8g2rtvfcpl6j9pqslmfcs4exqnh9wxfzw9yyfsdcl7pynrn2ql0wrt8yq56gxd464nraypyj7z70xnmvull9s3rh0kgl4fq5dfdzkramq7d0ezphfzv7gdut625tgkxdrpg27zzxxs8m4tkrmmndrmkjumyadytaa39mmrsegrvqwxmye3jlk3a7uaqmnhexdvmxamyfy9tp72j3e4jyw7xcgfvxm8ftzugr5zjrfd68s4f8wfnsdteggneuvd3s9t49wlyvzj9szqhrsvt8s9w6z5rak24408rk6nesfg0jwpme2fj55cfvh6tfpfnaz7fxzt7tuu3dtwfyfpvnq9lwd7g5ctj3nesdcss8acazs2ytxrpm3v70sesdwe29yjvptzgpqsw9ptsz29c00p63jt82ju0lz00pvzazhypw3t2hxq7npmza2903apkyxz8d735x8xlxcg7l258neaq8yxx0qfs2uhxn88k6a3l0f699yvnept62vj7qk0l0vy4n5vegnf28quevz9zd3q6vfs5dyze23mq4hap57j8cvfug6jff9ew30tymcd5s60jsgv0s9y7lkdj9yctm3dztkc7ykr62gd7h2udaf33l4c6xx80qa3ru6vjseekuevr4qe9fy6ew6x94899qwjl69jjttrfkt2pnxs77wz8ry6e76dx0qu4c7sy003dqx873af408z2rfgks7dy3wf3adwp2l9rjp5fz35en9s75vd7us2jpvddcu3k2vn44msw2dq9mqmef7n029aj8p3ufrpvdfwf7qdl5jpackyj5hh9pyeqw35v9y3ggw9zm7cmpkpvwuzdrywum96ypq3xepnntv268p5nzxdy0p4wmk5ymfayd9eu3825j94k4yh43gazlxqp2ptzzs7ujqd6cw94lpj3qdcs9n79r595gyh5esr2nem0uvyqu90v0jmz2ezn56rutag4u2r5l605yepeqhw6t20kpfzrrc6rzyg855mxy36f0zzlpekrjuqkf5nuywvde2z5yvlz7u2yfef3ja8ueqmhsqlnq53yq33wagqpq26j5l3r03c8kvwpnjk99k6yjyxcs2aeh2n6ezlfksynp83829gcxves9rqa4fa0n7gksnvm4fxr3m5azh4g64g4pawvpevu8sdez2ucn2f442l02hyaj7v5lt2vnqwpkqv3s4dvte9jtxvy7tmj3zzh9xm3z0r6u4n9ghn364df02g853jwvcndkdp0za9gzjp33ltyfgkqquqdqf35443f0fcgr9pkq7e58zav0dsaqr94g5gg0jr6er5ckfeja3ae244rjcqprsp6q6f3eqa3uzsxl7asvzhyk7e0qzuplwtlr4rvy23yl7z4jfqes9r7sj80g7fn8jrtjq73ys38z4ju2fcrp0xw8fk9469tyjh3w222jsgxqsxf6u9n49lx9es0gk6wy4uat2yvd0tkta338nn2jjkqux806fc9637pepx4e9z6zthd3scz9wn6x97t9cz4j2amcy0phgmqnxxyz0230ytsyuu7xwsng4qfnyjgkgrcvrr9sljdw8n6j5jh45ureqvm2twux8pq2s2cqgzppjrs5w5execpzuvvcttcu9u70243uqntf2fxz89ujnflwk9khpeezjfs0rl33qvwjcgvs5h0yzszujdsa5z5nq4cxnxtzfy6sev77dtxc5qrrfafx4qsz9tz0lqc00u4mrtxej382684wskhcjm0zlpmqnkrznacvgg24zv2qp6q9nq76g6a6lvqah84tu7l54muphxm5lkn69yq8vp6lq8c0vyrrz27jv24n8y2fxngenhuf4qyfvsztl50
    # vpngw reads no fleet-shared secrets, so it stays out of allhosts.
    vpngw=age1pq1d2538nzgjkmrnwnnav7244jzstrrs22q4237y3ymmjw4743prlfcss4u3lpfjvpyaxzqw6uauxdjlthx0rgqwmy34d95esav9dsqhd6rg43xva5x5z3qs3y2g2p528hg993std7kk6hjl5q9zkz32ya2peaynpwfw79e9pz8v4c4mzag2y4zqzn802793wa2eswyty4nqrhj5asnsg2tjpngc6pk7uwueze9e8ak5w5xm5y2hckpnm7m50a7kdzk32ezzg4m7hgmgqsjs2p02jg0j7vm8sau40zm03p9r3a988ldkyejvgmyr8y2f84xf2dnnfpxxhpy4evmjcqzwsakn9gncdpdxfjuuaspctwr0qhtvpzyerhtsfmt2vqn3vyr2hyxhwt4chnjtww7efy2akpyc3k4pk9uddxplfwa9f45smfhcpdffrupv4ssy6ymlvejke9slgnypuy833el3spv7xpmt7tyyzxm973w5wnzze6wc9unhs4qjawhsxu4j4qnwddaem9e0yzruj48cgpz0vrass8vnyrlvzmya46ckslsyzq2xkfs74nyk5r8kr9r0maeq3j85ah6xxma5hj2dfgxpnxwc8tvxccv8fn3l62v0rkm8gjyfp8h6exqc599a3f66p3mkv6wxukq55r55qtjh6ek467zplvw500sh3pddsqvemtffdatyh56fd5zc96pe3g65qxpsmt809eqsjdhu927995nxgkpyzxg06al9gufvqc4hy2tm3tr6lt4jm8me05q3gujzwfkdu7rq7dk2da9j484e9cg2ddzujjtqck9dhhk585e7whupszajfg2tfwh8uetz9n0hpha4juuv43cketvzqu3nwujwv5mpke0zeg4e6e5r383ew048rrvqyyg57wp8ceu4965jq8hkce9vw5uyq69d896w3ru5uxgfnp0xpvn2qjhkn5qyrctjqveyzr03zsgysvhflzyyscmxzpnc24skjcvhps9tpwy0c57c0p4dsdaj2nn3qmszkmpeprahy6sjjwpszzv9c5552tzt3a2pttd7aaz9z2979z6hnhhg3q5xursmsgqf7ul4mt2adhz3xpm2clmxsq275unh3thjpp94en89n2dnq22mscdkv233zk3y8uvcpgnm2w3m9q9656kgqqcehmr4f50lg6wu8zs6zcyt8ghhnzysgnhgfdedku2jux8rdd9zufswrrlqwnavgdtfrsrmqhes0uecjw7y594zpeerzmjj58yzzyjc0zfx3uj4hyfr47pl67tjuedctnaesfklwp3mdpcpyr92nlcpfemkvetr35q9wvtqau6psvagp55kumxpz53lfqrfpxfrd7r9zw6rd5hy9zvmudp8gmvzdtqkhlkqfuluxe7tee5p4vjjkwpxfgjuq8c55wqs8x23q4qpuv7ycm77sfkqffgrrwfk4ynv6mgs59gg7hx0sacns4r2t3q4mpkpj7gz7cxykd2jtzsqpc6cckyqdw55ymrqz3339je8u8py89fvppsqez0f4r8uvpsmycj0499drfujzxtxu6dtqc48y72wa9nz9jk2fftuj2q3xpn0lkpkuvnzhfr7322lmq3e0nu6sm5tfn99s2uv40w35n34suh67rygd7hyk2ec8ys8xyegvzvlcsf5xf94yedpqm77fu68fajaewx4j4vj2vcqlyhh2nnny5c0nhs4rn2rdy6dyjrkjytggcy6gwcndwf9qt8x7j5cprzlgyvyalk0wwqvrfy8src7epv2s4cjsytxrgv4gdmkxw2mm9ka06pxvzszpvv5tfh32yk5kes2dxp7ncg86tw7grk8cl4x78ps6nxxrrrzyjugved6sr64kemryaegp7m2xn848wwk7a2znv8l8rhmh4yx9hhfhr06fftt8th9qs3fmcl
    allhosts="$doc1 $doc2 $igpu $epi $fw $wsl $servarr $musicbrainz $discogs $kopia"
    fail=0
    for d in ${../../secrets/hosts}/*/; do
      h=$(basename "$d")
      case "$h" in
        proxmox-vm) own=$doc1 ;;
        doc2) own=$doc2 ;;
        igpu) own=$igpu ;;
        epimetheus) own=$epi ;;
        framework) own=$fw ;;
        wsl) own=$wsl ;;
        servarr) own=$servarr ;;
        musicbrainz) own=$musicbrainz ;;
        discogs) own=$discogs ;;
        vpngw) own=$vpngw ;;
        kopia) own=$kopia ;;
        *) echo "unknown host dir: $h"; fail=1; continue ;;
      esac
      for f in "$d"*; do
        [ -f "$f" ] || continue
        case "$f" in *.pub) continue ;; esac
        for k in $allhosts; do
          [ "$k" = "$own" ] && continue
          if $grep -q "$k" "$f"; then echo "LEAK: hosts/$h/$(basename "$f") is encrypted to a sibling host key"; fail=1; fi
        done
        $grep -q "$own" "$f" || { echo "MISSING own-host key: hosts/$h/$(basename "$f")"; fail=1; }
        $grep -q "$ed" "$f" || { echo "MISSING editor key: hosts/$h/$(basename "$f")"; fail=1; }
        $grep -q "$bg" "$f" || { echo "MISSING break-glass key: hosts/$h/$(basename "$f")"; fail=1; }
      done
    done
    f=${../../secrets/ntfy-server.env}
    for k in $allhosts; do
      [ "$k" = "$doc2" ] && continue
      if $grep -q "$k" "$f"; then echo "LEAK: ntfy-server.env is encrypted to a non-doc2 host key"; fail=1; fi
    done
    $grep -q "$doc2" "$f" || { echo "MISSING doc2 key: ntfy-server.env"; fail=1; }
    $grep -q "$ed" "$f" || { echo "MISSING editor key: ntfy-server.env"; fail=1; }
    $grep -q "$bg" "$f" || { echo "MISSING break-glass key: ntfy-server.env"; fail=1; }
    # No classical X25519 age recipient may remain anywhere (PQ migration):
    # an X25519 bech32 recipient is exactly age1 + 58 data chars; age1pq1 never matches.
    if $grep -rlE 'age1[02-9ac-hj-np-z]{58}([^02-9ac-hj-np-z]|$)' ${../../secrets} >/dev/null; then
      echo "X25519 (non-PQ) age recipient found in:"; $grep -rlE 'age1[02-9ac-hj-np-z]{58}([^02-9ac-hj-np-z]|$)' ${../../secrets}
      fail=1
    fi
    if [ $fail -ne 0 ]; then
      echo ""
      echo "sops recipient scope violated (#234): every secrets/hosts/<H>/ secret"
      echo "must be encrypted to EXACTLY {that host key, editor, break-glass}."
      echo "Re-key with 'sops updatekeys' after fixing secrets/.sops.yaml. See"
      echo "docs/wiki/infrastructure/sops-break-glass-recovery.md."
      exit 1
    fi
    echo "sops recipient scope OK: every hosts/<H>/ secret is host-scoped."
    touch $out
  '';

  # Credential-to-argv ratchet (#49). Audit both authored source and the
  # evaluated systemd contracts. The unit text catches changes hidden by
  # Nix rendering; deterministic known-bad fixtures qualify every owned
  # detector before the real files are scanned.
  secretArgvAuditCheck = let
    discogsSystemd = self.nixosConfigurations.discogs.config.systemd;
    # kopia moved off doc2 to its own LXC on 2026-09-11 (forgejo#218); these
    # units live on the `kopia` host now. Repointed rather than dropped — the
    # kopia curl/credential paths are exactly what this ratchet exists to guard.
    kopiaSystemd = self.nixosConfigurations.kopia.config.systemd;
    renderedContracts = pkgs.writeText "secret-argv-rendered-contracts" (lib.concatStringsSep "\n" [
      discogsSystemd.units."discogs-api.service".text
      discogsSystemd.units."discogs-import.service".text
      kopiaSystemd.services."kopia-mum".script
      kopiaSystemd.services."kopia-photos".script
    ]);
    renderedKopiaExecutables = [
      kopiaSystemd.services."kopia-mum-source-sync".serviceConfig.ExecStart
      kopiaSystemd.services."kopia-photos-source-sync".serviceConfig.ExecStart
      kopiaSystemd.services."deep-probe-kopia-mum-freshness".serviceConfig.ExecStart
      kopiaSystemd.services."deep-probe-kopia-mum-backup".serviceConfig.ExecStart
      kopiaSystemd.services."deep-probe-kopia-photos-freshness".serviceConfig.ExecStart
      kopiaSystemd.services."deep-probe-kopia-photos-backup".serviceConfig.ExecStart
      "${pkgs.callPackage ../../modules/nixos/services/probes/check-kopia-fresh.nix {}}/bin/check-kopia-fresh"
      "${pkgs.callPackage ../../modules/nixos/services/probes/check-kopia-backup-errors.nix {}}/bin/check-kopia-backup-errors"
    ];
  in
    pkgs.runCommand "secret-argv-audit" {
      nativeBuildInputs = [pkgs.python3 pkgs.gnugrep];
    } ''
      SECRET_ARGV_AUDIT=${./secret-argv-audit.py} \
        python3 ${./test_secret_argv_audit.py}
      bash ${./test-kopia-curl-auth.sh} \
        ${../../modules/nixos/services/probes/kopia-curl-auth.sh}
      python3 ${./secret-argv-audit.py} \
        ${renderedContracts} \
        ${lib.escapeShellArgs renderedKopiaExecutables} \
        ${../../modules/nixos/services/discogs.nix} \
        ${../../modules/nixos/services/kopia.nix} \
        ${../../modules/nixos/services/probes/check-kopia-fresh.nix} \
        ${../../modules/nixos/services/probes/check-kopia-backup-errors.nix}

      test "$(grep -c -- '--credential-file %d/postgres-password' ${renderedContracts})" -eq 2
      test "$(grep -c '^LoadCredential=postgres-password:' ${renderedContracts})" -eq 2
      if grep -q '^EnvironmentFile=.*discogs-pgpass' ${renderedContracts}; then
        echo "Discogs must not receive its PostgreSQL password through the environment" >&2
        exit 1
      fi
      touch "$out"
    '';
in {
  inherit
    errorPatternsCheck
    hostBindAuditCheck
    unitHardeningAuditCheck
    containerNetworkAuditCheck
    containerRootAuditCheck
    sopsRecipientScopeCheck
    secretArgvAuditCheck
    ;
}
