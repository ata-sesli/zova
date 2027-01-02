# Saving a large table

Use the steps on this page when a whole new set of rows replaces the old one and
the table has indexes, such as a list of products that is replaced every night.
An index that is built after the rows is sorted once and written in order, so
saving is faster and writes less than into a table that has its indexes already.

Do not use them to add or change a few rows: ordinary inserts and updates are
simpler and faster there. There is no exact number of rows from which the steps
pay. Only 336,000 rows with two indexes were measured, on one computer.

The steps are ordinary SQL and work in every native binding.

## The steps

Each save goes into a table of its own. One row in a small table of the
application names the current one.

1. Read that row, and drop every other table of this kind: the one before the
   current one, and what a save that did not finish left behind.
2. Create the new table, without its indexes.
3. Insert the rows in slices, each in one short transaction. After `Conflict` or
   `Busy`, roll back and insert the slice again.
4. Create each index, in a transaction of its own.
5. Call a `truncate` checkpoint.
6. Update the row. From here on, readers use the new table.

In Python, with an object store that is bound under the name `catalog`, so its SQL
schema is `object_store_catalog` ([names](named-stores.md#sql)):

```python
def repeat(work, attempts=100):
    """Run `work` again while another handle is in the way."""
    for attempt in range(attempts):
        try:
            return work()
        except zova.ZovaError as error:
            if error.status_name not in ("ZOVA_CONFLICT", "ZOVA_BUSY") or attempt + 1 == attempts:
                raise
            time.sleep(0.01)


def column(db, sql):
    with db.prepare(sql) as statement:
        values = []
        while statement.step() == zova.Step.ROW:
            values.append(statement.column_text(0))
        return values


def insert_slice(db, table, rows):
    db.begin()
    try:
        with db.prepare(f"insert into object_store_catalog.{table} values (?1, ?2, ?3)") as insert:
            for category, name, price in rows:
                insert.bind_text(1, category)
                insert.bind_text(2, name)
                insert.bind_int(3, price)
                insert.step()
                insert.reset()
        db.commit()
    except BaseException:
        db.rollback()
        raise


def save_products(db, rows, slice_rows=5000):
    current = column(db, "select table_name from current_tables where kind = 'products'")
    for table in column(
        db,
        "select name from object_store_catalog.sqlite_schema"
        " where type = 'table' and name glob 'products_[0-9]*'",
    ):
        if table not in current:
            repeat(lambda: db.exec(f"drop table object_store_catalog.{table}"))

    number = int(current[0].removeprefix("products_")) + 1 if current else 1
    table = f"products_{number}"
    repeat(lambda: db.exec(f"create table object_store_catalog.{table}(category text, name text, price int)"))
    for start in range(0, len(rows), slice_rows):
        repeat(lambda: insert_slice(db, table, rows[start : start + slice_rows]))
    for name in ("category", "price"):
        repeat(lambda: db.exec(f"create index object_store_catalog.{table}_{name} on {table}({name})"))
    db.checkpoint("truncate")
    repeat(lambda: db.exec(f"insert or replace into current_tables values ('products', '{table}')"))
```

The complete program, with a reader, is in each language's examples:
[C](../examples/saving_a_large_table.c),
[Python](../bindings/python/examples/saving_a_large_table.py),
[JavaScript](../bindings/javascript/examples/saving-a-large-table.ts),
[Go](../bindings/go/examples/saving_a_large_table/main.go) and
[Rust](../bindings/rust/zova/examples/saving_a_large_table.rs).

## What to know before you use it

- **Disk space for two tables.** The old table stays until the next save, so
  readers can finish with it. Dropping it is quick (about 0.13 s for 336,000 rows
  with two indexes) and does not make the file smaller; the next save uses the
  space again. `zova reclaim` gives free space back.
- **Writes to the same file wait.** While a slice is saved or an index is built,
  every other write to that file waits, up to its busy timeout. Building an index
  takes the longest: 0.7 to 0.8 s each for 336,000 rows, and longer on a busy
  disk. Writes to other files of the set go on, except
  transactions begun with `beginImmediate`, which take every file. Readers never
  wait. So put the table into a store, not into the main file, and into a store
  of its own if other writes to the store can't wait that long.
- **Other transactions can fail with `Conflict`.** When a table or an index is
  created or dropped in any file of the set, a writing transaction that another
  handle has open with `begin` fails with `Conflict` and has to be
  [run again](concurrency.md#running-a-transaction-again). A save does this once
  for the table, once for each index and once for each table it drops. Transactions
  that only read, those begun with `beginImmediate` and single statements are not
  affected. The slices of the save can be refused too, often once each if another
  handle keeps writing to the same store; that is why the code repeats them.
- **One save at a time.** Zova doesn't stop two saves of the same table from
  running at once, and the second would drop the table of the first. Make sure in
  the application that only one runs.
- **Call the checkpoint.** An index goes through the `-wal` file as a whole, also
  when it is larger than the 32 MiB at which Zova
  [empties that file](concurrency.md#operating-notes-for-wal). Without the
  checkpoint, the next write to any file of the set copies it and takes that much
  longer. The checkpoint covers every file of the set. Another handle that reads or
  copies at that moment can keep it from finishing; the result then says `busy`,
  and a later write does the rest.
- **Bind the store under a name other than `default`.** A set whose stores are all
  named `default` is copied into one file, and `backup` and `compact` then refuse
  a store that holds a table of yours, with `Misuse`. A set with any other
  store name is copied with its store files. So is every set with the
  [store-files option](storage-compatibility.md#copying-a-bound-set). A restore
  into memory refuses such a set in both cases.
- **The kind of the store matters for Zova's own calls.** Once a store of a kind is
  bound, [calls that name no store](named-stores.md#where-data-lives) don't use
  the main file for that kind any more. Choose a kind that the application does
  not keep in the main file.

## Reading

Read the row and the table in one transaction. Otherwise a later save can drop
the table between the two. Inside the transaction, the table stays readable even
when a save drops it. Before the last step, no reader that goes through the
row sees the new table; after it, the table is complete.

## After a crash

Each slice and each index is saved completely or not at all. If a save ends
early, for any reason, the row still names the old table, and readers
go on with it. What is left is one table that nothing names, perhaps without all
its rows or indexes. The first step of the next save drops it. A backup taken
in between contains it too.

## What belongs to the table

- **PRIMARY KEY and UNIQUE in `create table`** are checked and written with every
  row, so they don't gain from this. Rows in the order of the key
  cost the least. With `create unique index` after the rows, a duplicate is found
  only then: the index fails with `Constraint`, and the old table stays current.
- **Foreign keys** of the new table are checked as always. Don't save a table in
  this way if another table refers to it: a foreign key names one table and does
  not follow the row.
- **Triggers** belong to one table. Create them on the new one after the rows;
  earlier, they fire for every row.
- **Full-text tables** are tables of their own and can be filled in slices in
  the same way.
- **Change tracking** covers only tables in the main file and follows one table. A
  new table starts untracked, so consumers don't see the save. Use ordinary writes
  for a tracked table.
- **Replication** ships the save like any other commits. An index arrives as one
  commit.
- **Memory.** While SQLite sorts an index, it uses as much memory as the cache of
  the main file may have, also for a table in a store, and temporary files beyond
  that. `PRAGMA main.cache_size = -65536` allows 64 MiB on this handle.

## Other ways

- **[Online index builds](online-index.md)** are for a table that stays in use
  while it gets a new index, and only for tables in the main file.
- **A fresh build** loads the first data of a new database in one
  transaction. It is refused once the database holds objects, vectors or graphs.
- **Renaming** the new table to a fixed name also works, but the old
  one must be dropped in the same transaction, which makes the switch longer, and
  indexes keep the names they were created with.
