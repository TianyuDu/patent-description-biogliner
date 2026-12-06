"""Report scoring progress from the files the jobs write. Reads only; changes nothing.

    container/bin/python scripts/status.py            # the 2016-2024 handoff, tasks 320-391
    container/bin/python scripts/status.py 344-351    # one year's eight tasks

A block is one row group of a year table (64 patents). It counts as finished
when scored/YEAR/rgNNNNN/manifest.json exists, which score.py writes last.
Task N scores year 1976 + N // 8, taking every eighth block from block N % 8.
"""
from collections import defaultdict
import json
from pathlib import Path
import sys
import time

import pyarrow.parquet as pq

first, last = map(int, (sys.argv[1] if len(sys.argv) > 1 else "320-391").split("-"))
assert 0 <= first <= last <= 391
now = time.time()
tasks = {}  # task number -> block and patent counts, and its latest finish time
finished = []  # (finish time, patents) for every finished block
cards = defaultdict(lambda: [0.0, 0, 0])  # card name -> scoring seconds, patents, blocks
unbuilt = []
for year in range(1976 + first // 8, 1976 + last // 8 + 1):
    if not Path(f"years/{year}.json").is_file():
        unbuilt.append(year)
        continue
    meta = pq.ParquetFile(f"years/{year}.parquet").metadata
    for group in range(meta.num_row_groups):
        number = (year - 1976) * 8 + group % 8
        if not first <= number <= last:
            continue
        rows = meta.row_group(group).num_rows
        task = tasks.setdefault(number, dict(blocks=0, done=0, patents=0, scored=0, end=0.0))
        task["blocks"] += 1
        task["patents"] += rows
        manifest = Path(f"scored/{year}/rg{group:05d}/manifest.json")
        if manifest.is_file():
            when = manifest.stat().st_mtime
            task["done"] += 1
            task["scored"] += rows
            task["end"] = max(task["end"], when)
            finished.append((when, rows))
            record = json.loads(manifest.read_text())
            card = cards[record["gpu"]]
            card[0] += record["elapsed_seconds"]
            card[1] += record["documents"]
            card[2] += 1


def stamp(when):
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(when))


if unbuilt:
    print("Year tables not built yet:", ", ".join(map(str, unbuilt)))
if not tasks:
    print("No year table in this range is built, so there is nothing to score yet.")
    sys.exit()
blocks = sum(t["blocks"] for t in tasks.values())
done = sum(t["done"] for t in tasks.values())
patents = sum(t["patents"] for t in tasks.values())
scored = sum(t["scored"] for t in tasks.values())
print(f"Blocks finished: {done:,} of {blocks:,} ({done / blocks:.1%}). "
      f"Patents covered: {scored:,} of {patents:,}.")
complete = sorted((t["end"], n) for n, t in tasks.items() if t["done"] == t["blocks"])
names = ", ".join(str(n) for n in sorted(n for _, n in complete))
print(f"Tasks finished: {len(complete)} of {last - first + 1}" + (f": {names}." if complete else "."))
if complete:
    when, number = complete[0]
    print(f"First finished task (shard): {number} (year {1976 + number // 8}), at {stamp(when)}.")

if done == blocks and not unbuilt:
    print(f"All blocks are finished. The last one finished at {stamp(max(w for w, _ in finished))}.")
elif finished:
    # Wall-clock speed over the recent past, so it reflects how many jobs
    # actually ran, including queue waits and preemptions.
    window = min(3 * 3600, now - min(w for w, _ in finished))
    recent = sum(rows for w, rows in finished if w >= now - window)
    if window >= 900 and recent:
        rate = recent / window * 3600
        left = patents - scored
        print(f"Speed over the last {window / 3600:.1f} h: {rate:,.0f} patents per hour. "
              f"At that speed the remaining {left:,} patents take about {left / rate:,.0f} h.")
    else:
        print("Too early for a speed estimate: fewer than 15 minutes of finished blocks.")
    print(f"Latest block finished at {stamp(max(w for w, _ in finished))}.")
else:
    print("No block is finished yet.")

print("By year (tasks finished, blocks finished):")
for year in range(1976 + first // 8, 1976 + last // 8 + 1):
    mine = [t for n, t in tasks.items() if 1976 + n // 8 == year]
    if mine:
        whole = sum(t["done"] == t["blocks"] for t in mine)
        print(f"  {year}: {whole}/{len(mine)} tasks, "
              f"{sum(t['done'] for t in mine):,}/{sum(t['blocks'] for t in mine):,} blocks")
if cards:
    print("Scoring time per patent for one worker, by card (several workers can share a card):")
    for name, (seconds, documents, count) in sorted(cards.items()):
        print(f"  {name}: {seconds / documents:.1f} s over {count:,} blocks")
