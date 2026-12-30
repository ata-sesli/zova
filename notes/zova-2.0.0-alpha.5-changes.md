# Changes for the 2.0.0-alpha.5 release text

Each change adds its own part here. The release text is made from this file.

## A store without a readable owner record

A power loss can damage the `-cwal-own` file beside a store. A database whose
list shows an older bind of the store than the store itself does no longer takes
it then: the open leaves the store alone, as with a readable record (#917).

## Outcomes of prepared transactions

- Unbinding a store no longer loses the outcomes of the prepared transactions
  that wrote it. `preparedOutcome` and a repeated `resolvePrepared` still answer,
  and the ids stay used (#928).
- Binding a store no longer brings another database's outcomes along. Before, one
  with the same id could decide a transaction that was still prepared (#927).
- Stores that an earlier alpha bound or unbound: see "Coordinator contract" in
  `docs/concurrency.md`.
