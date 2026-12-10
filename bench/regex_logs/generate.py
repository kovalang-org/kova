#!/usr/bin/env python3
"""Generate a reproducible, skewed Combined Log Format workload."""
import argparse
import random
from pathlib import Path


def generate(path, count, seed=962):
    rng = random.Random(seed)
    paths = [f"/catalog/{i % 97:02d}/products/item-{i:05d}?view=detail" for i in range(8000)]
    hosts = [f"192.0.2.{i}" for i in range(1, 255)]
    agents = [
        "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36",
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Gecko/20100101 Firefox/134.0",
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) Version/18.2 Mobile Safari/604.1",
        "Mozilla/5.0 (compatible; ExampleBot/2.1; +https://example.test/bot.html)",
        "ExampleCrawler/1.0 (+https://crawler.example.test/help)",
    ]
    statuses = [200] * 14 + [204, 206, 301, 304, 400, 403, 404, 429, 500, 503]
    with path.open("w", encoding="ascii", newline="\n") as out:
        for i in range(count):
            if rng.randrange(100) == 0:
                out.write(f"unparseable record {i}\n")
                continue
            target = paths[rng.randrange(40 if rng.randrange(4) == 0 else len(paths))]
            when = i % 86400
            size = "-" if rng.randrange(20) == 0 else str(rng.randrange(32, 90000))
            agent = agents[rng.randrange(5 if rng.randrange(5) == 0 else 3)]
            out.write(
                f'{rng.choice(hosts)} - - [17/Jun/2026:{when // 3600:02d}:'
                f'{when // 60 % 60:02d}:{when % 60:02d} +0000] '
                f'"GET {target} HTTP/1.1" {rng.choice(statuses)} {size} '
                f'"https://example.test/store" "{agent}"\n'
            )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path)
    parser.add_argument("--lines", type=int, default=10_000_000)
    parser.add_argument("--seed", type=int, default=962)
    args = parser.parse_args()
    generate(args.path, args.lines, args.seed)
