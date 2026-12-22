"""Split the national granted-abstract archive once, retaining the entire C15 roster."""
import csv
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile
from collections import Counter, defaultdict
from contextlib import ExitStack

import pyarrow as pa
import pyarrow.parquet as pq

from roster import EXPECTED, verify


NAME = "g_patent_abstract.tsv.zip"
URL = f"https://zenodo.org/records/15783125/files/{NAME}?download=1"
CHECKSUM = "md5:bb7ff59781633edb61032429a7d8f6f1"
ROSTER = Path(__file__).resolve().parents[1] / "input/roster_for_thresholds.parquet"
# The scorer reads description_text. Only the original abstract goes into this slot.
SCHEMA = pa.schema([("patent_id", pa.string()), ("description_text", pa.large_string()),
                    ("text_status", pa.string())])


def fetch(archive):
    part = archive.with_suffix(".zip.part")
    if not archive.exists():
        subprocess.run(["curl", "-fsSL", "--retry", "4", "--connect-timeout", "30",
                        "--max-time", "10800", "-C", "-", "-o", str(part), URL], check=True)
    candidate = archive if archive.exists() else part
    with candidate.open("rb") as f:
        if "md5:" + hashlib.file_digest(f, "md5").hexdigest() != CHECKSUM:
            raise ValueError(f"Wrong abstract archive checksum: {candidate}. Check before retrying.")
    if candidate == part:
        part.replace(archive)


def split(archive, roster, dest):
    pending = dict(zip(roster["patent_id"].to_pylist(), roster["grant_year"].to_pylist()))
    if len(pending) != roster.num_rows:
        raise ValueError("Duplicate roster IDs")
    sizes = Counter(pending.values())
    batches = defaultdict(list)
    counts = defaultdict(Counter)
    seen = set()

    def flush(year):
        if batches[year]:
            writers[year].write_table(pa.Table.from_pylist(batches[year], schema=SCHEMA))
            batches[year].clear()

    def emit(year, pid, status, text=None):
        counts[year][status] += 1
        batches[year].append(dict(patent_id=pid, description_text=text, text_status=status))
        if len(batches[year]) == 64:
            flush(year)

    csv.field_size_limit(sys.maxsize)
    with ExitStack() as stack:
        writers = {year: stack.enter_context(pq.ParquetWriter(
            dest / f"{year}.parquet", SCHEMA, compression="zstd", use_dictionary=["text_status"]
        )) for year in sizes}
        with zipfile.ZipFile(archive) as z, z.open(NAME[:-4]) as stream:
            rows = csv.reader(io.TextIOWrapper(stream, encoding="utf-8-sig", newline=""),
                              delimiter="\t", strict=True)
            if next(rows) != ["patent_id", "patent_abstract"]:
                raise ValueError("Expected PatentsView granted abstracts, not applications")
            for pid, text in rows:
                year = pending.pop(pid, None)
                if year is None:
                    if pid in seen:
                        raise ValueError(f"Duplicate C15 abstract: {pid}")
                    continue
                seen.add(pid)
                if text.strip() and text != r"\N":
                    emit(year, pid, "ok", text)
                else:
                    emit(year, pid, "empty")
        for pid, year in sorted(pending.items()):
            emit(year, pid, "absent")
        for year in sizes:
            flush(year)

    for year, n in sorted(sizes.items()):
        c = counts[year]
        if not c["ok"] or sum(c.values()) != n or pq.ParquetFile(dest/f"{year}.parquet").metadata.num_rows != n:
            raise ValueError(f"Invalid abstract coverage for {year}: {c}")
        meta = dict(year=year, roster=n, nonempty=c["ok"], empty=c["empty"], absent=c["absent"],
                    archive=NAME, archive_checksum=CHECKSUM, source=URL, text_field="patent_abstract",
                    roster_sha256=EXPECTED)
        (dest / f"{year}.json").write_text(json.dumps(meta, indent=2) + "\n")
        print(year, n, dict(c), flush=True)


def main():
    if Path.cwd().name != "abstracts":
        raise RuntimeError("Run via the abstract worker in its separate abstracts/ directory")
    with open("build.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        roster = verify(ROSTER)
        if Path("years").exists():
            print("Reusing published years; the abstract audit must pass before scoring.")
            return
        archive = Path(NAME)
        fetch(archive)
        # Publish all years together. A failed parse must not look like a completed run.
        with tempfile.TemporaryDirectory(dir=".", prefix=".building-") as tmp:
            split(archive, roster, Path(tmp))
            os.rename(tmp, "years")


if __name__ == "__main__":
    main()
