"""Hosted cloud-terminal build: one codebase, two compiled variants.

``MT{4,5}ConnectorEAHosted`` define ``CONNECTOR_HOSTED_BUILD`` and include the
customer source. These checks evaluate the preprocessor branches statically so
the standard customer build always uses WinINet (the setup file allows DLL imports
for it), ``MT{4,5}ConnectorEANoDLL`` (``CONNECTOR_NO_DLL_BUILD``) has no DLL import
and uses WebRequest only, while the hosted build always uses WinINet, requires a runner token and keeps
Market Watch empty.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

ROOT = Path(__file__).parents[2]
EA = ROOT / "src/finatic_mt_connector/ea_reference"
PLATFORMS = {
    "mt4": (EA / "mt4/MT4ConnectorEA.mq4", EA / "mt4/MT4ConnectorEAHosted.mq4"),
    "mt5": (EA / "mt5/MT5ConnectorEA.mq5", EA / "mt5/MT5ConnectorEAHosted.mq5"),
}
HOSTED_ASSETS = (
    "MT4ConnectorEAHosted.ex4",
    "MT5ConnectorEAHosted.ex5",
    "MT4ConnectorEAHosted.mq4",
    "MT5ConnectorEAHosted.mq5",
    "MT4ConnectorEAHosted.build.log",
    "MT5ConnectorEAHosted.build.log",
)
FLAG = "CONNECTOR_HOSTED_BUILD"
NO_DLL = "CONNECTOR_NO_DLL_BUILD"
NO_DLL_WRAPPERS = {
    "mt4": EA / "mt4/MT4ConnectorEANoDLL.mq4",
    "mt5": EA / "mt5/MT5ConnectorEANoDLL.mq5",
}
NO_DLL_ASSETS = (
    "MT4ConnectorEANoDLL.ex4",
    "MT5ConnectorEANoDLL.ex5",
    "MT4ConnectorEANoDLL.mq4",
    "MT5ConnectorEANoDLL.mq5",
    "MT4ConnectorEANoDLL.build.log",
    "MT5ConnectorEANoDLL.build.log",
)


def active_source(text: str, defined: set[str]) -> str:
    """Lines MetaEditor compiles for the given defines (#ifdef/#ifndef/#else/#endif)."""
    stack: list[bool] = []
    kept: list[str] = []
    for line in text.split("\n"):
        directive = line.strip()
        if directive.startswith("#ifdef ") or directive.startswith("#ifndef "):
            name = directive.split()[1]
            wanted = (name in defined) == directive.startswith("#ifdef ")
            stack.append(wanted)
        elif directive == "#else":
            stack[-1] = not stack[-1]
        elif directive == "#endif":
            stack.pop()
        elif all(stack):
            kept.append(line)
    assert stack == []
    return "\n".join(kept)


def code_only(text: str) -> str:
    return re.sub(r"//[^\n]*", "", text)


def function(text: str, name: str) -> str:
    start = re.search(rf"^\w[\w ]*\b{name}\(", text, re.M)
    assert start, name
    end = text.index("\n  }\n", start.start())
    return text[start.start() : end]


@pytest.mark.parametrize("platform", PLATFORMS)
def test_wrapper_only_defines_the_flag_and_includes_the_customer_source(
    platform: str,
) -> None:
    source, wrapper = PLATFORMS[platform]
    lines = [
        line
        for line in code_only(wrapper.read_text()).split("\n")
        if line.strip()
    ]
    assert lines == [f"#define {FLAG}", f'#include "{source.name}"']
    assert "finatic" not in wrapper.read_text().lower()


@pytest.mark.parametrize("platform", PLATFORMS)
def test_standard_build_always_posts_through_wininet(platform: str) -> None:
    """MetaTrader refuses to start an EA with a DLL import when DLLs are off, so a
    runtime WebRequest fallback can never run: the standard build is WinINet only."""
    source, _ = PLATFORMS[platform]
    customer = code_only(active_source(source.read_text(), set()))
    assert '#import "wininet.dll"' in customer
    init = function(customer, "OnInit")
    assert "g_directHttp = true;" in init
    assert "MQL_DLLS_ALLOWED" not in init
    attempt = function(customer, "connectorPostMinimalRouteAttempt")
    assert "if(g_directHttp)" in attempt
    assert "connectorDirectHttpPost(requestUrl, httpHeaders, 12000" in attempt
    for hosted_only in ("connectorHosted", "(hosted build)", "(no-DLL build)"):
        assert hosted_only not in customer, hosted_only
    # The runner token stays optional for customers.
    assert "StringLen(RunnerToken) < 1" not in customer


@pytest.mark.parametrize("platform", PLATFORMS)
def test_no_dll_wrapper_only_defines_the_flag_and_includes_the_customer_source(
    platform: str,
) -> None:
    source, _ = PLATFORMS[platform]
    wrapper = NO_DLL_WRAPPERS[platform]
    lines = [
        line
        for line in code_only(wrapper.read_text()).split("\n")
        if line.strip()
    ]
    assert lines == [f"#define {NO_DLL}", f'#include "{source.name}"']


@pytest.mark.parametrize("platform", PLATFORMS)
def test_no_dll_build_has_no_dll_import_and_posts_through_webrequest(
    platform: str,
) -> None:
    source, _ = PLATFORMS[platform]
    no_dll = code_only(active_source(source.read_text(), {NO_DLL}))
    assert "#import" not in no_dll
    assert "wininet" not in no_dll.lower()
    assert "g_directHttp = false;" in function(no_dll, "OnInit")
    assert "g_directHttp = true;" not in no_dll
    attempt = function(no_dll, "connectorPostMinimalRouteAttempt")
    assert (
        'WebRequest(\n         "POST"' in attempt
        or 'WebRequest("POST"' in attempt
    )
    assert "(no-DLL build)" in active_source(source.read_text(), {NO_DLL})
    for hosted_only in ("connectorHosted", "(hosted build)"):
        assert hosted_only not in no_dll, hosted_only


def test_release_ships_the_no_dll_build_beside_the_standard_one() -> None:
    workflow = (ROOT / ".github/workflows/ea-build.yml").read_text()
    for platform, wrapper in NO_DLL_WRAPPERS.items():
        env = f"{platform.upper()}_NO_DLL_SOURCE_PATH: "
        assert env + str(wrapper.relative_to(ROOT)) in workflow
    step = workflow.split("- name: Compile no-DLL EAs", 1)[1].split(
        "- name:", 1
    )[0]
    assert "0 errors and 0 warnings" in step
    checksums = workflow.split("- name: Generate SHA-256 checksums", 1)[
        1
    ].split("- name:", 1)[0]
    release = workflow.split("- name: Create immutable draft release", 1)[1]
    local = (ROOT / "scripts/release/local_release.ps1").read_text()
    guards = (ROOT / "scripts/release/white_label_guards.ps1").read_text()
    for asset in NO_DLL_ASSETS:
        assert asset in checksums, asset
        assert asset in release, asset
        assert local.count(asset) >= 3, asset  # bundle, publish, checksums
        assert asset in guards, asset
    # The setup file keeps installing the standard build. Only the update mode may name the no-DLL files (to keep
    # the build of a terminal that already runs it), so they stay out of the required asset list.
    installer = (ROOT / "scripts/install/installer-core.ps1").read_text()
    setup = (ROOT / "scripts/install/setup-connector.sh").read_text()
    required = installer.split("$script:OptionalAssets", 1)[0]
    for asset in NO_DLL_ASSETS:
        assert asset not in required, asset
        assert "$script:OptionalAssets" in installer
        assert "NoDLL" in setup  # update mode only


@pytest.mark.parametrize("platform", PLATFORMS)
def test_hosted_build_always_posts_through_wininet(platform: str) -> None:
    source, _ = PLATFORMS[platform]
    hosted = code_only(active_source(source.read_text(), {FLAG}))
    assert '#import "wininet.dll"' in hosted
    assert "g_directHttp = true;" in function(hosted, "OnInit")
    assert "MQL_DLLS_ALLOWED) != 0);" not in function(hosted, "OnInit")
    attempt = function(hosted, "connectorPostMinimalRouteAttempt")
    assert "connectorDirectHttpPost(requestUrl, httpHeaders, 12000" in attempt
    # The single-runner token (#103) still travels on every hosted request.
    assert 'wireHeaderPrefix() + "Runner-Token: " + RunnerToken' in attempt
    post = function(hosted, "connectorDirectHttpPost")
    assert "CONNECTOR_INET_FLAG_SECURE" in post
    assert (
        post.count("InternetCloseHandle(") == 3
    )  # request, connection, error path
    assert '" (hosted)"' in function(hosted, "connectorUserAgent")


@pytest.mark.parametrize("platform", PLATFORMS)
def test_hosted_build_refuses_to_start_without_runner_token_or_dll_imports(
    platform: str,
) -> None:
    source, _ = PLATFORMS[platform]
    hosted = code_only(active_source(source.read_text(), {FLAG}))
    validate = function(hosted, "connectorHostedValidateRuntime")
    assert "StringLen(RunnerToken) < 1" in validate
    assert "MQLInfoInteger(MQL_DLLS_ALLOWED)" in validate
    init = function(hosted, "OnInit")
    gate = init.index("if(!connectorHostedValidateRuntime())")
    assert gate < init.index("EventSetTimer(")
    assert "return(INIT_PARAMETERS_INCORRECT);" in init[gate : gate + 200]


@pytest.mark.parametrize("platform", PLATFORMS)
def test_hosted_build_keeps_market_watch_empty(platform: str) -> None:
    source, _ = PLATFORMS[platform]
    hosted = code_only(active_source(source.read_text(), {FLAG}))
    trim = function(hosted, "connectorHostedTrimMarketWatch")
    assert "SymbolsTotal(true) - 1" in trim
    assert "SymbolSelect(symbolName, false)" in trim
    assert "_Symbol" in trim or "Symbol()" in trim  # never the chart symbol
    # At start, after every command batch, and periodically.
    assert "connectorHostedTrimMarketWatch();" in function(hosted, "OnInit")
    assert "connectorHostedTrimMarketWatch();" in function(
        hosted, "connectorDrainPendingCommands"
    )
    assert "HOSTED_MARKET_WATCH_TRIM_SECONDS" in function(hosted, "OnTimer")
    # Orders select their symbol first and wait for a quote on market orders.
    place = function(hosted, "connectorExecutePlaceOrderCommand")
    assert place.index("SymbolSelect(symbolValue, true)") < place.index(
        "OrderSend("
    )
    assert "connectorWaitForQuote(symbolValue)" in place


@pytest.mark.parametrize("platform", PLATFORMS)
def test_hosted_build_is_neutral(platform: str) -> None:
    source, _ = PLATFORMS[platform]
    hosted = active_source(source.read_text(), {FLAG})
    assert "finatic" not in hosted.lower()


def test_release_workflow_builds_hosted_variants_outside_the_customer_release() -> (
    None
):
    """Hosted builds ship as their own checksummed workflow artifact, never as
    customer release assets."""
    workflow = (ROOT / ".github/workflows/ea-build.yml").read_text()
    for platform, (_, wrapper) in PLATFORMS.items():
        env = f"{platform.upper()}_HOSTED_SOURCE_PATH: "
        assert env + str(wrapper.relative_to(ROOT)) in workflow
    step = workflow.split("- name: Compile hosted EAs", 1)[1].split(
        "- name:", 1
    )[0]
    assert "0 errors and 0 warnings" in step
    assert "LastWriteTimeUtc -lt $compileStartedAtUtc" in step
    assert "$env:HOSTED_DIST_DIRECTORY" in step
    package = workflow.split("- name: Package hosted build", 1)[1].split(
        "- name:", 1
    )[0]
    assert (
        "Assert-NeutralFiles -Directory $distDirectory -Names $hostedAssets"
        in package
    )
    assert "checksums.sha256" in package
    assert "build-provenance.txt" in package
    upload = workflow.split("- name: Upload hosted build artifacts", 1)[1]
    assert (
        "connector-ea-hosted-${{ steps.release-tag.outputs.release_tag }}"
        in upload
    )
    assert "path: ${{ env.HOSTED_DIST_DIRECTORY }}" in upload
    customer_checksums = workflow.split(
        "- name: Generate SHA-256 checksums", 1
    )[1]
    customer_checksums = customer_checksums.split("- name:", 1)[0]
    release = workflow.split("- name: Create immutable draft release", 1)[1]
    installer = (ROOT / "scripts/install/installer-core.ps1").read_text()
    for asset in HOSTED_ASSETS:
        assert f'"{asset}"' in package, asset
        assert asset not in customer_checksums, asset
        assert asset not in release, asset
        assert asset not in installer, asset
