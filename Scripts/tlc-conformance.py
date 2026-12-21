#!/usr/bin/env python3
"""Runs every spec in Tests/TLCConformance/specs through the real TLC model checker.

    Scripts/tlc-conformance.py            # rewrite Tests/TLCConformance/expected.json from TLC
    Scripts/tlc-conformance.py --check    # fail if TLC disagrees with the checked-in expected.json
    Scripts/tlc-conformance.py --transpile  # also regenerate Tests/TLCConformance/transpiled first

Two groups of specs are checked: `specs` (hand-written TLA+) and `transpiled` (what Verity's
Swift-to-TLA+ transpiler produces for the actor examples in Examples/). A test pins the transpiled
files to the transpiler's current output, so TLC is always judging what the transpiler really emits.

`VerityCoreTests` compares Verity's own TLA+ engine against expected.json, so the engine is held to
TLC's answers without needing Java to run the tests. CI runs `--check` so expected.json cannot
drift from what TLC really says.

Needs Java 11+. TLC is downloaded once (pinned version, checksum verified) into .build/tlc.
"""

import hashlib
import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request

TLC_VERSION = "1.7.4"
TLC_URL = f"https://github.com/tlaplus/tlaplus/releases/download/v{TLC_VERSION}/tla2tools.jar"
TLC_SHA256 = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"

ROOT = pathlib.Path(__file__).resolve().parent.parent
CORPUS = ROOT / "Tests" / "TLCConformance"
EXPECTED = CORPUS / "expected.json"
GROUPS = ["specs", "transpiled"]
# Swift actor examples whose generated TLA+ is checked. Keep in step with TLCConformanceTests.swift.
TRANSPILED_EXAMPLES = ["Counter", "BankTransfer", "TokenRefreshActor", "TokenRefreshActorFixed", "OptionalToken"]
JAR = ROOT / ".build" / "tlc" / f"tla2tools-{TLC_VERSION}.jar"


def tlc_jar():
    if not JAR.exists():
        JAR.parent.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen(TLC_URL) as response:
            data = response.read()
        JAR.write_bytes(data)
    digest = hashlib.sha256(JAR.read_bytes()).hexdigest()
    if digest != TLC_SHA256:
        JAR.unlink()
        sys.exit(f"tla2tools.jar checksum mismatch: {digest}")
    return JAR


def run_tlc(java, jar, spec):
    with tempfile.TemporaryDirectory() as work:
        work = pathlib.Path(work)
        shutil.copy(spec, work)
        shutil.copy(spec.with_suffix(".cfg"), work)
        completed = subprocess.run(
            [java, "-XX:+UseParallelGC", "-cp", str(jar), "tlc2.TLC", "-workers", "1",
             "-config", spec.with_suffix(".cfg").name, spec.name],
            cwd=work, capture_output=True, text=True, timeout=300,
        )
    return completed.stdout + completed.stderr


def parse(output, name):
    result = {}
    if "Model checking completed. No error has been found." in output:
        result["outcome"] = "pass"
    elif match := re.search(r"Error: Invariant (\S+) is violated", output):
        result["outcome"] = "invariant"
        result["property"] = match.group(1)
    elif "Error: Deadlock reached." in output:
        result["outcome"] = "deadlock"
    elif match := re.search(r"Error: Action property (\S+) is violated", output):
        result["outcome"] = "actionProperty"
        result["property"] = match.group(1)
    elif "Error: Temporal properties were violated." in output:
        result["outcome"] = "temporal"
    elif re.search(r"Error: (Evaluating \S+ \S+ failed\.|Attempted to )", output):
        # TLC could not evaluate the spec (for example, comparing an integer with a string).
        result["outcome"] = "error"
    else:
        sys.exit(f"{name}: could not read TLC's verdict:\n{output}")

    if result["outcome"] == "pass":
        # State counts are only comparable for a full exploration: after a violation they depend
        # on where each checker happened to stop.
        match = re.search(r"(\d+) states generated, (\d+) distinct states found", output)
        result["distinctStates"] = int(match.group(2))
    if result["outcome"] in ("invariant", "deadlock", "actionProperty"):
        # Breadth-first search with one worker reports a shortest trace, so its length is
        # determined by the spec. (Liveness traces are not unique in length.)
        # TLC prints a violating initial state without a numbered trace.
        numbers = [int(n) for n in re.findall(r"^State (\d+):", output, re.M)]
        result["traceLength"] = max(numbers, default=1)
    return result


def regenerate_transpiled():
    subprocess.run(["swift", "build", "--product", "verity"], cwd=ROOT, check=True)
    target = CORPUS / "transpiled"
    shutil.rmtree(target, ignore_errors=True)
    target.mkdir(parents=True)
    for example in TRANSPILED_EXAMPLES:
        completed = subprocess.run(
            [str(ROOT / ".build" / "debug" / "verity"), "transpile", f"Examples/{example}.swift",
             "--format", "json"],
            cwd=ROOT, capture_output=True, text=True, check=True,
        )
        generated = json.loads(completed.stdout)
        # TLC requires the file to be named after the module, which the transpiler takes from the
        # actor's name.
        module = generated["module"]
        (target / f"{module}.tla").write_text(generated["tla"])
        (target / f"{module}.cfg").write_text(generated["cfg"])


def main():
    if "--transpile" in sys.argv:
        regenerate_transpiled()
    java = shutil.which("java")
    if java is None:
        sys.exit("java not found on PATH")
    jar = tlc_jar()
    actual = {}
    for group in GROUPS:
        for spec in sorted((CORPUS / group).glob("*.tla")):
            name = f"{group}/{spec.stem}"
            actual[name] = parse(run_tlc(java, jar, spec), name)
            print(f"{name}: {actual[name]}")

    if "--check" in sys.argv:
        expected = json.loads(EXPECTED.read_text())
        if expected != actual:
            for name in sorted(set(expected) | set(actual)):
                if expected.get(name) != actual.get(name):
                    print(f"MISMATCH {name}: expected.json {expected.get(name)}, TLC {actual.get(name)}")
            sys.exit(1)
        print(f"expected.json matches TLC {TLC_VERSION} for {len(actual)} specs")
    else:
        EXPECTED.write_text(json.dumps(actual, indent=2, sort_keys=True) + "\n")
        print(f"wrote {EXPECTED.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
