# Deep probe for whisper-server: transcribe a known clip through the public
# front door (nginx -> dispatcher -> backend) once per model alias and check
# the words come back. A GET of / stays 200 while a backend whose Vulkan
# context died after a GPU reset answers 500 to every transcription
# (2026-12-05). --health checks a backend's /health instead, which needs no GPU
# work: 200 only once the model is loaded. See
# docs/wiki/services/whisper-gpu-reset.md.
{pkgs}:
pkgs.writeShellApplication {
  name = "check-whisper";
  runtimeInputs = [pkgs.curl pkgs.gnugrep];
  text = ''
    # usage: check-whisper [--audio-ctx N] [--health NAME=URL]...
    #                      <url> <sample.wav> <expected-phrase> [model]...
    audio_ctx=
    health=()
    while [ $# -gt 0 ]; do
      case "$1" in
        --audio-ctx) audio_ctx=$2; shift 2 ;;
        --health) health+=("$2"); shift 2 ;;
        *) break ;;
      esac
    done
    url=$1
    sample=$2
    expect=$3
    shift 3

    fail=0
    for entry in "''${health[@]}"; do
      name=''${entry%%=*}
      hurl=''${entry#*=}
      if code=$(curl -sS -o /dev/null --max-time 10 -w '%{http_code}' "$hurl/health") && [ "$code" = 200 ]; then
        echo "check-whisper: model=$name health ok"
      else
        echo "check-whisper: model=$name: /health HTTP ''${code:-none} (backend down or model not loaded)" >&2
        fail=1
      fi
    done

    extra=()
    if [ -n "$audio_ctx" ]; then
      extra=(-F "audio_ctx=$audio_ctx")
    fi
    for model in "$@"; do
      if ! out=$(curl -sS --max-time 90 -w '\n%{http_code}' \
        -F "file=@$sample" -F "model=$model" -F response_format=json "''${extra[@]}" "$url"); then
        echo "check-whisper: model=$model: request failed (no HTTP response)" >&2
        fail=1
        continue
      fi
      code=''${out##*$'\n'}
      body=''${out%$'\n'*}
      if [ "$code" != 200 ]; then
        echo "check-whisper: model=$model: HTTP $code: ''${body:0:300}" >&2
        fail=1
      elif ! grep -qiF -- "$expect" <<<"$body"; then
        echo "check-whisper: model=$model: transcript missing '$expect': ''${body:0:300}" >&2
        fail=1
      else
        echo "check-whisper: model=$model ok"
      fi
    done
    exit "$fail"
  '';
}
