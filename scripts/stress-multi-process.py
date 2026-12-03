"""Multi-process stress test for issue #265.

For each configuration ({single file, bound set} x {rollback journal, WAL},
and a bound set under the cross-file commit protocol, CWAL) one writer process and several reader processes run on their own handles.
Each cycle kills the writer at a random moment, usually inside a commit,
stops the readers, verifies the closed set, and starts the next cycle on the
same files, so the next writer reopens after the kill.

Usage: stress-multi-process.py <driver> <empty dir> [seconds per config] [readers] [seed]

A bound WAL set without the cross-file commit protocol can end a kill with
its files at different commits (docs/concurrency.md, "Bound stores"). The
driver reports that with exit status 3; this script counts it, recreates the
set and goes on. Any other mismatch fails the run.
"""
import pathlib
import random
import shutil
import subprocess
import sys
import time

CONFIGS = ("single-rollback", "single-wal", "bound-rollback", "bound-wal", "bound-cwal")
CROSS_FILE_MISMATCH = 3


def main():
    if not 3 <= len(sys.argv) <= 6:
        print(__doc__)
        return 2
    driver = str(pathlib.Path(sys.argv[1]).resolve())
    root = pathlib.Path(sys.argv[2]).resolve()
    seconds = float(sys.argv[3]) if len(sys.argv) > 3 else 60
    readers = int(sys.argv[4]) if len(sys.argv) > 4 else 3
    seed = int(sys.argv[5]) if len(sys.argv) > 5 else 265
    rng = random.Random(seed)
    print(f"seed {seed}, {seconds:g} s per config, {readers} readers", flush=True)

    def run(*args, check=True):
        result = subprocess.run([driver, *args], capture_output=True, text=True, timeout=120)
        if check and result.returncode != 0:
            raise SystemExit(f"{' '.join(args[:3])} exited {result.returncode}:\n{result.stderr}")
        return result

    failed = False
    for config in CONFIGS:
        directory = root / config
        if directory.exists():
            shutil.rmtree(directory)
        directory.mkdir(parents=True)
        common = [str(directory), config, str(seed)]
        run("init", *common)
        start = time.monotonic()
        cycles = mismatches = 0
        last_head = 0
        while time.monotonic() - start < seconds and not failed:
            cycles += 1
            stop = directory / f"stop-{cycles}"
            reader_procs = [
                subprocess.Popen([driver, "reader", *common, str(stop)],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                for _ in range(readers)
            ]
            # Readers open before the writer starts: opening a bound set while
            # another process commits can fail validation (see the notes).
            for proc in reader_procs:
                proc.stdout.readline()
            writer = subprocess.Popen([driver, "writer", *common], stderr=subprocess.PIPE, text=True)
            # Kill between 0.2 and 1.5 s in: the writer spends most of its time
            # inside a transaction or its commit.
            time.sleep(rng.uniform(0.2, 1.5))
            writer_exit = writer.poll()
            writer.kill()
            writer.wait()
            writer_log = writer.stderr.read()
            stop.touch()
            reader_logs = []
            for proc in reader_procs:
                try:
                    proc.wait(timeout=60)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
                    reader_logs.append(f"timed out\n{proc.stderr.read()}")
                    failed = True
                    continue
                log = proc.stderr.read()
                reader_logs.append(log)
                if proc.returncode != 0:
                    failed = True
            if writer_exit is not None:
                print(f"[{config}] cycle {cycles}: writer exited early with {writer_exit}\n{writer_log}", flush=True)
                failed = True
            verify = run("verify", *common, check=False)
            if verify.returncode == CROSS_FILE_MISMATCH and config == "bound-wal":
                mismatches += 1
                print(f"[{config}] cycle {cycles}: {verify.stderr.strip()}; recreating the set", flush=True)
                shutil.rmtree(directory)
                directory.mkdir()
                run("init", *common)
                last_head = 0
                continue
            if verify.returncode != 0:
                print(f"[{config}] cycle {cycles}: verify exited {verify.returncode}\n{verify.stderr}", flush=True)
                failed = True
            if failed:
                for log in reader_logs:
                    print(f"[{config}] cycle {cycles}: {log.strip()}", flush=True)
                break
            head = int(verify.stderr.split("head ")[1].split()[0].rstrip(","))
            if head < last_head:
                print(f"[{config}] cycle {cycles}: head moved back from {last_head} to {head}", flush=True)
                failed = True
                break
            reads = sum(int(log.split("reader: ")[1].split()[0]) for log in reader_logs)
            print(f"[{config}] cycle {cycles}: head {head} (+{head - last_head}), {reads} reads", flush=True)
            last_head = head
        status = "FAILED" if failed else "ok"
        print(f"[{config}] {status}: {cycles} kill cycles in {time.monotonic() - start:.0f} s, "
              f"{mismatches} cross-file mismatches after a kill", flush=True)
        if failed:
            break
    print("stress-multi-process: " + ("FAILED" if failed else "ok"), flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
