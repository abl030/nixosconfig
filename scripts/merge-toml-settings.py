#!/usr/bin/env python3
"""Merge managed table keys into a mutable TOML file without rewriting it."""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import stat
import tempfile
from pathlib import Path
from typing import Any

import tomllib

TABLE_RE = re.compile(r"^\s*\[\[?([^]]+)\]\]?\s*(?:#.*)?$")


def toml_value(value: Any) -> str:
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return str(value)
    if isinstance(value, list):
        return "[" + ", ".join(toml_value(item) for item in value) + "]"
    if isinstance(value, dict):
        entries = [
            f"{json.dumps(str(key))} = {toml_value(item)}"
            for key, item in value.items()
        ]
        return "{ " + ", ".join(entries) + " }"
    raise ValueError(f"unsupported TOML value: {value!r}")


def table_bounds(lines: list[str], section: str) -> tuple[int, int] | None:
    if section == "__root__":
        for index, line in enumerate(lines):
            if TABLE_RE.match(line.rstrip("\n")):
                return -1, index
        return -1, len(lines)
    start = None
    for index, line in enumerate(lines):
        match = TABLE_RE.match(line.rstrip("\n"))
        if start is None:
            if match and match.group(1) == section:
                start = index
        elif match:
            return start, index
    return None if start is None else (start, len(lines))


def remove_tables(lines: list[str], sections: list[str]) -> None:
    """Remove exact TOML tables and their descendant tables."""
    headers: list[tuple[int, str]] = []
    for index, line in enumerate(lines):
        match = TABLE_RE.match(line.rstrip("\n"))
        if match:
            headers.append((index, match.group(1)))

    ranges = []
    for position, (start, name) in enumerate(headers):
        if any(
            name == section or name.startswith(f"{section}.") for section in sections
        ):
            end = (
                headers[position + 1][0] if position + 1 < len(headers) else len(lines)
            )
            ranges.append((start, end))

    for start, end in reversed(ranges):
        del lines[start:end]


def merge_text(text: str, settings: dict[str, Any]) -> str:
    lines = text.splitlines(keepends=True)
    remove_sections = settings.get("__remove_sections__", [])
    if not isinstance(remove_sections, list) or not all(
        isinstance(section, str) for section in remove_sections
    ):
        raise ValueError("section '__remove_sections__' must contain a string list")
    remove_tables(lines, remove_sections)

    for section, values in settings.items():
        if section == "__remove_sections__":
            continue
        if not isinstance(values, dict):
            raise ValueError(f"section {section!r} must contain an object")
        bounds = table_bounds(lines, section)
        if bounds is None:
            if lines and lines[-1].strip():
                lines.append("\n")
            lines.append(f"[{section}]\n")
            bounds = (len(lines) - 1, len(lines))

        for key, value in values.items():
            start, end = table_bounds(lines, section) or bounds
            key_re = re.compile(rf"^\s*{re.escape(key)}\s*=")
            replacement = f"{key} = {toml_value(value)}\n"
            for index in range(start + 1, end):
                if key_re.match(lines[index]):
                    lines[index] = replacement
                    break
            else:
                if end > 0 and not lines[end - 1].endswith(("\n", "\r")):
                    lines[end - 1] += "\n"
                lines.insert(end, replacement)
    return "".join(lines)


def merge_file(config_path: Path, settings_path: Path) -> bool:
    settings = json.loads(settings_path.read_text())
    if not isinstance(settings, dict):
        raise ValueError("managed settings must be a JSON object")
    config_path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = config_path.with_name(
        f".{config_path.name}.homelab-managed-settings.lock"
    )
    with lock_path.open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if config_path.is_symlink():
            raise ValueError(f"refusing to replace symlinked config: {config_path}")
        original = config_path.read_text() if config_path.exists() else ""
        parsed_original = tomllib.loads(original)

        root_settings = settings.get("__root__", {})
        if not isinstance(root_settings, dict):
            raise ValueError("section '__root__' must contain an object")
        desired_notify = root_settings.get("notify")
        existing_notify = parsed_original.get("notify")
        if desired_notify is not None and existing_notify not in (None, desired_notify):
            managed = (
                isinstance(existing_notify, list)
                and len(existing_notify) == 2
                and str(existing_notify[0]).endswith("/bin/ai-gotify-notify")
                and existing_notify[1] == "codex-notify"
            )
            if not managed:
                raise ValueError(
                    "refusing to replace unrelated top-level Codex notify command"
                )

        merged = merge_text(original, settings)
        tomllib.loads(merged)
        if merged == original:
            return False

        mode = (
            stat.S_IMODE(config_path.stat().st_mode) if config_path.exists() else 0o600
        )
        descriptor, temporary = tempfile.mkstemp(
            prefix=f".{config_path.name}.", dir=config_path.parent
        )
        try:
            with os.fdopen(descriptor, "w") as handle:
                handle.write(merged)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(temporary, mode)
            current = config_path.read_text() if config_path.exists() else ""
            if current != original or config_path.is_symlink():
                raise RuntimeError(f"concurrent update detected for {config_path}")
            os.replace(temporary, config_path)
            directory = os.open(config_path.parent, os.O_RDONLY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    return True


def self_test() -> None:
    # A new host starts from an empty file.
    empty = merge_text("", {"__root__": {"model": "x"}, "a": {"b": True}})
    assert tomllib.loads(empty) == {"model": "x", "a": {"b": True}}

    source = (
        '# keep me\nmodel = "test"\n\n[features]\nother = true\n\n[tail]\nvalue = 1\n'
    )
    settings = {
        "__root__": {
            "notify": ["/nix/store/test/bin/ai-gotify-notify", "codex-notify"]
        },
        "features": {"memories": True},
        "memories": {
            "generate_memories": True,
            "use_memories": True,
            "disable_on_external_context": True,
        },
        "__remove_sections__": ["mcp_servers.vinsight"],
    }
    source += (
        '\n[mcp_servers.vinsight]\ncommand = "old-launcher"\n'
        '\n[mcp_servers.vinsight.tools.write]\napproval_mode = "prompt"\n'
        '\n[mcp_servers.keep]\ncommand = "keep-me"\n'
    )
    merged = merge_text(source, settings)
    parsed = tomllib.loads(merged)
    assert parsed["notify"][-1] == "codex-notify"
    assert parsed["features"] == {"other": True, "memories": True}
    assert parsed["memories"]["disable_on_external_context"] is True
    assert "vinsight" not in parsed["mcp_servers"]
    assert parsed["mcp_servers"]["keep"]["command"] == "keep-me"
    assert "# keep me" in merged and parsed["tail"]["value"] == 1
    assert merge_text(merged, settings) == merged
    no_final_newline = merge_text("[features]", {"features": {"memories": True}})
    assert tomllib.loads(no_final_newline)["features"]["memories"] is True

    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        config = root / "config.toml"
        managed = root / "managed.json"
        managed.write_text(json.dumps(settings))
        config.write_text('notify = ["/bin/unrelated"]\n')
        try:
            merge_file(config, managed)
        except ValueError as error:
            assert "unrelated" in str(error)
        else:
            raise AssertionError("unrelated Codex notify command was replaced")

        config.write_text(
            'notify = ["/nix/store/old/bin/ai-gotify-notify", "codex-notify"]\n'
        )
        assert merge_file(config, managed)
        assert (
            tomllib.loads(config.read_text())["notify"]
            == settings["__root__"]["notify"]
        )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("config", nargs="?", type=Path)
    parser.add_argument("settings", nargs="?", type=Path)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        print("TOML merge self-test passed.")
        return
    if args.config is None or args.settings is None:
        parser.error("config and settings paths are required")
    changed = merge_file(args.config, args.settings)
    print("updated" if changed else "already current")


if __name__ == "__main__":
    main()
