"""Render the pressure and storage figures from the saved database experiments."""

import argparse
import json
from pathlib import Path
from statistics import median

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.ticker import FuncFormatter


SCALES = ("S", "M")
COLORS = {"read": "#206c90", "mixed": "#ac4a22"}
INK = "#18303c"
MUTED = "#4d6370"
MIB = 1024**2


def style():
    plt.rcParams.update({
        "font.family": "DejaVu Sans",
        "font.size": 10,
        "text.color": INK,
        "axes.labelcolor": INK,
        "axes.edgecolor": "#b9c6cd",
        "axes.spines.top": False,
        "axes.spines.right": False,
        "axes.axisbelow": True,
        "grid.color": "#dce6eb",
        "grid.linewidth": 0.8,
        "xtick.color": MUTED,
        "ytick.color": MUTED,
        "legend.frameon": False,
        "savefig.dpi": 220,
    })


def pressure_figure(results, destination):
    fig, axes = plt.subplots(1, 2, figsize=(11.3, 4.8))
    fig.subplots_adjust(left=0.095, right=0.98, bottom=0.24, top=0.75, wspace=0.32)
    fig.text(0.095, 0.95, "Concurrent database pressure", fontsize=20, weight="bold", va="top")
    dataset = "   /   ".join(f"{scale}: {results[scale]['dataset_rows']['loans']:,} loan rows" for scale in SCALES)
    fig.text(0.095, 0.85, f"{dataset}   ·   Client-side measurement, including result fetch", color=MUTED)

    counts = set()
    for scale in SCALES:
        runs = results[scale]["runs"]
        for workload in ("read", "mixed"):
            group = [run for run in runs if run["workload"] == workload]
            if not group:
                continue
            workers = sorted({run["workers"] for run in group})
            counts.update(workers)
            line = "--" if scale == "S" else "-"
            marker = "o" if scale == "S" else "s"
            for ax, metric in zip(axes, ("successful_ops_per_sec", "p95_ms")):
                samples = [[run[metric] for run in group if run["workers"] == count and run[metric] is not None]
                           for count in workers]
                central = [median(values) if values else float("nan") for values in samples]
                low = [min(values) if values else float("nan") for values in samples]
                high = [max(values) if values else float("nan") for values in samples]
                color = COLORS[workload]
                ax.fill_between(workers, low, high, color=color, alpha=0.12)
                ax.plot(workers, central, color=color, linestyle=line, marker=marker,
                        linewidth=2, markersize=5, label=f"{scale} · {workload}")

    for ax, title, ylabel in zip(axes, ("Successful throughput", "P95 request latency"),
                                  ("Operations per second", "Milliseconds")):
        ax.set_title(title, loc="left", weight="bold", pad=10)
        ax.set_ylabel(ylabel)
        ax.set_xlabel("Concurrent connections")
        ax.set_xscale("log", base=2)
        ax.set_xticks(sorted(counts), [str(count) for count in sorted(counts)])
        ax.set_ylim(bottom=0)
        ax.grid(axis="y")
    axes[0].yaxis.set_major_formatter(FuncFormatter(lambda value, _: f"{value:,.0f}"))
    handles, labels = axes[0].get_legend_handles_labels()
    fig.legend(handles, labels, loc="lower center", bbox_to_anchor=(0.54, 0.095), ncol=4)
    fig.text(0.095, 0.035, "Points show medians across repeats. Shading shows the observed range. P95 uses successful requests.",
             color=MUTED, fontsize=9)
    fig.savefig(destination)
    plt.close(fig)


def parse_storage(path):
    raw = path.read_bytes()
    encoding = "utf-16" if raw.startswith((b"\xff\xfe", b"\xfe\xff")) else "utf-8-sig"
    lines = [line.split("\t") for line in raw.decode(encoding).splitlines()]
    summary = None
    comparison = None
    columns = []
    for fields in lines:
        if fields[0] == "table_name" and "clustered_bytes" in fields:
            columns = fields
        elif fields[0] == "ALL_13_BUSINESS_TABLES" and "secondary_bytes" in columns:
            summary = dict(zip(columns, fields))
        elif fields[0] == "covered_works" and "normalization_savings_pct" in fields:
            columns = fields
        elif columns and columns[0] == "covered_works" and len(fields) == len(columns):
            comparison = dict(zip(columns, fields))
            columns = []
    if summary is None or comparison is None:
        raise ValueError(f"{path} is missing the business-table summary or matched catalog result.")
    if (int(comparison["mismatched_copy_rows"]) != 0
            or comparison["normalized_copies"] != comparison["flat_copies"]):
        raise ValueError(f"{path} reports a mismatch between the catalog designs.")
    return summary, comparison


def storage_figure(results, destination):
    fig, (pages, catalog) = plt.subplots(1, 2, figsize=(11.3, 4.8))
    fig.subplots_adjust(left=0.095, right=0.98, bottom=0.24, top=0.75, wspace=0.32)
    fig.text(0.095, 0.95, "InnoDB storage efficiency", fontsize=20, weight="bold", va="top")
    fig.text(0.095, 0.85, "Allocated index pages measured after bulk loading and statistics refresh", color=MUTED)

    x = range(len(SCALES))
    clustered = [int(results[scale][0]["clustered_bytes"]) / MIB for scale in SCALES]
    secondary = [int(results[scale][0]["secondary_bytes"]) / MIB for scale in SCALES]
    totals = [data + index for data, index in zip(clustered, secondary)]
    pages.bar(x, clustered, width=0.50, color="#216b8b", label="Clustered index and row data")
    bars = pages.bar(x, secondary, bottom=clustered, width=0.50, color="#81afc5", label="Secondary indexes")
    pages.bar_label(bars, [f"{total:,.1f} MiB" for total in totals], padding=4, color=INK, fontsize=9)
    pages.set_ylim(0, max(totals) * 1.22)
    pages.set_ylabel("Allocated MiB")
    pages.set_title("All 13 business tables", loc="left", weight="bold", pad=10)

    normalized = [float(results[scale][1]["normalized_bytes_per_copy"]) for scale in SCALES]
    flat = [float(results[scale][1]["flat_bytes_per_copy"]) for scale in SCALES]
    savings = [float(results[scale][1]["normalization_savings_pct"]) for scale in SCALES]
    bars = catalog.bar([i - 0.17 for i in x], normalized, width=0.32, color="#277763", label="Normalized catalog")
    catalog.bar_label(bars, [f"{value:,.0f}" for value in normalized], padding=4, color=INK, fontsize=9)
    bars = catalog.bar([i + 0.17 for i in x], flat, width=0.32, color="#b45b36", label="Flat catalog")
    catalog.bar_label(bars, [f"{value:,.0f}" for value in flat], padding=4, color=INK, fontsize=9)
    catalog.set_ylim(0, max(normalized + flat) * 1.22)
    catalog.set_ylabel("Allocated bytes per copy")
    catalog.set_title("Matched catalog · primary keys only", loc="left", weight="bold", pad=10)

    pages.set_xticks(list(x), SCALES)
    catalog.set_xticks(list(x), [f"{scale}   ({value:.1f}% saved)" for scale, value in zip(SCALES, savings)])
    for ax in (pages, catalog):
        ax.grid(axis="y")
        ax.legend(loc="upper center", bbox_to_anchor=(0.5, -0.15), fontsize=8.6, ncol=2,
                  handlelength=1.2, columnspacing=1.2)
    fig.text(0.095, 0.035, "The catalog comparison represents identical copy records. Sizes exclude logs, free extents and other server files.",
             color=MUTED, fontsize=9)
    fig.savefig(destination)
    plt.close(fig)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--results", type=Path, default=Path(__file__).resolve().parents[1] / "output" / "results",
                        help="Directory containing s/ and m/ results. Figures are saved here.")
    args = parser.parse_args()
    loads = {scale: json.loads((args.results / scale.lower() / "load.json").read_text(encoding="utf-8-sig"))
             for scale in SCALES}
    storage = {scale: parse_storage(args.results / scale.lower() / "storage.tsv") for scale in SCALES}
    style()
    pressure_figure(loads, args.results / "pressure.png")
    storage_figure(storage, args.results / "storage.png")


if __name__ == "__main__":
    main()
