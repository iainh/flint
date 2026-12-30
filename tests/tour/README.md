# Offline language tour

These 63 fixtures are adapted from the [Gleam language tour](https://github.com/gleam-lang/language-tour/tree/c033cc1fd8dbcad321e94011fa8faf5346fb5395/src/content), distributed under [Apache 2.0](../../LICENSE). Number the `chapter*/lesson*/code.gleam` files in sorted path order. Each `.fl` file uses `flint/` instead of `gleam/` imports. Lesson 16 also drops a trailing space in a comment. Keep line numbers and signatures intact.

`expected.json` records Gleam 1.20.0 JavaScript results with `gleam_stdlib` 1.3.2. To refresh a lesson, export its original `lesson` module with `gleam export package-interface` and use the return type in a separate Flint caller. Qualify local types with `lesson.` and instantiate unconstrained variables at `Int`. Compare with a Gleam caller that imports `lesson` on line 1 and runs `echo lesson.main()` on line 3. The [runner](../gleam.py) shows the library clients for 27 and 46. Lesson 14 compares the tree’s text instead of its opaque representation.

Strip terminal colours and change diagnostic file extensions to `.fl`. Keep the final `src/main.fl:3` echo: it checks the result separately from the lesson’s own output. For intentional exceptions, preserve preceding output and translate the failure kind, line and message to Flint’s native diagnostic and exit status 70. Never regenerate expected values from Flint itself.

Lesson 60 keeps its reference runtime outcome, but `proof` requires Flint to diagnose the same assertion at check time. The runner counts this separately from execution and foreign declarations. Lesson 59 still tests an assertion failure at runtime.

The six random lessons have finite sets of valid traces. Lessons 29, 30, 32, 36, 37 and 48 have 5, 5, 11, 4, 10 and 8 possible traces respectively. Each run must match a complete trace, so a valid draw paired with the wrong branch fails. The test does not require a particular distribution. Only lesson 53 ignores dictionary entry order.
