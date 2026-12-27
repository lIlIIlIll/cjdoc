"""Expand v22 captured records for comparisons with full public projections."""

_RANGE_KEYS = {"path", "startLine", "startColumn", "startByte", "endLine", "endColumn", "endByte"}


def _source(record: dict) -> dict:
    def position(prefix: str) -> dict:
        return {"line": record[prefix + "Line"], "column": record[prefix + "Column"],
                "byteOffset": record[prefix + "Byte"]}
    return {"path": record["path"], "start": position("start"), "end": position("end")}


def expanded_diagnostic(record: dict) -> dict:
    if "path" not in record:
        return record
    if set(record) != _RANGE_KEYS | {"severity", "code", "message", "symbolId"}:
        raise ValueError("invalid located diagnostic fields")
    return {**{key: record[key] for key in record.keys() - _RANGE_KEYS}, "source": _source(record)}


def _plain_summary(record: dict) -> dict:
    if set(record) != _RANGE_KEYS | {"rawText", "plainSummary", "defaultLanguage", "fieldId", "translationState"}:
        raise ValueError("invalid plain summary fields")
    text = record["plainSummary"]
    language = record["defaultLanguage"]
    state = record["translationState"]
    if state not in (None, "complete", "fallback"):
        raise ValueError("invalid plain summary translation state")
    node = dict(literal="", source=None, metadata=None)
    leaf = dict(node, kind="text", literal=text, children=[])
    tree = dict(node, kind="document", children=[dict(node, kind="paragraph", children=[leaf])])
    common = dict(subject="", referenceState="unavailable", targetSymbolId=None,
                  fieldId=record["fieldId"], navigation=None, entryId=None)
    field = dict(common, kind="summary", language=language, text=text, markdown=tree,
                 source=_source(record), state="valid", directives="")
    tags = [] if state is None else [dict(common, name="summary", description=text, source=None,
                                        contentLanguage=language, translationState=state, descriptionMarkdown=tree)]
    return dict(rawText=record["rawText"], summary=text, description="", markdown=tree, tags=tags,
                localizationScope="all", defaultLanguage=language, localizedTexts=[field])


def expanded_declaration(record: dict) -> dict:
    result = record.copy()
    if result.get("origin") == "source":
        result["origin"] = {"kind": "source", "macroSymbolId": None}
    comment = result.get("documentation")
    if comment and "plainSummary" in comment:
        result["documentation"] = _plain_summary(comment)
    return result
