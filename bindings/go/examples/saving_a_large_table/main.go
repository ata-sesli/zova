// Save a large table with its indexes built at the end: docs/saving-a-large-table.md.
package main

import (
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	zova "github.com/ata-sesli/zova/bindings/go/v2"
)

type row struct {
	category, name string
	price          int64
}

var categories = []string{"books", "toys", "garden"}

// repeat runs work again while another handle is in the way.
func repeat(work func() error) error {
	for attempt := 1; ; attempt++ {
		err := work()
		var failed *zova.Error
		again := errors.As(err, &failed) &&
			(failed.Status == zova.StatusConflict || failed.Status == zova.StatusBusy)
		if !again || attempt == 100 {
			return err
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func exec(db *zova.DB, sql string) error {
	return repeat(func() error { return db.Exec(sql) })
}

func column(db *zova.DB, sql string) ([]string, error) {
	statement, err := db.Prepare(sql)
	if err != nil {
		return nil, err
	}
	defer statement.Close()
	var values []string
	for {
		step, err := statement.Step()
		if err != nil {
			return nil, err
		}
		if step != zova.StepRow {
			return values, nil
		}
		value, _, err := statement.ColumnText(0)
		if err != nil {
			return nil, err
		}
		values = append(values, value)
	}
}

func insertRows(db *zova.DB, table string, rows []row) error {
	insert, err := db.Prepare("insert into object_store_catalog." + table + " values (?1, ?2, ?3)")
	if err != nil {
		return err
	}
	defer insert.Close()
	for _, r := range rows {
		if err := insert.BindText(1, r.category); err != nil {
			return err
		}
		if err := insert.BindText(2, r.name); err != nil {
			return err
		}
		if err := insert.BindInt64(3, r.price); err != nil {
			return err
		}
		if _, err := insert.Step(); err != nil {
			return err
		}
		if err := insert.Reset(); err != nil {
			return err
		}
	}
	return nil
}

func insertSlice(db *zova.DB, table string, rows []row) error {
	if err := db.Begin(); err != nil {
		return err
	}
	err := insertRows(db, table, rows)
	if err == nil {
		err = db.Commit()
	}
	if err != nil {
		_ = db.Rollback()
	}
	return err
}

func saveProducts(db *zova.DB, rows []row, sliceRows int) error {
	names, err := column(db, "select table_name from current_tables where kind = 'products'")
	if err != nil {
		return err
	}
	current, number := "", 1
	if len(names) > 0 {
		current = names[0]
		last, err := strconv.Atoi(strings.TrimPrefix(current, "products_"))
		if err != nil {
			return err
		}
		number = last + 1
	}
	saved, err := column(db, "select name from object_store_catalog.sqlite_schema"+
		" where type = 'table' and name glob 'products_[0-9]*'")
	if err != nil {
		return err
	}
	for _, old := range saved {
		if old == current {
			continue
		}
		if err := exec(db, "drop table object_store_catalog."+old); err != nil {
			return err
		}
	}

	table := fmt.Sprintf("products_%d", number)
	if err := exec(db, "create table object_store_catalog."+table+"(category text, name text, price int)"); err != nil {
		return err
	}
	for start := 0; start < len(rows); start += sliceRows {
		slice := rows[start:min(start+sliceRows, len(rows))]
		if err := repeat(func() error { return insertSlice(db, table, slice) }); err != nil {
			return err
		}
	}
	for _, name := range []string{"category", "price"} {
		if err := exec(db, fmt.Sprintf("create index object_store_catalog.%[1]s_%[2]s on %[1]s(%[2]s)", table, name)); err != nil {
			return err
		}
	}
	if _, err := db.Checkpoint(zova.CheckpointTruncate); err != nil {
		return err
	}
	return exec(db, "insert or replace into current_tables values ('products', '"+table+"')")
}

// cheapest reads the row and the table in one transaction.
func cheapest(db *zova.DB, category string) ([]string, error) {
	if err := db.Begin(); err != nil {
		return nil, err
	}
	defer db.Rollback()
	tables, err := column(db, "select table_name from current_tables where kind = 'products'")
	if err != nil {
		return nil, err
	}
	if len(tables) == 0 {
		return nil, errors.New("nothing is saved yet")
	}
	return column(db, "select name from object_store_catalog."+tables[0]+" where category = '"+category+"' order by price limit 3")
}

func run(directory string) error {
	store := filepath.Join(directory, "catalog.zova")
	if err := zova.CreateStore(zova.StoreRoleObject, store); err != nil {
		return err
	}
	db, err := zova.Create(filepath.Join(directory, "shop.zova"))
	if err != nil {
		return err
	}
	defer db.Close()
	if err := db.BindNamedStore(zova.StoreRoleObject, "catalog", store); err != nil {
		return err
	}
	if err := db.Exec("create table current_tables(kind text primary key, table_name text not null)"); err != nil {
		return err
	}
	for save := 1; save <= 3; save++ {
		rows := make([]row, 20000)
		for n := range rows {
			rows[n] = row{categories[n%3], fmt.Sprintf("product %d", n), int64(100 + n*save)}
		}
		if err := saveProducts(db, rows, 5000); err != nil {
			return err
		}
		names, err := cheapest(db, "toys")
		if err != nil {
			return err
		}
		fmt.Println(names)
	}
	return nil
}

func main() {
	directory, err := os.MkdirTemp("", "zova-saving-a-large-table-")
	if err != nil {
		log.Fatal(err)
	}
	err = run(directory)
	_ = os.RemoveAll(directory)
	if err != nil {
		log.Fatal(err)
	}
}
