# Deep probe for whisper-server: transcribe a known clip through the public
# front door (nginx -> dispatcher -> backend) once per model alias and check
# the words come back. A GET of / stays 200 while a backend whose Vulkan
# context died after a GPU reset answers 500 to every transcription
# (2026-12-05). See docs/wiki/services/whisper-gpu-reset.md.
{pkgs}:
pkgs.writeShellApplication {
  name = "check-whisper";
  runtimeInputs = [pkgs.curl pkgs.gnugrep];
  text = ''
    # usage: check-whisper <url> <sample.wav> <expected-phrase> <model>...
    url=$1
    sample=$2
    expect=$3
    shift 3

    fail=0
    for model in "$@"; do
      if ! out=$(curl -sS --max-time 90 -w '\n%{http_code}' \
        -F "file=@$sample" -F "model=$model" -F response_format=json "$url"); then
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
