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

## A refused open keeps every commit

An open after a crash could drop acknowledged commits from the main database's WAL
and then be refused, because the file at a store's path was not the store. With the
store's own file back, those commits were gone. An open now looks at the whole set
first and changes a file only if the set opens (#930).

After a crash, an open also refuses a store file that another file replaced since
its bind or since a relocation: `CommitSetNeedsRepair`, with the message that the
file was changed or replaced outside Zova. Before, such an open could succeed
without the commits, or without the store, if the store had not been checkpointed
since. To use the new file, accept it with `zova relocate-stores` (#930).

## A store that another database bound

- If a store's file was moved without its `-cwal-own` file, another database can
  bind it. The first database now says so, in an open and in
  `zova relocate-stores`, and names the other database if its record is beside the
  store. The relocation fails with `MemberOwned` then, not with
  `BoundStoreInvalid`, and leaves the record as it was: before, a second open or
  relocation blamed a file copy, or nothing (#923).
- `zova salvage` copies the rest of such a database also when the store's file is
  a copy from before its last bind, and names the store as left out.
- The advice for moving a store file names the `-cwal-own` file too.
