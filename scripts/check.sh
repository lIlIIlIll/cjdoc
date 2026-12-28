#!/usr/bin/env bash
# Staged acceptance gate for cjdoc.
#
# With no arguments this runs the complete local gate:
#   preflight -> build -> native -> python-tools -> cli -> provider
#
# CI and Pages call only the stages they need, so no orchestration repeats the
# whole gate. Every stage records machine-readable timing, identity and cache
# evidence through scripts/ci_stage.py. Callers that compile with the pinned STS
# toolchain must source scripts/with_sts_cjpm.sh first, exactly as before.
set -euo pipefail

export PYTHONDONTWRITEBYTECODE=1

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
self_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
python_cmd="${CJDOC_PYTHON:-python3}"
evidence_root="${CJDOC_CI_EVIDENCE:-${repo_root}/target/ci-evidence}"
fixture_project_root="${repo_root}/tests/fixtures/projects"
worker_project="${repo_root}/tools/chir-worker"
source_edges_project="${CJDOC_SOURCE_EDGES_PROJECT:-tests/fixtures/projects/source_edges}"
unset CJDOC_SOURCE_EDGES_PROJECT CJDOC_SOURCE_EDGES_COMMIT CJDOC_SOURCE_EDGES_TREE

usage() {
    cat <<'EOF'
Usage: check.sh [stage [options]]

Stages:
  (none)        complete local gate: preflight, build, native, python-tools, cli, provider
  preflight     tracked repository inputs and SDK-installer/stdx unit tests
  build         compile cjdoc and the CHIR worker, then write a build manifest
  native        cjpm test for the Cangjie unit suites
  python-tools  Pyflakes and the repository's Python unittest suites
  cli           CLI, schema, golden, HTML, output-safety and fixture contracts
  provider      provider-plugin fixture run
  smoke         real-repository smoke against a fresh two-run output tree
  html-a11y     real-browser package index responsive/semantic/accessibility matrix (issue #115);
                requires Playwright + Chromium and a built binary, so it is not part
                of the default chain: bash scripts/check.sh html-a11y --identity <manifest>
  browser       Node Playwright regression suite over generated sites (separate Linux CI stage)
  render-mutations  optional native renderer and decoder negative controls

Common options:
  --repo DIR           repository root (default: this script's parent)
  --evidence DIR       ci_stage evidence directory
  --identity PATH      build manifest used to re-verify artifact identity
  --workdir DIR        stage-private writable root (must not already exist)
  --output-root DIR    stage-private output root for CLI artifacts

Build only:
  --main-binary-out PATH --worker-binary-out PATH --manifest PATH

Binary-consuming stages:
  --main-binary PATH --worker-binary PATH
EOF
}

stage_id=""
inner=""
original_args=("$@")
repo="${repo_root}"
evidence_dir="${evidence_root}"

identity=""
workdir=""
output_root=""
main_binary=""
worker_binary=""
main_binary_out=""
worker_binary_out=""
manifest=""

if [[ $# -gt 0 && "$1" == "--inner" ]]; then
    inner="$2"
    stage_id="$2"
    shift 2
elif [[ $# -gt 0 && "$1" != -* ]]; then
    stage_id="$1"
    shift
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --inner) inner="$2"; shift 2 ;;
        --repo) repo="$2"; shift 2 ;;
        --evidence) evidence_dir="$2"; shift 2 ;;
        --identity) identity="$2"; shift 2 ;;
        --workdir) workdir="$2"; shift 2 ;;
        --output-root) output_root="$2"; shift 2 ;;
        --main-binary) main_binary="$2"; shift 2 ;;
        --worker-binary) worker_binary="$2"; shift 2 ;;
        --main-binary-out) main_binary_out="$2"; shift 2 ;;
        --worker-binary-out) worker_binary_out="$2"; shift 2 ;;
        --manifest) manifest="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "check.sh: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "${stage_id}" in
    ""|preflight|build|native|python-tools|cli|provider|smoke|html-a11y|browser|render-mutations) ;;
    *) echo "check.sh: unknown stage: ${stage_id}" >&2; usage >&2; exit 2 ;;
esac

"${python_cmd}" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 12) else "check.sh requires Python 3.12 or newer")'

# Use this for Python acceptance drivers, including new ones. Audit in the
# selected interpreter, after any stage-specific environment setup.
driver_python=("${python_cmd}")
run_driver() {
    "${driver_python[@]}" "${repo_root}/scripts/check_test_suite.py" --repo "${repo}" --run-driver "$@"
}

run_stage() {
    local id="$1" kind="$2"
    # macOS ships bash 3.2, where an empty array expanded under `set -u` is an
    # unbound-variable error. The `+` guard keeps a zero-argument gate working.
    local inner_args=(${original_args[@]+"${original_args[@]}"})
    # The inner process learns its stage from --inner, so drop the stage token
    # that the caller may have spelled out explicitly.
    if [[ ${#inner_args[@]} -gt 0 && "${inner_args[0]}" != -* ]]; then
        inner_args=("${inner_args[@]:1}")
    fi
    local diagnostic_args=()
    if [[ "${id}" == "provider" && "${OS:-}" == "Windows_NT" &&
          "${GITHUB_ACTIONS:-}" == "true" ]]; then
        diagnostic_args=(--capture-native-compiler)
    fi
    "${python_cmd}" "${repo}/scripts/ci_stage.py" run \
        --id "${id}" --kind "${kind}" --evidence "${evidence_dir}" \
        ${diagnostic_args[@]+"${diagnostic_args[@]}"} \
        -- "${BASH:-bash}" "${self_path}" --inner "${id}" \
        ${inner_args[@]+"${inner_args[@]}"}
}

# Map a stage name to its ci_stage kind.
stage_kind() {
    case "$1" in
        preflight|python-tools) echo python ;;
        build) echo build ;;
        native|render-mutations) echo native ;;
        cli) echo cli ;;
        provider) echo provider ;;
        smoke) echo smoke ;;
        html-a11y|browser) echo browser ;;
        *) echo "check.sh: unknown stage: $1" >&2; exit 2 ;;
    esac
}

dispatch_stage() {
    case "$1" in
        preflight) stage_preflight ;;
        build) stage_build ;;
        native) stage_native ;;
        python-tools) stage_python_tools ;;
        cli)
            source "${repo_root}/scripts/check_cli.sh"
            stage_cli
            ;;
        provider) stage_provider ;;
        smoke) stage_smoke ;;
        html-a11y) stage_html_a11y ;;
        browser) stage_browser ;;
        render-mutations) run_driver scripts/check_render_mutations.py --repo "${repo}" ;;
        *) echo "check.sh: unknown stage: $1" >&2; exit 2 ;;
    esac
}

# Refuse to guess when a consumer stage was handed an identity manifest.
require_identity() {
    if [[ -z "${identity}" ]]; then
        return 0
    fi
    local args=(--manifest "${identity}" --repo "${repo}")
    if [[ -n "${main_binary}" ]]; then
        args+=(--main-binary "${main_binary}")
    fi
    if [[ -n "${worker_binary}" ]]; then
        args+=(--worker-binary "${worker_binary}")
    fi
    "${python_cmd}" "${repo}/scripts/ci_stage.py" verify-identity "${args[@]}"
}

# Create a stage-private writable root, refusing reuse and symlinks so one stage
# can never adopt or destroy another stage's (or a user's) outputs.
prepare_workdir() {
    local target="$1"
    if [[ -z "${target}" ]]; then
        return 0
    fi
    "${python_cmd}" - "${target}" <<'PY'
import os
from pathlib import Path
import stat
import sys

target = Path(sys.argv[1])
for parent in list(target.absolute().parents)[::-1]:
    if parent.exists() and (parent.is_symlink() or not parent.is_dir()):
        raise SystemExit(f"stage workdir parent is not a directory: {parent}")
if target.exists() or target.is_symlink():
    raise SystemExit(f"stage workdir already exists; refusing reuse: {target}")
target.mkdir(parents=True)
mode = target.lstat().st_mode
if not stat.S_ISDIR(mode):
    raise SystemExit(f"stage workdir is not a directory: {target}")
PY
}

# List fixture/worker build outputs that exist, without following symlinks.
existing_build_outputs() {
    "${python_cmd}" - "${fixture_project_root}" "${worker_project}" "${1:-}" <<'PY'
from pathlib import Path
import stat
import sys

fixture_root = Path(sys.argv[1]).resolve()
worker_project = Path(sys.argv[2]).resolve()
scope = sys.argv[3]
found: list[str] = []
if scope in {"", "fixtures", "all"}:
    for entry in sorted(fixture_root.rglob("target"), key=lambda item: item.relative_to(fixture_root).as_posix()):
        if entry.is_symlink():
            found.append(str(entry))
        elif entry.exists() and stat.S_ISDIR(entry.lstat().st_mode):
            found.append(str(entry))
    # A regular file or special node named `target` is also a refusal: deleting it
    # could destroy user data that merely looks like a build directory.
    for entry in sorted(fixture_root.rglob("target")):
        if not entry.is_symlink() and entry.exists() and not stat.S_ISDIR(entry.lstat().st_mode):
            found.append(str(entry))
if scope in {"", "worker", "all"}:
    candidate = worker_project / "target"
    if candidate.is_symlink() or candidate.exists():
        found.append(str(candidate))
import sys as _sys
# Emit LF-only explicitly: Windows text-mode print() writes CRLF, and a trailing
# CR would make every consumer address a non-existent path.
_sys.stdout.write("\n".join(sorted(set(found))) + "\n")
PY
}

# Delete only the build outputs owned by this stage, after lstat validation.
remove_owned_outputs() {
    "${python_cmd}" - "$@" <<'PY'
import shutil
from pathlib import Path
import stat
import sys

for value in sys.argv[1:]:
    if not value:
        continue
    target = Path(value)
    mode = target.lstat().st_mode if target.is_symlink() or target.exists() else None
    if target.is_symlink():
        target.unlink()
    elif mode is not None and stat.S_ISDIR(mode):
        shutil.rmtree(target)
    elif mode is not None:
        raise SystemExit(f"owned build output is not a directory: {target}")
PY
}

refuse_existing_outputs() {
    local scope="$1"
    local existing
    existing="$(existing_build_outputs "${scope}")"
    if [[ -n "${existing}" ]]; then
        printf '%s\n' "build output already exists; refusing destructive cleanup:" >&2
        printf '%s\n' "${existing}" >&2
        exit 1
    fi
}

stage_preflight() {
    cd "${repo}"
    run_driver scripts/verify_repository_inputs.py --repo "${repo}" --require-tracked
    "${python_cmd}" -m unittest scripts.test_install_cangjie_sdk scripts.test_with_stdx
}

stage_build() {
    cd "${repo}"
    "${python_cmd}" "${repo}/scripts/safe_output_root.py" --repo "${repo}" \
        --directory "${repo}/target" --create >/dev/null
    if [[ -n "${main_binary_out}" ]]; then
        "${python_cmd}" "${repo}/scripts/safe_output_root.py" --repo "${repo}" \
            --directory "$(dirname "${main_binary_out}")" --allow-missing >/dev/null
    fi
    # An ignored-but-present worker build tree makes the repository-input gate
    # fail closed, and deleting a pre-existing one could destroy user data, so
    # refuse first and clean only what this stage creates. The tree did not exist
    # a moment ago, so a failure from here on owns it: without this trap a
    # transient compiler failure would leave it behind and the very next
    # invocation would stop at `refuse_existing_outputs`.
    refuse_existing_outputs worker
    build_worker_cleaned=0
    cleanup_build_worker() {
        if [[ "${build_worker_cleaned}" == "1" ]]; then
            return 0
        fi
        build_worker_cleaned=1
        remove_owned_outputs "$(worker_target_path)"
    }
    trap cleanup_build_worker EXIT
    # Keep the incremental single-job argv consistent with acceptance and release receipts.
    cjpm build -i --jobs 1
    # Resolve the real executable name. Windows produces `main.exe`, and the
    # `-f main` test can succeed on a non-executable stub, so the `.exe` spelling
    # is preferred whenever it exists.
    local binary="${repo}/target/release/bin/main"
    if [[ -f "${binary}.exe" ]]; then
        binary="${binary}.exe"
    elif [[ -x "${binary}" ]] || [[ -f "${binary}" && ( "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ) ]]; then
        :
    else
        echo "cjdoc binary is missing or not executable: ${binary}" >&2
        exit 1
    fi
    run_driver scripts/verify_repository_inputs.py --repo "${repo}" \
        --require-tracked --binary "${binary}"
    local worker
    worker="$(resolve_worker_binary "${worker_project}/target/release/bin/main")"
    (cd "${worker_project}" && cjpm build -i --jobs 1)
    if [[ ! -x "${worker}" && ! ( -f "${worker}" && ( "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ) ) ]]; then
        echo "CHIR worker executable was not produced at ${worker}" >&2
        exit 1
    fi
    # The build stage owns both executables and the worker build directory it just
    # created. It copies the worker binary into a stage-owned staging directory,
    # records both identities there, then removes only the worker build tree, so
    # a consumer receives ready binaries instead of rebuilding anything.
    "${python_cmd}" - "${repo}" "${binary}" "${worker}" "${manifest:-}" "${main_binary_out}" \
        "${worker_binary_out}" <<'PY'
from pathlib import Path
import json
import subprocess
import sys
sys.path.insert(0, str(Path(sys.argv[1]) / "scripts"))
from ci_stage import BUILD_MANIFEST_SCHEMA, runtime_platform, sha256_file, stage_environment
from sts_compile_override import OPTION, PRODUCT_OPTIONS

repo = Path(sys.argv[1]).resolve()
binary, worker = Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
manifest, main_out, worker_out = sys.argv[4], sys.argv[5], sys.argv[6]

def record(path: Path, *, with_version: bool) -> dict[str, object]:
    entry: dict[str, object] = {"path": path.relative_to(repo).as_posix(),
                                "sha256": sha256_file(path), "size": path.stat().st_size}
    if with_version:
        completed = subprocess.run([str(path), "--version"], capture_output=True, text=True)
        entry["versionOutput"] = completed.stdout.strip()
    return entry

environment = stage_environment(repo)
platform_id, os_name = runtime_platform()
document = {
    "schemaVersion": BUILD_MANIFEST_SCHEMA,
    "checkoutCommit": environment["checkoutCommit"],
    "checkoutTree": environment["checkoutTree"],
    "platform": platform_id,
    "os": os_name,
    "architecture": environment["architecture"],
    "toolchain": {
        "version": environment["sdkVersion"],
        "target": environment["toolchainTarget"],
        "stdxDigest": environment["stdxDigest"],
        "fingerprint": environment["toolchainFingerprint"],
    },
    "compileOptions": ["--jobs 1", *PRODUCT_OPTIONS],
    "effectiveManifest": f'override-compile-option = "{OPTION}"',
    "mainBinary": record(binary, with_version=True),
    "workerBinary": record(worker, with_version=False),
    "runId": environment["runId"],
    "runAttempt": environment["runAttempt"],
    "job": environment["job"],
}
if main_out and Path(main_out).resolve() != repo / "target/release/bin/main":
    raise SystemExit("--main-binary-out must be target/release/bin/main")
# A normal build must already have the installed companion layout, even when
# the caller did not request an artifact staging path.
sibling_worker = binary.parent / ("chir-worker-main" + binary.suffix)
resolved_worker_out = Path(worker_out).resolve() if worker_out else sibling_worker
if binary.suffix == ".exe" and resolved_worker_out == binary.parent / "chir-worker-main":
    resolved_worker_out = sibling_worker
if resolved_worker_out != sibling_worker:
    raise SystemExit("--worker-binary-out must be the sibling target/release/bin/chir-worker-main[.exe]")
if resolved_worker_out != worker:
    resolved_worker_out.parent.mkdir(parents=True, exist_ok=True)
    resolved_worker_out.write_bytes(worker.read_bytes())
    resolved_worker_out.chmod(worker.stat().st_mode & 0o777)
    document["workerBinary"] = record(resolved_worker_out, with_version=False)
if manifest:
    manifest_path = Path(manifest)
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(json.dumps(document, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
                             encoding="utf-8", newline="\n")
    print(f"build manifest written: {manifest_path}")
PY
    # The sealed sibling is the only worker consumers need. The stage owns this
    # temporary tree; retaining it would invalidate subsequent exact-input gates.
    cleanup_build_worker
    trap - EXIT
}

# Cleanup guards live at script scope: a nested function cannot read a `local`
# declared by its caller under `set -u`, and macOS ships bash 3.2.
native_cleaned=0
cli_cleaned=0

# Cleanup guards live at script scope: a nested function cannot read a
# `local` declared by its caller under `set -u`, and macOS ships bash 3.2.
build_worker_cleaned=0

# The worker build directory, i.e. what `refuse_existing_outputs worker` guards.
worker_target_path() {
    printf '%s' "${worker_project}/target"
}

# Build callers pass their temporary worker basename; consumers use the paired
# sibling next to their selected main executable.
resolve_worker_binary() {
    local candidate="${1:-}"
    if [[ -z "${candidate}" ]]; then
        candidate="$(dirname "${main_binary:-${repo}/target/release/bin/main}")/chir-worker-main"
    fi
    if [[ -f "${candidate}.exe" ]]; then
        candidate="${candidate}.exe"
    elif [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]]; then
        candidate="${candidate}.exe"
    fi
    printf '%s' "${candidate}"
}

stage_native() {
    cd "${repo}"
    require_identity
    refuse_existing_outputs fixtures
    cleanup_native() {
        if [[ "${native_cleaned}" == "1" ]]; then
            return 0
        fi
        native_cleaned=1
        while IFS= read -r owned; do
            owned="${owned%$'\r'}"
            [[ -z "${owned}" ]] && continue
            remove_owned_outputs "${owned}"
        done < <(existing_build_outputs fixtures)
    }
    trap cleanup_native EXIT
    export CJDOC_CHIR_WORKER="${worker_binary:-$(resolve_worker_binary)}"
    # Bound the suite. The runner has repeatedly wedged inside `cjpm test` and
    # consumed the whole 110-minute job budget with no output, so the stage now
    # fails fast and names the phase instead of hiding behind the job timeout.
    # `timeout` sends TERM first (the runner reports it as a failure, not a
    # success) and KILL if the process ignores it; a generous limit keeps healthy
    # runs unaffected (the suite is ~5 min, allowances are far larger).
    native_timeout="${CJDOC_NATIVE_TIMEOUT_SECONDS:-2400}"
    # The bound is portable on purpose. macOS has no `timeout` binary and Git Bash
    # resolves Windows' unrelated `timeout.exe`, and the stage wedged on macOS too,
    # so a shell-level bound would leave the platform that needs it uncovered. The
    # wrapper kills the whole process group and exits 124 on expiry.
    # Cases exercise source/provider worker pools internally; schedule test cases
    # with one unittest worker while retaining those concurrency checks.
    # Native Windows Python bypasses the extensionless Bash cjpm wrapper.
    # Resolve cjpm in Bash so the pinned STS override and restore trap apply.
    # The wrapper selects -O1 only for this test command: paired Linux unit
    # compilation under plain -O2 and -O2 --fno-chir-function-inlining both
    # fails with compiler ICE 13 before any case runs. Its
    # fresh --target-dir cannot seed the product's -O2 target/cache or receipt.
    # STS 1.2's animated collector can throw after every assertion has passed.
    # Plain reporting retains case results and the real failing process status.
    native_bound=(env CJDOC_TEST_REQUIRE_LINK_ANCESTOR=1 \
        "${python_cmd}" scripts/run_with_timeout.py "${native_timeout}" -- \
        "${BASH:-bash}" -c 'exec cjpm "$@"' cjdoc-native-test test --jobs 1 --parallel 1 --no-progress)
    # The suite has wedged on runners more than once, always the same way: one
    # case parks on futexes with no runnable thread and the log stops mid-suite.
    # The post-mortem cannot inspect a process that the bound above has already
    # killed, so keep refreshing a snapshot of the live process tree while the
    # stage runs. On success it is deleted; on a wedge the newest snapshot is the
    # one taken just before termination and is uploaded with the other
    # diagnostics.
    native_snapshot="${evidence_dir}/native-process-snapshot.txt"
    # `wchan` and `etimes` are GNU extensions; macOS rejects the whole selection,
    # so probe once and use the portable column set there. The process tree and
    # its states are what identify the wedge; a missing kernel wait channel only
    # costs one hint.
    snapshot_columns=(pid,ppid,stat,etime,args)
    if ps -o pid,p pid >/dev/null 2>&1 && ps -eo pid,wchan:1 >/dev/null 2>&1; then
        snapshot_columns=(pid,ppid,stat,wchan:18,etimes,args)
    fi
    snapshot_ticker() {
        while true; do
            {
                echo "sampledAt: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
                ps -eo "$(IFS=,; echo "${snapshot_columns[*]}")" 2>/dev/null |
                    grep -E "[s]td\.testrunner|[u]nittest_bin/|[c]jdoc-process-supervisor" || true
            } > "${native_snapshot}.tmp" 2>/dev/null
            mv -f "${native_snapshot}.tmp" "${native_snapshot}" 2>/dev/null || true
            sleep 20
        done
    }
    snapshot_ticker &
    native_snapshot_ticker=$!
    # Remove this stage's fixture outputs even when the tests fail, then keep the
    # original exit status so a failing suite is never reported as a pass.
    status=0
    "${native_bound[@]}" || status=$?
    if [[ "${status}" == "0" ]]; then
        kill "${native_snapshot_ticker}" 2>/dev/null || true
        rm -f "${native_snapshot}" "${native_snapshot}.tmp" 2>/dev/null || true
        cleanup_native
        trap - EXIT
    elif [[ "${status}" == "124" || "${status}" == "137" ]]; then
        kill "${native_snapshot_ticker}" 2>/dev/null || true
        echo "native stage exceeded ${native_timeout}s and was terminated" >&2
        echo "process snapshot: ${native_snapshot}" >&2
        cleanup_native
        trap - EXIT
        return 124
    else
        kill "${native_snapshot_ticker}" 2>/dev/null || true
        cleanup_native
        trap - EXIT
        return "${status}"
    fi
}

# Resolve before verification; a bare filename must not turn into a PATH lookup
# when Bash or a Python test runs the measured executable.
fixture_binary_path() {
    local candidate="$1"
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -am "${candidate}"
    elif [[ "${candidate}" == /* ]]; then
        printf '%s' "${candidate}"
    else
        printf '%s/%s' "${PWD}" "${candidate}"
    fi
}

require_fixture_binaries() {
    if [[ -z "${main_binary}" ]]; then
        main_binary="${PWD}/target/release/bin/main"
        if [[ -f "${main_binary}.exe" ]]; then
            main_binary="${main_binary}.exe"
        fi
    fi
    main_binary="$(fixture_binary_path "${main_binary}")"
    worker_binary="$(fixture_binary_path "${worker_binary:-$(resolve_worker_binary)}")"
    if [[ ! -f "${main_binary}" ]]; then
        echo "${stage_id} requires a cjdoc binary: ${main_binary}" >&2
        return 2
    fi
    if [[ ! -f "${worker_binary}" ]]; then
        echo "${stage_id} requires its paired CHIR worker: ${worker_binary}" >&2
        return 2
    fi
    require_identity
    export CJDOC_BINARY="${main_binary}" CJDOC_CHIR_WORKER="${worker_binary}"
}

stage_python_tools() {
    cd "${repo}"
    require_fixture_binaries
    # This stage can run without preflight; exercise the CI identity export here too.
    "${python_cmd}" -m unittest -v \
        scripts.test_with_stdx.WithStdxTest.test_print_env_exports_every_identity_key_for_the_selected_sidecar
    "${python_cmd}" -m pyflakes scripts
    "${python_cmd}" scripts/check_test_suite.py
    run_driver scripts/agent_evaluation_protocol.py
    # This runner checks each module as unittest loads it; aggregate success
    # cannot hide a file that contributes zero collected cases.
    "${python_cmd}" scripts/check_test_suite.py --run-registered scripts
    "${python_cmd}" scripts/check_test_suite.py --run-registered showcase
    "${python_cmd}" scripts/check_test_suite.py --verify-direct-collection
}

stage_provider() (
    # Bash 3.2 drops function locals before EXIT; the subshell scopes these values.
    cd "${repo}"
    require_identity
    provider_project="${repo}/tests/fixtures/projects/provider_plugin"
    provider_build_cache="${provider_project}/build-script-cache"
    provider_target="${provider_project}/target"
    "${python_cmd}" - "${provider_build_cache}" "${provider_target}" <<'PY'
from pathlib import Path
import stat
import sys

for value in sys.argv[1:]:
    path = Path(value)
    if path.is_symlink() or path.exists():
        mode = path.lstat().st_mode
        kind = "symlink" if path.is_symlink() else ("directory" if stat.S_ISDIR(mode) else "non-directory")
        raise SystemExit(f"provider output already exists ({kind}); refusing destructive cleanup: {path}")
PY
    cleanup_provider() {
        provider_status=$?
        trap - EXIT
        provider_cleanup_status=0
        remove_owned_outputs "${provider_build_cache}" "${provider_target}" || provider_cleanup_status=$?
        if [[ "${provider_status}" == "0" && "${provider_cleanup_status}" != "0" ]]; then
            provider_status="${provider_cleanup_status}"
        fi
        exit "${provider_status}"
    }
    trap cleanup_provider EXIT
    (cd "${provider_project}" && cjpm run --build-args "--jobs 1")
    # Bash 3.2 can continue here after a failed subshell command.
    exit "$?"
)

stage_smoke() {
    cd "${repo}"
    require_identity
    local smoke_evidence="${output_root:-${repo}/target/ci-evidence}/real-repository.json"
    "${python_cmd}" - "${smoke_evidence}" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
if path.exists() or path.is_symlink():
    raise SystemExit(f"smoke evidence must be a new file: {path}")
path.parent.mkdir(parents=True, exist_ok=True)
PY
    # Callers export an authenticated stdx environment, which always includes a
    # CJDOC_STDX_DIGEST (see with_stdx.py --print-env). Re-resolving here would be
    # redundant and would fail on an SDK layout the caller already resolved, so
    # only wrap when nothing was authenticated.
    # This stage documents this repository itself with `--no-cache`, and that working
    # set exceeds the workflow default: the job failed with `active units: 127779
    # (523382784 B)` of `131072 (536870912 B)` and "region statistics when gc ends".
    # Raise the ceiling HERE rather than for the whole job, because the example
    # subprocesses in the unit-test stage derive their memory bound from the ambient
    # heap and misbehave at a larger value.
    local smoke_heap="${CJDOC_SMOKE_HEAP:-2GB}"
    local binary="${main_binary:-${repo}/target/release/bin/main}"
    if [[ -z "${CJDOC_STDX_DIGEST:-}" || -z "${CJDOC_STDX_PATH:-}" ]]; then
        local -a driver_python=("${python_cmd}" scripts/with_stdx.py --variant static -- "${python_cmd}")
    fi
    run_driver scripts/check_heap_guide.py --binary "${binary}" \
        --workdir "${smoke_evidence%/*}" || return "$?"
    cjHeapSize="${smoke_heap}" run_driver scripts/real_repository_smoke.py \
        --project "${repo}" --binary "${binary}" --evidence "${smoke_evidence}"
}


# Issue #115: the package index responsive/semantic/accessibility matrix runs a
# real Chromium over generated pages, so it needs Playwright and the built
# binary. It is a required stage: a missing browser is a failure, not a skip.
stage_html_a11y() {
    cd "${repo}"
    # Bind the default binary BEFORE verifying: `require_identity` only passes
    # `--main-binary` when the option was given, so leaving it empty would verify
    # the checkout alone while the matrix later ran the default path, and a stale
    # or replaced binary would still produce passing evidence.
    if [[ -z "${main_binary}" ]]; then
        main_binary="${repo}/target/release/bin/main"
    fi
    # A browser pass for a stale or different artifact is worse than no evidence,
    # so this stage verifies exactly what every other binary stage verifies.
    require_identity
    local matrix_root="${output_root:-${repo}/target/ci-evidence}/package-index-matrix"
    run_driver scripts/accept_package_index_matrix.py \
        --binary "${main_binary}" \
        --output "${matrix_root}"
}

stage_browser() {
    cd "${repo}"
    main_binary="${main_binary:-${repo}/target/release/bin/main}"
    require_identity
    CJDOC_PYTHON="${python_cmd}" bash scripts/check_browser.sh \
        "${main_binary}" "${output_root:-${repo}/target/browser-regression}"
}

cd "${repo}"

# Inner invocation: this process is the timed child of ci_stage.py, so it runs
# the stage body directly instead of wrapping itself again.
if [[ -n "${inner}" ]]; then
    dispatch_stage "${inner}"
    echo "cjdoc acceptance gate passed (${inner})"
    exit 0
fi

stage="${stage_id}"
if [[ -z "${stage}" ]]; then
    # The zero-argument gate owns everything it BUILT, so it leaves the worktree
    # clean: the worker build tree plus every fixture `target/` created by the
    # native, cli and provider stages (the CHIR worker compiles fixture
    # projects). A leftover tree makes the repository-input gate refuse and, in
    # the release job, makes the candidate receipt's worktree identity fail.
    #
    # Trees that already existed before the gate started are NOT owned by it.
    # `stage_build`/`stage_native` refuse to proceed in that case, and the trap
    # must not delete the very tree that caused the refusal.
    preexisting_outputs="$(existing_build_outputs all)"
    cleanup_full_gate() {
        # `existing_build_outputs all` already covers the worker tree, so the
        # guard below protects a pre-existing one too.
        while IFS= read -r owned; do
            owned="${owned%$'\r'}"
            [[ -z "${owned}" ]] && continue
            # Only remove trees this run created.
            if printf '%s\n' "${preexisting_outputs}" | grep -Fxq -- "${owned}"; then
                continue
            fi
            remove_owned_outputs "${owned}"
        done < <(existing_build_outputs all)
    }
    trap 'status=$?; cleanup_full_gate; exit "${status}"' EXIT
    # Browser stages are separate: the default cross-platform gate does not
    # install or require Chromium. Linux acceptance runs both explicitly.
    for stage in preflight build native python-tools cli provider; do
        run_stage "${stage}" "$(stage_kind "${stage}")"
    done
    cleanup_full_gate
    trap - EXIT
else
    run_stage "${stage}" "$(stage_kind "${stage}")"
fi

echo "cjdoc acceptance gate passed (${stage_id:-full})"
