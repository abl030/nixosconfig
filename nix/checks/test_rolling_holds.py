#!/usr/bin/env python3
"""Replay the rolling updater's package-hold logic with a mocked nix.

The hold functions are taken from the real script source. `nix` is a shell
function that answers from fixture files, so no build, network or store access
happens. Covers release, auto-hold (including every refusal guard and the climb from a
non-top-level library to the top-level package above it), input holds (a
flake input whose nixpkgs follows ours, pinned to the rev it last built on,
found by a failed drv name or by an evaluation-error probe), the
nixpkgs-held re-pin, and the nightly hold summary.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SOURCE = Path(os.environ.get("ROLLING_UPDATE_SOURCE", ROOT / "scripts/rolling_flake_update.sh"))
AUDIT = Path(os.environ.get("NIXPKGS_FOLLOWS_AUDIT", ROOT / "nix/checks/nixpkgs-follows-audit.py"))
FUNCTIONS = (
    "locked_input_ref", "valid_hold_name", "held_names", "held_inputs", "nixpkgs_following_inputs",
    "follows_line", "pinned_line", "replace_input_line", "pin_held_nixpkgs", "drv_name", "drv_pname",
    "drv_is_fixed_output", "fod_failure_is_deterministic", "build_failures", "drv_depends_on", "drv_is_top_level",
    "release_holds", "input_eval_error", "auto_hold_inputs", "auto_hold_failures",
    "hold_summary",
)
BASE_REV = "a" * 40
CAND_REV = "b" * 40
OLD_HELD_REV = "c" * 40
HERMES_REF = f"github:nousresearch/hermes-agent/{'d' * 40}"
CAND = f"github:NixOS/nixpkgs/{CAND_REV}"


def lock(nixpkgs, held):
    def node(rev):
        return {"locked": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "rev": rev}}
    return json.dumps({"root": "root", "version": 7, "nodes": {
        "root": {"inputs": {"nixpkgs": "nixpkgs", "nixpkgs-held": "nixpkgs-held",
                            "hermes-agent": "hermes-agent", "lrclib-src": "lrclib-src"}},
        "nixpkgs": node(nixpkgs), "nixpkgs-held": node(held),
        # An input whose nixpkgs follows ours (holdable) and a plain source input.
        "hermes-agent": {"inputs": {"nixpkgs": ["nixpkgs"]}, "locked": {
            "type": "github", "owner": "nousresearch", "repo": "hermes-agent", "rev": "d" * 40}},
        "lrclib-src": {"locked": {"type": "github", "owner": "tranxuanthang", "repo": "lrclib", "rev": "e" * 40}}}})


def pinned_line(inp, rev):
    return (f'      inputs.nixpkgs.url = "github:NixOS/nixpkgs/{rev}"; # NIXPKGS-OWN-OK: {inp} — auto input hold'
            ' by rolling-flake-update; released once it builds on our nixpkgs')


def flake_nix(held_rev, hermes_follows):
    # A github: value means hermes-agent is input-held (its nixpkgs pinned).
    if hermes_follows.startswith("github:"):
        hermes_line = pinned_line("hermes-agent", hermes_follows.rsplit("/", 1)[1])
    else:
        hermes_line = f'      inputs.nixpkgs.follows = "{hermes_follows}";'
    return (f'  inputs = {{\n    nixpkgs-held.url = "github:NixOS/nixpkgs/{held_rev}";\n'
            '    hermes-agent = {\n      url = "github:nousresearch/hermes-agent";\n'
            f'{hermes_line}\n    }};\n'
            '    lrclib-src = {\n      url = "github:tranxuanthang/lrclib";\n      flake = false;\n    };\n  };\n')


def failure(drv, reason):
    return f"error: Cannot build '/nix/store/{'0' * 32}-{drv}.drv'.\n       Reason: {reason}\n       Output paths:\n"


ROOT_FAIL = "builder failed with exit code 1."
DEP_FAIL = "1 dependency failed."

PRELUDE = r'''
set -euo pipefail
HELD_FILE=nix/held-packages.json
HELD_INPUT=nixpkgs-held
HOLD_MAX_AUTO=3
HOLD_MAX_CLIMB=6
HOLD_STALE_DAYS=30
HOLD_NOTIFY=0
TAG=nix-rolling
DATE=2026-10-14
WORK_DIR=$PWD/work
SUMMARY_LINES=()
log() { printf '%s\n' "$*" >> messages; }
nix() {
  printf 'nix %s\n' "$*" >> calls
  case "$1 $2" in
    "derivation show")
      local f="drvs/${3##*/}.json"
      [ -f "$f" ] && cat "$f" && return 0
      return 1 ;;
    "eval --raw")
      local v
      v="$(jq -er --arg k "$3" '.[$k]' evals.json)" || return 1
      printf '%s' "$v" ;;
    "eval --override-input")
      # Input eval probe: eval --override-input nixpkgs <ref> --impure --raw <input ref>#default.drvPath
      local v
      v="$(jq -er --arg k "$4 $7" '.[$k]' input-evals.json)" || {
        echo "error: flake does not provide attribute 'default'" >&2; return 1; }
      case "$v" in error:*) printf '       %s\n' "$v" >&2; return 1 ;; esac
      printf '%s' "$v" ;;
    "build --no-link")
      local attr="${4##*#}"
      # Input release: build --no-link --impure --override-input nixpkgs <ref> <input ref>
      [ "$4" = "--override-input" ] && attr="input:$7"
      grep -Fxq -- "$attr" buildable ;;
    "flake lock")
      local rev
      rev="$(sed -nE 's|^    nixpkgs-held\.url = "github:NixOS/nixpkgs/([0-9a-f]{40})";$|\1|p' flake.nix)"
      jq --arg r "$rev" '.nodes["nixpkgs-held"].locked.rev = $r' flake.lock > flake.lock.tmp && mv flake.lock.tmp flake.lock ;;
    *) return 97 ;;
  esac
}
nix-store() {
  printf 'nix-store %s\n' "$*" >> calls
  if [ "$1" = "--realise" ]; then
    # A fixture log means the retry fails with that output; none means it passes.
    local r="realise/${2##*/}"
    [ -f "$r" ] || return 0
    cat "$r"
    return 1
  fi
  [ "$1 $2" = "--query --requisites" ] || return 97
  local f="closures/${3##*/}"
  printf '%s\n' "$3"
  [ -f "$f" ] && cat "$f"
  return 0
}
'''


def drv_json(pname=None, fod=False, structured=False):
    env = {"name": "x"}
    if pname:
        env["pname"] = pname
    if fod:
        env["outputHash"] = "sha256-x"
    if structured:
        # __structuredAttrs: .env holds only output paths; pname moves under .structuredAttrs.
        return json.dumps({"derivations": {"x.drv": {
            "env": {"out": "/nix/store/x"}, "outputs": {"out": {"path": "/nix/store/x"}},
            "structuredAttrs": {**env, "env": {}}}}})
    return json.dumps({"/nix/store/x.drv": {"env": env, "outputs": {"out": {"path": "/nix/store/x"}}}})


def store(drv):
    return f"/nix/store/{'0' * 32}-{drv}.drv"


def run_case(root, bash, functions, *, held, body, log_text="", drvs=None, evals=None, input_evals=None,
             buildable=(), held_rev=OLD_HELD_REV, closures=None, realise=None, hermes_follows="nixpkgs"):
    for name in ("calls", "messages"):
        (root / name).write_text("")
    shutil.rmtree(root / "drvs", ignore_errors=True)
    (root / "drvs").mkdir()
    shutil.rmtree(root / "work", ignore_errors=True)
    (root / "work").mkdir()
    shutil.rmtree(root / "closures", ignore_errors=True)
    (root / "closures").mkdir()
    for drv, inputs in (closures or {}).items():
        (root / "closures" / f"{'0' * 32}-{drv}.drv").write_text("".join(f"{store(i)}\n" for i in inputs))
    shutil.rmtree(root / "realise", ignore_errors=True)
    (root / "realise").mkdir()
    for drv, text in (realise or {}).items():
        (root / "realise" / f"{'0' * 32}-{drv}.drv").write_text(text)
    for drv, data in (drvs or {}).items():
        (root / "drvs" / f"{'0' * 32}-{drv}.drv.json").write_text(data)
    (root / "evals.json").write_text(json.dumps(evals or {}))
    (root / "input-evals.json").write_text(json.dumps(input_evals or {}))
    (root / "buildable").write_text("".join(f"{b}\n" for b in buildable))
    (root / "build.log").write_text(log_text)
    (root / "nix/held-packages.json").write_text(json.dumps(held))
    (root / "work/held.start.json").write_text(json.dumps(held))
    (root / "flake.lock").write_text(lock(CAND_REV, held_rev))
    (root / "base.lock").write_text(lock(BASE_REV, held_rev))
    (root / "flake.nix").write_text(flake_nix(held_rev, hermes_follows))
    script = root / "replay.sh"
    script.write_text(PRELUDE + "\n".join(functions) + "\n" + body
                      + '\nprintf "%s\\n" "${SUMMARY_LINES[@]:-}" > summary\necho "$HOLD_NOTIFY" > notify\n')
    env = {"PATH": str(root / "bin"), "HOME": str(root), "LC_ALL": "C.UTF-8"}
    result = subprocess.run([bash, "--noprofile", "--norc", str(script)], cwd=root, env=env,
                            text=True, capture_output=True, timeout=20)
    assert result.returncode == 0, (body, result.stderr, (root / "messages").read_text())
    return {
        "held": json.loads((root / "nix/held-packages.json").read_text()),
        "flake": (root / "flake.nix").read_text(),
        "lock_held": json.loads((root / "flake.lock").read_text())["nodes"]["nixpkgs-held"]["locked"]["rev"],
        "messages": (root / "messages").read_text(),
        "summary": (root / "summary").read_text().splitlines(),
        "notify": (root / "notify").read_text().strip(),
    }


def main():
    source = SOURCE.read_text()
    functions = []
    for name in FUNCTIONS:
        match = re.search(r"^" + name + r"\(\) \{\n.*?^}", source, re.M | re.S)
        assert match, name
        functions.append(match.group())
    bash = shutil.which("bash")
    assert bash
    zotero = {"since": "2026-10-14", "added_by": "manual", "reason": "r", "tracking": "t"}
    leaf_log = failure("zotero-10.0.4", ROOT_FAIL) + failure("home-manager-path", DEP_FAIL) \
        + failure("zotero-10.0.4-fish-completions", DEP_FAIL)
    leaf_drvs = {"zotero-10.0.4": drv_json("zotero"), "home-manager-path": drv_json(),
                 "zotero-10.0.4-fish-completions": drv_json()}
    leaf_evals = {f"{CAND}#zotero.name": "zotero-10.0.4",
                  f"github:NixOS/nixpkgs/{BASE_REV}#zotero.name": "zotero-10.0.2"}
    auto = 'rc=0; auto_hold_failures build.log base.lock || rc=$?; echo "$rc" > rc\n'

    with tempfile.TemporaryDirectory(prefix="rolling-holds-fixture-") as temp:
        root = Path(temp)
        (root / "nix").mkdir()
        (root / "bin").mkdir()
        for command in ("awk", "cat", "cp", "date", "grep", "jq", "mv", "sed", "sort"):
            resolved = shutil.which(command)
            assert resolved, command
            (root / "bin" / command).symlink_to(resolved)

        def rc():
            return (root / "rc").read_text().strip()

        # Release: a held package that builds on the candidate is dropped.
        out = run_case(root, bash, functions, held={"zotero": zotero}, buildable=["zotero"],
                       body="release_holds build.log\n")
        assert out["held"] == {}, out
        out = run_case(root, bash, functions, held={"zotero": zotero}, body="release_holds build.log\n")
        assert out["held"] == {"zotero": zotero}, out

        # Auto-hold of a leaf with no hold active re-pins nixpkgs-held to the base rev.
        out = run_case(root, bash, functions, held={}, body=auto, log_text=leaf_log, drvs=leaf_drvs,
                       evals=leaf_evals)
        assert rc() == "0", out["messages"]
        assert list(out["held"]) == ["zotero"] and out["held"]["zotero"]["added_by"] == "rolling-flake-update", out
        assert BASE_REV in out["flake"] and out["lock_held"] == BASE_REV, out

        # With a hold already active, the existing nixpkgs-held pin is kept.
        other = {"other": zotero}
        evals = {**leaf_evals, f"github:NixOS/nixpkgs/{OLD_HELD_REV}#zotero.name": "zotero-10.0.1"}
        out = run_case(root, bash, functions, held=other, body=auto, log_text=leaf_log, drvs=leaf_drvs,
                       evals=evals)
        assert rc() == "0" and set(out["held"]) == {"other", "zotero"}, out
        assert out["lock_held"] == OLD_HELD_REV and BASE_REV not in out["flake"], out

        # Fetch (fixed-output) roots: retried once. A fetch that fails the same
        # way with no network/hash error climbs to the package above it
        # (2026-11-06 neovide: wrong source hash, so no Cargo.lock to vendor).
        staging = "neovide-0.17.1-vendor-staging"
        fod_log = failure(staging, ROOT_FAIL) + failure("neovide-0.17.1-vendor", DEP_FAIL) \
            + failure("neovide-0.17.1", DEP_FAIL) + failure("home-manager-path", DEP_FAIL)
        fod_drvs = {staging: drv_json(fod=True), "neovide-0.17.1-vendor": drv_json(),
                    "neovide-0.17.1": drv_json("neovide"), "home-manager-path": drv_json()}
        fod_closures = {"neovide-0.17.1-vendor": [staging], "neovide-0.17.1": ["neovide-0.17.1-vendor", staging],
                        "home-manager-path": ["neovide-0.17.1", "neovide-0.17.1-vendor", staging]}
        fod_evals = {f"{CAND}#neovide.name": "neovide-0.17.1",
                     f"github:NixOS/nixpkgs/{BASE_REV}#neovide.name": "neovide-0.17.0"}
        cargo_fail = ("Compiling rustls and openssl-sys crates listed\n"
                      "FileNotFoundError: [Errno 2] No such file or directory: 'Cargo.lock'\n")
        out = run_case(root, bash, functions, held={}, body=auto, log_text=fod_log, drvs=fod_drvs,
                       evals=fod_evals, closures=fod_closures, realise={staging: cargo_fail})
        assert rc() == "0", out["messages"]
        assert "fails the same way on retry" in out["messages"], out["messages"]
        assert list(out["held"]) == ["neovide"] and out["lock_held"] == BASE_REV, out
        fod_refusals = {
            "passed on retry": None,
            "hit a hash mismatch": "error: hash mismatch in fixed-output derivation '/nix/store/x.drv':\n",
            "hit a network error": "curl: (6) Could not resolve host: static.crates.io\n",
        }
        for why, text in fod_refusals.items():
            out = run_case(root, bash, functions, held={}, body=auto, log_text=fod_log, drvs=fod_drvs,
                           evals=fod_evals, closures=fod_closures,
                           realise={staging: text} if text else None)
            assert rc() == "1", (why, out["messages"])
            assert f"fixed-output) failure that {why}" in out["messages"], (why, out["messages"])
            assert out["held"] == {} and out["lock_held"] == OLD_HELD_REV, (why, out)

        # Refusals: each leaves the hold list and pin untouched.
        refusals = {
            "library": (failure("openssl-3.5", ROOT_FAIL) + failure("curl-8.1", DEP_FAIL),
                        {"openssl-3.5": drv_json("openssl"), "curl-8.1": drv_json("curl")},
                        {f"{CAND}#openssl.name": "openssl-3.5"}, "depends on"),
            "fetch": (failure("source", ROOT_FAIL), {"source": drv_json("zotero", fod=True)},
                      {f"{CAND}#zotero.name": "source"}, "fixed-output"),
            "not top-level": (leaf_log, leaf_drvs, {f"{CAND}#zotero.name": "zotero-10.0.5"}, "not nixpkgs"),
            "too many": ("".join(failure(f"p{i}-1", ROOT_FAIL) for i in range(4)), {}, {}, "only 1-3"),
            "nothing": (failure("home-manager-path", DEP_FAIL), {}, {}, "0 root"),
            "no pname": (failure("weird", ROOT_FAIL), {"weird": drv_json()}, {}, "no usable pname"),
            "structured attrs": (failure("python3.14-foo-1.0-post9", ROOT_FAIL),
                                 {"python3.14-foo-1.0-post9": drv_json("foo", structured=True)}, {},
                                 "not nixpkgs' top-level foo"),
        }
        for label, (log_text, drvs, evals, why) in refusals.items():
            out = run_case(root, bash, functions, held={}, body=auto, log_text=log_text, drvs=drvs,
                           evals={**leaf_evals, **evals} if label != "not top-level" else evals)
            assert rc() == "1", (label, out["messages"])
            assert why in out["messages"], (label, out["messages"])
            assert out["held"] == {} and out["lock_held"] == OLD_HELD_REV, (label, out)

        # Climb: a non-top-level library root holds the top-level package above it.
        lib = "python3.14-pyopenjtalk-plus-0.4.1-post9"
        climb_log = failure(lib, ROOT_FAIL) + failure("piper-tts-1.8.0", DEP_FAIL) \
            + failure("calibre-9.16.0", DEP_FAIL) + failure("unit-shelfarr-calibre.service", DEP_FAIL)
        climb_drvs = {lib: drv_json("pyopenjtalk-plus", structured=True), "piper-tts-1.8.0": drv_json("piper-tts"),
                      "calibre-9.16.0": drv_json("calibre"), "unit-shelfarr-calibre.service": drv_json()}
        climb_closures = {"piper-tts-1.8.0": [lib], "calibre-9.16.0": ["piper-tts-1.8.0", lib],
                          "unit-shelfarr-calibre.service": ["calibre-9.16.0", "piper-tts-1.8.0", lib]}
        climb_evals = {f"{CAND}#calibre.name": "calibre-9.16.0", f"{CAND}#piper-tts.name": "piper-tts-1.8.0",
                       f"github:NixOS/nixpkgs/{BASE_REV}#calibre.name": "calibre-9.15.0"}
        out = run_case(root, bash, functions, held={}, body=auto, log_text=climb_log, drvs=climb_drvs,
                       evals=climb_evals, closures=climb_closures)
        assert rc() == "0", out["messages"]
        assert list(out["held"]) == ["calibre"], out
        assert "because a dependency did not build" in out["held"]["calibre"]["reason"], out
        assert out["lock_held"] == BASE_REV, out

        # Climb refusals leave the hold list and pin untouched.
        wide = [f"app{i}-1" for i in range(7)]
        kmod = "linux-7.3-modules"
        climb_refusals = {
            "too wide": (failure(lib, ROOT_FAIL) + "".join(failure(w, DEP_FAIL) for w in wide),
                         {lib: drv_json("pyopenjtalk-plus"), **{w: drv_json(w[:-2]) for w in wide}},
                         {w: [lib] for w in wide}, climb_evals, "only 6 can be climbed"),
            "top not top-level": (climb_log, climb_drvs, climb_closures,
                                  {**climb_evals, f"{CAND}#calibre.name": "calibre-9.17.0"},
                                  "failed above a library but is not nixpkgs' top-level calibre"),
            "unholdable sibling root": (climb_log + failure(kmod, ROOT_FAIL) + failure("initrd-linux-7.3", DEP_FAIL),
                                        {**climb_drvs, kmod: drv_json("linux-modules"),
                                         "initrd-linux-7.3": drv_json()},
                                        {**climb_closures, "initrd-linux-7.3": [kmod]}, climb_evals,
                                        "and no top-level package above it failed"),
        }
        for label, (log_text, drvs, closures, evals, why) in climb_refusals.items():
            out = run_case(root, bash, functions, held={}, body=auto, log_text=log_text, drvs=drvs,
                           evals=evals, closures=closures)
            assert rc() == "1", (label, out["messages"])
            assert why in out["messages"], (label, out["messages"])
            assert out["held"] == {} and out["lock_held"] == OLD_HELD_REV, (label, out)

        # Input hold (2026-11-14): nixpkgs broke an override inside hermes-agent,
        # an input whose nixpkgs follows ours. Pin its nixpkgs to the base rev;
        # the shared nixpkgs-held pin and package holds are left alone.
        pinned = pinned_line("hermes-agent", BASE_REV)
        follows = '      inputs.nixpkgs.follows = "nixpkgs";'
        inputs_body = 'rc=0; auto_hold_inputs build.log base.lock || rc=$?; echo "$rc" > rc\n'
        hermes_log = failure("patchelf-0.15.2", ROOT_FAIL) + failure("pnpm-12.15.0", DEP_FAIL) \
            + failure("hermes-agent-inputs.json", DEP_FAIL) + failure("hermes-agent-0.0.0", DEP_FAIL) \
            + failure("lrclib-0.1.0", ROOT_FAIL) + failure("system-path", DEP_FAIL)
        for start in ({}, {"zotero": zotero}):
            out = run_case(root, bash, functions, held=start, body=inputs_body, log_text=hermes_log)
            assert rc() == "0", out["messages"]
            assert out["held"]["hermes-agent"]["kind"] == "input", out
            assert out["held"]["hermes-agent"]["rev"] == BASE_REV, out
            assert "hermes-agent-0.0.0" in out["held"]["hermes-agent"]["reason"], out
            assert pinned in out["flake"] and follows not in out["flake"], out["flake"]
            assert out["lock_held"] == OLD_HELD_REV and OLD_HELD_REV in out["flake"], out
            assert set(out["held"]) == {"hermes-agent", *start}, out
        # The held flake.nix must pass the real nixpkgs-follows audit once the
        # lock gives hermes-agent its own nixpkgs (2026-11-15: the unmarked pin
        # failed the audit and core reverted anyway). Without the marker it fails.
        held_lock = json.loads(lock(CAND_REV, OLD_HELD_REV))
        held_lock["nodes"]["hermes-agent"]["inputs"]["nixpkgs"] = "nixpkgs_2"
        held_lock["nodes"]["nixpkgs_2"] = {"locked": {"type": "github", "owner": "NixOS", "repo": "nixpkgs",
                                                      "rev": BASE_REV}}
        (root / "audit.lock").write_text(json.dumps(held_lock))
        for text, want in ((out["flake"], 0), (out["flake"].split(" # NIXPKGS-OWN-OK")[0] + ";\n", 1)):
            (root / "audit.nix").write_text(text)
            audit = subprocess.run([sys.executable, str(AUDIT), str(root / "audit.lock"), str(root / "audit.nix")],
                                   text=True, capture_output=True, timeout=20)
            assert audit.returncode == want, (want, text, audit.stdout, audit.stderr)
        # Only <input> or <input>-<version> names count; an input that does not
        # follow our nixpkgs (lrclib-src) is never held; nothing to hold -> 1.
        for log_text in (failure("hermes-agent-inputs.json", DEP_FAIL), failure("lrclib-src-1", ROOT_FAIL),
                         failure("home-manager-path", DEP_FAIL), ""):
            out = run_case(root, bash, functions, held={}, body=inputs_body, log_text=log_text)
            assert rc() == "1" and out["held"] == {} and follows in out["flake"], (log_text, out)
        # Evaluation-time failure (2026-12-09/10): codex-cli-nix asked for the
        # removed libz, so no drv failed and nothing named the input. The probe
        # holds an input that fails to evaluate on the candidate with the error
        # in the log and evaluates on the base rev.
        libz = "error: 'libz' has been removed as it is an unmaintained fork of zlib."
        eval_log = ("\x1b[31;1merror:\x1b[0m\n       … while evaluating the option `home.activation.installPackages.data':\n"
                    f"       \x1b[31;1merror:\x1b[0m {libz[7:]}\n")
        cand_key, base_key = f"{CAND} {HERMES_REF}#default.drvPath", f"github:NixOS/nixpkgs/{BASE_REV} {HERMES_REF}#default.drvPath"
        good = {cand_key: libz, base_key: "/nix/store/x-hermes.drv"}
        out = run_case(root, bash, functions, held={}, body=inputs_body, log_text=eval_log, input_evals=good)
        assert rc() == "0", out["messages"]
        assert out["held"]["hermes-agent"]["kind"] == "input" and out["held"]["hermes-agent"]["rev"] == BASE_REV, out
        assert "failed to evaluate" in out["held"]["hermes-agent"]["reason"], out
        assert "'libz' has been removed" in out["held"]["hermes-agent"]["reason"], out
        assert pinned in out["flake"] and follows not in out["flake"], out["flake"]
        # The error near the top of a large log (2026-12-11: line 347 of 109 KB).
        # grep -q quits at the match, sed gets SIGPIPE, and pipefail used to read
        # that as "not in the log", so the hold was dropped.
        big_log = eval_log + "".join(f"       building '/nix/store/{i:032d}-filler.drv'...\n" for i in range(4000))
        out = run_case(root, bash, functions, held={}, body=inputs_body, log_text=big_log, input_evals=good)
        assert rc() == "0" and out["held"]["hermes-agent"]["kind"] == "input", out["messages"]
        # Same for a closure query: a match at the top of thousands of paths.
        big = [f"dep{i}" for i in range(20000)]
        out = run_case(root, bash, functions, held={}, closures={"top": big},
                       body=f'rc=0; drv_depends_on {store("top")} {store("dep0")} || rc=$?; echo "$rc" > rc\n')
        assert rc() == "0", out["messages"]
        # Refused: base fails too (holding cannot help); the error is not the
        # one in the log; the candidate evaluates fine.
        for label, evals_, text in (
            ("base fails", {cand_key: libz, base_key: libz}, eval_log),
            ("other error", {cand_key: "error: attribute 'foo' missing", base_key: "/nix/store/x"}, eval_log),
            ("not in log", good, "error: something else entirely broke\n"),
            ("evaluates", {cand_key: "/nix/store/y", base_key: "/nix/store/x"}, eval_log),
        ):
            out = run_case(root, bash, functions, held={}, body=inputs_body, log_text=text, input_evals=evals_)
            assert rc() == "1" and out["held"] == {} and follows in out["flake"], (label, out)
        # A block whose layout is not the one-line follows form is refused untouched.
        out = run_case(root, bash, functions, held={}, body=inputs_body, log_text=hermes_log,
                       hermes_follows="nixpkgs-other")
        assert rc() == "1" and "could not pin hermes-agent" in out["messages"] and out["held"] == {}, out
        # An input hold does not count as a package hold: a later package hold
        # still re-pins nixpkgs-held to the base rev.
        hermes_held = {"kind": "input", "rev": BASE_REV, "since": "2026-11-14", "added_by": "rolling-flake-update",
                       "reason": "r", "tracking": ""}
        out = run_case(root, bash, functions, held={"hermes-agent": hermes_held}, body=auto,
                       log_text=leaf_log, drvs=leaf_drvs, evals=leaf_evals)
        assert rc() == "0" and set(out["held"]) == {"hermes-agent", "zotero"}, out
        assert out["lock_held"] == BASE_REV, out
        # Release: builds on the candidate -> follows ours again; else kept.
        out = run_case(root, bash, functions, held={"hermes-agent": hermes_held}, body="release_holds build.log\n",
                       buildable=[f"input:{HERMES_REF}"], hermes_follows=f"github:NixOS/nixpkgs/{BASE_REV}")
        assert out["held"] == {}, out
        assert follows in out["flake"] and pinned not in out["flake"], out["flake"]
        out = run_case(root, bash, functions, held={"hermes-agent": hermes_held}, body="release_holds build.log\n",
                       hermes_follows=f"github:NixOS/nixpkgs/{BASE_REV}")
        assert out["held"] == {"hermes-agent": hermes_held} and pinned in out["flake"], out
        assert "still fails" in out["messages"], out["messages"]
        out = run_case(root, bash, functions, held={},
                       body='printf "{}\\n" > work/held.start.json\n'
                            'printf \'{"hermes-agent": {"kind": "input"}}\\n\' > nix/held-packages.json\nhold_summary\n')
        assert any(line.startswith("🧊 hold added — hermes-agent") for line in out["summary"]), out

        # Already held and still failing: refuse (the hold did not fix it).
        out = run_case(root, bash, functions, held={"zotero": zotero}, body=auto, log_text=leaf_log,
                       drvs=leaf_drvs, evals=leaf_evals)
        assert rc() == "1" and "already held" in out["messages"], out["messages"]

        # Summary: added and released notify; a fresh hold lists its age quietly.
        body = 'hold_summary\n'
        out = run_case(root, bash, functions, held={"zotero": zotero},
                       body='printf "{}\\n" > work/held.start.json\n' + body)
        assert any(line.startswith("🧊 hold added — zotero") for line in out["summary"]), out
        assert out["notify"] == "1", out
        out = run_case(root, bash, functions, held={}, body='printf \'{"zotero": {}}\\n\' > work/held.start.json\n' + body)
        assert "🔓 hold released — zotero builds on current nixpkgs" in out["summary"] and out["notify"] == "1", out
        out = run_case(root, bash, functions, held={"zotero": {**zotero, "since": "2026-10-10"}}, body=body)
        assert out["summary"] == ["🧊 held zotero 4d (t)"] and out["notify"] == "0", out
        # Stale holds warn every night and notify on day 30, 37, 44, ...
        out = run_case(root, bash, functions, held={"zotero": {**zotero, "since": "2026-09-14"}}, body=body)
        assert out["summary"][0].startswith("⚠️ held zotero 30d") and out["notify"] == "1", out
        out = run_case(root, bash, functions, held={"zotero": {**zotero, "since": "2026-09-13"}}, body=body)
        assert out["summary"][0].startswith("⚠️ held zotero 31d") and out["notify"] == "0", out
    print("rolling package-hold replay: ok")


if __name__ == "__main__":
    main()
