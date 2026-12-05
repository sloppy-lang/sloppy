// The same as server.slop: each row encoded by itself and written in 64 KiB pieces, each flushed.
package main

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strconv"
)

type Row struct {
	ID         int     `json:"id"`
	Name       string  `json:"name"`
	Email      string  `json:"email"`
	Status     string  `json:"status"`
	TotalCents int     `json:"totalCents"`
	Note       *string `json:"note"`
	Active     bool    `json:"active"`
}

var statuses = []string{"draft", "paid", "shipped", "refunded"}

func send(w http.ResponseWriter, r *http.Request, compress bool) {
	n, _ := strconv.Atoi(r.URL.Query().Get("n"))
	w.Header().Set("Content-Type", "application/json")
	var out interface {
		Write([]byte) (int, error)
	} = w
	var gz *gzip.Writer
	if compress {
		w.Header().Set("Content-Encoding", "gzip")
		gz = gzip.NewWriter(w)
		out = gz
	}
	flusher := w.(http.Flusher)
	var piece bytes.Buffer
	flush := func() {
		out.Write(piece.Bytes())
		piece.Reset()
		if gz != nil {
			gz.Flush()
		}
		flusher.Flush()
	}
	note := "left at the door"
	for i := 0; i < n; i++ {
		who := i % 1000
		row := Row{ID: i, Name: fmt.Sprintf("Customer %d", who), Email: fmt.Sprintf("customer%d@example.com", who), Status: statuses[i%4], TotalCents: (i * 7) % 100000, Active: i%2 == 0}
		if i%3 != 0 {
			row.Note = &note
		}
		text, _ := json.Marshal(row)
		if i == 0 {
			piece.WriteByte('[')
		} else {
			piece.WriteByte(',')
		}
		piece.Write(text)
		if piece.Len() >= 65536 {
			flush()
		}
	}
	piece.WriteByte(']')
	flush()
	if gz != nil {
		gz.Close()
	}
}

func main() {
	http.HandleFunc("/rows", func(w http.ResponseWriter, r *http.Request) { send(w, r, true) })
	http.HandleFunc("/plain", func(w http.ResponseWriter, r *http.Request) { send(w, r, false) })
	http.ListenAndServe("127.0.0.1:"+os.Args[1], nil)
}
