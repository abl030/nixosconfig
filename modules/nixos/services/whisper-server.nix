# Self-hosted whisper.cpp transcription server with an OpenAI-compatible HTTP
# endpoint, so phone keyboards (Dictate, etc.) and any other OpenAI Whisper
# client can send audio to this tailnet host instead of Groq/OpenAI.
#
# whisper.cpp 1.8.3+ ships a Vulkan backend; on the igpu VM with AMD iGPU
# passthrough we get GPU-accelerated inference without CUDA. faster-whisper /
# CTranslate2 don't have a ROCm or Vulkan backend, which is why whisper.cpp
# wins this matchup on our hardware. See:
# https://github.com/ggerganov/whisper.cpp
# https://www.phoronix.com/news/Whisper-cpp-1.8.3-12x-Perf
#
# Multi-model design (added 2026-05-20). whisper-server itself loads one model
# at startup; per-request switching would force a reload from disk and burn
# 1–2 s of latency every other call. Instead we run one whisper-server
# instance per ggml model on consecutive localhost ports, and a tiny Python
# dispatcher peeks at the multipart `model` form field and forwards to the
# matching backend. Dictate's "custom server" provider sends whatever string
# the user types in the model field, so switching models in the app is just
# changing one word (e.g. `small` / `medium` / `large`).
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.services.whisper-server;

  modelNames = lib.attrNames cfg.models; # alphabetical, stable
  modelFile = name: "${cfg.dataDir}/models/ggml-${cfg.models.${name}}.bin";

  # Port layout: dispatcher on cfg.port, backends on cfg.port + 1 + i.
  backendPort = name: cfg.port + 1 + (lib.lists.findFirstIndex (n: n == name) null modelNames);

  backendsEnv = lib.concatStringsSep "," (map (n: "${n}=http://127.0.0.1:${toString (backendPort n)}") modelNames);

  dispatcher =
    pkgs.writers.writePython3Bin "whisper-dispatcher" {
      flakeIgnore = ["E501" "E402"];
    } ''
      """Whisper multi-model dispatcher.

      Reads the `model` multipart form field on incoming POSTs to
      /v1/audio/transcriptions and forwards the request unchanged to the
      backend whisper-server instance that has that model loaded. Falls back
      to WHISPER_DEFAULT when the field is missing or unknown.

      Environment:
        WHISPER_BACKENDS  comma-separated name=url pairs
        WHISPER_DEFAULT   name of the default backend (must appear in BACKENDS)
        HOST, PORT        listen address (default 127.0.0.1:9875)
      """
      import os
      import sys
      import time
      import urllib.request
      import urllib.error
      from http.server import HTTPServer, BaseHTTPRequestHandler
      from socketserver import ThreadingMixIn

      BACKENDS: dict[str, str] = {}
      DEFAULT_BACKEND: str | None = None

      HOP_HEADERS = {"connection", "transfer-encoding", "content-length", "host", "expect"}


      def parse_model_field(body: bytes, content_type: str) -> str | None:
          if "multipart/form-data" not in content_type.lower():
              return None
          boundary = None
          for part in content_type.split(";"):
              part = part.strip()
              if part.lower().startswith("boundary="):
                  boundary = part[len("boundary="):].strip().strip('"')
                  break
          if not boundary:
              return None
          sep = b"--" + boundary.encode()
          for chunk in body.split(sep):
              if b'name="model"' not in chunk:
                  continue
              i = chunk.find(b"\r\n\r\n")
              if i < 0:
                  return None
              value = chunk[i + 4:]
              # Trim trailing CRLF and any boundary suffix dashes.
              value = value.rstrip(b"-").rstrip(b"\r\n")
              try:
                  return value.decode("utf-8").strip()
              except UnicodeDecodeError:
                  return None
          return None


      class Handler(BaseHTTPRequestHandler):
          server_version = "whisper-dispatcher/1"

          def log_message(self, fmt, *args):
              sys.stderr.write("dispatcher: " + (fmt % args) + "\n")

          def do_GET(self):  # noqa: N802 (stdlib signature)
              self._proxy("GET", b"")

          def do_POST(self):  # noqa: N802
              length = int(self.headers.get("content-length", "0") or "0")
              body = self.rfile.read(length) if length > 0 else b""
              self._proxy("POST", body)

          def _proxy(self, method: str, body: bytes) -> None:
              ctype = self.headers.get("content-type", "")
              model = parse_model_field(body, ctype) if body else None
              backend = BACKENDS.get(model) if model else None
              picked = model if backend else "default"
              if backend is None:
                  backend = DEFAULT_BACKEND
              if backend is None:
                  self.send_error(503, "no backends configured")
                  return
              target = backend.rstrip("/") + self.path
              sys.stderr.write(f"dispatcher: {method} {self.path} model={model!r} backend={picked} -> {target}\n")
              status, headers, payload = self._forward(method, target, body)
              # A GPU reset kills the backend's Vulkan context mid-request: it
              # answers 500 (or drops the connection) and whisper-gpu-guard
              # restarts it. Replay the transcription once against the fresh
              # process so the client never sees the reset.
              if method == "POST" and (status is None or status >= 500) and not isinstance(payload, TimeoutError):
                  sys.stderr.write(f"dispatcher: backend={picked} failed ({status or payload}); waiting for it to become healthy, then retrying once\n")
                  if wait_healthy(backend):
                      status, headers, payload = self._forward(method, target, body)
                      sys.stderr.write(f"dispatcher: retry on backend={picked} -> {status or payload}\n")
                  else:
                      sys.stderr.write(f"dispatcher: backend={picked} not healthy after {RETRY_WAIT_SECS}s; not retrying\n")
              if status is None:
                  self.send_error(502, f"upstream error: {payload}")
                  return
              self.send_response(status)
              for k, v in headers.items():
                  if k.lower() in HOP_HEADERS:
                      continue
                  self.send_header(k, v)
              self.send_header("content-length", str(len(payload)))
              self.end_headers()
              self.wfile.write(payload)

          def _forward(self, method: str, target: str, body: bytes):
              """Return (status, headers, payload), or (None, None, exception)."""
              req = urllib.request.Request(target, data=body if body else None, method=method)
              for k, v in self.headers.items():
                  if k.lower() in HOP_HEADERS:
                      continue
                  req.add_header(k, v)
              if body:
                  req.add_header("content-length", str(len(body)))
              try:
                  with urllib.request.urlopen(req, timeout=600) as up:
                      return up.status, up.headers, up.read()
              except urllib.error.HTTPError as e:
                  return e.code, e.headers, e.read()
              except Exception as e:  # noqa: BLE001
                  return None, None, e


      RETRY_WAIT_SECS = 180


      def wait_healthy(backend: str) -> bool:
          # Give whisper-gpu-guard time to kill the broken process first, so
          # the old process's /health cannot answer for the new one.
          time.sleep(3)
          deadline = time.monotonic() + RETRY_WAIT_SECS
          while time.monotonic() < deadline:
              try:
                  with urllib.request.urlopen(backend.rstrip("/") + "/health", timeout=5) as r:
                      if r.status == 200:
                          return True
              except Exception:  # noqa: BLE001
                  pass
              time.sleep(1)
          return False


      class ThreadedHTTPServer(ThreadingMixIn, HTTPServer):
          daemon_threads = True
          allow_reuse_address = True


      def main() -> None:
          global DEFAULT_BACKEND
          spec = os.environ.get("WHISPER_BACKENDS", "")
          for entry in spec.split(","):
              entry = entry.strip()
              if not entry:
                  continue
              name, _, url = entry.partition("=")
              name = name.strip()
              url = url.strip()
              if not name or not url:
                  continue
              BACKENDS[name] = url
          default_name = os.environ.get("WHISPER_DEFAULT", "").strip()
          DEFAULT_BACKEND = BACKENDS.get(default_name)
          if DEFAULT_BACKEND is None and BACKENDS:
              DEFAULT_BACKEND = next(iter(BACKENDS.values()))
          host = os.environ.get("HOST", "127.0.0.1")
          port = int(os.environ.get("PORT", "9875"))
          sys.stderr.write(
              f"dispatcher: listening on {host}:{port} backends={BACKENDS} default={DEFAULT_BACKEND}\n"
          )
          ThreadedHTTPServer((host, port), Handler).serve_forever()


      if __name__ == "__main__":
          main()
    '';

  pkg = pkgs.whisper-cpp-vulkan;

  # The backends share prom's amdgpu with tdarr, jellyfin and mailsearch-embed.
  # When any of them trips an amdgpu reset, a backend that had work in flight
  # keeps a dead Vulkan context: it logs `ggml_vulkan: device lost`, answers
  # HTTP 500 to every request, and only aborts several requests later.
  # This supervisor tees the backend's output and kills it on the first
  # device-lost line, so systemd restarts it with a fresh context right away.
  # See docs/wiki/services/whisper-gpu-reset.md.
  gpuGuard =
    pkgs.writers.writePython3Bin "whisper-gpu-guard" {
      flakeIgnore = ["E501"];
    } ''
      """Run a whisper-server backend; exit non-zero when its GPU context dies."""
      import signal
      import subprocess
      import sys

      MARKERS = (
          b"ggml_vulkan: device lost",
          b"The CS has been cancelled because the context is lost",
      )
      EXIT_DEVICE_LOST = 75


      def main() -> None:
          child = subprocess.Popen(sys.argv[1:], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

          def forward(signum, _frame):
              if child.poll() is None:
                  child.send_signal(signum)

          signal.signal(signal.SIGTERM, forward)
          signal.signal(signal.SIGINT, forward)

          out = sys.stderr.buffer
          for line in child.stdout:
              out.write(line)
              out.flush()
              if any(m in line for m in MARKERS):
                  out.write(b"whisper-gpu-guard: Vulkan device lost (GPU reset); stopping backend so systemd restarts it\n")
                  out.flush()
                  # Don't wait for pipe EOF: an ffmpeg grandchild may hold it.
                  # systemd's control-group kill reaps anything left over.
                  child.terminate()
                  try:
                      child.wait(timeout=10)
                  except subprocess.TimeoutExpired:
                      child.kill()
                      child.wait()
                  sys.exit(EXIT_DEVICE_LOST)
          rc = child.wait()
          sys.exit(rc if rc >= 0 else 128 - rc)


      if __name__ == "__main__":
          main()
    '';

  # Silero VAD model for whisper.cpp's built-in voice-activity detection.
  # Pinned via fetchurl rather than downloaded in preStart because the ggml
  # downloader bundled with whisper-cpp predates VAD models — it only knows
  # the ggerganov/whisper.cpp repo, and the VAD weights live under
  # ggml-org/whisper-vad. See docs/wiki/services/whisper-vad-long-audio.md.
  vadModel = pkgs.fetchurl {
    url = "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin";
    hash = "sha256-KZQNmNQrkfvQXOSJ8+z3xy8KQvAn5IdZGaKPtMBOos8=";
  };

  # The 11 s JFK clip shipped in whisper.cpp's source, used by the deep probe.
  probeSample = pkgs.runCommand "whisper-probe-jfk.wav" {} ''
    cp ${pkg.src}/samples/jfk.wav $out
  '';

  vadArgs = lib.optionals cfg.vad.enable [
    "--vad"
    "--vad-model"
    "${vadModel}"
    "--vad-threshold"
    (toString cfg.vad.threshold)
    "--vad-max-speech-duration-s"
    (toString cfg.vad.maxSpeechDurationSeconds)
  ];

  mkBackendService = name: let
    bport = backendPort name;
    mfile = modelFile name;
  in {
    description = "whisper.cpp server (model=${name}, ggml=${cfg.models.${name}})";
    wantedBy = ["multi-user.target"];
    after = ["network-online.target"];
    wants = ["network-online.target"];
    # Restarts are this unit's GPU-reset recovery; never let the start limit
    # park it in `failed`. RestartSteps backs off a genuinely broken start.
    startLimitIntervalSec = 0;

    # whisper-server's --convert shells out to ffmpeg for mp3/m4a/opus → wav.
    path = [pkgs.ffmpeg-headless];

    preStart = ''
      if [ ! -f ${mfile} ]; then
        echo "whisper-server[${name}]: downloading model ${cfg.models.${name}}..."
        cd ${cfg.dataDir}/models
        ${pkg}/bin/whisper-cpp-download-ggml-model ${cfg.models.${name}} .
      fi
    '';

    serviceConfig = {
      User = "whisper-server";
      Group = "whisper-server";
      SupplementaryGroups = ["video" "render"];

      # stdbuf: whisper-server's stdout is block-buffered once it is a pipe.
      ExecStart = lib.concatStringsSep " " ([
          "${gpuGuard}/bin/whisper-gpu-guard"
          "${pkgs.coreutils}/bin/stdbuf"
          "-oL"
          "-eL"
          "${pkg}/bin/whisper-server"
          "--host"
          "127.0.0.1"
          "--port"
          (toString bport)
          "--model"
          mfile
          "--inference-path"
          cfg.inferencePath
          "--threads"
          (toString cfg.threads)
          "--convert"
          "--tmp-dir"
          "/tmp"
        ]
        ++ vadArgs
        ++ cfg.extraArgs);

      Restart = "on-failure";
      RestartSec = "2s";
      RestartSteps = 5;
      RestartMaxDelaySec = "60s";

      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [cfg.dataDir];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      PrivateTmp = true;
      RestrictSUIDSGID = true;
      RestrictNamespaces = true;
      LockPersonality = true;
      RestrictRealtime = true;
      SystemCallArchitectures = "native";
      RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
    };
  };
in {
  options.homelab.services.whisper-server = {
    enable = lib.mkEnableOption "Self-hosted whisper.cpp transcription server (OpenAI-compatible)";

    port = lib.mkOption {
      type = lib.types.port;
      default = 9875;
      description = ''
        Localhost port for the dispatcher. Backend whisper-server instances
        bind to port + 1, port + 2, … in alphabetical order of the models
        attrset.
      '';
    };

    fqdn = lib.mkOption {
      type = lib.types.str;
      default = "whisper.ablz.au";
      description = ''
        Tailnet-only FQDN proxied to the dispatcher. Cloudflare A record
        points at the host's Tailscale IP via
        homelab.localProxy.tailscaleOnly, so the endpoint is only routable
        from inside the tailnet.
      '';
    };

    models = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        small = "tiny.en";
        medium = "small.en";
        large = "large-v3-turbo";
      };
      example = {
        en = "small.en";
        multi = "large-v3-turbo";
      };
      description = ''
        Mapping of short model alias → ggml model name. One whisper-server
        instance is spawned per entry, loading the named ggml model. The
        dispatcher routes a Dictate request to the instance whose alias
        matches the `model` form field. Aliases should be short and
        memorable since they are typed into the app.

        ggml options (size, English-only marker, notes):
          tiny.en        ~75MB, en, fastest
          base.en        ~142MB, en
          small.en       ~466MB, en, robust to mild noise
          medium.en      ~1.5GB, en, very accurate
          large-v3       ~3GB, multilingual
          large-v3-turbo ~1.6GB, multilingual, faster than v3
      '';
    };

    defaultModel = lib.mkOption {
      type = lib.types.str;
      default = "large";
      description = ''
        Alias used when an incoming request omits the `model` form field or
        sends an unknown alias. Must be a key in `models`.
      '';
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/whisper-server";
      description = "Where GGML model files are downloaded and cached.";
    };

    inferencePath = lib.mkOption {
      type = lib.types.str;
      default = "/v1/audio/transcriptions";
      description = ''
        HTTP path for transcription requests. Defaults to OpenAI's path so
        any OpenAI-compatible client (Dictate Keyboard, Speaches-clients,
        etc.) works without a per-client suffix tweak.
      '';
    };

    threads = lib.mkOption {
      type = lib.types.int;
      default = 4;
      description = "CPU threads for whisper-server's preprocessing/fallback paths.";
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["--language" "en" "--no-fallback"];
      description = "Extra command-line flags passed to every whisper-server backend.";
    };

    probe = {
      hourlyModels = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["large"];
        description = ''
          Model aliases too heavy to transcribe every 10 minutes on the shared
          iGPU. They get a GPU-free /health check every 10 minutes and a real
          transcription hourly; every other alias is transcribed every 10 min.
        '';
      };
      audioCtx = lib.mkOption {
        type = lib.types.ints.positive;
        default = 768;
        description = ''
          Per-request whisper.cpp `audio_ctx` the probes send (1500 = 30 s,
          the default). 768 covers the 11 s probe clip at about half the
          encoder work. whisper-server copies params per request, so this
          never affects real clients.
        '';
      };
    };

    vad = {
      enable =
        lib.mkEnableOption "Silero voice-activity detection"
        // {default = true;};

      threshold = lib.mkOption {
        type = lib.types.float;
        default = 0.5;
        description = ''
          Speech-probability threshold (0.0–1.0). Lower keeps more marginal
          audio; raise it if noisy input produces spurious segments. Car-cabin
          recordings have a continuous noise floor, so leave headroom before
          raising this — see the wiki page for measured behaviour.
        '';
      };

      maxSpeechDurationSeconds = lib.mkOption {
        type = lib.types.int;
        default = 30;
        description = ''
          Auto-split any speech run longer than this many seconds. This is the
          anti-loop control: whisper.cpp degenerates into a repetition loop on
          long single-pass decodes (a 17-minute recording lost its last ~90s to
          a stutter), and capping the run length prevents the decoder reaching
          that state. See docs/wiki/services/whisper-vad-long-audio.md.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.models != {};
        message = "homelab.services.whisper-server.models must define at least one alias.";
      }
      {
        assertion = builtins.hasAttr cfg.defaultModel cfg.models;
        message = "homelab.services.whisper-server.defaultModel (\"${cfg.defaultModel}\") must be a key in models.";
      }
    ];

    users.users.whisper-server = {
      isSystemUser = true;
      group = "whisper-server";
      extraGroups = ["video" "render"];
      home = cfg.dataDir;
      createHome = false;
    };
    users.groups.whisper-server = {};

    users.users.whisper-dispatcher = {
      isSystemUser = true;
      group = "whisper-dispatcher";
    };
    users.groups.whisper-dispatcher = {};

    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0750 whisper-server whisper-server -"
      "d ${cfg.dataDir}/models 0750 whisper-server whisper-server -"
    ];

    # One backend systemd unit per model alias.
    systemd.services =
      lib.listToAttrs (map (n: {
          name = "whisper-server-${n}";
          value = mkBackendService n;
        })
        modelNames)
      // {
        whisper-dispatcher = {
          description = "Whisper multi-model dispatcher (OpenAI-compatible front door)";
          wantedBy = ["multi-user.target"];
          after = ["network-online.target"] ++ (map (n: "whisper-server-${n}.service") modelNames);
          wants = ["network-online.target"];
          environment = {
            HOST = "127.0.0.1";
            PORT = toString cfg.port;
            WHISPER_BACKENDS = backendsEnv;
            WHISPER_DEFAULT = cfg.defaultModel;
          };
          serviceConfig = {
            User = "whisper-dispatcher";
            Group = "whisper-dispatcher";
            ExecStart = "${dispatcher}/bin/whisper-dispatcher";
            Restart = "on-failure";
            RestartSec = "5s";

            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            ProtectClock = true;
            ProtectHostname = true;
            PrivateTmp = true;
            PrivateDevices = true;
            RestrictSUIDSGID = true;
            RestrictNamespaces = true;
            LockPersonality = true;
            RestrictRealtime = true;
            SystemCallArchitectures = "native";
            RestrictAddressFamilies = ["AF_INET" "AF_INET6"];
            MemoryDenyWriteExecute = true;
          };
        };
      };

    homelab.localProxy.hosts = [
      {
        host = cfg.fqdn;
        inherit (cfg) port;
        tailscaleOnly = true;
        maxBodySize = "100M";
        # Long-form transcription holds the request open for minutes: ~4 min for
        # a 17-minute recording even with VAD. nginx's default 60s returned a
        # hard 504 while the backend kept working. See
        # docs/wiki/services/whisper-vad-long-audio.md.
        proxyTimeout = "1800s";
      }
    ];

    homelab.monitoring.monitors = [
      {
        name = "Whisper Server (Tailnet)";
        url = "https://${cfg.fqdn}/";
      }
    ];

    # The GET monitor above only proves nginx and the dispatcher answer; it
    # stayed green for an hour while every transcription returned 500 after a
    # GPU reset (2026-12-05). This transcribes a real clip on every model.
    # Two probes, because a heavy model's encoder pass on the shared 2-CU iGPU
    # is itself a GPU-reset trigger: every reset on 2026-12-05/06 began within
    # seconds of the 10-minute probe's large run. Light models are transcribed
    # every 10 min. Heavy models only get a GPU-free /health check every
    # 10 min (backend up, model loaded) and a real transcription hourly.
    # Each run sends audio_ctx (768 of 1500 frames, still covering the 11 s
    # clip), which roughly halves the encoder work. Both windows tolerate one
    # failed round (a self-healing reset) and page on the second.
    # See docs/wiki/services/whisper-gpu-reset.md.
    homelab.monitoring.deepProbes = let
      check = "${pkgs.callPackage ./probes/check-whisper.nix {}}/bin/check-whisper";
      heavy = lib.filter (n: lib.elem n cfg.probe.hourlyModels) modelNames;
      light = lib.filter (n: !(lib.elem n cfg.probe.hourlyModels)) modelNames;
      transcribeArgs = [
        "--audio-ctx"
        (toString cfg.probe.audioCtx)
        "https://${cfg.fqdn}${cfg.inferencePath}"
        "${probeSample}"
        "ask not what your country"
      ];
      units = map (n: "whisper-server-${n}.service");
    in
      [
        {
          # Name kept from the single-probe design: Kuma monitor 143.
          name = "Whisper transcription";
          command = lib.escapeShellArgs ([check]
            ++ lib.concatMap (n: ["--health" "${n}=http://127.0.0.1:${toString (backendPort n)}"]) heavy
            ++ transcribeArgs
            ++ light);
          # DOWN 1200 + 8*60s = 28 min after the last success: the second
          # consecutive failed round. The old 900 + 5*60s window equalled two
          # cadences and paged DOWN/UP a second apart after one lost round.
          interval = "10m";
          intervalSecs = 1200;
          maxretries = 8;
          timeout = "300s";
          requiresUnit = ["whisper-dispatcher.service"] ++ units modelNames;
          serviceConfig.DynamicUser = true;
        }
      ]
      ++ lib.optional (heavy != []) {
        name = "Whisper large-model transcription";
        command = lib.escapeShellArgs ([check] ++ transcribeArgs ++ heavy);
        # DOWN 7800 + 10*60s = 2h20m after the last success: the second
        # consecutive failed hourly round.
        interval = "1h";
        intervalSecs = 7800;
        maxretries = 10;
        timeout = "300s";
        requiresUnit = ["whisper-dispatcher.service"] ++ units heavy;
        serviceConfig.DynamicUser = true;
      };

    # A single GPU reset is self-healing and does not page. A backend that
    # keeps restarting pages via alerting.nix unitHealthAlert.restartBudgets
    # (Grafana on doc2 only builds rules from doc2's own config, so an
    # errorPatterns entry here would never fire).
    homelab.monitoring.errorPatterns = [];
  };
}
