#!/usr/bin/env python3
"""Runs the specs of Crystal's standard library with the Boehm GC and with this one,
and compares their failures, for CI.

    test/ports/std_spec.py path/to/crystal/checkout [arguments for the specs...]

The checkout should have the version of the installed compiler. The programs that the
specs compile use the same GC as the specs. Those of LLVM are left out, since they
need an LLVM of the right version. Fails if an example fails only with this GC, and
runs those examples again, to tell whether they always do.

Env: TEST_FLAGS (for both builds), GCS (default "boehm gangue"), TEST_TIMEOUT
(seconds per run, default 1800), BUILD_DIR.
"""
import os, pathlib, shutil, subprocess, sys, time
import xml.etree.ElementTree as ElementTree
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from run import BUILD, EXE, ROOT, stacks

CHECKOUT = pathlib.Path(sys.argv[1]).resolve()
ARGUMENTS = sys.argv[2:]
FLAGS = os.environ.get("TEST_FLAGS", "").split()
GCS = os.environ.get("GCS", "boehm gangue").split()
TIMEOUT = float(os.environ.get("TEST_TIMEOUT", "1800"))

# (file, part of the name): why
EXPECTED = {
    ("call_stack_spec.cr", "prints crash backtrace to stderr"): "reallocates a string literal, which is fatal here",
}


def build(gc):
    entry = CHECKOUT / "spec" / "std_spec_ports.cr"
    specs = sorted((CHECKOUT / "spec" / "std").rglob("*_spec.cr"))
    names = [path.relative_to(CHECKOUT / "spec").as_posix() for path in specs]
    names = [name for name in names if not name.startswith("std/llvm/")]
    entry.write_text("".join(f'require "./{name}"\n' for name in ["support/mt_abort_timeout", *names]))

    # `Crystal::PATH`, for the programs that the specs compile, is this one too
    path = ([str(ROOT / "src")] if gc == "gangue" else []) + ["lib", "src"]
    env = dict(os.environ, CRYSTAL_PATH=os.pathsep.join(path), CRYSTAL_CACHE_DIR=str(BUILD / f"cache-std-{gc}"))
    target = BUILD / f"std_spec.{gc}{EXE}"
    start = time.monotonic()
    result = subprocess.run(["crystal", "build", *FLAGS, "--exclude-warnings", "spec", str(entry), "-o", str(target)],
                            cwd=CHECKOUT, env=env, stdin=subprocess.DEVNULL)
    print(f"{gc}: built in {time.monotonic() - start:.0f} s, exit {result.returncode}", flush=True)
    return target if result.returncode == 0 else None


def run(program, gc, arguments):
    """Returns the failed examples, {(file, name): line}, or None if the run didn't end."""
    report = BUILD / f"{gc}.xml"
    report.unlink(missing_ok=True)
    env = dict(os.environ, CRYSTAL_SPEC_COMPILER_BIN=shutil.which("crystal"))
    env.setdefault("SPEC_SPLIT_DOTS", "160")
    start = time.monotonic()
    process = subprocess.Popen([str(program), "--junit_output", str(report), *arguments],
                               cwd=CHECKOUT, env=env, stdin=subprocess.DEVNULL)
    try:
        status = process.wait(TIMEOUT)
    except subprocess.TimeoutExpired:
        print(f"\n{gc}: timeout after {TIMEOUT:.0f} s\n{stacks(process.pid)}", flush=True)
        process.kill()
        process.wait()
        return None
    print(f"{gc}: exit {status} after {time.monotonic() - start:.0f} s", flush=True)
    try:
        suite = ElementTree.parse(report).getroot()
    except (OSError, ElementTree.ParseError) as error:
        print(f"{gc}: no report: {error}")
        return None
    print(f"{gc}: {suite.get('tests')} examples, {suite.get('failures')} failures, {suite.get('errors')} errors, "
          f"{suite.get('skipped')} pending", flush=True)
    return {(pathlib.PurePath(case.get("file")).as_posix(), case.get("name")): case.get("line")
            for case in suite.iter("testcase") if case.find("failure") is not None or case.find("error") is not None}


def expected(example):
    file, name = example
    return any(file.endswith("/" + f) and n in name for f, n in EXPECTED)


programs = {gc: build(gc) for gc in GCS}
failed = {gc: run(program, gc, ARGUMENTS) if program else None for gc, program in programs.items()}
if "gangue" not in failed:
    sys.exit(0)
if failed["gangue"] is None:
    sys.exit("The specs didn't finish with Gangue")
reference = failed.get("boehm") or {}
print("\nFailed examples:")
new = {}
for example in sorted({*reference, *failed["gangue"]}):
    if example not in failed["gangue"]:
        kind = "only with Boehm"
    elif example in reference:
        kind = "with both"
    elif expected(example):
        kind = "expected"
    else:
        kind = "ONLY WITH GANGUE"
        new[example] = failed["gangue"][example]
    print(f"  {kind}: {example[0]}: {example[1]}")
if new:
    locations = [part for (file, _), line in new.items() for part in ("--location", f"{file}:{line}")]
    for attempt in 1, 2:
        print(f"\nAgain ({attempt}):", flush=True)
        again = run(programs["gangue"], "gangue", locations)
        for file, name in sorted(again or {}):
            print(f"  fails again: {file}: {name}")
print(f"\n{len(new)} failed only with Gangue")
sys.exit(1 if new else 0)
