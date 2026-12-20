"""Pull real MQL functions out of an EA source and run them as C++ (no MetaEditor needed).

The production function text is compiled unchanged; only the terminal's native API is shimmed
(tests/mql/command_gate_shim.hpp). Names in ``stub`` are supplied by the test, not extracted.
"""

import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REF = ROOT / "src/finatic_mt_connector/ea_reference"
SHIM = ROOT / "tests/mql/command_gate_shim.hpp"

_START = re.compile(r"^[A-Za-z_][\w<>:&]*\s+(\w+)\s*\(")


def functions(source: str) -> dict[str, str]:
    lines = source.split("\n")
    found: dict[str, str] = {}
    index = 0
    while index < len(lines):
        match = _START.match(lines[index])
        if match and not lines[index].rstrip().endswith(";"):
            end = index
            while end < len(lines) and lines[end] != "  }":
                end += 1
            found.setdefault(match.group(1), "\n".join(lines[index : end + 1]))
            index = end
        index += 1
    return found


def closure(source: str, roots: list[str], stub: set[str]) -> str:
    defined = functions(source)
    order: list[str] = []
    seen: set[str] = set()

    def visit(name: str) -> None:
        if name in seen or name in stub or name not in defined:
            return
        seen.add(name)
        for called in re.findall(r"\b(connector\w+)\s*\(", defined[name]):
            if called != name:
                visit(called)
        order.append(name)

    for root in roots:
        assert root in defined, root
        visit(root)
    return "\n\n".join(defined[name] for name in order)


def build_and_run(
    tmp_path: Path,
    *,
    source: str,
    roots: list[str],
    stub: set[str],
    harness: str,
    extra_globals: str = "",
    compiler_defines: tuple[str, ...] = (),
) -> str:
    compiler = shutil.which("g++")
    assert compiler
    body = closure(source, roots, stub)
    cpp = tmp_path / "gate.cpp"
    cpp.write_text(f'#include "{SHIM}"\n{extra_globals}\n{body}\n\n{harness}\n')
    binary = tmp_path / "gate"
    built = subprocess.run(
        [
            compiler,
            "-std=c++17",
            "-w",
            *compiler_defines,
            str(cpp),
            "-o",
            str(binary),
        ],
        capture_output=True,
        text=True,
    )
    assert built.returncode == 0, built.stderr
    run = subprocess.run([str(binary)], capture_output=True, text=True)
    assert run.returncode == 0, run.stdout + run.stderr
    return run.stdout


def between(source: str, start: str, last: str) -> str:
    """Text from ``start`` through the end of ``last`` (module-level declarations)."""
    begin = source.index(start)
    end = source.index(last, begin) + len(last)
    return source[begin:end]
