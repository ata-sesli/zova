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
since. To use the new file, accept it with `zova relocate-stores` (#930). That also
works if the process died while it unbound this store; the store is bound again then.
A copy that `zova salvage` makes of such a database can lack that store: it names the
store now, with the issue `store_unbind_unfinished`.

A call that is refused, fails or stops halfway leaves this check as it was. Before,
a `zova relocate-stores` that was refused because another database had bound the
given file switched it off: an older copy at the store's recorded path then opened
without an error and without the newest commits (#931).

## A store whose bind was interrupted

After a process died during a bind, replacing that store's file could make the
main database refuse to open with `CommitSetNeedsRepair`, although the store never
belonged to it, and the advice in the message did not work. The database now opens
(#934).

## An open handle after a store was exchanged

A handle could get `Busy` from every call, even from `resolvePrepared`, after
another one had unbound a store, bound a new one and prepared a transaction that
writes it. The handle now goes on, and can resolve the transaction (#932).

## A transaction prepared on a new store, with replication

With replication, a transaction could be prepared on a store that had just been
bound or split off. The first cut after that failed with `Busy`, and so did every
later cut and bootstrap export; the transaction could not be committed
(`PreparedMemberChanged`), and if it wrote only that store, not aborted either,
until the database was opened for writing again. Both now work at once (#936).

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

## A store on a disk that does not answer

A disk can fail every access and still be mounted. A store with its recorded path
on such a disk (#922):

- `zova relocate-stores` accepts the store's file at a new place if it is as the
  last clean close left it. Otherwise it fails with `CantOpen` and says to unmount
  the disk, after which it works as for a missing file. Before, it failed with a
  message that did not help, and in rare cases it could accept an older copy.
- `zova drop-lost-stores` fails with `CantOpen` and the same advice, and no longer
  says that the store's file is there.
- `zova salvage` leaves the store out and names it under `missing_stores`.

## An open no longer waits without end

An open waits while another process has the database or a store file to itself, for
example to recover it, to move a store or to switch replication. If that process
was stopped, the open waited forever. It now fails with `Busy` after its busy
timeout, but not before 10 seconds, and says why. The same holds for a bind and for
switching replication. A recovery by another process that takes longer also ends
so: an application that has to wait longer sets a longer busy timeout (#918).

## A write that lost its transaction in the middle (#883)

An `INSERT` into an R*Tree table, or one whose trigger writes such a table,
could go on after a disk error, or a lack of memory, had rolled back everything
under it. The rows it wrote after that were saved without the ones before, a
full-text table could be damaged by the next insert, and in a transaction the
earlier changes were gone while the write reported success or an ordinary
constraint error. Now none of its rows are saved, and it fails: usually with
`Conflict`, or with its own error. In a transaction, everything after it fails
with `Conflict` until `rollback()`.

## Queries beside a commit that failed (#877)

A commit over several files that failed on a disk error could leave its handle
reading one of the files with the rows that were undone, for as long as a query
was open on it. Now every query that was open on the handle ends with `Conflict`.
Until they are closed, new queries of that file, writes and `begin` fail with
`Conflict`, and copies with `Busy`. The other handles always read what was
saved.

## After a commit that failed on a disk error (#874, #906, #892)

- The next write on the handle works at once if the disk failed while SQLite
  started a WAL file anew. Before, it could fail with `Busy` or `Conflict` until
  every open query was closed (#874).
- If a checkpoint could not empty a WAL file and another process then died in a
  commit, the database could not be written until every handle had been closed.
  Now it goes on (#874).
- An SQL function that a `SELECT` calls can write again after a commit has failed
  or its process died. Before, it got `Busy` each time (#906).
- Closing a handle whose commit failed undoes that commit in the files, as
  `rollback()` does. Before, it could be there after the next open (#892).

## Releasing the outermost savepoint in memory (#880)

In an in-memory database, a `RELEASE` of the savepoint that began the
transaction could run out of memory or be interrupted, and lose every row while
the transaction stayed open: a later `commit()` reported success although
nothing was saved. The transaction is over then, as in database files and as
`docs/concurrency.md` says, and that `commit()` fails because no transaction is
open.

## Full-text rows after another call failed (#869)

A write, a savepoint or a release that ran out of memory, was interrupted or
failed on a disk error could damage a full-text index: the terms of an earlier
insert in the same transaction, which had succeeded, were gone, and the commit
saved the rows without them. The earlier insert now stays whole. If that is not
possible, the whole transaction is lost, and everything after it fails with
`Conflict` until `rollback()`.

Known limit, new with SQLite 3.55.0: after a full-text write that ran out of
memory in the tokenizer, further writes to that table on the same handle can fail
with "fts5 tokenizer error" until a `rollback()`. They save nothing.

## `TEMP` tables of a prepare that failed (#881)

If `prepareTransaction` failed on a disk error, what the transaction had written
to `TEMP` tables could stay, while everything else was undone. Now it is undone
too. A prepare whose `TEMP` rows cannot be written, for example on a full disk,
fails before it promises anything.

## Databases that keep their text in UTF-16 (#912)

Zova makes such a database only from an SQLite file of that kind
(`convertSqliteToZova`). SQLite needs memory to read a text there.

- With low memory, an open could call a healthy file `NotZovaDatabase`,
  `UnsupportedZovaVersion` or `CommitSetNeedsRepair`. It now
  fails with an error that says nothing about the file, usually `NoMemory`.
- A query, or a write with `RETURNING`, that ran out of memory while a text was
  read gave an empty text. Its step now fails with `NoMemory`.
- Binding a store file to such a database, or splitting one off, is not possible.
  The error now says so and names the encoding.
