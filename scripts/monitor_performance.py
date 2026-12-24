#!/usr/bin/env python3
"""Bounded CPU/RSS sampler for explicitly selected macOS PIDs."""
from __future__ import annotations

import argparse, csv, json, math, os, re, signal, statistics, subprocess, sys, time
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
OUT_ROOT = REPO / "build" / "performance"
PROBE = REPO / "build" / "performance-tools" / "thermal-probe"
CMD_TO, PROBE_TO, SNAP_TO = 5, 2, 8
SLEEP_CHUNK = 0.25
PS_FMT = "pid=,pcpu=,rss=,comm="
ROW_RE = re.compile(r"^\s*(\d+)\s+(\S+)\s+(\S+)\s+(.*)$")
SLUG_RE = re.compile(r"[^A-Za-z0-9._-]+")
BATT_ID_RE = re.compile(r"\(id=[^)]*\)")
RSS_INT_RE = re.compile(r"\d+")
_stop = False


def _on_sigint(_s, _f):
    global _stop
    _stop = True


def run_cmd(argv, timeout):
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        out = e.stdout.decode() if isinstance(e.stdout, bytes) else (e.stdout or "")
        err = e.stderr.decode() if isinstance(e.stderr, bytes) else (e.stderr or "")
        return -1, out, err + "\ntimeout"
    except OSError as e:
        return -1, "", str(e)


def redact_battery_ids(text):
    return BATT_ID_RE.sub("(id=redacted)", text or "")


def parse_ps_table(text, requested):
    """Parse `ps -o pid=,pcpu=,rss=,comm=` rows. comm may contain spaces.

    RSS must be a nonnegative integer token. CPU must be finite and nonnegative.
    """
    found, invalid = {}, []
    for raw in text.splitlines():
        line = raw.rstrip("\n")
        if not line.strip():
            continue
        m = ROW_RE.match(line)
        if not m:
            invalid.append(line)
            continue
        pid_s, cpu_s, rss_s, comm = m.group(1), m.group(2), m.group(3), m.group(4).rstrip()
        if not RSS_INT_RE.fullmatch(rss_s):
            invalid.append(line)
            continue
        try:
            pid, cpu, rss = int(pid_s), float(cpu_s), int(rss_s)
        except ValueError:
            invalid.append(line)
            continue
        if not math.isfinite(cpu) or cpu < 0 or rss < 0:
            invalid.append(line)
            continue
        if pid in requested:
            found[pid] = {"pid": pid, "pcpu": cpu, "rss_kib": rss, "comm": comm}
    return found, sorted(p for p in requested if p not in found), invalid


def process_lstart(pid):
    code, out, _err = run_cmd(["ps", "-p", str(pid), "-o", "lstart="], CMD_TO)
    stamp = out.strip()
    return stamp if code == 0 and stamp else None


def decide_sample(baseline, before, after, measurement_present):
    """Classify one PID for this iteration.

    `ok` requires the original lstart to be known and to match both immediately
    before and immediately after the ps sample, plus a validated measurement.
    A missing baseline never adopts a later process. A different lstart is reuse.
    An empty lstart on either side, or no measurement, is missing.
    """
    if not baseline:
        return "identity_unavailable"
    reused = (before not in (None, "") and before != baseline) or (
        after not in (None, "") and after != baseline
    )
    if reused:
        return "pid_reused_stopped"
    if before != baseline or after != baseline or not measurement_present:
        return "missing"
    return "ok"


def timing_error(duration, interval):
    if isinstance(duration, bool) or not isinstance(duration, (int, float)):
        return "duration"
    if not math.isfinite(duration) or duration <= 0 or duration > 3600:
        return "duration"
    if isinstance(interval, bool) or not isinstance(interval, (int, float)):
        return "interval"
    if not math.isfinite(interval) or interval < 1 or interval > 60:
        return "interval"
    return None


def unique_outdir(label):
    OUT_ROOT.mkdir(parents=True, exist_ok=True)
    slug = SLUG_RE.sub("-", (label or "sample").strip()).strip("-._")[:80] or "sample"
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S")
    path, n = OUT_ROOT / f"{stamp}-{slug}", 0
    while path.exists():
        n += 1
        path = OUT_ROOT / f"{stamp}-{slug}-{n}"
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def capture_host():
    cmds = {
        "sw_vers": ["sw_vers"],
        "uname_m": ["uname", "-m"],
        "pmset_batt": ["pmset", "-g", "batt"],
        "pmset_therm": ["pmset", "-g", "therm"],
    }
    host = {k: dict(zip(("exitcode", "stdout", "stderr"), run_cmd(v, CMD_TO))) for k, v in cmds.items()}
    batt = host["pmset_batt"]
    batt["stdout"] = redact_battery_ids(batt["stdout"])
    batt["stderr"] = redact_battery_ids(batt["stderr"])
    return host


def read_thermal():
    if not PROBE.is_file():
        return {"available": False, "reason": "thermal-probe binary missing"}
    code, stdout, stderr = run_cmd([str(PROBE)], PROBE_TO)
    rec = {
        "available": code == 0,
        "exitcode": code,
        "stdout": stdout.strip(),
        "stderr": stderr,
        "note": "ProcessInfo.thermalState is system-wide, not degrees and not Rain-specific",
    }
    if code == 0:
        try:
            rec["json"] = json.loads(stdout)
        except json.JSONDecodeError:
            rec["available"] = False
            rec["reason"] = "probe JSON parse failed"
    return rec


def median(vals):
    return statistics.median(vals) if vals else None


def complete_group_rss_mib(pids, samples):
    """Sum RSS only at timestamps where every selected PID has an ok sample."""
    wanted = set(pids)
    by_t = {}
    for row in samples:
        if row.get("event") != "ok" or row.get("pid") not in wanted:
            continue
        by_t.setdefault(row["t"], {})[row["pid"]] = row["rss_kib"] / 1024.0
    sums = [sum(group[p] for p in pids) for _t, group in sorted(by_t.items()) if wanted <= group.keys()]
    return sums


def summarize(pids, samples, missing_events, reused, interrupted, duration, interval, sampling_elapsed_s):
    by_pid = {p: [r for r in samples if r.get("event") == "ok" and r["pid"] == p] for p in pids}
    per = {}
    for p in pids:
        rows = by_pid[p]
        rss = [r["rss_kib"] / 1024.0 for r in rows]
        cpu = [r["pcpu"] for r in rows]
        per[str(p)] = {
            "ok_samples": len(rows),
            "median_rss_mib": median(rss),
            "max_rss_mib": max(rss) if rss else None,
            "median_ps_pcpu": median(cpu),
            "max_ps_pcpu": max(cpu) if cpu else None,
            "reused_pid_stopped": p in reused,
            "missing_or_exited_events": missing_events.get(p, 0),
        }
    sums = complete_group_rss_mib(pids, samples)
    return {
        "scope": "explicitly selected processes only; not the whole browser or WebKit set",
        "selected_pids": pids,
        "interrupted": interrupted,
        "requested_duration_s": duration,
        "requested_interval_s": interval,
        "sampling_elapsed_s": sampling_elapsed_s,
        "ps_cpu_note": "pcpu is the OS time-averaged %CPU from ps, not interval CPU",
        "rss_note": "RSS from ps is not physical footprint; summing selected RSS can double-count shared pages",
        "missing_policy": "vanished PIDs recorded as missing; zeros are never substituted",
        "per_pid": per,
        "approx_sum_selected_rss_mib": {
            "median": median(sums),
            "max": max(sums) if sums else None,
            "complete_group_sample_count": len(sums),
        },
        "ok_sample_count": sum(1 for r in samples if r.get("event") == "ok"),
    }


def _write_snap(dest, name, rec, stdout="", stderr=""):
    dest.mkdir(exist_ok=True)
    (dest / f"{name}.json").write_text(json.dumps(rec, indent=2), encoding="utf-8")
    (dest / f"{name}.stdout.txt").write_text(stdout, encoding="utf-8")
    (dest / f"{name}.stderr.txt").write_text(stderr, encoding="utf-8")


def snapshot_pid(pid, dest, baseline):
    """Run footprint and vmmap only while lstart still matches the original identity."""
    for name, argv in (
        ("footprint", ["footprint", "-p", str(pid)]),
        ("vmmap", ["vmmap", "-summary", str(pid)]),
    ):
        if _stop:
            return
        now = process_lstart(pid)
        if not baseline or now != baseline:
            _write_snap(dest, name, {
                "argv": argv,
                "skipped": True,
                "reason": "identity_mismatch",
                "baseline_lstart": baseline,
                "lstart": now,
            })
            continue
        code, stdout, stderr = run_cmd(argv, SNAP_TO)
        _write_snap(dest, name, {
            "argv": argv, "exitcode": code, "stdout": stdout, "stderr": stderr,
            "baseline_lstart": baseline, "lstart": now,
        }, stdout, stderr)


def bounded_sleep(delay, chunk):
    """Nonnegative sleep length. A deadline that passes between the wait check and sleep stays at 0."""
    return min(chunk, max(0.0, delay))


def chunked_sleep(seconds, chunk=SLEEP_CHUNK):
    end = time.monotonic() + max(0.0, seconds)
    while not _stop and time.monotonic() < end:
        time.sleep(bounded_sleep(end - time.monotonic(), chunk))


def next_wait(t0, interval, deadline, now, stopped):
    """Seconds to sleep before the next sample, or None to leave the loop.

    Overrunning the interval before the deadline returns 0 so collection continues.
    The loop stops only at the deadline or when stopped is set.
    """
    if stopped or now >= deadline:
        return None
    return max(0.0, min(deadline, t0 + interval) - now)


FIELDS = ["t", "elapsed_s", "pid", "pcpu", "rss_kib", "comm", "event", "thermal"]


def _row(t, elapsed_s, pid, event, thermal, rec=None):
    base = {
        "t": t,
        "elapsed_s": elapsed_s,
        "pid": pid,
        "pcpu": "",
        "rss_kib": "",
        "comm": "",
        "event": event,
        "thermal": json.dumps(thermal),
    }
    if rec:
        base.update(pcpu=rec["pcpu"], rss_kib=rec["rss_kib"], comm=rec["comm"])
    return base


def sample_loop(pids, duration, interval, do_snapshot, label):
    outdir = unique_outdir(label)
    print(f"output: {outdir}", flush=True)
    identities = {p: process_lstart(p) for p in pids}
    host_start = capture_host()
    samples, reused = [], set()
    missing_events = {p: 0 for p in pids}
    errors = []
    loop_start = time.monotonic()
    with (outdir / "samples.csv").open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=FIELDS)
        writer.writeheader()
        fh.flush()
        deadline = loop_start + duration
        while not _stop and time.monotonic() < deadline:
            t0 = time.monotonic()
            tstamp = datetime.now(timezone.utc).isoformat()
            elapsed_s = round(t0 - loop_start, 3)
            live = [p for p in pids if p not in reused]
            thermal = read_thermal()
            before = {p: process_lstart(p) for p in live}
            to_query = [p for p in live if identities.get(p) and before[p] == identities[p]]
            found, invalid = {}, []
            ps_failed = False
            if to_query:
                spec = ",".join(str(p) for p in to_query)
                code, stdout, err = run_cmd(["ps", "-p", spec, "-o", PS_FMT], CMD_TO)
                if code != 0:
                    ps_failed = True
                    errors.append({
                        "t": tstamp,
                        "op": "ps",
                        "pids": list(to_query),
                        "exitcode": code,
                        "stderr": err,
                    })
                else:
                    found, _missing, invalid = parse_ps_table(stdout, set(to_query))
            after = {p: process_lstart(p) for p in to_query}
            for line in invalid:
                writer.writerow(_row(
                    tstamp, elapsed_s, "", "invalid_ps_row", thermal,
                    {"pcpu": "", "rss_kib": "", "comm": line},
                ))
            for p in live:
                if p in to_query:
                    event = decide_sample(identities.get(p), before[p], after.get(p), p in found)
                    if ps_failed and event == "ok":
                        event = "ps_error"
                    elif ps_failed and event == "missing":
                        event = "ps_error"
                else:
                    event = decide_sample(identities.get(p), before[p], before[p], False)
                if event == "pid_reused_stopped":
                    reused.add(p)
                elif event != "ok":
                    missing_events[p] += 1
                if event == "ok":
                    row = _row(tstamp, elapsed_s, p, "ok", thermal, found[p])
                else:
                    row = _row(tstamp, elapsed_s, p, event, thermal)
                writer.writerow(row)
                samples.append(row)
            fh.flush()
            wait = next_wait(t0, interval, deadline, time.monotonic(), _stop)
            if wait is None:
                break
            chunked_sleep(wait)
        sampling_elapsed_s = round(time.monotonic() - loop_start, 3)
    if do_snapshot:
        for p in pids:
            if _stop:
                break
            if p not in reused:
                snapshot_pid(p, outdir / f"snapshot-{p}", identities.get(p))
    summary = summarize(
        pids, samples, missing_events, reused, _stop,
        duration, interval, sampling_elapsed_s,
    )
    summary.update(
        host_start=host_start,
        host_end=capture_host(),
        output_dir=str(outdir),
        identities_lstart={str(k): v for k, v in identities.items()},
        errors=errors,
    )
    summary_path = outdir / "summary.json"
    summary_path.write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"summary: {summary_path}", flush=True)
    return outdir, summary


def self_test():
    global _stop
    fails = []

    def check(name, cond):
        if not cond:
            fails.append(name)

    table = (
        "  42  1.5  2048 /Applications/Safari.app/Contents/MacOS/Safari\n"
        "  99  0.0  512 /Library/Application Support/Foo Bar/helper\n"
    )
    found, missing, invalid = parse_ps_table(table, {42, 99})
    check("space path kept", found[99]["comm"].endswith("Foo Bar/helper"))
    check("safari path", "Safari.app" in found[42]["comm"])
    check("no missing on full table", missing == [])
    check("rss int", found[42]["rss_kib"] == 2048)
    found2, missing2, invalid2 = parse_ps_table("not a ps row\n  xx  1.0  10 /bin/zsh\n", {1})
    check("invalid rows captured", len(invalid2) == 2)
    check("missing pid 1", missing2 == [1] and found2 == {})
    gone, miss, _ = parse_ps_table("", {7, 8})
    check("empty ps is all missing", gone == {} and miss == [7, 8])

    bad_cpu = "  42  nan  2048 /bin/zsh\n  43  inf  10 /bin/zsh\n  44  -1  10 /bin/zsh\n"
    found_bad, _, inv_bad = parse_ps_table(bad_cpu, {42, 43, 44})
    check("reject nonfinite and negative cpu", found_bad == {} and len(inv_bad) == 3)
    bad_rss = "  42  1.0  2048.5 /bin/zsh\n  43  1.0  1e3 /bin/zsh\n  44  1.0  -4 /bin/zsh\n"
    found_rss, _, inv_rss = parse_ps_table(bad_rss, {42, 43, 44})
    check("reject float and negative rss", found_rss == {} and len(inv_rss) == 3)
    zero_ok, _, inv_zero = parse_ps_table("  7  0  0 /bin/zsh\n", {7})
    check("zero cpu and rss allowed", zero_ok[7]["rss_kib"] == 0 and zero_ok[7]["pcpu"] == 0.0 and inv_zero == [])

    base, later = "Sat Sep  1 12:00:00 2026", "Sat Sep  1 12:05:00 2026"
    check("stable identity with measurement is ok",
          decide_sample(base, base, base, True) == "ok")
    check("unknown baseline never adopts a later process",
          decide_sample(None, later, later, True) == "identity_unavailable")
    check("empty baseline is identity_unavailable",
          decide_sample("", "", later, True) == "identity_unavailable")
    check("exit before sample is missing",
          decide_sample(base, None, None, False) == "missing")
    check("exit during sample is missing not ok",
          decide_sample(base, base, None, True) == "missing")
    check("reuse after sample is not ok",
          decide_sample(base, base, later, True) == "pid_reused_stopped")
    check("reuse before sample is not ok",
          decide_sample(base, later, later, True) == "pid_reused_stopped")
    check("exit then new process is reuse",
          decide_sample(base, None, later, True) == "pid_reused_stopped")
    check("stable identity without measurement is missing",
          decide_sample(base, base, base, False) == "missing")

    check("reject nan duration", timing_error(float("nan"), 2) == "duration")
    check("reject inf duration", timing_error(float("inf"), 2) == "duration")
    check("reject nan interval", timing_error(30, float("nan")) == "interval")
    check("reject inf interval", timing_error(30, float("inf")) == "interval")
    check("reject interval above 60", timing_error(30, 60.1) == "interval")
    check("accept interval 60 and duration 3600", timing_error(3600, 60) is None)
    check("reject nonpositive duration", timing_error(0, 2) == "duration")
    check("reject interval below 1", timing_error(30, 0.5) == "interval")

    check("battery id redacted",
          redact_battery_ids("InternalBattery-0 (id=1234567)\t100%") == "InternalBattery-0 (id=redacted)\t100%")
    check("battery text without id unchanged",
          redact_battery_ids("Now drawing from 'AC Power'") == "Now drawing from 'AC Power'")

    empty_sum = summarize([3], [], {3: 2}, set(), False, 60, 2, 0.0)
    check("median none when no ok samples", empty_sum["per_pid"]["3"]["median_rss_mib"] is None)
    check("missing counted", empty_sum["per_pid"]["3"]["missing_or_exited_events"] == 2)
    check("no zero rss", empty_sum["approx_sum_selected_rss_mib"]["median"] is None)
    check("complete group count zero", empty_sum["approx_sum_selected_rss_mib"]["complete_group_sample_count"] == 0)
    check("requested timing recorded",
          empty_sum["requested_duration_s"] == 60 and empty_sum["requested_interval_s"] == 2)
    mixed = [{"t": "a", "pid": 3, "pcpu": 2.0, "rss_kib": 2048, "event": "ok"},
             {"t": "b", "pid": 3, "event": "missing"}]
    mixed_sum = summarize([3], mixed, {3: 1}, set(), True, 10, 1, 1.5)
    check("median from present only", mixed_sum["per_pid"]["3"]["median_rss_mib"] == 2.0)
    check("interrupted flag", mixed_sum["interrupted"] is True)
    check("sampling elapsed recorded", mixed_sum["sampling_elapsed_s"] == 1.5)

    group = [
        {"t": "t1", "pid": 1, "pcpu": 1.0, "rss_kib": 1024, "event": "ok"},
        {"t": "t1", "pid": 2, "event": "missing"},
        {"t": "t2", "pid": 1, "pcpu": 1.0, "rss_kib": 2048, "event": "ok"},
        {"t": "t2", "pid": 2, "pcpu": 1.0, "rss_kib": 1024, "event": "ok"},
    ]
    group_sum = summarize([1, 2], group, {2: 1}, set(), False, 30, 2, 4.0)
    check("partial pid sample kept", group_sum["per_pid"]["1"]["ok_samples"] == 2)
    check("other pid partial kept", group_sum["per_pid"]["2"]["ok_samples"] == 1)
    check("mixed timestamp excluded from sum", group_sum["approx_sum_selected_rss_mib"]["median"] == 3.0)
    check("one complete group", group_sum["approx_sum_selected_rss_mib"]["complete_group_sample_count"] == 1)
    none_group = [
        {"t": "t1", "pid": 1, "event": "missing"},
        {"t": "t1", "pid": 2, "event": "missing"},
    ]
    none_sum = summarize([1, 2], none_group, {1: 1, 2: 1}, set(), False, 30, 2, 2.0)
    check("all missing group has no sum", none_sum["approx_sum_selected_rss_mib"]["median"] is None)
    check("all missing complete count zero",
          none_sum["approx_sum_selected_rss_mib"]["complete_group_sample_count"] == 0)

    _stop = True
    t_sleep = time.monotonic()
    chunked_sleep(5)
    check("stop flag ends sleep without full interval", time.monotonic() - t_sleep < 1)
    _stop = False

    # Slow sample finishes at t=3, interval wake was t=2, deadline is t=10: keep going.
    check("interval overrun before deadline continues",
          next_wait(0.0, 2.0, 10.0, 3.0, False) == 0.0)
    # Same overrun once the clock is on or past the deadline: stop.
    check("deadline reached stops", next_wait(0.0, 2.0, 10.0, 10.0, False) is None)
    check("past deadline stops", next_wait(0.0, 2.0, 10.0, 12.0, False) is None)
    check("stop flag stops before deadline", next_wait(0.0, 2.0, 10.0, 0.5, True) is None)
    check("early sample waits out the interval", next_wait(0.0, 2.0, 10.0, 0.5, False) == 1.5)
    # t0+interval is 11, but the deadline is 10, and now is 9.5.
    check("last gap sleeps only until deadline", next_wait(9.0, 2.0, 10.0, 9.5, False) == 0.5)
    check("sleep clamps a crossed deadline to zero", bounded_sleep(-0.25, 0.25) == 0.0)
    check("sleep uses the shorter remainder", bounded_sleep(0.125, 0.25) == 0.125)
    check("sleep uses the chunk when remainder is longer", bounded_sleep(1.0, 0.25) == 0.25)

    if fails:
        print("SELF-TEST FAIL:", ", ".join(fails), file=sys.stderr)
        return 1
    print("SELF-TEST PASS")
    return 0


def parse_args(argv):
    p = argparse.ArgumentParser(description="Sample explicit PIDs (ps CPU/RSS) into build/performance/")
    p.add_argument("--pid", type=int, help="required positive PID unless --self-test")
    p.add_argument("--extra-pid", type=int, action="append", default=[], dest="extra_pid")
    p.add_argument("--duration", type=float, default=60.0)
    p.add_argument("--interval", type=float, default=2.0)
    p.add_argument("--label", default="sample")
    p.add_argument("--snapshot", action="store_true")
    p.add_argument("--self-test", action="store_true")
    args = p.parse_args(argv)
    if args.self_test:
        return args
    if args.pid is None or args.pid <= 0:
        p.error("--pid must be a positive integer")
    if any(x <= 0 for x in args.extra_pid):
        p.error("--extra-pid must be a positive integer")
    err = timing_error(args.duration, args.interval)
    if err == "duration":
        p.error("--duration must be a finite value in (0, 3600]")
    if err == "interval":
        p.error("--interval must be a finite value in [1, 60]")
    return args


def main(argv=None):
    args = parse_args(argv if argv is not None else sys.argv[1:])
    if args.self_test:
        return self_test()
    signal.signal(signal.SIGINT, _on_sigint)
    pids = []
    for n in [args.pid, *args.extra_pid]:
        if n not in pids:
            pids.append(n)
    sample_loop(pids, args.duration, args.interval, args.snapshot, args.label)
    return 0


if __name__ == "__main__":
    sys.exit(main())
