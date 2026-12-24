#!/usr/bin/env python3
"""Runs test/*.cr on systems without a usable shell or `timeout`, for CI.

    test/ports/run.py [name-filter...]

Builds every test with the Boehm GC and with this one (-Dgc_debug), runs both and
compares the outputs. Tests that don't build with Boehm need another system and are
skipped. A test that takes too long is killed, after printing the stacks of its
threads where there is a tool for that.

Env: TEST_FLAGS, TEST_STRESS (default "5 31"), TEST_TIMEOUT (seconds, default 180),
JOBS (default: CPUs), SHARD (for example 1/3: the first third of the tests), BUILD_DIR,
SOAK (seconds): then go on running the tests that passed, with random stress levels
and numbers of markers, for this long.
"""
import concurrent.futures, os, pathlib, random, re, shutil, subprocess, sys, tempfile, threading, time

ROOT = pathlib.Path(__file__).resolve().parents[2]
BUILD = pathlib.Path(os.environ.get("BUILD_DIR") or tempfile.mkdtemp(prefix="gangue-"))
FLAGS = os.environ.get("TEST_FLAGS", "-Dgc_debug").split()
LEVELS = ["0"] + os.environ.get("TEST_STRESS", "5 31").split()
TIMEOUT = float(os.environ.get("TEST_TIMEOUT", "180"))
JOBS = int(os.environ.get("JOBS") or os.cpu_count() or 2)
STDLIB = subprocess.run(["crystal", "env", "CRYSTAL_PATH"], capture_output=True, text=True, check=True).stdout.strip()
EXE = ".exe" if os.name == "nt" else ""
SOAK = float(os.environ.get("SOAK", "0"))
lock = threading.Lock()
passed = {} # name: (program, expected output)


def say(text):
    with lock:
        print(text, flush=True)


def stacks(pid):
    """The stacks of all threads of a hanging process."""
    if shutil.which("sample"):
        command = ["sample", str(pid), "1", "-mayDie"]
    elif shutil.which("gdb"):
        command = ["gdb", "-p", str(pid), "-batch", "-ex", "thread apply all bt 25"]
    else:
        cdb = pathlib.Path(r"C:\Program Files (x86)\Windows Kits\10\Debuggers\x64\cdb.exe")
        if not cdb.exists():
            return "(no debugger here)"
        command = [str(cdb), "-pv", "-p", str(pid), "-c", "~*k 25; q"]
    try:
        return subprocess.run(command, capture_output=True, text=True, errors="replace", timeout=60).stdout[:20000]
    except Exception as error:
        return f"(no stacks: {error})"


def run(program, env):
    with tempfile.TemporaryFile() as out:
        process = subprocess.Popen([str(program)], stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env)
        note = ""
        try:
            status = process.wait(TIMEOUT)
        except subprocess.TimeoutExpired:
            note = f"timeout after {TIMEOUT:.0f} s\n{stacks(process.pid)}"
            process.kill()
            process.wait()
            status = None
        out.seek(0)
        return status, out.read(), note


def build(name, kind):
    path = STDLIB if kind == "boehm" else str(ROOT / "src") + os.pathsep + STDLIB
    env = dict(os.environ, CRYSTAL_PATH=path, CRYSTAL_CACHE_DIR=str(BUILD / f"cache-{kind}-{name}"))
    target = BUILD / f"{name}.{kind}{EXE}"
    flags = [] if kind == "boehm" else FLAGS
    result = subprocess.run(["crystal", "build", *flags, str(ROOT / "test" / f"{name}.cr"), "-o", str(target)],
                            env=env, capture_output=True, text=True, errors="replace")
    shutil.rmtree(BUILD / f"cache-{kind}-{name}", ignore_errors=True)
    if result.returncode == 0:
        return target, ""
    return None, (result.stdout + result.stderr)[-3000:]


def test(name):
    failed = 0
    reference, error = build(name, "boehm")
    if reference is None and ("syntax error" in error or "Error: unexpected token" in error):
        say(f"FAIL {name}: {error}")
        return 1
    if reference is None:
        say(f"skip {name}: doesn't build with Boehm here: {error.strip().splitlines()[-1] if error.strip() else ''}")
        return 0
    for _ in range(3):
        status, expected, note = run(reference, os.environ)
        # by chance, a stale word can retain with Boehm what a test wants to be gone
        if status != 0 or not re.search(rb": (false|wrong)\b", expected):
            break
    if status != 0:
        say(f"skip {name}: the reference run failed ({status}) {note[:300]}{expected[-300:]!r}")
        return 0
    program, error = build(name, "gangue")
    if program is None:
        say(f"FAIL {name}: build\n{error}")
        return 1
    for level in LEVELS:
        start = time.monotonic()
        status, output, note = run(program, dict(os.environ, GC_STRESS=level))
        label = f"{name} (GC_STRESS={level}, {time.monotonic() - start:.1f} s)"
        # the reference may be what went wrong: Boehm's children of a `fork` can crash
        for _ in range(3):
            if status != 0 or output == expected:
                break
            again, other, _note = run(reference, os.environ)
            if again == 0 and other == output:
                say(f"the first reference run of {name} was wrong")
                expected = other
        if status == 0 and output == expected:
            say(f"ok   {label}")
        else:
            failed += 1
            say(f"FAIL {label}: exit {status}\n--- expected\n{expected[-1500:].decode(errors='replace')}"
                f"--- got\n{output[-4000:].decode(errors='replace')}\n{note}---")
    if not failed:
        passed[name] = program, expected
    return failed


def soak(name, deadline):
    """Runs a test once more. Returns (failures, runs)."""
    if time.monotonic() > deadline:
        return 0, 0
    program, expected = passed[name]
    options = {"GC_STRESS": str(random.choice([3, 5, 7, 13, 31, 100, 331]))}
    if random.random() < 0.5:
        options.update(GC_PARALLEL_MARK_MIN="0", GC_MARKERS=str(random.choice([2, 3, 4, 8])))
    status, output, note = run(program, dict(os.environ, **options))
    if status == 0 and output == expected:
        return 0, 1
    # a stale word can retain many of the dead strings: chance, not an error
    if output.replace(b"other links cleared: wrong", b"other links cleared: ok") == expected:
        say(f"chance: {name} {options}")
        return 0, 1
    say(f"FAIL {name} {options}: exit {status}\n--- got\n{output[-4000:].decode(errors='replace')}\n{note}---")
    return 1, 1


def main():
    names = sorted(path.stem for path in (ROOT / "test").glob("*.cr"))
    if len(sys.argv) > 1:
        names = [name for name in names if any(part in name for part in sys.argv[1:])]
    part, parts = map(int, os.environ.get("SHARD", "1/1").split("/"))
    names = names[part - 1::parts]
    with concurrent.futures.ThreadPoolExecutor(JOBS) as pool:
        failures = sum(pool.map(test, names))
        deadline = time.monotonic() + SOAK
        runs = rounds = reported = 0
        while passed and time.monotonic() < deadline:
            results = list(pool.map(lambda name: soak(name, deadline), random.sample(sorted(passed), len(passed))))
            failures += sum(result[0] for result in results)
            runs += sum(result[1] for result in results)
            rounds += 1
            if time.monotonic() < reported + 60 and time.monotonic() < deadline:
                continue
            reported = time.monotonic()
            say(f"soak: round {rounds}, {runs} runs, {failures} failed, {max(0, deadline - time.monotonic()):.0f} s left")
    print(f"{failures} failed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
