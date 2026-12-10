// Go encoding/json side of std/json/e2e: prints `<id>\t<json>` for the cases
// where Pion's #derive(Json) output is declared byte-identical to Go's
// (see ../README.md), and `<id>\t<ok|err> ...` for the decode table.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"strings"
)

type Item struct {
	ID    int64    `json:"item-id"`
	Name  string   `json:"name"`
	Tags  []string `json:"tags"`
	Qty   int32    `json:"qty"`
	Note  *string  `json:"note"`
	Score float64  `json:"score"`
}

type Page struct {
	Items []Item  `json:"items"`
	Next  *string `json:"next"`
	Total uint64  `json:"total"`
}

type Conf struct {
	Addr    string   `json:"listen-addr"`
	Port    int32    `json:"port"`
	Cache   []string `json:"-"`
	Verbose *bool    `json:"verbose"`
}

type F struct {
	V float64 `json:"v"`
}

func enc(v any) string {
	var b bytes.Buffer
	e := json.NewEncoder(&b)
	e.SetEscapeHTML(false)
	if err := e.Encode(v); err != nil {
		panic(err)
	}
	return strings.TrimSuffix(b.String(), "\n")
}

func sp(s string) *string { return &s }
func bp(b bool) *bool     { return &b }

func item(id int64, name string, note *string) Item {
	return Item{ID: id, Name: name, Tags: []string{"a", "b"}, Qty: 3, Note: note, Score: 0.25}
}

func emit(id, s string) { fmt.Printf("%s\t%s\n", id, s) }

func main() {
	if len(os.Args) > 1 && os.Args[1] == "dec" {
		dec()
		return
	}
	emit("item_basic", enc(item(7, "widget", nil)))
	emit("item_escapes", enc(item(-9007199254740993, "q\"b\\s\n\t\r\x01\x1f/é中\U0001F600", sp("note"))))
	emit("page", enc(Page{Items: []Item{item(1, "x", nil), item(2, "y", sp(""))}, Next: sp("cursor=2"), Total: 2}))
	emit("conf", enc(Conf{Addr: "0.0.0.0", Port: 1, Cache: []string{"x"}, Verbose: bp(false)}))
	for _, c := range []struct {
		id string
		v  float64
	}{{"f_0_1", 0.1}, {"f_third", 1.0 / 3.0}, {"f_sum", sum(0.1, 0.2)}, {"f_123", 123.456}, {"f_neg", -4.35}} {
		emit(c.id, enc(F{c.v}))
	}
	emit("arr_top", enc([]Item{item(4, "w", nil)}))
}

func res(id string, err error, v any) {
	if err != nil {
		emit(id, "err "+err.Error())
	} else {
		emit(id, "ok "+enc(v))
	}
}

func dec() {
	cases := []struct{ id, kind, text string }{
		{"missing_field", "item", `{"item-id":1,"tags":[],"qty":2,"score":1}`},
		{"extra_field_ignored", "item", `{"item-id":1,"name":"n","tags":[],"qty":2,"score":1,"x":{"y":[1,2,{}]}}`},
		{"null_for_string", "item", `{"item-id":1,"name":null,"tags":[],"qty":2,"score":1}`},
		{"dup_key", "item", `{"item-id":1,"item-id":2,"name":"n","tags":[],"qty":2,"score":1}`},
		{"int_fraction", "int", `1.5`},
		{"int_exponent", "int", `1e2`},
		{"int_overflow", "int", `2147483648`},
		{"dbl_overflow", "f64", `1e400`},
		{"str_lone_high", "str", `"\ud800"`},
		{"str_bad_utf8", "str", "\"a\xffb\""},
		{"map_dup", "map", `{"a":1,"a":2}`},
		{"trailing", "int", `1 2`},
	}
	for _, c := range cases {
		switch c.kind {
		case "item":
			var v Item
			res(c.id, json.Unmarshal([]byte(c.text), &v), v)
		case "int":
			var v int32
			res(c.id, json.Unmarshal([]byte(c.text), &v), v)
		case "f64":
			var v float64
			res(c.id, json.Unmarshal([]byte(c.text), &v), v)
		case "str":
			var v string
			res(c.id, json.Unmarshal([]byte(c.text), &v), v)
		case "map":
			var v map[string]int
			res(c.id, json.Unmarshal([]byte(c.text), &v), v)
		}
	}
}

// sum keeps 0.1 + 0.2 a run-time float64 addition (Go folds constants exactly).
func sum(a, b float64) float64 { return a + b }
