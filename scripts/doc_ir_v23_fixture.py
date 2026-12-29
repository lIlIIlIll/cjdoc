"""Test-only strict Doc IR v23 bundle fixture encoder.

Derived from the encode portion of doc_ir_v23_probe.py. Used exclusively by
regression and acceptance scripts that mutate an in-memory logical /23 document
before passing a directory bundle to `cjdoc render --input` or `query --snapshot`.
Not a product importer or legacy decoder.
"""
from __future__ import annotations

import base64
import collections
import hashlib
import json
import pathlib
import struct
from typing import Any

GLOBAL_DIAGNOSTICS = "diagnostics/diagnostics.json"

STATIC_CORE_V1: list[str] = [
    "COLON:1::", "LPAREN:1:(", "RPAREN:1:)", "LSQUARE:1:[", "RSQUARE:1:]", "LCURL:1:{", "RCURL:1:}",
    "LT:1:<", "GT:1:>", "COMMA:1:,", "SEMI:1:;", "DOT:1:.", "QUEST:1:?", "NOT:1:!", "ASSIGN:1:=",
    "ARROW:2:->", "UPPERBOUND:2:<:", "BITAND:1:&", "BITOR:1:|", "ELLIPSIS:3:...", "AT:1:@",
    "EQUAL:2:==", "NOTEQ:2:!=", "ADD:1:+", "SUB:1:-", "MUL:1:*", "DIV:1:/",
    "PUBLIC:6:public", "PROTECTED:9:protected", "INTERNAL:8:internal", "PRIVATE:7:private",
    "OPEN:4:open", "ABSTRACT:8:abstract", "SEALED:6:sealed", "STATIC:6:static", "OVERRIDE:8:override",
    "REDEF:5:redef", "MUT:3:mut", "CONST:5:const", "FOREIGN:7:foreign", "UNSAFE:6:unsafe",
    "FUNC:4:func", "INIT:4:init", "PROP:4:prop", "LET:3:let", "VAR:3:var", "CLASS:5:class",
    "STRUCT:6:struct", "INTERFACE:9:interface", "ENUM:4:enum", "EXTEND:6:extend", "TYPE:4:type",
    "MACRO:5:macro", "WHERE:5:where", "OPERATOR:8:operator", "THIS:4:This", "INOUT:5:inout",
    "INT64:5:Int64", "INT32:5:Int32", "INT16:5:Int16", "INT8:4:Int8", "INTNATIVE:9:IntNative",
    "UINT64:6:UInt64", "UINT32:6:UInt32", "UINT16:6:UInt16", "UINT8:5:UInt8", "UINTNATIVE:10:UIntNative",
    "FLOAT64:7:Float64", "FLOAT32:7:Float32", "FLOAT16:7:Float16", "BOOLEAN:4:Bool", "RUNE:4:Rune",
    "UNIT:4:Unit", "NOTHING:7:Nothing", "IDENTIFIER:3:Any", "IDENTIFIER:6:String", "IDENTIFIER:5:Array",
    "IDENTIFIER:9:ArrayList", "IDENTIFIER:7:HashMap", "IDENTIFIER:7:HashSet", "IDENTIFIER:6:Option",
    "IDENTIFIER:12:ReadOnlyList", "IDENTIFIER:4:Byte", "IDENTIFIER:1:T",
]
VOCAB_INDEX = {tok: i for i, tok in enumerate(STATIC_CORE_V1)}

CONSUMER_HARD_CAPS = {
    "maxTotalBytes": 2 * 1024 * 1024 * 1024,
    "maxShardCount": 65536,
    "maxShardObjects": 262144,
    "maxShardArrayItems": 524288,
    "maxAssetBytes": 16 * 1024 * 1024,
    "maxTotalAssetBytes": 64 * 1024 * 1024,
    "maxExpansionStepsPerShard": 1048576,
    "maxExpansionStepsPerQuery": 4194304,
    "maxTypeDepth": 64,
    "maxMarkdownDepth": 64,
}


def canonical_bytes(obj: Any) -> bytes:
    """Compact sorted-key UTF-8 JSON with a single trailing LF (matches BundleWriter)."""
    return (json.dumps(obj, ensure_ascii=False, separators=(",", ":"), sort_keys=True, allow_nan=False) + "\n").encode("utf-8")


def sha256_prefixed(data: bytes) -> str:
    return "sha256:" + hashlib.sha256(data).hexdigest()


def count_shapes(node: Any) -> tuple[int, int]:
    objs, arrs = 0, 0
    stack = [node]
    while stack:
        cur = stack.pop()
        if isinstance(cur, dict):
            objs += 1
            stack.extend(cur.values())
        elif isinstance(cur, list):
            arrs += len(cur)
            stack.extend(cur)
    return objs, arrs


def encode_sig(sig: dict[str, Any]) -> dict[str, Any]:
    if sig["state"] != "available":
        return {"state": "unavailable", "encoded": ""}
    parts = []
    for tok in sig["tokens"]:
        if tok in VOCAB_INDEX:
            parts.append(f"@{VOCAB_INDEX[tok]}")
        else:
            raw = tok.encode("utf-8")
            parts.append(f"={len(raw)}:{tok}")
    return {"state": "available", "encoded": " ".join(parts)}


def intern_local_file(local_files: list[str], fmap: dict[str, int], path: str) -> int:
    idx = fmap.get(path)
    if idx is None:
        idx = len(local_files)
        local_files.append(path)
        fmap[path] = idx
    return idx


def encode_range(rng: dict[str, Any], local_files: list[str], fmap: dict[str, int]) -> str:
    fid = intern_local_file(local_files, fmap, rng["path"])
    start, end = rng["start"], rng["end"]
    return f"{fid}:{start['line']}:{start['column']}:{start['byteOffset']}-{end['line']}:{end['column']}:{end['byteOffset']}"


def intern_type(tr: dict[str, Any], local_types: list[dict[str, Any]], tmap: dict[bytes, int]) -> int:
    arg_ids = [intern_type(a, local_types, tmap) for a in tr["arguments"]]
    node = {
        "kind": tr["kind"], "spelling": tr["spelling"], "nullable": tr["nullable"],
        "argumentIds": arg_ids, "semanticState": tr["semanticState"],
        "semanticCanonical": tr["semanticCanonical"], "semanticProvider": tr["semanticProvider"],
        "navigation": tr["navigation"],
    }
    key = canonical_bytes(node)
    idx = tmap.get(key)
    if idx is None:
        idx = len(local_types)
        local_types.append(node)
        tmap[key] = idx
    return idx


def rewrite_md_ranges(
    node: dict[str, Any],
    local_files: list[str],
    fmap: dict[str, int],
    max_depth: int = 64,
    depth: int = 0,
) -> dict[str, Any]:
    if depth > max_depth:
        raise ValueError(f"Markdown depth {depth} exceeds maxMarkdownDepth={max_depth}")
    out = dict(node)
    if out.get("source") is not None:
        out["source"] = encode_range(out["source"], local_files, fmap)
    out["children"] = [rewrite_md_ranges(c, local_files, fmap, max_depth, depth + 1) for c in out["children"]]
    return out


def encode_v23_bundle(
    doc: dict[str, Any],
    out_dir: pathlib.Path,
    target_shard_bytes: int = 2 * 1024 * 1024,
) -> dict[str, Any]:
    """Encode a strict logical cjdoc.doc-ir/23 dict into a v23 bundle directory."""
    if not isinstance(doc, dict) or doc.get("schemaVersion") != "cjdoc.doc-ir/23":
        raise ValueError(f"expected logical cjdoc.doc-ir/23 document, got {doc.get('schemaVersion') if isinstance(doc, dict) else type(doc).__name__!r}")
    out_dir.mkdir(parents=True, exist_ok=False)

    shards: list[dict[str, Any]] = []
    totals = {"bytes": 0, "objects": 0, "arrayItems": 0}

    def write_json_shard(
        role: str, rel_path: str, payload: dict[str, Any], entry_count: int,
        *, language: str | None = None, module_id: str | None = None,
        package_name: str | None = None, bucket: int | None = None,
    ) -> None:
        if "\\" in rel_path or ":" in rel_path or any(part in ("", ".", "..") for part in rel_path.split("/")):
            raise ValueError("unsafe fixture shard path")
        data = canonical_bytes(payload)
        path = out_dir / rel_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        objs, arrs = count_shapes(payload)
        totals["bytes"] += len(data)
        totals["objects"] += objs
        totals["arrayItems"] += arrs
        shards.append({
            "role": role, "path": rel_path, "schemaVersion": payload["schemaVersion"],
            "sha256": sha256_prefixed(data), "bytes": len(data), "entryCount": entry_count,
            "language": language, "moduleId": module_id, "packageName": package_name,
            "bucket": bucket, "extensionId": None,
        })

    write_json_shard("files_table", "tables/files.json",
                     {"schemaVersion": "cjdoc.doc-ir-files/23", "files": doc["files"]}, len(doc["files"]))
    write_json_shard("signature_vocab", "tables/signature-vocab.json",
                     {"schemaVersion": "cjdoc.doc-ir-sig-vocab/23", "policy": "static-core-v1", "tokens": STATIC_CORE_V1},
                     len(STATIC_CORE_V1))

    m_files: list[str] = []
    m_fmap: dict[str, int] = {}
    enc_packages = []
    for pkg in doc["packages"]:
        ep = dict(pkg)
        ep["reExports"] = [{**rx, "source": encode_range(rx["source"], m_files, m_fmap)} for rx in pkg["reExports"]]
        enc_packages.append(ep)
    write_json_shard("modules", "modules/modules.json", {
        "schemaVersion": "cjdoc.doc-ir-modules/23", "localFiles": m_files,
        "metadata": doc["metadata"], "dependencies": doc["dependencies"],
        "documentSets": doc["documentSets"], "externalDocumentation": doc.get("externalDocumentation", []),
        "modules": doc["modules"], "packages": enc_packages,
    }, len(doc["modules"]))

    by_pkg: dict[tuple[str, str], list[dict[str, Any]]] = collections.defaultdict(list)
    for decl in doc["declarations"]:
        by_pkg[(decl["moduleId"], decl["packageName"])].append(decl)

    rel_by_mod: dict[str, dict[str, Any]] = collections.defaultdict(
        lambda: {"typeEdges": [], "symbolEdges": [], "localTypes": [], "typeMap": {}}
    )
    symbol_index_entries = []
    package_index_entries = []
    base_lang = (doc.get("languageOptions") or {}).get("defaultLanguage") or doc.get("readingLanguage") or "_base"

    for (mod_id, pkg_name), decls in sorted(by_pkg.items()):
        pkg_key = hashlib.sha256(f"{mod_id}\n{pkg_name}".encode("utf-8")).hexdigest()[:16]
        est_bytes = len(canonical_bytes(decls))
        bucket_count = 1
        while est_bytes > target_shard_bytes * bucket_count and bucket_count < 32:
            bucket_count *= 2

        buckets: dict[int | None, list[dict[str, Any]]] = collections.defaultdict(list)
        for decl in decls:
            bucket = None if bucket_count == 1 else struct.unpack(">H", hashlib.sha256(decl["id"].encode("utf-8")).digest()[:2])[0] % bucket_count
            buckets[bucket].append(decl)

        pkg_decl_shards = []
        pkg_comment_shards = []

        for bucket, b_decls in sorted(buckets.items(), key=lambda item: (-1 if item[0] is None else item[0])):
            suffix = "" if bucket is None else f"-b{bucket:02d}"
            decl_path = f"declarations/{pkg_key}{suffix}.json"
            pkg_decl_shards.append(decl_path)

            d_files: list[str] = []
            d_fmap: dict[str, int] = {}
            d_types: list[dict[str, Any]] = []
            d_tmap: dict[bytes, int] = {}
            encoded_decls = []
            lang_comments: dict[str, tuple[list[str], dict[str, int], list[dict[str, Any]]]] = collections.defaultdict(
                lambda: ([], {}, [])
            )

            for decl in b_decls:
                params = [{
                    "name": p["name"], "typeId": intern_type(p["type"], d_types, d_tmap),
                    "documentation": p["documentation"], "defaultExpression": p["defaultExpression"],
                } for p in decl["parameters"]]
                ret_id = None if decl["returnType"] is None else intern_type(decl["returnType"], d_types, d_tmap)
                ed: dict[str, Any] = {
                    "id": decl["id"], "kind": decl["kind"], "name": decl["name"],
                    "qualifiedName": decl["qualifiedName"], "ownerId": decl["ownerId"],
                    "visibility": decl["visibility"], "genericParameters": decl["genericParameters"],
                    "parameters": params, "returnTypeId": ret_id, "annotations": decl["annotations"],
                    "documentationState": "available" if decl["documentation"] is not None else "missing",
                    "source": encode_range(decl["source"], d_files, d_fmap),
                    "headerSpelling": decl["headerSpelling"],
                    "sourceApiSignature": encode_sig(decl["sourceApiSignature"]),
                    "semantic": decl["semantic"], "origin": decl["origin"],
                    "enumNonExhaustive": decl["enumNonExhaustive"],
                }
                if "signatureHighlight" in decl:
                    ed["signatureHighlight"] = decl["signatureHighlight"]
                encoded_decls.append(ed)

                rm = rel_by_mod[mod_id]
                for tr in decl["typeRelationships"]:
                    rm["typeEdges"].append({
                        "fromSymbolId": decl["id"], "kind": tr["kind"],
                        "targetTypeId": intern_type(tr["target"], rm["localTypes"], rm["typeMap"]),
                    })
                for sr in decl["symbolRelationships"]:
                    rm["symbolEdges"].append({
                        "fromSymbolId": decl["id"], "kind": sr["kind"],
                        "targetDisplay": sr["targetDisplay"], "bindingState": sr["state"],
                        "targetSymbolId": sr["targetSymbolId"],
                        "sourceEvidence": "unknown", "semanticState": "unavailable",
                        "navigation": None, "reason": None,
                    })

                comm_refs = []
                if decl["documentation"] is not None:
                    comment = decl["documentation"]
                    c_files, c_fmap, c_entries = lang_comments[base_lang]
                    if "plainSummary" in comment:
                        c_entries.append({
                            "symbolId": decl["id"], "form": "plainSummary",
                            "rawText": comment["rawText"], "plainSummary": comment["plainSummary"],
                            "defaultLanguage": comment["defaultLanguage"], "fieldId": comment["fieldId"],
                            "translationState": comment["translationState"],
                            "source": encode_range({
                                "path": comment["path"],
                                "start": {"line": comment["startLine"], "column": comment["startColumn"], "byteOffset": comment["startByte"]},
                                "end": {"line": comment["endLine"], "column": comment["endColumn"], "byteOffset": comment["endByte"]},
                            }, c_files, c_fmap),
                        })
                        comm_refs.append({"language": base_lang, "shard": f"comments/{base_lang}/{pkg_key}{suffix}.json"})
                    else:
                        enc_tags = []
                        for tag in comment["tags"]:
                            et = dict(tag)
                            if et.get("source") is not None:
                                et["source"] = encode_range(et["source"], c_files, c_fmap)
                            if "exampleMarkdown" in et:
                                et["exampleMarkdown"] = rewrite_md_ranges(et["exampleMarkdown"], c_files, c_fmap)
                            if "descriptionMarkdown" in et:
                                et["descriptionMarkdown"] = rewrite_md_ranges(et["descriptionMarkdown"], c_files, c_fmap)
                            enc_tags.append(et)
                        base_loc = []
                        extra_loc_by_lang: dict[str, list[dict[str, Any]]] = collections.defaultdict(list)
                        for ordinal, lt in enumerate(comment.get("localizedTexts", [])):
                            target_lang = lt["language"] if lt.get("language") else base_lang
                            if target_lang == base_lang:
                                elt = dict(lt)
                                elt["ordinal"] = ordinal
                                elt["markdown"] = rewrite_md_ranges(elt["markdown"], c_files, c_fmap)
                                if elt.get("source") is not None:
                                    elt["source"] = encode_range(elt["source"], c_files, c_fmap)
                                elt["baseTextDigest"] = None
                                base_loc.append(elt)
                            else:
                                lf2, lm2, _ = lang_comments[target_lang]
                                elt = dict(lt)
                                elt["ordinal"] = ordinal
                                elt["markdown"] = rewrite_md_ranges(elt["markdown"], lf2, lm2)
                                if elt.get("source") is not None:
                                    elt["source"] = encode_range(elt["source"], lf2, lm2)
                                elt["baseTextDigest"] = None
                                extra_loc_by_lang[target_lang].append(elt)
                        c_entries.append({
                            "symbolId": decl["id"], "form": "full",
                            "rawText": comment["rawText"], "summary": comment["summary"], "description": comment["description"],
                            "markdown": rewrite_md_ranges(comment["markdown"], c_files, c_fmap),
                            "tags": enc_tags, "localizationScope": comment["localizationScope"],
                            "defaultLanguage": comment.get("defaultLanguage"), "localizedTexts": base_loc,
                        })
                        comm_refs.append({"language": base_lang, "shard": f"comments/{base_lang}/{pkg_key}{suffix}.json"})
                        for tlang, items in sorted(extra_loc_by_lang.items()):
                            _, _, te = lang_comments[tlang]
                            te.append({"symbolId": decl["id"], "form": "localized", "localizedTexts": items})
                            comm_refs.append({"language": tlang, "shard": f"comments/{tlang}/{pkg_key}{suffix}.json"})
                    comm_refs.sort(key=lambda item: item["language"])

                symbol_index_entries.append({
                    "symbolId": decl["id"], "moduleId": mod_id, "packageName": pkg_name,
                    "kind": decl["kind"], "declShard": decl_path, "commentShards": comm_refs,
                })

            write_json_shard("declarations", decl_path, {
                "schemaVersion": "cjdoc.doc-ir-decl-shard/23",
                "moduleId": mod_id, "packageName": pkg_name, "bucket": bucket,
                "localFiles": d_files, "localTypes": d_types, "declarations": encoded_decls,
            }, len(encoded_decls), module_id=mod_id, package_name=pkg_name, bucket=bucket)

            for lang, (lf, _, entries) in sorted(lang_comments.items()):
                cpath = f"comments/{lang}/{pkg_key}{suffix}.json"
                write_json_shard("comments", cpath, {
                    "schemaVersion": "cjdoc.doc-ir-comment-shard/23",
                    "language": lang, "moduleId": mod_id, "packageName": pkg_name, "bucket": bucket,
                    "localFiles": lf, "entries": entries,
                }, len(entries), language=lang, module_id=mod_id, package_name=pkg_name, bucket=bucket)
                pkg_comment_shards.append({"language": lang, "shard": cpath})

        package_index_entries.append({
            "moduleId": mod_id, "packageName": pkg_name, "bucketCount": bucket_count,
            "declShards": sorted(pkg_decl_shards),
            "commentShards": sorted(pkg_comment_shards, key=lambda item: (item["language"], item["shard"])),
        })

    for mod_id, rm in sorted(rel_by_mod.items()):
        mkey = hashlib.sha256(mod_id.encode("utf-8")).hexdigest()[:16]
        write_json_shard("relations_forward", f"relations/forward/{mkey}.json", {
            "schemaVersion": "cjdoc.doc-ir-relations/23", "scope": "declarations_and_docs_only",
            "moduleId": mod_id, "localTypes": rm["localTypes"],
            "typeEdges": rm["typeEdges"], "symbolEdges": rm["symbolEdges"],
        }, len(rm["typeEdges"]) + len(rm["symbolEdges"]), module_id=mod_id)
        rev_edges = sorted([
            {
                "toSymbolId": edge["targetSymbolId"], "kind": edge["kind"], "fromSymbolId": edge["fromSymbolId"],
                "bindingState": edge["bindingState"], "sourceEvidence": edge["sourceEvidence"], "semanticState": edge["semanticState"],
            }
            for edge in rm["symbolEdges"] if edge["targetSymbolId"] is not None
        ], key=lambda edge: (edge["toSymbolId"], edge["kind"], edge["fromSymbolId"]))
        write_json_shard("relations_reverse", f"relations/reverse/{mkey}.json", {
            "schemaVersion": "cjdoc.doc-ir-relations-reverse/23", "scope": "declarations_and_docs_only",
            "moduleId": mod_id, "symbolEdges": rev_edges,
        }, len(rev_edges), module_id=mod_id)

    def enc_diag(item: dict[str, Any], dg_files: list[str], dg_fmap: dict[str, int]) -> dict[str, Any]:
        if "path" in item:
            rng = encode_range({
                "path": item["path"],
                "start": {"line": item["startLine"], "column": item["startColumn"], "byteOffset": item["startByte"]},
                "end": {"line": item["endLine"], "column": item["endColumn"], "byteOffset": item["endByte"]},
            }, dg_files, dg_fmap)
            return {"severity": item["severity"], "code": item["code"], "message": item["message"], "source": rng, "symbolId": item["symbolId"]}
        return {
            "severity": item["severity"], "code": item["code"], "message": item["message"],
            "source": None if item["source"] is None else encode_range(item["source"], dg_files, dg_fmap),
            "symbolId": item["symbolId"],
        }

    locations = {entry["symbolId"]: entry["declShard"] for entry in symbol_index_entries}
    groups: dict[str, list[tuple[int, dict[str, Any]]]] = {GLOBAL_DIAGNOSTICS: []}
    for ordinal, item in enumerate(doc["diagnostics"]):
        sid = item["symbolId"]
        path = GLOBAL_DIAGNOSTICS if sid is None else locations[sid].replace("declarations/", "diagnostics/", 1)
        groups.setdefault(path, []).append((ordinal, item))
    source_lists = ("orphanDocComments", "macroInvocations", "unsupportedDeclarations")
    for path, group in sorted(groups.items()):
        dg_files: list[str] = []
        dg_fmap: dict[str, int] = {}
        inventory = doc if path == GLOBAL_DIAGNOSTICS else {}
        payload: dict[str, Any] = {
            "schemaVersion": "cjdoc.doc-ir-diagnostics/23", "localFiles": dg_files,
            "unboundSemanticDeclarations": inventory.get("unboundSemanticDeclarations", []),
            "diagnostics": [dict(enc_diag(item, dg_files, dg_fmap), ordinal=i) for i, item in group],
        }
        for field in source_lists:
            payload[field] = [dict(row, source=encode_range(row["source"], dg_files, dg_fmap))
                              for row in inventory.get(field, [])]
        write_json_shard("diagnostics", path, payload, len(group))

    if "pages" in doc:
        pages_by_lang: dict[str, list[dict[str, Any]]] = collections.defaultdict(list)
        for ordinal, page in enumerate(doc["pages"]):
            plang = page.get("language") or page.get("defaultLanguage") or "_base"
            pages_by_lang[plang].append({**page, "ordinal": ordinal})
        for plang, plist in sorted(pages_by_lang.items()):
            pf: list[str] = []
            pfm: dict[str, int] = {}
            enc_pages = [{**page, "markdown": rewrite_md_ranges(page["markdown"], pf, pfm)} for page in plist]
            write_json_shard("pages", f"pages/{plang}/pages.json", {
                "schemaVersion": "cjdoc.doc-ir-pages/23", "language": plang, "localFiles": pf, "pages": enc_pages,
            }, len(enc_pages), language=plang)

    asset_meta = []
    for asset in doc["assets"]:
        blob = base64.b64decode(asset["base64"], validate=True)
        digest = hashlib.sha256(blob).hexdigest()
        rel = f"assets/blobs/{digest}"
        path = out_dir / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(blob)
        totals["bytes"] += len(blob)
        shards.append({
            "role": "asset_blob", "path": rel, "schemaVersion": None,
            "sha256": f"sha256:{digest}", "bytes": len(blob), "entryCount": 1,
            "language": None, "moduleId": None, "packageName": None, "bucket": None, "extensionId": None,
        })
        asset_meta.append({"id": asset["id"], "mediaType": asset["mediaType"], "sourcePath": asset["sourcePath"], "blobPath": rel})
    write_json_shard("assets_index", "assets/index.json",
                     {"schemaVersion": "cjdoc.doc-ir-assets/23", "assets": asset_meta}, len(asset_meta))

    symbol_index_entries.sort(key=lambda item: item["symbolId"])
    write_json_shard("symbol_index", "indexes/symbols.json",
                     {"schemaVersion": "cjdoc.doc-ir-symbol-index/23", "entries": symbol_index_entries}, len(symbol_index_entries))
    write_json_shard("package_index", "indexes/packages.json",
                     {"schemaVersion": "cjdoc.doc-ir-package-index/23", "entries": package_index_entries}, len(package_index_entries))

    shards.sort(key=lambda item: item["path"])
    lang_opts = {**doc["languageOptions"], "fallback": []} if "languageOptions" in doc else None
    manifest = {
        "schemaVersion": "cjdoc.doc-ir-manifest/23",
        "generator": doc["generator"], "status": doc["status"], "apiCollectionState": doc["apiCollectionState"],
        "documentationRevision": doc["documentationRevision"], "project": doc["project"],
        "configuration": doc["configuration"], "providers": doc["providers"],
        "shardingPolicy": {
            "keyScheme": "sha256-module-package-16hex", "targetShardBytes": target_shard_bytes,
            "maxShardBytes": 8 * 1024 * 1024, "bucketAlgorithm": "sha256-symbol-id-u16be-mod",
        },
        "budgets": dict(CONSUMER_HARD_CAPS),
        "summary": {
            "moduleCount": len(doc["modules"]), "packageCount": len(doc["packages"]),
            "fileCount": len(doc["files"]), "declarationCount": len(doc["declarations"]),
            "diagnosticCount": len(doc["diagnostics"]), "assetCount": len(doc["assets"]),
            "totalShardBytes": sum(item["bytes"] for item in shards),
        },
        "languages": {"languageOptions": lang_opts, "readingLanguage": doc.get("readingLanguage")},
        "shards": shards, "extensions": [],
    }
    mbytes = canonical_bytes(manifest)
    (out_dir / "manifest.json").write_bytes(mbytes)
    mo, ma = count_shapes(manifest)
    totals["bytes"] += len(mbytes)
    totals["objects"] += mo
    totals["arrayItems"] += ma
    return {"manifest": manifest, "totals": totals, "bundleDigest": sha256_prefixed(mbytes)}
