"""Static contract checks for immutable MT4/MT5 customer releases."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tomllib
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).parents[2]
MT4_SOURCE = REPO_ROOT / (
    "src/finatic_mt_connector/ea_reference/mt4/MT4ConnectorEA.mq4"
)
MT5_SOURCE = REPO_ROOT / (
    "src/finatic_mt_connector/ea_reference/mt5/MT5ConnectorEA.mq5"
)
PYTHON_REFERENCE = REPO_ROOT / (
    "src/finatic_mt_connector/ea_reference/reference_connector_base.py"
)
CUSTOMER_ASSETS = {
    "MT4ConnectorEA.ex4",
    "MT5ConnectorEA.ex5",
    "MT4ConnectorEA.mq4",
    "MT5ConnectorEA.mq5",
}
RELEASE_EVIDENCE = {
    "MT4ConnectorEA.build.log",
    "MT5ConnectorEA.build.log",
    "build-provenance.txt",
    "release-notes.md",
}
NATIVE_GUARDS = REPO_ROOT / "scripts/release/native_command_guards.ps1"


def _project_version() -> str:
    with (REPO_ROOT / "pyproject.toml").open("rb") as pyproject_file:
        project = tomllib.load(pyproject_file)
    return str(project["project"]["version"])


def _property_version(version: str) -> str:
    # major.(minor*100+patch, at least two digits): numerically increasing (1.0.9 -> 1.09, 1.0.10 -> 1.10, 1.1.0 -> 1.100).
    major, minor, patch = version.split(".")
    return f"{major}.{int(minor) * 100 + int(patch):02d}"


def test_ea_version_markers_match_package_version() -> None:
    version = _project_version()
    property_marker = f'#property version   "{_property_version(version)}"'
    signed_body_marker = f'#define CONNECTOR_VERSION "{version}"'

    for platform, source_path in (("MT4", MT4_SOURCE), ("MT5", MT5_SOURCE)):
        source = source_path.read_text(encoding="utf-8")
        assert property_marker in source
        assert source.count(signed_body_marker) == 1
        assert source.count(f"{platform} Connector v{version}") >= 2

    python_source = PYTHON_REFERENCE.read_text(encoding="utf-8")
    assert python_source.count(f'CONNECTOR_VERSION = "{version}"') == 1


def test_ea_signed_body_uses_python_canonical_key_order() -> None:
    expected_keys = (
        "connector_version",
        "payload",
        "platform",
        "secret_version",
        "sequence",
    )

    for source_path in (MT4_SOURCE, MT5_SOURCE):
        source = source_path.read_text(encoding="utf-8")
        function_start = source.index(
            "string connectorBuildCanonicalPayloadJson"
        )
        function_end = source.index(
            "string connectorHmacSha256Hex", function_start
        )
        body_builder = source[function_start:function_end]
        key_positions = [
            body_builder.index(f'\\"{key}\\"') for key in expected_keys
        ]
        assert key_positions == sorted(key_positions)


def test_both_eas_default_to_the_shared_signed_transport() -> None:
    required_headers = {
        "X-Finatic-Connector-Id",
        "X-Finatic-Secret-Version",
        "X-Finatic-Scheme-Version",
        "X-Finatic-Timestamp",
        "X-Finatic-Signature",
    }
    required_routes = {"heartbeat", "snapshot", "events", "command-result"}

    for source_path in (MT4_SOURCE, MT5_SOURCE):
        source = source_path.read_text(encoding="utf-8")
        assert re.search(r"input bool\s+SignEnvelopes\s*=\s*true;", source)
        assert required_headers <= {
            header
            for header in required_headers
            if ('wireHeaderPrefix() + "' + header.removeprefix("X-Finatic-"))
            in source
        }
        for route in required_routes:
            assert f'connectorPostMinimalRoute("{route}"' in source


def test_release_paths_publish_complete_checksummed_assets() -> None:
    workflow = (REPO_ROOT / ".github/workflows/ea-build.yml").read_text(
        encoding="utf-8"
    )
    local_release = (REPO_ROOT / "scripts/release/local_release.ps1").read_text(
        encoding="utf-8"
    )

    for asset in CUSTOMER_ASSETS | RELEASE_EVIDENCE:
        assert workflow.count(asset) >= 2
        assert local_release.count(asset) >= 2

    for contract_marker in (
        "Tag $tagVersion does not match pyproject version",
        "draft: true",
        "0 errors and 0 warnings",
        "checksums.sha256",
        "overwrite_files: false",
    ):
        assert contract_marker in workflow

    for contract_marker in (
        "clean immutable-tag worktree",
        "must exist and resolve to HEAD",
        "0 errors and 0 warnings",
        "checksums.sha256",
        "Invoke-CheckedNativeCommand",
        "Assert-GitHubReleaseAbsent",
    ):
        assert contract_marker in local_release


def test_tag_creation_is_bound_to_current_develop_tip() -> None:
    tag_workflow = (
        REPO_ROOT / ".github/workflows/auto-version-release.yml"
    ).read_text(encoding="utf-8")

    assert "github.ref == 'refs/heads/develop'" in tag_workflow
    assert "git fetch --no-tags origin develop" in tag_workflow
    assert "git rev-parse refs/remotes/origin/develop" in tag_workflow
    assert tag_workflow.index("Verify reviewed develop checkout") < (
        tag_workflow.index("Create and push release tag")
    )


def test_dispatch_inputs_are_validated_via_environment_variables() -> None:
    tag_workflow = (
        REPO_ROOT / ".github/workflows/auto-version-release.yml"
    ).read_text(encoding="utf-8")
    build_workflow = (REPO_ROOT / ".github/workflows/ea-build.yml").read_text(
        encoding="utf-8"
    )

    assert "BUMP_TYPE: ${{ github.event.inputs.bump }}" in tag_workflow
    assert 'bump_type="$BUMP_TYPE"' in tag_workflow
    assert 'bump_type="${{ github.event.inputs.bump }}"' not in tag_workflow

    assert (
        "RELEASE_TAG_INPUT: ${{ github.event.inputs.release_tag }}"
        in build_workflow
    )
    assert 'release_tag="$RELEASE_TAG_INPUT"' in build_workflow
    assert (
        'release_tag="${{ github.event.inputs.release_tag }}"'
        not in build_workflow
    )


def _assert_stale_outputs_cannot_satisfy_compile(
    release_path: str,
    *,
    binary_variable: str,
    log_variable: str,
    compile_command: str,
    missing_output_check: str,
) -> None:
    """Verify seeded output and log paths are removed before compilation."""
    remove_binary = (
        f"Remove-Item -LiteralPath ${binary_variable} -Force "
        "-ErrorAction SilentlyContinue"
    )
    remove_log = (
        f"Remove-Item -LiteralPath ${log_variable} -Force "
        "-ErrorAction SilentlyContinue"
    )

    remove_binary_position = release_path.index(remove_binary)
    remove_log_position = release_path.index(remove_log)
    compile_position = release_path.index(
        compile_command, max(remove_binary_position, remove_log_position)
    )
    rejection_position = release_path.index(
        missing_output_check, compile_position
    )

    assert remove_binary_position < compile_position < rejection_position
    assert remove_log_position < compile_position < rejection_position


def test_preexisting_workflow_outputs_are_removed_and_cannot_be_reused() -> (
    None
):
    workflow = (REPO_ROOT / ".github/workflows/ea-build.yml").read_text(
        encoding="utf-8"
    )

    for platform in ("mt4", "mt5"):
        _assert_stale_outputs_cannot_satisfy_compile(
            workflow,
            binary_variable=f"{platform}CompiledPath",
            log_variable=f"{platform}BuildLogPath",
            compile_command=f'/compile:"${platform}SourcePath"',
            missing_output_check=f"-not (Test-Path ${platform}CompiledPath)",
        )
        assert (
            f"(Get-Item ${platform}CompiledPath).LastWriteTimeUtc "
            "-lt $compileStartedAtUtc"
        ) in workflow

    assert ".AddMinutes(-1)" not in workflow


def test_preexisting_local_outputs_are_removed_and_cannot_be_reused() -> None:
    local_release = (REPO_ROOT / "scripts/release/local_release.ps1").read_text(
        encoding="utf-8"
    )

    for platform in ("mt4", "mt5"):
        _assert_stale_outputs_cannot_satisfy_compile(
            local_release,
            binary_variable=f"{platform}BinaryPath",
            log_variable=f"{platform}BuildLogPath",
            compile_command=f'/compile:"${platform}CompilePath"',
            missing_output_check=(
                f"Assert-FreshCompiledBinary -ExpectedPath ${platform}BinaryPath"
            ),
        )

    assert "Resolve-CompiledBinaryPath" not in local_release
    assert "-Filter $BinaryFilename" not in local_release
    assert ".AddMinutes(-1)" not in local_release


def _run_guard_harness(
    tmp_path: Path,
    *,
    fake_native: str,
    command: str,
    executable_name: str = "gh",
) -> subprocess.CompletedProcess[str]:
    pwsh = shutil.which("pwsh")
    if pwsh is None:
        assert os.environ.get("CI") != "true", (
            "PowerShell Core is required in CI to exercise native exit behavior"
        )
        pytest.skip(
            "PowerShell Core is required for native-command guard tests"
        )

    bin_directory = tmp_path / "bin"
    bin_directory.mkdir()
    executable_path = bin_directory / executable_name
    executable_path.write_text(fake_native, encoding="utf-8")
    executable_path.chmod(0o755)

    guard_path = str(NATIVE_GUARDS).replace("'", "''")
    bin_path = str(bin_directory).replace("'", "''")
    harness = (
        f"$env:PATH = '{bin_path}:' + $env:PATH; . '{guard_path}'; {command}"
    )
    return subprocess.run(
        [pwsh, "-NoLogo", "-NoProfile", "-Command", harness],
        check=False,
        capture_output=True,
        text=True,
    )


@pytest.mark.parametrize(
    ("fake_gh", "expected_return_code"),
    [
        ("#!/bin/sh\necho 'gh: Not Found (HTTP 404)' >&2\nexit 1\n", 0),
        ("#!/bin/sh\necho 'HTTP/2.0 200 OK'\nexit 0\n", 1),
        (
            "#!/bin/sh\necho 'gh: API rate limit exceeded (HTTP 403)' >&2\nexit 1\n",
            1,
        ),
    ],
)
def test_release_absence_probe_classifies_native_exit_behavior(
    tmp_path: Path,
    fake_gh: str,
    expected_return_code: int,
) -> None:
    result = _run_guard_harness(
        tmp_path,
        fake_native=fake_gh,
        command=(
            "Assert-GitHubReleaseAbsent "
            "-Repository 'ORG/MTConnector' "
            "-ReleaseTag 'v1.0.1'"
        ),
    )

    assert result.returncode == expected_return_code, result.stderr


def test_checked_native_command_rejects_failed_release_write(
    tmp_path: Path,
) -> None:
    result = _run_guard_harness(
        tmp_path,
        fake_native="#!/bin/sh\necho 'publish failed' >&2\nexit 9\n",
        command=(
            "Invoke-CheckedNativeCommand -Command 'gh' "
            "-Arguments @('release', 'create', 'v1.0.1') "
            "-FailureMessage 'Unable to publish release.'"
        ),
    )

    assert result.returncode != 0
    assert "Unable to publish release. Exit code: 9" in result.stderr


def test_checked_native_command_rejects_failed_ci_validation(
    tmp_path: Path,
) -> None:
    result = _run_guard_harness(
        tmp_path,
        executable_name="uv",
        fake_native="#!/bin/sh\necho 'ci failed' >&2\nexit 17\n",
        command=(
            "Invoke-CheckedNativeCommand -Command 'uv' "
            "-Arguments @('run', 'poe', 'ci-fast') "
            "-FailureMessage 'Repository CI validation failed.'"
        ),
    )

    assert result.returncode != 0
    assert "Repository CI validation failed. Exit code: 17" in result.stderr


def test_local_release_checks_ci_and_publish_native_commands() -> None:
    local_release = (REPO_ROOT / "scripts/release/local_release.ps1").read_text(
        encoding="utf-8"
    )

    assert re.search(
        r'Invoke-CheckedNativeCommand\s+`\s*\n\s*-Command "uv"\s+`'
        r'\s*\n\s*-Arguments @\("run", "poe", "ci-fast"\)',
        local_release,
    )
    assert re.search(
        r'Invoke-CheckedNativeCommand\s+`\s*\n\s*-Command "gh"\s+`'
        r"\s*\n\s*-Arguments \$releaseArguments",
        local_release,
    )


def test_release_build_runs_on_ephemeral_hosted_windows_runner() -> None:
    workflow = (REPO_ROOT / ".github/workflows/ea-build.yml").read_text(
        encoding="utf-8"
    )

    assert "runs-on: windows-latest" in workflow
    assert "runs-on: [self-hosted" not in workflow
    assert "mt-builder" not in workflow
    for installer in ("mt4/mt4setup.exe", "mt5/mt5setup.exe"):
        assert (
            "https://download.mql5.com/cdn/web/metaquotes.software.corp/"
            + installer
        ) in workflow
    assert "Get-AuthenticodeSignature" in workflow
    assert '-notmatch "O=MetaQuotes Ltd"' in workflow
    assert workflow.index("Install official MetaTrader compilers") < (
        workflow.index("Discover MetaEditor executables")
    )
    for field in ("mt4_installer_sha256=", "mt5_compiler_sha256="):
        assert field in workflow
    assert workflow.index("git config --global core.autocrlf false") < (
        workflow.index("uses: actions/checkout")
    )


def test_metaeditor_is_awaited_and_judged_by_log_not_exit_code() -> None:
    workflow = (REPO_ROOT / ".github/workflows/ea-build.yml").read_text(
        encoding="utf-8"
    )

    for platform in ("mt4", "mt5"):
        assert (
            f'/compile:"${platform}SourcePath" /log:"${platform}BuildLogPath"'
            " | Out-Null"
        ) in workflow
    assert "compilation command failed. Exit code" not in workflow
    # Customer MT4, customer MT5, the no-DLL loop and the hosted loop (one reset per MetaEditor call).
    assert workflow.count("$global:LASTEXITCODE = 0") == 4
    assert (
        '& $hostedEditorPath /compile:"$wrapperPath" /log:"$hostedLogPath"'
        " | Out-Null"
    ) in workflow


def test_local_metaeditor_is_awaited_and_judged_by_outputs_not_exit_code() -> (
    None
):
    local_release = (REPO_ROOT / "scripts/release/local_release.ps1").read_text(
        encoding="utf-8"
    )

    for platform in ("mt4", "mt5"):
        label = platform.upper()
        compile_command = (
            f'& ${platform}EditorPath /compile:"${platform}CompilePath" '
            f'/log:"${platform}BuildLogPath" | Out-Null'
        )
        exit_code_log = (
            f'Write-Host "{label} MetaEditor exit code: $LASTEXITCODE"'
        )
        log_gate = (
            f"Assert-MetaEditorCompileLog -LogPath ${platform}BuildLogPath "
            f'-Platform "{label}"'
        )
        binary_gate = (
            f"Assert-FreshCompiledBinary -ExpectedPath ${platform}BinaryPath "
            f'-Platform "{label}" '
            f"-CompileStartedAtUtc ${platform}CompileStartedAtUtc"
        )

        compile_position = local_release.index(compile_command)
        exit_code_position = local_release.index(
            exit_code_log, compile_position
        )
        reset_position = local_release.index(
            "$global:LASTEXITCODE = 0", exit_code_position
        )
        log_gate_position = local_release.index(log_gate, reset_position)
        binary_gate_position = local_release.index(binary_gate, reset_position)
        assert compile_position < exit_code_position < reset_position
        assert reset_position < min(log_gate_position, binary_gate_position)

    # Customer MT4, customer MT5, and the no-DLL loop.
    assert local_release.count("$global:LASTEXITCODE = 0") == 3
    assert "$LASTEXITCODE -ne 0" not in local_release
    assert "compilation failed." not in local_release
    assert "$compiledFile.Length -le 0" in local_release
    assert (
        "$compiledFile.LastWriteTimeUtc -lt $CompileStartedAtUtc"
        in local_release
    )
    assert (
        "'(?i)0\\s+error(?:s|\\(s\\))?,\\s*0\\s+warning(?:s|\\(s\\))?'"
        in local_release
    )


def test_dry_run_never_touches_a_release() -> None:
    workflow = (REPO_ROOT / ".github/workflows/ea-build.yml").read_text(
        encoding="utf-8"
    )

    assert "dry_run:" in workflow
    refuse_step = workflow.index("- name: Refuse an existing immutable release")
    release_step = workflow.index("- name: Create immutable draft release")
    dry_run_guard = "github.event.inputs.dry_run != 'true'"
    assert dry_run_guard in workflow[refuse_step : refuse_step + 200]
    assert dry_run_guard in workflow[release_step : release_step + 200]


def test_position_rows_carry_current_price_and_profit() -> None:
    for platform, path in (("mt4", MT4_SOURCE), ("mt5", MT5_SOURCE)):
        source = path.read_text(encoding="utf-8")
        assert '\\"price_current\\":' in source, path
        assert '\\"profit\\":' in source, path
        if platform == "mt5":
            assert "PositionGetDouble(POSITION_PRICE_CURRENT)" in source
            assert "PositionGetDouble(POSITION_PROFIT)" in source


def test_no_compiled_ea_binaries_are_tracked() -> None:
    tracked = subprocess.run(
        ["git", "ls-files", "*.ex4", "*.ex5"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split()
    assert tracked == []
