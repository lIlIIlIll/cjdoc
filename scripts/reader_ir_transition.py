"""Evidence-only comparison for the registered v17/v22 default-field transition.

This is not a product decoder or input migration. Raw observations stay unchanged.
"""
from __future__ import annotations

from copy import deepcopy
import hashlib
from pathlib import Path
import sys

sys.dont_write_bytecode = True
try:
    from .doc_ir_records import expanded_declaration, expanded_diagnostic
    from .strict_json import strict_loads
except ImportError:
    from doc_ir_records import expanded_declaration, expanded_diagnostic
    from strict_json import strict_loads

TRANSITION_NAME = "v17-v22-compact-comments"
# v20 records the directly imported name on every re-export binding. Only the
# kinds whose selection is literally that name can be proven without the
# original import spec, so every other kind stays a strict comparison.
PROVABLE_IMPORT_KINDS = ("single", "all")
UNREGISTERED_SOURCE = {
    "state": "unavailable", "reason": "no_project_repository",
    "repository": None, "repositoryPath": None, "sourceDigest": None,
    "normalizedDigest": None, "evidenceIdentity": None, "evidenceKind": "none",
}


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError("registered Doc IR transition: " + message)


def _reject_admonitions(value: object) -> None:
    if isinstance(value, list):
        for child in value:
            _reject_admonitions(child)
    elif isinstance(value, dict):
        _require(not (value.get("kind") == "admonition" and
                      isinstance(value.get("children"), list)),
                 "authored admonitions are not default fields")
        for child in value.values():
            _reject_admonitions(child)


def _baseline_document(document: dict) -> None:
    _require(document.get("schemaVersion") == "cjdoc.doc-ir/17", "baseline must be exactly v17")
    _reject_admonitions(document)
    for module in document["modules"]:
        _require("repositoryPath" in module and module["repositoryPath"] is None,
                 "baseline module repositoryPath must be present and null")
    for file in document["files"]:
        _require("provenance" not in file, "baseline unexpectedly contains file provenance")
    for package in document.get("packages", []):
        for re_export in package["reExports"]:
            for binding in re_export["bindings"]:
                _require("importedName" not in binding,
                         "baseline already contains the binding import name")
    for declaration in document["declarations"]:
        comment = declaration.get("documentation")
        if comment is None:
            continue
        _require("localizationScope" not in comment, "baseline already contains localization scope")
        for tag in comment["tags"]:
            _require("entryId" not in tag and "source" not in tag,
                     "baseline already contains prompt tag fields")
        for text in comment.get("localizedTexts", []):
            _require("entryId" not in text, "baseline already contains prompt text identity")


def _normalize_re_export_bindings(new: dict) -> None:
    """Drop only the binding import name v20 restates literally.

    A named or wildcard selection exposes each selected name under itself, so
    the new field is the same nonempty string as ``exposedName``. Alias and
    multi selections depend on the original import spec, which these
    observations no longer carry: they keep the field as an unregistered
    difference instead of being inferred. Counts, identities, kinds and every
    remaining binding field are still checked by the final strict comparison.
    """
    for package in new.get("packages", []):
        for re_export in package["reExports"]:
            if re_export.get("kind") not in PROVABLE_IMPORT_KINDS:
                continue
            for binding in re_export["bindings"]:
                _require("importedName" in binding, "after binding import name is missing")
                _require(isinstance(binding["exposedName"], str) and bool(binding["exposedName"]),
                         "after binding exposed name is empty")
                _require(binding["importedName"] == binding["exposedName"],
                         "after binding import name is not the selected exposed name")
                del binding["importedName"]


def register_ir_transition(path: Path, expected_sha256: str, expected_after_version: str) -> dict:
    encoded = path.read_bytes()
    _require(hashlib.sha256(encoded).hexdigest() == expected_sha256,
             "baseline raw Doc IR disagrees with its capture receipt")
    document = strict_loads(encoded, description="baseline native Doc IR")
    return register_ir_observation(document, expected_sha256, expected_after_version)


def register_ir_observation(document: dict, observed_sha256: str, expected_after_version: str) -> dict:
    """Bind verified baseline bytes and the candidate source version before after capture."""
    _baseline_document(document)
    _require(isinstance(expected_after_version, str) and bool(expected_after_version),
             "candidate generator version must be a nonempty string")
    return {"name": TRANSITION_NAME, "baselineDocIrSha256": observed_sha256,
            "baselineGenerator": deepcopy(document["generator"]),
            "afterGeneratorVersion": expected_after_version}


def compare_ir_transition(before: dict, after: dict, registration: dict,
                          baseline_sha256: str) -> None:
    _require(set(registration) == {"name", "baselineDocIrSha256", "baselineGenerator",
                                   "afterGeneratorVersion"},
             "unexpected registration fields")
    _require(registration["name"] == TRANSITION_NAME, "unsupported transition name")
    _require(registration["baselineDocIrSha256"] == baseline_sha256,
             "baseline raw identity differs from registration")
    _baseline_document(before)
    _require(before["generator"] == registration["baselineGenerator"],
             "baseline generator differs from registration")
    after_version = registration["afterGeneratorVersion"]
    _require(isinstance(after_version, str) and bool(after_version),
             "registered candidate generator version must be a nonempty string")
    expected_generator = {**before["generator"], "version": after_version}
    _require(after.get("generator") == expected_generator,
             "after generator differs from the registered candidate version or baseline identity")
    _require(after.get("schemaVersion") == "cjdoc.doc-ir/22", "after must be exactly v22")
    _reject_admonitions(after)
    old, new = deepcopy(before), deepcopy(after)
    _require(new["metadata"].get("fields") == [], "after must have no comment fields")
    del new["metadata"]["fields"]
    for module in old["modules"]:
        del module["repositoryPath"]
    for module in new["modules"]:
        _require("repositoryPath" not in module, "after retains an obsolete module field")
    for file in new["files"]:
        _require(file.get("provenance") == UNREGISTERED_SOURCE,
                 "after provenance is not the exact unavailable/no_project_repository default")
        del file["provenance"]
    _normalize_re_export_bindings(new)
    new["declarations"] = [expanded_declaration(row) for row in new["declarations"]]
    if "diagnostics" in new:
        new["diagnostics"] = [expanded_diagnostic(row) for row in new["diagnostics"]]
    for declaration in new["declarations"]:
        comment = declaration.get("documentation")
        if comment is None:
            continue
        _require(comment.get("localizationScope") == "all", "after comment has a nondefault scope")
        del comment["localizationScope"]
        for tag in comment["tags"]:
            _require("entryId" in tag and tag["entryId"] is None and
                     "source" in tag and tag["source"] is None,
                     "after tag has missing or nondefault prompt identity/source")
            del tag["entryId"]
            del tag["source"]
        for text in comment.get("localizedTexts", []):
            _require("entryId" in text and text["entryId"] is None,
                     "after localized text has missing or nondefault prompt identity")
            del text["entryId"]
    new["schemaVersion"] = old["schemaVersion"]
    new["generator"]["version"] = old["generator"]["version"]
    _require(old == new, "original fields changed beyond the exact registered defaults")
