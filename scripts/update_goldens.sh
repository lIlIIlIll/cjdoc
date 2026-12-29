#!/usr/bin/env bash
set -euo pipefail

export PYTHONDONTWRITEBYTECODE=1

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
binary="${CJDOC_BINARY:-${repo_root}/target/release/bin/main}"
update_dir="${repo_root}/target/golden-update"
golden_dir="${repo_root}/tests/fixtures/golden-v23"
golden_parent="${repo_root}/tests/fixtures"
obsolete_golden_dir="${golden_parent}/golden-v22"
python_cmd="${CJDOC_PYTHON:-python3}"
source_edges_override="${CJDOC_SOURCE_EDGES_PROJECT:-}"
source_edges_commit="${CJDOC_SOURCE_EDGES_COMMIT:-}"
source_edges_tree="${CJDOC_SOURCE_EDGES_TREE:-}"
stage_dir=""
backup_dir=""

cleanup() {
    if [[ -n "${stage_dir}" && -e "${stage_dir}" ]]; then
        rm -rf "${stage_dir}"
    fi
    if [[ -n "${backup_dir}" && -e "${backup_dir}" && ! -e "${golden_dir}" ]]; then
        mv "${backup_dir}" "${golden_dir}"
    fi
}
trap cleanup EXIT

cd "${repo_root}"
if [[ -x "${binary}" || ( -f "${binary}" && ( "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ) ) ]]; then
    :
elif [[ -f "${binary}.exe" ]]; then
    binary="${binary}.exe"
else
    echo "cjdoc binary is missing or not executable: ${binary}" >&2
    exit 1
fi
if [[ -n "${CJDOC_UPDATE_WORKDIR:-}" ]]; then
    update_dir="${CJDOC_UPDATE_WORKDIR}"
    "${python_cmd}" - "${update_dir}" <<'PYWORK'
from pathlib import Path
import sys
from scripts.safe_output_root import lexical_absolute, verify_directory_chain
work = lexical_absolute(Path(sys.argv[1]))
verify_directory_chain(work.parent)
if work.exists() or work.is_symlink():
    raise SystemExit("update workdir already exists; refusing reuse")
work.mkdir(mode=0o700)
PYWORK
else
    "${python_cmd}" scripts/safe_output_root.py \
        --repo "${repo_root}" --directory "${repo_root}/target" --create >/dev/null
    target_root="${repo_root}/target"
    update_dir="${target_root}/golden-update"
    "${python_cmd}" scripts/safe_output_root.py \
        --repo "${repo_root}" --directory "${update_dir}" --allow-missing >/dev/null
    rm -rf "${update_dir}"
    "${python_cmd}" scripts/safe_output_root.py \
        --repo "${repo_root}" --directory "${update_dir}" --create >/dev/null
fi
mkdir -p "${golden_parent}"
if [[ -L "${obsolete_golden_dir}" || ( -e "${obsolete_golden_dir}" && ! -d "${obsolete_golden_dir}" ) ]]; then
    echo "obsolete golden inventory path is not a regular directory" >&2
    exit 1
fi
stage_dir="$(mktemp -d "${golden_parent}/.golden-v23.XXXXXX")"
snapshot_dir="${update_dir}/fixture-snapshot"
snapshot_receipt="${update_dir}/fixture-snapshot.json"

snapshot_args=(
    prepare --repo "${repo_root}" --destination "${snapshot_dir}"
    --receipt "${snapshot_receipt}"
)
if [[ -n "${source_edges_override}" ]]; then
    snapshot_args+=(
        --source-edges-override "${source_edges_override}"
        --expected-commit "${source_edges_commit}"
        --expected-tree "${source_edges_tree}"
    )
elif [[ -n "${source_edges_commit}" || -n "${source_edges_tree}" ]]; then
    echo "source_edges commit/tree identity requires CJDOC_SOURCE_EDGES_PROJECT" >&2
    exit 1
fi
"${python_cmd}" scripts/fixture_snapshot.py "${snapshot_args[@]}"
fixture_root="${snapshot_dir}/tests/fixtures/projects"
source_edges_project="${fixture_root}/source_edges"

"${binary}" schema list | tr -d '\r' >"${update_dir}/schema-list.txt"
"${python_cmd}" -c 'import sys; from scripts.repository_inputs.contracts import DOC_IR_BUNDLE_SCHEMA_NAMES; names=set(open(sys.argv[1], encoding="utf-8").read().splitlines()); expected_v={"doc-ir-v23", *DOC_IR_BUNDLE_SCHEMA_NAMES}; assert {"doc-ir","doc-ir-v23","source-provenance"} <= names and {n for n in names if n.startswith("doc-ir-v")} == expected_v' \
    "${update_dir}/schema-list.txt"

update_golden() {
    local name="$1"
    local project="$2"
    shift 2
    "${binary}" generate --project "${project}" --semantic source --format json \
        --output "${update_dir}/${name}" --no-cache "$@" >/dev/null
    test -d "${update_dir}/${name}/doc-ir"
    cp -R "${update_dir}/${name}/doc-ir" "${stage_dir}/${name}"
}

update_golden basic "${fixture_root}/basic"
update_golden functions "${fixture_root}/functions"
update_golden types "${fixture_root}/types"
update_golden extend "${fixture_root}/extend_visibility"
update_golden source-edges "${source_edges_project}"
update_golden unsupported "${fixture_root}/unsupported"
update_golden workspace "${fixture_root}/workspace"
update_golden conditional-linux "${fixture_root}/conditional" --cfg os=Linux
update_golden path-dependencies "${fixture_root}/path_dependencies" --include-path-dependencies

"${python_cmd}" - "${stage_dir}" <<'PY'
from pathlib import Path
import sys
from scripts.repository_inputs.contracts import GOLDEN_NAMES
from scripts.repository_inputs.files import safe_relative
from scripts.strict_json import strict_load

root = Path(sys.argv[1])
expected = set(GOLDEN_NAMES)
actual = {path.name for path in root.iterdir()}
if actual != expected:
    raise SystemExit(
        "v23 golden set mismatch: missing=" + ",".join(sorted(expected - actual)) +
        " unexpected=" + ",".join(sorted(actual - expected))
    )
for name in sorted(expected):
    bundle = root / name
    manifest_path = bundle / "manifest.json"
    value = strict_load(manifest_path, description=f"generated v23 golden {name}/manifest.json")
    if value.get("schemaVersion") != "cjdoc.doc-ir-manifest/23":
        raise SystemExit(f"non-v23 golden generated: {name}")
    shards = value.get("shards")
    if not isinstance(shards, list) or not shards:
        raise SystemExit(f"missing shards in generated v23 golden: {name}")
    for entry in shards:
        rel = safe_relative(entry.get("path") if isinstance(entry, dict) else None,
                            f"generated v23 shard path in {name}")
        shard_path = bundle / rel
        if shard_path.is_symlink() or not shard_path.is_file():
            raise SystemExit(f"missing shard in generated v23 golden: {name}/{rel}")
PY

"${python_cmd}" scripts/fixture_snapshot.py verify --receipt "${snapshot_receipt}"

if [[ -e "${golden_dir}" ]]; then
    backup_dir="${golden_parent}/.golden-v23.backup.$$"
    test ! -e "${backup_dir}"
    mv "${golden_dir}" "${backup_dir}"
fi
if mv "${stage_dir}" "${golden_dir}"; then
    stage_dir=""
    if [[ -n "${backup_dir}" ]]; then
        rm -rf "${backup_dir}"
        backup_dir=""
    fi
    if [[ -e "${obsolete_golden_dir}" ]]; then
        rm -rf -- "${obsolete_golden_dir}"
    fi
else
    if [[ -n "${backup_dir}" && -e "${backup_dir}" ]]; then
        mv "${backup_dir}" "${golden_dir}"
        backup_dir=""
    fi
    exit 1
fi

trap - EXIT

echo "updated Doc IR v23 goldens"
