"""Run the actual MQL conversion primitive as C++; no broker evidence asserted."""

import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "src/finatic_mt_connector/ea_reference/mt4/FinaticUtcPolicy.mqh"
BASE = 1_700_000_000
PERIOD = (BASE - 200_000, BASE + 200_000, 7200)


@pytest.fixture(scope="module")
def utc_binary(tmp_path_factory: pytest.TempPathFactory) -> Path:
    compiler = shutil.which("g++")
    assert compiler, "g++ is required for actual MQL conversion tests"
    source = (
        Path(os.environ.get("FINATIC_UTC_SOURCE", str(SOURCE)))
        .read_text()
        .replace(
            "FinaticUtcPeriod &periods[]",
            "std::vector<FinaticUtcPeriod> &periods",
        )
    )
    driver = r"""
#include <vector>
#include <iostream>
#include <cstdint>
static_assert(sizeof(long) == 8, "MQL long requires 64 bits");
#define ArraySize(v) ((int)(v).size())
// PRODUCTION_SOURCE
int main() {
    long local; int count; bool sentinel;
    std::cin >> local >> count >> sentinel;
    std::vector<FinaticUtcPeriod> periods(count);
    for (auto &p : periods) std::cin >> p.startUtc >> p.endUtc >> p.offsetSeconds;
    long utc = 99, ms = 99;
    bool ok = finaticResolveVerifiedUtc(local, periods, count, utc);
    bool msok = finaticVerifiedUtcMilliseconds(local, periods, count, sentinel, ms);
    std::cout << ok << " " << utc << " " << msok << " " << ms;
}
""".replace("// PRODUCTION_SOURCE", source)
    directory = tmp_path_factory.mktemp("mql-utc")
    cpp = directory / "utc.cpp"
    cpp.write_text(driver)
    binary = directory / "utc"
    result = subprocess.run(
        [compiler, "-std=c++17", str(cpp), "-o", str(binary)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    return binary


def convert(
    binary: Path,
    local: int,
    periods: list[tuple[int, int, int]],
    sentinel: bool = False,
) -> tuple[int, ...]:
    payload = f"{local} {len(periods)} {int(sentinel)}\n"
    payload += "\n".join(" ".join(map(str, period)) for period in periods)
    result = subprocess.run(
        [str(binary)],
        input=payload,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    return tuple(map(int, result.stdout.split()))


@pytest.mark.parametrize("offset", [-43200, -3600, 0, 1234, 7200, 10800, 50400])
def test_verified_offsets_and_epoch_ms(utc_binary: Path, offset: int) -> None:
    utc = BASE - offset
    assert convert(
        utc_binary, BASE, [(BASE - 200000, BASE + 200000, offset)]
    ) == (1, utc, 1, utc * 1000)


@pytest.mark.parametrize(
    ("local", "periods"),
    [
        (BASE, []),
        (0, [PERIOD]),
        (-1, [PERIOD]),
        (2**63 - 1, [PERIOD]),
        (50400, [PERIOD]),
        (32535215999, [PERIOD]),
        (BASE, [(BASE - 50000, BASE + 50000, 7200)]),
        (BASE, [(BASE - 50400, BASE + 43200, 7200)]),
        (BASE, [(BASE - 200000, BASE, 7200), (BASE + 1, BASE + 200000, 7200)]),
        (BASE, [(BASE - 200000, BASE + 1, 7200), (BASE, BASE + 200000, 7200)]),
        (BASE, [(BASE, BASE + 200000, 7200), (BASE - 200000, BASE, 7200)]),
        (BASE, [(BASE, BASE, 7200)]),
        (BASE, [(0, BASE + 200000, 7200)]),
        (BASE, [(1, 32535216000, 7200)]),
        (BASE, [(BASE - 200000, BASE + 200000, 50401)]),
        (BASE, [(BASE - 200000, BASE + 200000, -43201)]),
        # Fold: both summer and winter candidates are valid.
        (
            BASE + 9000,
            [(BASE - 200000, BASE, 10800), (BASE, BASE + 200000, 7200)],
        ),
        # Gap: neither candidate is valid.
        (
            BASE + 9000,
            [(BASE - 200000, BASE, 7200), (BASE, BASE + 200000, 10800)],
        ),
        # Missing adjacent summer coverage must not disguise fold as unique.
        (BASE + 9000, [(BASE, BASE + 200000, 7200)]),
    ],
)
def test_unknown_ambiguous_or_invalid_fails_closed(
    utc_binary: Path, local: int, periods: list[tuple[int, int, int]]
) -> None:
    assert convert(utc_binary, local, periods) == (0, 0, 0, 0)


def test_half_open_transition_and_historical_dates(utc_binary: Path) -> None:
    periods = [(BASE - 200000, BASE, 10800), (BASE, BASE + 200000, 7200)]
    for local, utc in [
        (BASE - 86400, BASE - 86400 - 10800),
        (BASE + 86400, BASE + 86400 - 7200),
    ]:
        assert convert(utc_binary, local, periods) == (1, utc, 1, utc * 1000)
    # The upper edge of the repeated local interval belongs only to winter.
    assert convert(utc_binary, BASE + 10800, periods) == (
        1,
        BASE + 3600,
        1,
        (BASE + 3600) * 1000,
    )
    # The lower edge is ambiguous: end is excluded, start included.
    assert convert(utc_binary, BASE + 7200, periods) == (0, 0, 0, 0)


def test_only_metadata_can_preserve_zero_sentinel(utc_binary: Path) -> None:
    assert convert(utc_binary, 0, [], sentinel=True) == (0, 0, 1, 0)
    assert convert(utc_binary, BASE, [], sentinel=True) == (0, 0, 0, 0)


def test_conversion_does_not_consume_host_or_quote_clock() -> None:
    source = SOURCE.read_text()
    for forbidden in (
        "TimeCurrent(",
        "TimeGMT(",
        "TimeLocal(",
        "TimeDaylightSavings(",
        "MathRound(",
    ):
        assert forbidden not in source
