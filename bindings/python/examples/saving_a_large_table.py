"""Save a large table with its indexes built at the end: docs/saving-a-large-table.md."""

import time
from pathlib import Path
from tempfile import TemporaryDirectory

import zova

CATEGORIES = ["books", "toys", "garden"]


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


def cheapest(db, category):
    """Read the row and the table in one transaction."""
    db.begin()
    try:
        table = column(db, "select table_name from current_tables where kind = 'products'")[0]
        return column(
            db,
            f"select name from object_store_catalog.{table}"
            f" where category = '{category}' order by price limit 3",
        )
    finally:
        db.rollback()


def main() -> None:
    with TemporaryDirectory() as tmp:
        store = str(Path(tmp) / "catalog.zova")
        zova.create_store("object", store)
        with zova.Database.create(str(Path(tmp) / "shop.zova")) as db:
            db.bind_store("object", store, name="catalog")
            db.exec("create table current_tables(kind text primary key, table_name text not null)")
            for save in (1, 2, 3):
                rows = [(CATEGORIES[n % 3], f"product {n}", 100 + n * save) for n in range(20_000)]
                save_products(db, rows)
                print(cheapest(db, "toys"))


if __name__ == "__main__":
    main()
