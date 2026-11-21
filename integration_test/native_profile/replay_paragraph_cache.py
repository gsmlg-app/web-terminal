#!/usr/bin/env python3
"""Compare same-capacity policies by miss count, not native render timing."""

from collections import OrderedDict
from itertools import chain

CAPACITY = 16_384
WARMUP = 40
FRAMES = 200


class Lru:
    def __init__(self):
        self.entries = OrderedDict()

    def access(self, key):
        if key in self.entries:
            self.entries.move_to_end(key)
            return True
        if len(self.entries) == CAPACITY:
            self.entries.popitem(last=False)
        self.entries[key] = None
        return False


class SegmentedLru:
    def __init__(self, shared):
        self.shared = shared
        self.probation = OrderedDict()
        self.protected = OrderedDict()
        self.protected_limit = CAPACITY * 3 // 4

    def access(self, key):
        if key in self.protected:
            self.protected.move_to_end(key)
            return True
        if key in self.probation:
            del self.probation[key]
            if len(self.protected) == self.protected_limit:
                oldest, _ = self.protected.popitem(last=False)
                self.probation[oldest] = None
            self.protected[key] = None
            return True
        probation_limit = CAPACITY - (
            len(self.protected) if self.shared else self.protected_limit
        )
        if len(self.probation) == probation_limit:
            self.probation.popitem(last=False)
        self.probation[key] = None
        return False


def projected_scan(cycle):
    # Replays the synthetic native source's key formula with a fixed viewport
    # of the last 46 source rows of each chunk. Actual native snapshot timing,
    # row count, reflow, and cadence are not represented by these lookups.
    for batch in range(FRAMES):
        yield (
            ((batch % 48 * 96 + row) * 30 + column) * 97 % cycle
            for row in range(50, 96)
            for column in range(30)
        )


def hot_and_scan(repeat):
    for frame in range(FRAMES):
        start = 128 + (frame % 20 if repeat else frame) * 1_024
        yield chain(range(128), range(start, start + 1_024))


def periodic_hot():
    for frame in range(FRAMES):
        start = 0 if frame % 20 in (0, 1) else (frame + 1) * 1_380
        yield range(start, start + 1_380)


def permanent_shift():
    for frame in range(FRAMES):
        yield range(12_000) if frame < WARMUP else range(12_000, 20_000)


def count(cache, frames):
    misses = lookups = 0
    for index, frame in enumerate(frames):
        for key in frame:
            hit = cache.access(key)
            if index >= WARMUP:
                lookups += 1
                misses += not hit
    return lookups, misses


def main():
    cases = {
        "scan-20992": lambda: projected_scan(20_992),
        "scan-8192": lambda: projected_scan(8_192),
        "scan-13001": lambda: projected_scan(13_001),
        "hot+unique-scan": lambda: hot_and_scan(False),
        "hot+repeat-scan": lambda: hot_and_scan(True),
        "periodic-hot+scan": periodic_hot,
        "permanent-workload-shift": permanent_shift,
    }
    print(f"{'pattern':26} {'lookups':>9} {'lru':>9} {'fixed':>9} {'shared':>9}")
    for name, fixture in cases.items():
        lookups, lru = count(Lru(), fixture())
        _, fixed = count(SegmentedLru(shared=False), fixture())
        _, shared = count(SegmentedLru(shared=True), fixture())
        print(f"{name:26} {lookups:9} {lru:9} {fixed:9} {shared:9}")


if __name__ == "__main__":
    main()
