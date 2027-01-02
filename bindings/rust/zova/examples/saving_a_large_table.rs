//! Save a large table with its indexes built at the end: docs/saving-a-large-table.md.

use std::time::Duration;
use zova::{create_store, CheckpointMode, Database, Result, Status, Step, StoreRole};

const CATEGORIES: [&str; 3] = ["books", "toys", "garden"];

struct Row {
    category: &'static str,
    name: String,
    price: i64,
}

/// Run `work` again while another handle is in the way.
fn repeat(mut work: impl FnMut() -> Result<()>) -> Result<()> {
    let mut attempt = 1;
    loop {
        match work() {
            Err(error)
                if attempt < 100
                    && matches!(error.status(), Some(Status::Conflict | Status::Busy)) =>
            {
                attempt += 1;
                std::thread::sleep(Duration::from_millis(10));
            }
            result => return result,
        }
    }
}

fn column(db: &mut Database, sql: &str) -> Result<Vec<String>> {
    let mut statement = db.prepare(sql)?;
    let mut values = Vec::new();
    while statement.step()? == Step::Row {
        values.push(statement.column_text(0)?.unwrap_or_default());
    }
    Ok(values)
}

fn insert_rows(db: &mut Database, table: &str, rows: &[Row]) -> Result<()> {
    let mut insert = db.prepare(&format!(
        "insert into object_store_catalog.{table} values (?1, ?2, ?3)"
    ))?;
    for row in rows {
        insert.bind_text(1, row.category)?;
        insert.bind_text(2, &row.name)?;
        insert.bind_i64(3, row.price)?;
        insert.step()?;
        insert.reset()?;
    }
    Ok(())
}

fn insert_slice(db: &mut Database, table: &str, rows: &[Row]) -> Result<()> {
    db.begin()?;
    let result = insert_rows(db, table, rows).and_then(|()| db.commit());
    if result.is_err() {
        let _ = db.rollback();
    }
    result
}

fn save_products(db: &mut Database, rows: &[Row], slice_rows: usize) -> Result<()> {
    let current = column(
        db,
        "select table_name from current_tables where kind = 'products'",
    )?
    .pop();
    for old in column(
        db,
        "select name from object_store_catalog.sqlite_schema
         where type = 'table' and name glob 'products_[0-9]*'",
    )? {
        if Some(&old) != current.as_ref() {
            repeat(|| db.exec(&format!("drop table object_store_catalog.{old}")))?;
        }
    }

    let last = current
        .as_deref()
        .and_then(|name| name.strip_prefix("products_")?.parse::<u64>().ok());
    let table = format!("products_{}", last.unwrap_or(0) + 1);
    repeat(|| {
        db.exec(&format!(
            "create table object_store_catalog.{table}(category text, name text, price int)"
        ))
    })?;
    for slice in rows.chunks(slice_rows) {
        repeat(|| insert_slice(db, &table, slice))?;
    }
    for name in ["category", "price"] {
        repeat(|| {
            db.exec(&format!(
                "create index object_store_catalog.{table}_{name} on {table}({name})"
            ))
        })?;
    }
    db.checkpoint(CheckpointMode::Truncate)?;
    repeat(|| {
        db.exec(&format!(
            "insert or replace into current_tables values ('products', '{table}')"
        ))
    })
}

/// Read the row and the table in one transaction.
fn cheapest(db: &mut Database, category: &str) -> Result<Vec<String>> {
    db.begin()?;
    let names = column(
        db,
        "select table_name from current_tables where kind = 'products'",
    )
    .and_then(|tables| {
        column(
            db,
            &format!(
                "select name from object_store_catalog.{} where category = '{category}' order by price limit 3",
                tables[0]
            ),
        )
    });
    db.rollback()?;
    names
}

fn main() -> Result<()> {
    let directory = std::env::temp_dir().join(format!(
        "zova-rust-saving-a-large-table-{}",
        std::process::id()
    ));
    std::fs::create_dir_all(&directory).expect("create the example's directory");
    let store = directory.join("catalog.zova");
    create_store(StoreRole::Object, &store)?;

    let mut db = Database::create(directory.join("shop.zova"))?;
    db.bind_named_store(StoreRole::Object, "catalog", &store)?;
    db.exec("create table current_tables(kind text primary key, table_name text not null)")?;
    for save in 1..=3 {
        let rows: Vec<Row> = (0..20_000_i64)
            .map(|n| Row {
                category: CATEGORIES[n as usize % 3],
                name: format!("product {n}"),
                price: 100 + n * save,
            })
            .collect();
        save_products(&mut db, &rows, 5000)?;
        println!("{:?}", cheapest(&mut db, "toys")?);
    }

    drop(db);
    let _ = std::fs::remove_dir_all(directory);
    Ok(())
}
