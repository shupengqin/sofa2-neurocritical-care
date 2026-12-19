"""Stream-filter AmsterdamUMCdb numericitems.csv (76 GB) to the study cohort.

Keeps rows whose admissionid is in the cohort list and whose measuredat lies in
[-6 h, +72 h] relative to ICU admission. Output keeps the original WIN1252 bytes
so it can be loaded with COPY ... ENCODING 'WIN1252'.

Usage:
    python -I filter_numeric.py <numericitems.csv> <cohort_ids.txt> <out.csv>
"""
import csv
import io
import sys
import time

LO_MS = -6 * 3600 * 1000
HI_MS = 72 * 3600 * 1000


def main(src, ids_file, out):
    ids = {line.strip().encode() for line in open(ids_file) if line.strip()}
    n_in = n_out = 0
    t0 = time.time()
    with open(src, "rb", buffering=1 << 24) as f, open(out, "wb", buffering=1 << 24) as g:
        header = f.readline()
        g.write(header)
        cols = header.decode("cp1252").strip().split(",")
        i_meas = cols.index("measuredat")
        pending = b""
        for line in f:
            if pending:
                line = pending + line
                pending = b""
            if line.count(b'"') % 2:          # quoted field spans lines
                pending = line
                continue
            n_in += 1
            if n_in % 50_000_000 == 0:
                print(f"{n_in:,} read, {n_out:,} kept, {time.time() - t0:,.0f} s", flush=True)
            if line[: line.find(b",")] not in ids:
                continue
            rec = next(csv.reader(io.StringIO(line.decode("cp1252", errors="replace"))))
            try:
                t = int(rec[i_meas])
            except (ValueError, IndexError):
                continue
            if LO_MS <= t <= HI_MS:
                g.write(line)
                n_out += 1
    print(f"done: {n_in:,} read, {n_out:,} kept, {time.time() - t0:,.0f} s", flush=True)


if __name__ == "__main__":
    main(*sys.argv[1:4])
