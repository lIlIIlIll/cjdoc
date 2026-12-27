# stdx.chir and source–CHIR binding findings

## Verification baseline

The Linux x86-64 probe used `cjc` and `cjpm` 1.2.1 STS with static `stdx` 1.2.1.1, selected by `scripts/with_stdx.py`. The project does not modify the SDK, compiler, std, or stdx sources.

The probe and fixture evidence is repository-relative:

- `probes/chir_flow/fixture.cj`
- `probes/chir_loader/main.cj`
- `tests/fixtures/projects/chir_semantics/src/api.cj`

With the [pinned toolchain](../maintainer/build.md) loaded, run from the repository root:

```bash
python3 scripts/with_stdx.py --variant static -- bash -ec '
  out=$(mktemp -d)
  trap "rm -rf \"$out\"" EXIT
  cjc --emit-chir=raw --output-type=staticlib --output-dir "$out" \
    -o fixture.chir probes/chir_flow/fixture.cj
  cjc --import-path "$CANGJIE_STDX_PATH" -L "$CANGJIE_STDX_PATH" \
    -l stdx.chir -o "$out/loader" probes/chir_loader/main.cj
  "$out/loader" "$out/fixture.chir"
'
```

Both compilations and the loader exited 0. Selected output:

```text
inherits=Child|chir_probe.Parent|chir_probe.Parent
conformsTo=DerivedMarker|chir_probe.Marker|chir_probe.Marker|interface=true
conformsTo=Child|chir_probe.DerivedMarker|chir_probe.DerivedMarker|interface=true
conformsTo=Choice|chir_probe.Marker|chir_probe.Marker|interface=true
conformsTo=Point|chir_probe.Marker|chir_probe.Marker|interface=true
conformsTo=extend chir_probe.Point|chir_probe.Reader|chir_probe.Reader|interface=true
overrideCandidate=Child.count|Parent.count
```

`Child.size` yielded two `Function.srcCodeName` values, `$sizeget` and `$sizeset`. Their `funcSrcCodeType` values were `() -> Int64` and `(Int64) -> Unit`. `Count` appeared as `Int64` in `count`, not as a separate custom type. `Parent.count(String)` did not match `Child.count(Count)`. A separate compile probe with `method: Function` and `pkg: Package` rejected each of `method.isOverride()`, `method.funcKind`, `method.location` and `pkg.typeAliases` as “not a member”. The online development branch's `isOverride()` is not evidence for STS.

## Capability gates on STS 1.2.1

| Gate | Result | Evidence and limit |
|---|---|---|
| G1 read a package | PASS | Raw artifact from `cjc`, read by `deserializePackage`. |
| G2 enumerate public declarations | PARTIAL | Nominal types, extensions, members and functions are present. Properties lower to accessors; aliases are erased. |
| G3 access level | PARTIAL | `isPublic()` distinguished `hidden` from public functions. The probe does not establish all source access rules. |
| G4 semantic types/signatures | PARTIAL | Overloads and concrete return types are distinct. Generic binder identities and alias spelling are not source signatures. |
| G5 declaration owner | PARTIAL | Member owners and both extension receivers were recovered from `declaredParent`; multiple extensions of the same type have no stable source identity. |
| G6 source locations sufficient for binding | FAIL | `MemberVar.location` exists but `Function.location` did not compile. |
| G7 ordinary project can use `stdx.chir` | PASS | Loader imports and links with the pinned static sidecar. |

The provider is supplementary. A resolved type or edge does not certify a whole declaration, and the gates do not authorize replacing source/AST binding.

## Working CHIR path

Default generation and explicit `--semantic chir` follow this path:

1. Source discovery reads and normalizes each source file once.
2. The source snapshot records package/import/re-export structure, cfg inputs, and manifest text.
3. A private worker staging directory receives only those captured source bytes.
4. The worker invokes `cjc --emit-chir=raw --output-type=staticlib` with the configured import roots and cfg values.
5. The worker bounds compiler output and artifact size, calls `stdx.chir.deserializePackage`, and emits a small versioned response protocol.
6. The provider adapter consumes structured functions, members, custom types, enum cases, type relationships and override candidates.
7. The source provider remains the declaration/comment boundary; unmatched or ambiguous CHIR records produce warnings and source-backed output remains available.

The worker never invokes a shell, network client, or `cjpm`; it does not parse `chir-dis` text or debug strings.

## Public API observations

The current same-version sidecar exposes enough structured data for conservative enrichment:

```text
Package.functions
Package.allCustomTypeDefs
CustomTypeDef.instanceVars/staticVars
EnumDef.constructors
Function.declaredParent
Function.genericTypeParams
Function.funcSrcCodeType.paramTypes
ExtendDef.extendedType
ClassLikeDef.superClass
CustomTypeDef.implementedInterfaceTypes
Function.isInstanceMemberMethod()
Function.isOpen()
Function.isAbstract()
```

The implementation filters `isCompilerAdd()` and `isImported()` records and keeps package identity in every serialized record. Ordinary member owners come from `declaredParent`; extension members use the `ExtendDef` target identity because extension functions do not provide a stable source span.

## Binding limits

A CHIR `Function` has no stable public source span. The provider matches package/name/owner, generic arity and parameter count, then uses structured parameter types to separate equal-shaped overloads when possible.

| Case | Result | Policy |
|---|---|---|
| unique top-level function | PARTIAL | retain source declaration and attach partial CHIR type data |
| ordinary member function | PARTIAL | match `declaredParent` owner |
| extension function | PARTIAL | match `ExtendDef.extendedType` target |
| same-name overload with unique shape | PARTIAL | accept only one unique shape |
| overload still ambiguous after type comparison | WARNING | emit `CJDOC2105`, do not claim one-to-one mapping |
| property | PARTIAL | match a unique zero-parameter `$nameget` under the correct owner; preserve the source spelling and use the getter's resolved result |
| type alias | PARTIAL | only corroborate a unique non-generic local alias through an unshadowed, whole-type use in a uniquely matched signature with a matching single-token RHS; never invent an alias declaration or return type from CHIR |
| unobserved or unsupported alias/property | WARNING | retain source information and `CJDOC2106` |
| superclass or interface | PARTIAL | `inherits` and `conformsTo` supply the canonical type for the authored `superType`; `std.core.Object` is not added implicitly |
| extension contract | PARTIAL | `extensionTarget` identifies the receiver; the extension's own interface evidence backs its `superType`, not a declaration on the receiver |
| override | PARTIAL | require explicit source `override`, one matching open/abstract instance method on a direct local parent, equal CHIR source function types and unique bindings at both ends |
| enum case | PARTIAL | match owner type and constructor source name |
| compiler-generated/imported function | EXCLUDED | filtered before binding |
| comments | SOURCE ONLY | lexer/source snapshot remains authoritative |

The provider emits `override` and local type targets using session-issued source IDs. Navigation can still use independent source evidence when CHIR cannot prove an edge. Source comments and declarations survive semantic-provider failure. Renderers receive only Doc IR.

## Failure categories

- `CJDOC2101`: compiler, worker executable, or compiler version unavailable.
- `CJDOC2102`: captured project input or dependency/build configuration cannot be reproduced by the worker.
- `CJDOC2103`: compiler failure or timeout.
- `CJDOC2104`: raw artifact, deserialization, or worker response failure.
- `CJDOC2105`: one-to-one source mapping is ambiguous.
- `CJDOC2106`: a source declaration is known but cannot be reliably mapped to a structured CHIR record.

This split is intentional: users can distinguish toolchain/input failures from a conservative mapping warning without changing the Doc IR schema or provider SPI.