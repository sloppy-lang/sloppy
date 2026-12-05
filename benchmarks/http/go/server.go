// The benchmark app, on net/http with no framework. See ../README.md.
package main

import (
	"crypto/tls"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
)

type message struct {
	Message string `json:"message"`
}

type user struct {
	ID string `json:"id"`
}

type tally struct {
	sku      string
	quantity int
	cents    int
}

// POST /work, the same steps in every server here: a checksum of the body, then its lines added up by SKU in a hash table, sorted, and written out.
func work(body string) string {
	digest := uint32(2166136261)
	for pass := 0; pass < 4; pass++ {
		for i := 0; i < len(body); i++ {
			digest = (digest ^ uint32(body[i])) * 16777619
		}
	}
	tallies := map[string]*tally{}
	lines, total := 0, 0
	for _, line := range strings.Split(body, "\n") {
		if line == "" {
			continue
		}
		fields := strings.Split(line, ",")
		quantity, _ := strconv.Atoi(fields[1])
		cents, _ := strconv.Atoi(fields[2])
		t := tallies[fields[0]]
		if t == nil {
			t = &tally{sku: fields[0]}
			tallies[fields[0]] = t
		}
		t.quantity += quantity
		t.cents += quantity * cents
		lines++
		total += quantity * cents
	}
	sorted := make([]*tally, 0, len(tallies))
	for _, t := range tallies {
		sorted = append(sorted, t)
	}
	sort.Slice(sorted, func(i, j int) bool {
		if sorted[i].cents != sorted[j].cents {
			return sorted[i].cents > sorted[j].cents
		}
		return sorted[i].sku < sorted[j].sku
	})
	items := make([]string, 0, len(sorted))
	for _, t := range sorted {
		items = append(items, "{\"sku\":\""+t.sku+"\",\"quantity\":"+strconv.Itoa(t.quantity)+",\"cents\":"+strconv.Itoa(t.cents)+"}")
	}
	return "{\"lines\":" + strconv.Itoa(lines) + ",\"total\":" + strconv.Itoa(total) + ",\"digest\":" + strconv.Itoa(int(digest)) + ",\"items\":[" + strings.Join(items, ",") + "]}"
}

func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /plaintext", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Write([]byte("Hello, World!"))
	})
	mux.HandleFunc("GET /json", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(message{"Hello, World!"})
	})
	mux.HandleFunc("GET /users/{id}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(user{r.PathValue("id")})
	})
	mux.HandleFunc("POST /echo", func(w http.ResponseWriter, r *http.Request) {
		// Not io.Copy(w, r.Body). Its ReadFrom flushes the head once it has copied 512 bytes, without a Content-Length, so a body of exactly
		// that size is sent chunked, which is what this benchmark's is. Reading it first is also what the Bun and Node servers do.
		body, err := io.ReadAll(r.Body)
		if err != nil {
			http.Error(w, "Bad Request", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Write(body)
	})
	mux.HandleFunc("POST /work", func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			http.Error(w, "Bad Request", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(work(string(body))))
	})
	// With TLS_CERT and TLS_KEY it's TLS. The empty map keeps it to HTTP/1.1, as for the others.
	if cert := os.Getenv("TLS_CERT"); cert != "" {
		server := &http.Server{Addr: "127.0.0.1:18084", Handler: mux, TLSNextProto: map[string]func(*http.Server, *tls.Conn, http.Handler){}}
		log.Fatal(server.ListenAndServeTLS(cert, os.Getenv("TLS_KEY")))
	}
	log.Fatal(http.ListenAndServe("127.0.0.1:18084", mux))
}
