"""Summarize the two Release builds measured by benchmark-native.sh."""

import csv
import math
import statistics
import sys
from collections import defaultdict


def summarize(path):
    samples = defaultdict(list)
    with open(path, newline="", encoding="utf-8") as file:
        for row in csv.DictReader(file):
            key = row["fixture"], row["stage"], row["version"]
            samples[key].append(float(row["ms"]))

    print("| 场景 | 每版样本数 | 2.3.0 中位数 | 2.4.0 中位数 | 耗时减少 | 2.3.0 P95 | 2.4.0 P95 |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    for fixture, stage in sorted({(f, s) for f, s, _ in samples}):
        old, new = (sorted(samples[fixture, stage, v]) for v in ("2.3.0", "2.4.0"))
        if not old or len(old) != len(new):
            raise ValueError(f"Unpaired measurements for {fixture}/{stage}")
        median_old, median_new = map(statistics.median, (old, new))
        p95 = math.ceil(0.95 * len(old)) - 1
        reduction = 1 - median_new / median_old
        if median_new < 0.001:
            median, change = "<0.001", "低于计时精度"
        else:
            median, change = f"{median_new:.3f}", f"{reduction:.1%}"
        new_tail = f"{new[p95]:.3f}" if new[p95] >= 0.001 else "<0.001"
        print(f"| {fixture}/{stage} | {len(old)} | {median_old:.3f} | {median} | "
              f"{change} | {old[p95]:.3f} | {new_tail} |")


if __name__ == "__main__":
    summarize(sys.argv[1])
