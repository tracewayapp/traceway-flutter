"""Merge pulled benchmark files and console output for one Test Lab device."""
import json
import sys


def samples(lines, run_id):
    decoder = json.JSONDecoder()
    latest = 0
    rows = {}
    for line in lines:
        _, marker, data = line.partition("BENCHMARK_RESULT:")
        if not marker:
            continue
        try:
            row, _ = decoder.raw_decode(data)
        except ValueError:
            continue  # Truncated console entry. The file may have the full row.
        if not isinstance(row, dict) or str(row.get("run_id")) != run_id:
            continue
        start = row.get("suite_start_us", 0)
        if not isinstance(start, int) or start < latest:
            continue
        if start > latest:
            rows.clear()
            latest = start
        # Older branches have timestamps but no sample index.
        key = row.get("sample_index")
        if not isinstance(key, int):
            key = json.dumps(row, sort_keys=True)
        rows[key] = row
    return rows.values()


if __name__ == "__main__":
    run, platform, device, api, label = sys.argv[1:]
    # Test Lab also packages console records inside binary result files.
    sys.stdin.reconfigure(encoding="utf-8", errors="replace")
    results = samples(sys.stdin, run)
    if not results:
        sys.exit(f"No benchmark measurements for run {run} on {label}")
    for sample in results:
        sample.update(device=device, api_level=api, platform=platform, device_label=label)
        print(json.dumps(sample))
