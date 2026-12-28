"""Summarize anonymous local workspace trials. Never echo invalid CSV data."""
import csv
import re
import sys
from collections import Counter, defaultdict
from statistics import median


GROUP = ("version", "task", "path", "mode")
CHOICES = {
    "task": ("open launch pane switch return input keyboard scroll detail popup "
             "layout reconnect resume network read session workflow").split(),
    "path": "lan cellular direct relay transition unknown offline".split(),
    "mode": ("human", "auto"),
    "outcome": ("ok", "failed", "interrupted", "timeout", "cancelled"),
}
MEASURES = ("first_correct_ms", "extra_actions", "input_interruptions", "input_errors",
            "recovery_ms", "mis_splits", "corrections", "minutes", "comfort")
HEADER = GROUP + ("outcome",) + MEASURES


def read_trials(source):
    reader = csv.reader(source, strict=True)
    if next(reader, None) != list(HEADER):
        raise ValueError("expected header " + ",".join(HEADER))
    groups = defaultdict(list)
    for cells in reader:
        if not cells:
            continue
        line = reader.line_num
        if len(cells) != len(HEADER):
            raise ValueError(f"line {line} invalid column count")
        row = dict(zip(HEADER, cells))
        if not re.fullmatch(r"[0-9]{1,3}(?:\.[0-9]{1,3}){0,2}", row["version"]):
            raise ValueError(f"line {line} invalid version")
        for key, allowed in CHOICES.items():
            if row[key] not in allowed:
                raise ValueError(f"line {line} invalid {key}")
        for key in MEASURES:
            value = row[key]
            if value and not re.fullmatch(r"[0-9]{1,9}", value):
                raise ValueError(f"line {line} invalid {key}")
            row[key] = int(value) if value else None
        if row["minutes"] == 0:
            raise ValueError(f"line {line} invalid minutes")
        if row["comfort"] is not None and (
            row["mode"] != "human" or not row["minutes"] or not 1 <= row["comfort"] <= 5
        ):
            raise ValueError(f"line {line} comfort requires human, minutes and score 1-5")
        groups[tuple(row[key] for key in GROUP)].append(row)
    if not groups:
        raise ValueError("no trials")
    return groups


def describe(rows, key, *, events=False, tail=True):
    if not rows:
        return f"{key} observed=0 eligible=0"
    values = sorted(r[key] for r in rows if r[key] is not None)
    n = len(values)
    result = f"{key} observed={n}/{len(rows)}"
    if n:
        if events:
            result += f" affected={sum(v > 0 for v in values)}/{n} total={sum(values)}"
        result += f" median={median(values)}"
        if tail and n >= 20:
            result += f" p95={values[(95 * n + 99) // 100 - 1]}"
    return result


def report(source):
    for group, rows in sorted(read_trials(source).items()):
        counts = Counter(r["outcome"] for r in rows)
        success = [r for r in rows if r["outcome"] == "ok"]
        yield " ".join(f"{k}={v}" for k, v in zip(GROUP, group))
        outcomes = " ".join(f"{k}={counts[k]}" for k in CHOICES["outcome"])
        yield f"  attempts={len(rows)} {outcomes}"
        for key in ("first_correct_ms", "extra_actions", "recovery_ms"):
            yield "  ok " + describe(success, key)
        # Include observed incidents even when the trial failed or was interrupted.
        for key in ("input_interruptions", "input_errors", "mis_splits", "corrections"):
            yield "  all " + describe(rows, key, events=True, tail=False)
        durations = defaultdict(list)
        for row in rows:
            if row["minutes"] is not None:
                durations[row["minutes"]].append(row)
        yield f"  all minutes observed={sum(map(len, durations.values()))}/{len(rows)}"
        for minutes, sessions in sorted(durations.items()):
            yield f"  minutes={minutes} " + describe(sessions, "comfort", tail=False)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: python3 scripts/workspace-metrics/report.py trials.csv")
    try:
        with open(sys.argv[1], encoding="utf-8-sig", newline="") as source:
            for line in report(source):
                print(line)
    except (OSError, UnicodeError, csv.Error):
        sys.exit("cannot read UTF-8 CSV")
    except ValueError as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
