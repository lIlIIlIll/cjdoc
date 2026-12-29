#!/usr/bin/env bash
set -euo pipefail

export PYTHONDONTWRITEBYTECODE=1

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
binary="${repo_root}/target/release/bin/main"
update_dir="${repo_root}/target/schema-update"
schema_dir="${repo_root}/docs/schema"
schema_parent="${repo_root}/docs"
python_cmd="${CJDOC_PYTHON:-python3}"
stage_dir=""
backup_dir=""

cleanup() {
    if [[ -n "${stage_dir}" && -e "${stage_dir}" ]]; then
        rm -rf "${stage_dir}"
    fi
    if [[ -n "${backup_dir}" && -e "${backup_dir}" && ! -e "${schema_dir}" ]]; then
        mv "${backup_dir}" "${schema_dir}"
    fi
}
trap cleanup EXIT

cd "${repo_root}"
"${python_cmd}" - "${schema_parent}" <<'PY'
from pathlib import Path
import sys
from scripts.safe_output_root import verify_directory_chain
verify_directory_chain(Path(sys.argv[1]))
PY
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
    update_dir="${target_root}/schema-update"
    "${python_cmd}" scripts/safe_output_root.py \
        --repo "${repo_root}" --directory "${update_dir}" --allow-missing >/dev/null
    rm -rf "${update_dir}"
    "${python_cmd}" scripts/safe_output_root.py \
        --repo "${repo_root}" --directory "${update_dir}" --create >/dev/null
fi
mkdir -p "${schema_parent}"
stage_dir="$(mktemp -d "${schema_parent}/.schema.XXXXXX")"

# Each entry is `<published file stem>=<CLI schema name>`. The published v1
# navigation file stays byte-frozen, so the CLI alias that now returns v2 is
# exported to the v2 file and the explicit v1 name republishes the frozen file
# unchanged. Every other name matches its file.
for entry in \
    doc-ir=doc-ir doc-ir-v23=doc-ir-v23 \
    doc-ir-v23-common=doc-ir-v23-common doc-ir-v23-manifest=doc-ir-v23-manifest \
    doc-ir-v23-files=doc-ir-v23-files doc-ir-v23-sig-vocab=doc-ir-v23-sig-vocab \
    doc-ir-v23-modules=doc-ir-v23-modules doc-ir-v23-decl-shard=doc-ir-v23-decl-shard \
    doc-ir-v23-comment-shard=doc-ir-v23-comment-shard \
    doc-ir-v23-relations=doc-ir-v23-relations \
    doc-ir-v23-relations-reverse=doc-ir-v23-relations-reverse \
    doc-ir-v23-diagnostics=doc-ir-v23-diagnostics doc-ir-v23-pages=doc-ir-v23-pages \
    doc-ir-v23-assets=doc-ir-v23-assets doc-ir-v23-symbol-index=doc-ir-v23-symbol-index \
    doc-ir-v23-package-index=doc-ir-v23-package-index \
    diagnostics=diagnostics cfg-matrix=cfg-matrix \
    search-index=search-index search-index-v12=search-index-v12 symbol-index=symbol-index \
    navigation-index=navigation-index-v1 navigation-index-v2=navigation-index \
    api-surface=api-surface api-surface-v3=api-surface-v3 \
    api-diff=api-diff api-diff-v2=api-diff-v2 \
    documentation-coverage=documentation-coverage documentation-quality=documentation-quality \
    versions=versions versions-v2=versions-v2 translation-coverage=translation-coverage \
    site-manifest=site-manifest \
    agent-full-index=agent-full-index declaration=declaration page=page \
    machine-manifest=machine-manifest query-request=query-request query-result=query-result \
    source-provenance=source-provenance; do
    published="${entry%%=*}"
    schema_name="${entry#*=}"
    "${binary}" schema "${schema_name}" | tr -d '\r' \
        >"${stage_dir}/${published}.schema.json"
done

"${python_cmd}" - "${stage_dir}" <<'PY'
from pathlib import Path
import sys
from scripts.repository_inputs.contracts import SCHEMA_NAMES
from scripts.repository_inputs.schema import validate_schema_document
from scripts.strict_json import strict_load

root = Path(sys.argv[1])
expected = {f"{name}.schema.json" for name in SCHEMA_NAMES}
actual = {path.name for path in root.glob("*.schema.json")}
if actual != expected:
    raise SystemExit(
        "schema set mismatch: missing=" + ",".join(sorted(expected - actual)) +
        " unexpected=" + ",".join(sorted(actual - expected))
    )
frozen_definitions = strict_load(
    root / "doc-ir-v23.schema.json", description="generated current Doc IR v23 schema"
)["$defs"]
common_definitions = strict_load(
    root / "doc-ir-v23-common.schema.json", description="generated current Doc IR v23 common schema"
)["$defs"]
for name in SCHEMA_NAMES:
    value = strict_load(root / f"{name}.schema.json", description=f"generated {name} schema")
    validate_schema_document(name, value, frozen_definitions, common_definitions)
PY

if [[ -e "${schema_dir}" ]]; then
    backup_dir="${schema_parent}/.schema.backup.$$"
    test ! -e "${backup_dir}"
    mv "${schema_dir}" "${backup_dir}"
fi
if mv "${stage_dir}" "${schema_dir}"; then
    stage_dir=""
    if [[ -n "${backup_dir}" ]]; then
        rm -rf "${backup_dir}"
        backup_dir=""
    fi
else
    if [[ -n "${backup_dir}" && -e "${backup_dir}" ]]; then
        mv "${backup_dir}" "${schema_dir}"
        backup_dir=""
    fi
    exit 1
fi

trap - EXIT

"${python_cmd}" -c 'from pathlib import Path; from scripts.verify_repository_inputs import verify_schema_set; verify_schema_set(Path.cwd())'

echo "updated embedded schema copies"
