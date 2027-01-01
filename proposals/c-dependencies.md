# C dependencies in `flint.toml`

**Proposal.** Extend Flint’s existing C imports in three independently useful phases. Each `[c.name]` describes one C interface. Flint selects one recipe for that interface, compiles its sources and links the result. The Flint caller always writes `import c/name`.

| Phase | What becomes possible | Release check |
| --- | --- | --- |
| 1. Local sources | Move C definitions out of headers. | Run Arrowhead with a separate `transport.c`. |
| 2. Installed libraries | Discover compiler and linker arguments with `pkg-config`. | Build SQLite and a libcurl wrapper with Gentoo’s toolchain settings. |
| 3. Replaceable bundles | Choose installed or bundled code without changing imports. | Delete `vendor/` and build against installed SQLite without editing the project. |

Today Flint supports `headers` and `link`. Keep those manifests working without new discovery tools, including the [directory example](../examples/directory/flint.toml). The new fields and commands below are proposed. Implement each phase only when its release check can run.

## Phase 1: Compile local C sources

Arrowhead currently defines its socket functions and buffer state in `transport.h`. Leave the declarations there and put the definitions in one translation unit:

```toml
name = "arrowhead"

[c.transport]
headers = ["native/transport.h"]
sources = ["native/transport.c"]
```

Keep `headers` mandatory and non-empty. Omit `sources` for existing header-only code. A module with several files can use multiline arrays, comments and a trailing comma:

```toml
[c.codec]
headers = ["codec.h"]
include_dirs = ["native/include"]
defines = ["CODEC_WIDE=1"]
sources = [
    "native/encode.c",
    "native/decode.c", # Shares the same header configuration.
]
```

- `sources` lists explicit `.c` files. Resolve them and `include_dirs` relative to the manifest, never the compiler’s staging directory. Reject absolute paths, parent traversal, paths that escape the project through symlinks and duplicate active source files. No globbing.
- `include_dirs` supplies ordered `-I` arguments. `defines` supplies `NAME` or `NAME=value` as individual `-D` arguments. Require C identifiers and reject duplicate names. Both fields apply to the module’s header import, adapters and source files. They never affect another section. Put implementation-only macros in the C source.
- `link` retains its existing meaning: ordered bare library names. Place objects before libraries. Preserve manifest order and repeated link arguments.

### Use the same recipe wherever Flint reads C

1. Extend the [Zig parser](../src/project.zig) and [self-hosted parser](../compiler/src/resolve.fl) with shared syntax fixtures. Keep the current string syntax and diagnostics for unknown or duplicate keys. Parsing, formatting and cleaning never inspect C files or run external tools. Test the same C imports with `flint` and [front](../compiler/src/cimport.fl).
2. In [compiler.zig](../src/compiler.zig), resolve each declared section into its name, location, headers, sources, compile arguments and link arguments. Keep toolchain settings separate. Preserve the existing order of declared modules. There are no edges between modules.
3. Give [cimport.zig](../src/cimport.zig) and [foreign.zig](../src/foreign.zig) the same effective target, C dialect, header search order, definitions and header preamble. Apply the owning recipe to generated adapters and SQLite wrappers. The former built-in lookup owner has been replaced by the generic [native-owner runtime](../src/native_owner.c); the lookup example declares its SQLite [connection fixture](../examples/lookup/c/connection.c) through its own [manifest](../examples/lookup/flint.toml). Keep unrelated runtime objects unchanged. `check` verifies source paths and imports declarations without compiling implementations or linking. Editor navigation and watch use the same resolution rules.
4. Compile each C file separately in the private stage with a unique object name, even for files with the same basename. Link those objects into the executable. Start with serial compilation on native GNU/Linux. Preserve existing `--lib` and ARM64 musl builds for legacy manifests. Reject new recipes in those modes before discovery until their export and target rules are defined.

### Keep watch and publication correct

Recompile selected C units on each build. Reuse existing declaration results only when the public header transcript and effective compile settings match. A `.c` body edit alone must not invalidate declarations. Bypass editor and link shortcuts that cannot account for the new inputs.

Extend the slow watch poll and pre-publication checks to cover selected sources, transitive headers and changes in header search results, including newly appearing headers. On input drift, discard the stage and use the existing retry path. Preserve output locking, rollback and `run`’s pinned executable. A failed C build must leave the last successful executable intact.

**Release check:** run Arrowhead’s wire tests and compare benchmark checksums before and after the split in development and release builds. Also test same-basename files, a macro-dependent prototype, conflicting macros in unrelated modules, a source-only watch edit and a failed rebuild. Keep existing header-only examples working and add no compiler probes to projects without C dependencies.

## Phase 2: Consume installed libraries

Use an installed library directly or let a local wrapper own its dependency. For example, a C wrapper can handle libcurl’s pointers and variadic calls while exposing only scalar functions to Flint.

```toml
[c.sqlite]
headers = ["sqlite3.h"]
pkg_config = "sqlite3"
min_version = "3.35.0"

[c.http]
headers = ["native/http.h"]
sources = ["native/http.c"]
pkg_config = "libcurl"
```

`pkg_config` names one installed module. `min_version` requires that field. Use the selected tool’s `--atleast-version` check when requested, then query `--cflags` and `--libs` separately. Empty output can be valid. Apply compile arguments only to the owning recipe. Append explicit `link` entries after that module’s link arguments. Preserve order and repetitions. Never guess a library directory, add an RPATH or request static dependencies implicitly.

Resolve project wrapper headers explicitly. For installed headers use the same angle includes in the import probe and adapter, without an implicit `-I.`. Otherwise a project-root `sqlite3.h` could override the installed header. Keep legacy header lookup unchanged. The original proposal called for replacing the built-in `flint/lookup` module’s literal `link = ["sqlite3"]` requirement while retaining its SQLite thread-safety check. Lookup is now an [example module](../examples/lookup/src/lookup.fl), with SQLite selected by `pkg_config = "sqlite3"` in its [manifest](../examples/lookup/flint.toml), not a SQLite-specific runtime owner. For source or installed providers, keep declaration checks and final symbol resolution, and validate required SQLite threading behaviour at the [connection binding](../examples/lookup/c/connection.c).

### Respect the build environment within Flint’s supported ABI

Read these settings once per invocation or session. Retain current driver defaults when unset.

| Input | Contract |
| --- | --- |
| `CLANG` | Select the Clang-compatible driver for C imports, C compilation and release LLVM compilation. Keep C-only arguments out of the LLVM invocation. |
| `CC` | Select the native executable link driver. Clang still extracts declarations. |
| `CPPFLAGS`, `CFLAGS` | Apply supported flags to all native C passes, including preprocessing. They cannot rebuild embedded runtime objects. |
| `LDFLAGS` | Pass to the final native executable link. Preserve compatible choices such as `-fuse-ld=mold`. |
| `PKG_CONFIG` | Select the discovery command. Respect `PKG_CONFIG_PATH`, `PKG_CONFIG_LIBDIR` and `PKG_CONFIG_SYSROOT_DIR`. |

Split quoted arguments and escapes without invoking a shell or evaluating substitutions. Reject malformed input and tool-control overrides. Accept ordinary include, macro, library path, library and threading arguments from installed metadata. Pass `-pthread` to compilation and linking. Diagnose unsupported metadata flags with the module and offending argument. Never execute response files or load plugins from metadata.

Keep [Flint’s existing ABI assumptions](../src/target.zig). Reject conflicting target, width, signedness and output-mode options, such as `-m32` on LP64. When overrides can affect declaration interpretation, check the effective Clang target, integer and pointer widths and plain `char` signedness against the importer before caching declarations. Do not infer cross-compilation support from a tool name or search path.

`--verbose` shows the selected tools, module versions and ordered commands. Report discovery failures at the manifest field. Refresh discovery results on the slow watch poll and before publication so a changed `.pc` file cannot leave stale flags in use.

**Release check:** build against installed SQLite and libcurl with Gentoo’s supported compiler and linker flags. Also exercise an installation prefix containing spaces, a conflicting root header, a missing or old module, incompatible ABI flags and a change to `.pc` output alone. Verify the executable uses the expected library and that `check`, editor navigation and `watch` see the same declarations.

## Phase 3: Let distributions replace bundled code

The parent describes the installed library. A `[c.name.bundled]` child provides an alternative using files already present in the project. Installed libraries are the default unless the project explicitly chooses otherwise:

```toml
name = "example"

[c.sqlite]
headers = ["sqlite3.h"]
pkg_config = "sqlite3"
min_version = "3.35.0"
provider = "bundled"

[c.sqlite.bundled]
sources = ["vendor/sqlite/sqlite3.c"]
include_dirs = ["vendor/sqlite"]
defines = ["SQLITE_THREADSAFE=1"]
link = ["m", "pthread", "dl"]
```

Only the module name and `headers` are common. The child replaces the full recipe. It accepts `sources`, `include_dirs`, `defines` and `link`, and requires sources or an include directory for a header-only bundle. Keep `sources` and project `include_dirs` off the system side of a replaceable module. A system header-only library needs no link name or `.pc` file. The version floor above applies only to installed SQLite. The bundled files and auxiliary libraries are the project’s responsibility.

Validate both recipes’ syntax, then select one **before** resolving paths or invoking tools. Never inspect the inactive recipe’s files or merge its flags. Apply these rules consistently to `build`, `run`, `check` and `watch`:

1. `--system-libs` forces every replaceable module to use its installed recipe. Reject a conflicting bundled override. Leave fixed project code alone.
2. Otherwise `--c-provider sqlite=system` or `--c-provider sqlite=bundled` overrides that module’s default. Reject repeated names, unknown names and overrides for fixed modules.
3. Otherwise use the manifest’s `provider`, defaulting to `system`. Reject `provider` without a bundled child. Never fall back after a failed lookup, compile or link.

Show the selected provider and reason in `--verbose`. Reject explicit contradictions such as selecting bundled SQLite while another section requests the same installed `pkg_config` module. The linker still owns library search. `--system-libs` cannot identify copied code in fixed sources, prevent environment overrides or guarantee dynamic linkage.

### Gentoo example

This native ebuild fragment assumes the package also declares Flint and Clang as build tools. Portage supplies the dependencies and installs the result. Flint never fetches sources or runs a package manager.

```bash
inherit toolchain-funcs

BDEPEND="virtual/pkgconfig"
RDEPEND=">=dev-db/sqlite-3.35.0:3"
DEPEND="${RDEPEND}"

src_compile() {
    tc-export PKG_CONFIG CC
    flint build --release --system-libs || die
}

src_install() {
    dobin build/example
}
```

Keep [build tools and host libraries](https://devmanual.gentoo.org/general-concepts/dependencies/) distinct. Portage owns slots, USE flags, patches and installation paths. A version check cannot establish whether SQLite supports threading or curl supports a particular TLS backend. Declare feature requirements in the ebuild where possible and check required behaviour in the application. See Gentoo’s [bundling guidance](https://devmanual.gentoo.org/general-concepts/bundled-deps/) and [pkg-config guidance](https://devmanual.gentoo.org/ebuild-writing/common-mistakes/).

**Release check:** build and run the same SQLite application with bundled sources and a failing `PKG_CONFIG` wrapper. Delete `vendor/`, force `--system-libs` and run again without editing the manifest or Flint code. Check the system fixture’s ELF `DT_NEEDED` entry and a result that distinguishes the two implementations. Restore the bundle, remove the installed fixture and verify that forcing system mode fails. Exercise both raw imports and Flint’s SQLite wrappers.

## Future work needs a concrete use case

- Add `depends`, public versus private definitions or headerless modules only when a wrapper cannot own its dependency in one recipe.
- Measure clean builds, repeat builds and single-file edits with Arrowhead and bundled SQLite before adding per-object caching or parallel compilation.
- Address exported symbols, static consumers and generated `.pc` metadata in a separate library distribution proposal. Extend cross-compilation only with a matching runtime, sysroot and toolchain.
- Revisit programmable builds if a project needs generated inputs or multiple dependent targets. Keep package fetching and installation outside Flint.
