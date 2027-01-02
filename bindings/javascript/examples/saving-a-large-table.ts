// Save a large table with its indexes built at the end: docs/saving-a-large-table.md.
import { createStore, Database, Step, ZovaError } from "zova-js";

type Row = { category: string; name: string; price: bigint };

const categories = ["books", "toys", "garden"];

/** Run `work` again while another handle is in the way. */
function repeat(work: () => void, attempts = 100): void {
  for (let attempt = 1; ; attempt++) {
    try {
      return work();
    } catch (error) {
      const again = error instanceof ZovaError && ["ZOVA_CONFLICT", "ZOVA_BUSY"].includes(error.code);
      if (!again || attempt === attempts) {
        throw error;
      }
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10);
    }
  }
}

function column(db: Database, sql: string): string[] {
  const statement = db.prepare(sql);
  try {
    const values: string[] = [];
    while (statement.step() === Step.Row) {
      values.push(statement.columnText(0) ?? "");
    }
    return values;
  } finally {
    statement.close();
  }
}

function insertSlice(db: Database, table: string, rows: Row[]): void {
  db.begin();
  try {
    const insert = db.prepare(`insert into object_store_catalog.${table} values (?1, ?2, ?3)`);
    try {
      for (const row of rows) {
        insert.bindText(1, row.category);
        insert.bindText(2, row.name);
        insert.bindInteger(3, row.price);
        insert.step();
        insert.reset();
      }
    } finally {
      insert.close();
    }
    db.commit();
  } catch (error) {
    db.rollback();
    throw error;
  }
}

function saveProducts(db: Database, rows: Row[], sliceRows = 5000): void {
  const current = column(db, "select table_name from current_tables where kind = 'products'")[0];
  const saved = column(
    db,
    "select name from object_store_catalog.sqlite_schema where type = 'table' and name glob 'products_[0-9]*'",
  );
  for (const old of saved.filter((name) => name !== current)) {
    repeat(() => db.exec(`drop table object_store_catalog.${old}`));
  }

  const number = current === undefined ? 1 : Number(current.slice("products_".length)) + 1;
  const table = `products_${number}`;
  repeat(() => db.exec(`create table object_store_catalog.${table}(category text, name text, price int)`));
  for (let start = 0; start < rows.length; start += sliceRows) {
    repeat(() => insertSlice(db, table, rows.slice(start, start + sliceRows)));
  }
  for (const name of ["category", "price"]) {
    repeat(() => db.exec(`create index object_store_catalog.${table}_${name} on ${table}(${name})`));
  }
  db.checkpoint("truncate");
  repeat(() => db.exec(`insert or replace into current_tables values ('products', '${table}')`));
}

/** Read the row and the table in one transaction. */
function cheapest(db: Database, category: string): string[] {
  db.begin();
  try {
    const [table] = column(db, "select table_name from current_tables where kind = 'products'");
    return column(db, `select name from object_store_catalog.${table} where category = '${category}' order by price limit 3`);
  } finally {
    db.rollback();
  }
}

createStore("object", "catalog-example.zova");
const db = Database.create("shop-example.zova");
db.bindStore("object", "catalog-example.zova", "catalog");
db.exec("create table current_tables(kind text primary key, table_name text not null)");
for (const save of [1, 2, 3]) {
  const rows = Array.from({ length: 20_000 }, (_, n) => ({
    category: categories[n % 3],
    name: `product ${n}`,
    price: BigInt(100 + n * save),
  }));
  saveProducts(db, rows);
  console.log(cheapest(db, "toys").join(", "));
}
db.close();
