"""Run a worker command and sample its resource usage.

Samples every 100 ms:
  - phys_footprint (what Activity Monitor calls "Memory") summed over the worker's
    process tree plus any extra own-user pids (e.g. the Ollama runner)
  - CPU time of that tree, and of named system daemons (via ps, CPU only)
  - GPU "Device Utilization %" from IOAccelerator
The worker prints JSON lines; lines with "start"/"end" mark inference windows so
CPU/GPU can be averaged over inference only (excluding model loading).
"""
import ctypes, json, struct, subprocess, sys, threading, time
import psutil

_lib = ctypes.CDLL('/usr/lib/libproc.dylib')


def footprint_mb(pid):
    buf = ctypes.create_string_buffer(1024)
    if _lib.proc_pid_rusage(pid, 4, buf):
        return 0.0
    return struct.unpack_from('<Q', buf, 72)[0] / 2**20


def gpu_util():
    out = subprocess.run(['ioreg', '-r', '-d', '1', '-w', '0', '-c', 'IOAccelerator'],
                         capture_output=True, text=True).stdout
    i = out.find('"Device Utilization %"=')
    return int(out[i + 23:].split(',')[0].split('}')[0]) if i >= 0 else None


def ps_cpu_seconds(names):
    """Total CPU seconds of processes whose command contains any of names."""
    if not names:
        return 0.0
    out = subprocess.run(['ps', '-axo', 'time=,command='], capture_output=True, text=True).stdout
    tot = 0.0
    for line in out.splitlines():
        t, _, cmd = line.strip().partition(' ')
        if any(n in cmd for n in names):
            parts = t.split(':')
            tot += sum(float(x) * 60**i for i, x in enumerate(reversed(parts)))
    return tot


def tree(pid_list):
    procs = []
    for pid in pid_list:
        try:
            p = psutil.Process(pid)
            procs.append(p)
            procs += p.children(recursive=True)
        except psutil.NoSuchProcess:
            pass
    return {p.pid: p for p in procs}.values()


def run(cmd, extra_pids=lambda: [], daemon_names=(), interval=0.1, stdin=None):
    """Returns (events, samples, summary)."""
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stdin=subprocess.PIPE if stdin else None,
                            text=True, bufsize=1)
    if stdin:
        proc.stdin.write(stdin); proc.stdin.close()
    samples, stop = [], threading.Event()
    cpu_seen = {}

    def sampler():
        gpu_last, gpu_t = None, 0
        while not stop.is_set():
            t = time.time()
            ps = list(tree([proc.pid] + list(extra_pids())))
            mem = sum(footprint_mb(p.pid) for p in ps)
            for p in ps:
                try:
                    c = p.cpu_times(); cpu_seen[p.pid] = c.user + c.system
                except psutil.Error:
                    pass
            if t - gpu_t > 0.25:
                gpu_last, gpu_t = gpu_util(), t
            samples.append(dict(t=t, mem=mem, cpu=sum(cpu_seen.values()), gpu=gpu_last))
            time.sleep(interval)

    d0 = ps_cpu_seconds(daemon_names)
    th = threading.Thread(target=sampler, daemon=True); th.start()
    t_start = time.time()
    events = []
    for line in proc.stdout:
        line = line.strip()
        if line.startswith('{'):
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                pass
    proc.wait()
    stop.set(); th.join()
    wall = time.time() - t_start
    d1 = ps_cpu_seconds(daemon_names)

    # CPU% (100 = one core) and GPU% averaged over inference windows only
    wins = [(e['start'], e['end']) for e in events if 'start' in e and 'end' in e]

    def in_win(t):
        return any(a <= t <= b for a, b in wins)

    cpu_pct = []
    for a, b in zip(samples, samples[1:]):
        if in_win(b['t']) and b['t'] > a['t']:
            cpu_pct.append(100 * (b['cpu'] - a['cpu']) / (b['t'] - a['t']))
    gpus = [s['gpu'] for s in samples if in_win(s['t']) and s['gpu'] is not None]
    infer_time = sum(b - a for a, b in wins)
    summary = dict(
        wall=wall,
        peak_mem_mb=max((s['mem'] for s in samples), default=0),
        cpu_avg_pct=sum(cpu_pct) / len(cpu_pct) if cpu_pct else None,
        cpu_peak_pct=max(cpu_pct) if cpu_pct else None,
        gpu_avg_pct=sum(gpus) / len(gpus) if gpus else None,
        gpu_peak_pct=max(gpus) if gpus else None,
        daemon_cpu_pct=(100 * (d1 - d0) / infer_time) if daemon_names and infer_time else None,
    )
    return events, samples, summary


if __name__ == '__main__':
    ev, _, s = run(sys.argv[1:])
    print(json.dumps(s, indent=1))
