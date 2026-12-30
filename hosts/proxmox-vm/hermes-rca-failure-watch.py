"""Page when a Hermes alert-RCA run fails, naming the alert it was given.

Hermes accepts an alert over its webhook before it runs the model, so a caller
only falls back to Gotify when the webhook is down. When the run itself fails
(model withdrawn, quota, provider outage) the alert was simply lost: 13 of them
on 29-30 Dec 2026. This reads the gateway's own log for failed turns and pages
Gotify directly, never through Hermes.

Alert-bridge batches ("Alert batch: ...") already paged one by one, so they
page here only when nothing has been said about a broken Hermes for a day.

Usage: hermes-rca-failure-watch.py [--dry-run]
Env: HERMES_HOME, STATE_DIRECTORY, GOTIFY_URL, GOTIFY_TOKEN_FILE.
"""

import glob
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from datetime import datetime

FAILED = re.compile(
    r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d),\d+ .*agent failure in session (\w+)", re.I
)
ALERT = re.compile(
    r"Alert payload:\nTitle: (.*?)\nPriority: .*?\nMessage:\n(.*)", re.S
)
REMIND_SECS = 24 * 3600


def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)


def failures(home, since):
    """(time, session id) of every failed turn logged after `since`, oldest first."""
    found = set()
    for path in glob.glob(f"{home}/logs/gateway.log*"):
        if path.endswith(".gz") or os.path.getmtime(path) < since:
            continue
        with open(path, encoding="utf-8", errors="replace") as log:
            for line in log:
                if match := FAILED.match(line):
                    when = datetime.strptime(match[1], "%Y-%m-%d %H:%M:%S").timestamp()
                    if when > since:
                        found.add((when, match[2]))
    return sorted(found)


def describe(home, session):
    """(title, body, error) of the alert; title None if unknown; None if not an RCA."""
    dumps = sorted(glob.glob(f"{home}/sessions/request_dump_{session}_*.json"))
    if not dumps:
        return None, "", "no saved request"
    with open(dumps[-1], encoding="utf-8") as handle:
        dump = json.load(handle)
    error = dump.get("error") or {}
    error = str(error.get("message") if isinstance(error, dict) else error)[:300]
    for text in strings(dump.get("request")):
        if match := ALERT.search(text):
            return match[1].strip(), match[2].strip()[:700], error
    return None


def compose(home, failed, last_page, now):
    """(title, message) to page, or None when there is nothing new to say."""
    runs = [d for _, session in failed if (d := describe(home, session))]
    if not runs:
        return None
    unseen = [r for r in runs if not (r[0] or "").startswith("Alert batch:")]
    if not unseen and now - last_page < REMIND_SECS:
        return None
    parts = [f"{len(runs)} alert diagnosis run(s) failed in Hermes.", f"Error: {runs[-1][2]}"]
    if unseen:
        parts.append("These may not have reached you any other way:")
        parts += [f"- {title or 'unknown alert'}\n{body}" for title, body, _ in unseen[:5]]
        if len(unseen) > 5:
            parts.append(f"... and {len(unseen) - 5} more")
    else:
        parts.append("The alerts themselves already paged.")
    known = [r[0] for r in unseen if r[0]]
    title = f"{known[0]} (Hermes failed)" if len(known) == 1 else "Hermes alert diagnosis is failing"
    return title, "\n\n".join(parts)


def page(title, message):
    with open(os.environ["GOTIFY_TOKEN_FILE"], encoding="utf-8") as handle:
        token = handle.read().strip().removeprefix("GOTIFY_TOKEN=")
    data = urllib.parse.urlencode({"title": title, "message": message, "priority": 6}).encode()
    request = urllib.request.Request(
        os.environ["GOTIFY_URL"].rstrip("/") + "/message", data, {"X-Gotify-Key": token}
    )
    urllib.request.urlopen(request, timeout=20).close()


def main():
    dry = "--dry-run" in sys.argv
    home = os.environ.get("HERMES_HOME") or os.path.expanduser("~/.hermes")
    state_file = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "state.json")
    now = time.time()
    try:
        with open(state_file, encoding="utf-8") as handle:
            state = json.load(handle)
    except FileNotFoundError:
        state = {"since": now, "last_page": 0}
    failed = failures(home, state["since"])
    if failed:
        message = compose(home, failed, state["last_page"], now)
        print(f"{len(failed)} failed turn(s); {'paging: ' + message[0] if message else 'nothing to page'}")
        if message and dry:
            print(message[1])
        elif message:
            page(*message)  # raises on failure: state is kept and the next run retries
            state["last_page"] = now
        state["since"] = failed[-1][0]
    if not dry:
        with open(state_file + ".tmp", "w", encoding="utf-8") as handle:
            json.dump(state, handle)
        os.replace(state_file + ".tmp", state_file)


if __name__ == "__main__":
    main()
