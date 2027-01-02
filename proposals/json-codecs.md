# Implicit JSON codecs without traits

**Proposal.** Let a type’s author opt into JSON conversion once. Callers write `json.encode(user)` or `json.decode(text)` when Flint can infer the concrete type. Generic helpers take an encoder or decoder as an ordinary argument. Imports never change which representation Flint selects.

```flint
import flint/json

@derive(json)
pub type User {
  User(id: Int, name: String)
}

pub fn save(user: User) -> Result(String, json.EncodeError) {
  json.encode(user)
}

pub fn load(text: String) -> Result(List(User), json.DecodeError) {
  json.decode(text)
}
```

`save(User(42, "Ada"))` returns `Ok("{\"id\":42,\"name\":\"Ada\"}")`. `load` expects an array because its return type supplies `List(User)`. Neither function repeats the field names. The annotations and `flint/json` APIs in this document are proposed.

| Phase | What becomes possible | Release check |
| --- | --- | --- |
| 1. Explicit codecs | Read and write JSON with ordinary Flint values. | Round-trip a hand-written user codec and report a bad field inside a list. |
| 2. Derivation | Generate those same values for opted-in types. | Match the hand-written representation and reject invalid declarations in both compilers. |
| 3. Inference | Omit the codec when the type determines it. | Check direct calls, callbacks, ambiguous calls and generic boundaries in both compilers and editors. |

## A codec is an ordinary value

Keep the two directions independent. A client may only need to read a response or write a request. Expose opaque `Encoder(a)` and `Decoder(a)` types so callers can store, pass and compose them without depending on a particular parser or buffer layout.

```flint
// Proposed signatures in flint/json
pub fn encode_with(value: a, encoder: Encoder(a)) -> Result(String, EncodeError)
pub fn decode_with(text: String, decoder: Decoder(a)) -> Result(a, DecodeError)

pub fn encoder() -> Encoder(a)
pub fn decoder() -> Decoder(a)
pub fn encode(value: a) -> Result(String, EncodeError)
pub fn decode(text: String) -> Result(a, DecodeError)
```

The last four signatures describe compiler-recognized operations. Their type variable must resolve to a concrete type at the use site. Show that restriction in hover text and API documentation. An ordinary generic function with the same signature cannot assume its caller supplies a codec.

For example, a generic helper can decode a batch of independent JSON documents. Its caller chooses the representation:

```flint
import flint/list

pub fn decode_lines(
  lines: List(String),
  decoder: json.Decoder(a),
) -> List(Result(a, json.DecodeError)) {
  list.map(lines, fn(line) { json.decode_with(line, decoder) })
}

pub fn load_users(lines: List(String)) -> List(Result(User, json.DecodeError)) {
  decode_lines(lines, json.decoder())
}
```

`load_users` could also pass a hand-written `legacy_user_decoder` for an older API. It needs no wrapper type or global registration. `decode_with` never asks for an implicit decoder, so it works even for types that don’t opt in.

## The defining module owns the wire format

`@derive(json)` requests both directions. `@derive(json.encode)` and `@derive(json.decode)` request just one. Generate private, type-checked definitions in the declaring module and expose the requested operations with the type’s visibility. Resolve them by declaration identity and direction, never by searching for a function named `user_decoder`.

Each type has at most one implicit representation per direction. A type alias uses its underlying type’s representation. A different module can supply an explicit conversion but cannot replace the default. Public fields alone don’t grant permission to serialize a type: a record may contain credentials. Adding a field to an opted-in record changes the wire format and deserves the same review as any other public API change.

Keep opaque types explicit in the first release. Their defining module can expose a decoder that calls a validating constructor. Deriving a decoder directly from the hidden fields could bypass that validation. Reject functions, scoped resources and native handles during derivation, with a diagnostic pointing to the offending field.

| Flint type | Default JSON representation |
| --- | --- |
| `Bool`, `String` | Boolean, string |
| `Int` | Integer token in Flint’s range, without conversion through `Float` |
| `Float` | Finite JSON number. Reject non-finite values on output and overflow on input. |
| `List(a)` | Array of elements using the codec for `a` |
| `Dict(String, a)` | Object with string keys and values using the codec for `a` |
| `Option(a)` | `None` becomes `null`. `Some(value)` uses the codec for `a`. |
| One constructor with named fields | Object keyed by field name |
| Constructors without payloads | String containing the constructor name |
| Multiple constructors with payloads | Tagged object with an explicit discriminator key and named payload fields |

Reject implicit `Option(Option(a))`: `None` and `Some(None)` would both encode as `null`. Require an explicit codec for positional payloads or any other unsupported shape. For a generic record such as `Page(a)`, derive a codec factory that takes the codecs its fields need. `Page(User)` can then use the same rules as `List(User)`.

```flint
@derive(json)
@json(tag: "type")
pub type Event {
  UserCreated(id: Int, name: String)
  UserDeleted(id: Int)
  Shutdown
}
```

`UserDeleted(42)` becomes `{"type":"UserDeleted","id":42}`. In this mixed type, `Shutdown` becomes `{"type":"Shutdown"}`. Reject unknown tags on input and reject a field that collides with the discriminator at compile time.

### Missing fields and explicit nulls have different meanings

```flint
@derive(json)
pub type Profile {
  Profile(
    @json(rename: "displayName") name: String,
    @json(default: False) active: Bool,
    @json(omit_none) avatar: Option(String),
  )
}
```

`{"displayName":"Ada"}` decodes to `Profile("Ada", False, None)`. Encoding that value includes `"active":false` and omits `avatar`. An explicit `"active":null` is an error: defaults apply only to absent keys. An absent optional field and an explicit `null` both produce `None`. Without `omit_none`, encode `None` as `null`.

Reject missing required fields, duplicate object keys and duplicate wire names after renaming. Ignore unknown fields by default so a server can add a response field. Offer `@json(deny_unknown_fields)` for strict inputs such as configuration files. Check defaults against field types at compile time. Defer bulk renaming and field-level custom codec syntax until explicit codecs cover real examples of both.

## Infer the type before selecting the codec

1. Resolve the actual `flint/json` declaration, including through import aliases. Give each use a fresh type variable and record its location and direction. A local function named `decode` has no special behaviour.
2. Run ordinary inference across the binding group. Arguments, return annotations, patterns and later uses can all constrain the type. Never inspect JSON text or search the set of derivable types to guess the answer.
3. Before generalization or fallback to `Nil`, reject any request that still contains an unknown or a generic type variable. Check unused definitions too. A concrete type without the requested direction gets a separate error.
4. Construct the typed codec from built-in rules and the owning declarations. Lower `json.decode(text)` to `json.decode_with(text, selected_decoder)` and do the same for encoding. A function reference such as `list.map(lines, json.decode)` needs a concrete unary function with the selected decoder bound.

For `List(User)`, the compiler composes the list decoder with the decoder generated for `User`. Reuse generated definitions by type and direction. Recursive types need references back to an existing definition rather than infinite expansion. Reject unsupported recursion at the declaration until both compilers can handle it.

The [Zig compiler](../src/specialize.zig) already inspects concrete types for structural equality. The [Flint compiler’s checker](../compiler/src/check.fl) and [specializer](../compiler/src/specialize.fl) separate inference from concrete substitution. Check codec availability before specialization loses the distinction between an unknown type and an intentional `Nil`. Keep generated calls subject to ordinary visibility, capture, ownership and worker-safety checks.

### An inference experiment exposes the fallback

This stand-in runs through today’s `flint core` without JSON support. Its error branch leaves the success type entirely up to the caller.

```flint
import flint/list

type User { User(id: Int) }
fn decode(text: String) -> Result(a, String) { Error(text) }
fn parse(text: String) -> Result(User, String) { decode(text) }
fn batch(lines: List(String)) -> List(Result(User, String)) { list.map(lines, decode) }

pub fn main() {
  let one: Result(User, _) = decode("one")
  echo one
  echo parse("two")
  echo batch(["three"])
  echo decode("unknown")
  Nil
}
```

The Zig compiler specialized the first three uses for `User` and the last for `Nil`. This checks inference only. For an implicit JSON request, the last call should instead report:

```text
Cannot infer what to decode from JSON.

  echo json.decode(text)
       ^^^^^^^^^^^^^^^^^

Give the result a type, for example:
  let user: Result(User, _) = json.decode(text)
Or pass a decoder to json.decode_with.
```

### Generic functions must state what they need

Reject this definition even if every current caller requests `User`:

```flint
pub fn parse_any(text: String) -> Result(a, json.DecodeError) {
  json.decode(text)
}
```

`a` promises the function works for any type. Ask the author to take `decoder: json.Decoder(a)` and call `json.decode_with(text, decoder)`. Apply the same rule to an inferred generic signature and to partially known types such as `List(a)`.

| Alternative | Benefit | Cost |
| --- | --- | --- |
| Wait for specialization | A generic `fetch(url)` can decode each caller’s result type. | A library can pass checking and fail only when a downstream caller instantiates it. |
| Infer and propagate requirements | Wrappers need no extra arguments. | Public signatures, higher-order calls and diagnostics need a constraint system. |
| Pass codecs explicitly in generic code | The signature states the requirement and the definition checks independently. | A generic caller passes an extra value. |

Start with explicit arguments. If HTTP clients repeatedly pass `json.decoder()`, revisit `needs json.Decoder(a)` alongside [Flint’s service proposal](../DESIGN.md#explicit-services). That proposal lets callers supply services. Automatically constructing one from a type would be a separate decision. Keep arbitrary implementation search, traits and runtime registries out of this feature.

## Keep bad input separate from bad declarations

Return structured errors for input failures. Syntax errors need a source position. Conversion errors need a path of keys and array indices, the expected type and the actual JSON kind. For example, decoding `[{"id":42,"name":"Ada"},{"id":"oops","name":"Jo"}]` as `List(User)` should report `$[1].id: expected Int, found String`. Callers should be able to inspect the path without parsing the message.

The [compiler’s JSON parser](../compiler/src/json.fl) preserves number spelling, but `get` collapses missing keys and explicit nulls, and `parse` returns `Nil` on failure. Detect duplicates before inserting into a dictionary. Evaluate [dynamic decoders](../src/dynamic/decode.fl) for field composition and error accumulation, preserving numeric precision and paths before converting to [Dynamic](../src/dynamic.fl). Keep the library independent of the compiler. An initial value tree can later give way to direct reading and writing without changing caller code.

## Check the same contract in both compilers

Extend the [bootstrap conformance tests](../tests/bootstrap.py) with the same fixtures for both implementations. Compare against literal JSON examples as well as round trips: a matching bug in the encoder and decoder can pass a round trip.

- Compare explicit and inferred conversions for nested records, generic containers, tagged variants and a function passed to `list.map`.
- Distinguish absent, `null`, malformed, duplicate and unknown fields. Check integer boundaries, non-finite output and a mismatch in the second array element.
- Reject ambiguous calls, generic wrappers with hidden requirements, missing directions, opaque types and conflicting field names. Accept an explicit validating decoder for an opaque type.
- Change a nested field’s wire name, remove a derive or change its direction. Compare clean and incremental builds, including editor diagnostics. Track the codec declaration and its dependencies even when the Flint type name stays the same.
- Confirm that importing a second explicit representation never changes an existing implicit call. Show the selected type and direction in editor hovers and navigate to the owning declaration.
