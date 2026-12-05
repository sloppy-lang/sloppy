// A one-off, for what TLS and HTTP/2 cost a server that has them: /plaintext on net/http, plain on 18090 and TLS on 18091, with HTTP/2 offered through ALPN.
package main

import (
	"log"
	"net/http"
)

func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /plaintext", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Write([]byte("Hello, World!"))
	})
	go func() { log.Fatal(http.ListenAndServe("127.0.0.1:18090", mux)) }()
	log.Fatal(http.ListenAndServeTLS("127.0.0.1:18091", "cert.pem", "key.pem", mux))
}
