#!/usr/bin/env python3
"""Read-only, boot-fenced footprint samples for one explicit Android session.

Compare reports only with the same workload, settle interval and display/GPU
configuration. Available memory includes reclaimable cache; it is not app PSS.
"""
import argparse
import concurrent.futures
import datetime
import json
import pathlib
import re
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--adb', required=True, type=pathlib.Path)
    parser.add_argument('--server-port', required=True, type=int)
    parser.add_argument('--serial', required=True)
    parser.add_argument('--output', required=True, type=pathlib.Path)
    parser.add_argument('--label', required=True)
    parser.add_argument('--host-pid', type=int)
    parser.add_argument('--samples', type=int, default=3)
    parser.add_argument('--interval', type=float, default=10)
    args = parser.parse_args()
    if not 5038 <= args.server_port <= 65535 or not 1 <= args.samples <= 60 or not 0 <= args.interval <= 60:
        parser.error('Use a private ADB port, 1–60 samples and an interval of 0–60 seconds.')
    adb = [str(args.adb.resolve(strict=True)), '-H', '127.0.0.1', '-P', str(args.server_port), '-s', args.serial]

    def shell(*command):
        result = subprocess.run(adb + ['shell', *command], capture_output=True, text=True, timeout=30)
        if result.returncode:
            raise RuntimeError(f'{command[0]} failed ({result.returncode}): {result.stderr[:2048]}')
        if len(result.stdout) > 2_000_000:
            raise RuntimeError('Diagnostic output exceeds limit')
        return result.stdout

    boot_id = shell('cat', '/proc/sys/kernel/random/boot_id').strip()
    if not re.fullmatch(r'[0-9a-fA-F-]{36}', boot_id):
        raise RuntimeError('Guest did not return a valid boot ID')

    def verify_boot():
        if shell('cat', '/proc/sys/kernel/random/boot_id').strip() != boot_id:
            raise RuntimeError('Android restarted during measurement; discard this comparison')

    packages = ['system_server', 'com.android.systemui', 'dev.meomeoplayer.home',
                'com.google.android.gms', 'com.android.vending']
    report = {'schema': 'meomeoplayer.guest-footprint.v1', 'label': args.label,
              'recorded_at': datetime.datetime.now(datetime.timezone.utc).isoformat(),
              'adb_server': f'127.0.0.1:{args.server_port}', 'serial': args.serial,
              'boot_id': boot_id, 'sample_interval_seconds': args.interval,
              'interpretation': 'Read-only idle/workload samples; no cache drop, task killer or forced GC.',
              'properties': shell('getprop'), 'samples': [], 'status': 'measuring'}
    args.output.parent.mkdir(parents=True, exist_ok=True)

    def save():
        temporary = args.output.with_suffix(args.output.suffix + '.tmp')
        temporary.write_text(json.dumps(report, indent=2) + '\n')
        temporary.replace(args.output)

    try:
        for index in range(args.samples):
            verify_boot()
            sample = {'index': index, 'monotonic_seconds': time.monotonic()}
            memory = shell('cat', '/proc/meminfo')
            sample['guest_meminfo_kib'] = {
                match[0]: int(match[1]) for match in re.findall(r'^(\w+):\s+(\d+) kB$', memory, re.M)}
            def process_memory(package):
                text = shell('dumpsys', 'meminfo', package)
                total = re.search(r'TOTAL PSS:\s*(\d+)', text)
                return package, {'total_pss_kib': int(total[1]) if total else None, 'raw': text}
            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
                sample['processes'] = dict(pool.map(process_memory, packages))
            sample['guest_cpuinfo_raw'] = shell('dumpsys', 'cpuinfo')
            if args.host_pid:
                process = subprocess.run(['/bin/ps', '-p', str(args.host_pid), '-o', 'pid=,rss=,%cpu='],
                                         capture_output=True, text=True, timeout=5)
                if process.returncode or not process.stdout.strip():
                    raise RuntimeError('Host emulator process exited during measurement')
                sample['host_ps_pid_rss_kib_cpu_percent'] = process.stdout.strip()
            verify_boot()
            report['samples'].append(sample)
            save()
            print(f'{args.label}: sample {index + 1}/{args.samples}', flush=True)
            if index + 1 < args.samples:
                time.sleep(args.interval)
        report['status'] = 'complete'
        save()
    except Exception as error:
        report.update(status='failed', error=str(error))
        save()
        raise


if __name__ == '__main__':
    main()
