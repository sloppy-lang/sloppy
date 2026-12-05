// A one-off closed-loop load generator that can speak TLS and HTTP/2, which ../../../loadgen.c can't. It's only for comparing a server with itself, plain
// against TLS, since it's slower than loadgen and the numbers don't compare with the tables.
//
//	load -addr 127.0.0.1:18091 -mode plain|tls|h2 -c 64 -d 5 -w 1 [-streams 1]
package main

import (
	"bytes"
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"sync/atomic"
	"time"
)

var counted atomic.Int64
var failed atomic.Int64
var measuring atomic.Bool

func finish() {
	if measuring.Load() {
		counted.Add(1)
	}
}

// The same request as loadgen, in a loop on one connection, parsing only as far as Content-Length.
func raw(conn net.Conn) {
	request := []byte("GET /plaintext HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
	buffer := make([]byte, 8192)
	for {
		if _, err := conn.Write(request); err != nil {
			failed.Add(1)
			return
		}
		have := 0
		for {
			n, err := conn.Read(buffer[have:])
			if err != nil {
				failed.Add(1)
				return
			}
			have += n
			end := bytes.Index(buffer[:have], []byte("\r\n\r\n"))
			if end < 0 {
				continue
			}
			head := bytes.ToLower(buffer[:end])
			at := bytes.Index(head, []byte("content-length:"))
			if at < 0 || !bytes.HasPrefix(buffer, []byte("HTTP/1.1 200")) {
				failed.Add(1)
				return
			}
			rest := head[at+15:]
			if line := bytes.IndexByte(rest, '\r'); line >= 0 {
				rest = rest[:line]
			}
			length, _ := strconv.Atoi(string(bytes.TrimSpace(rest)))
			if have >= end+4+length {
				break
			}
		}
		finish()
	}
}

func main() {
	addr := flag.String("addr", "", "")
	mode := flag.String("mode", "plain", "")
	connections := flag.Int("c", 64, "")
	seconds := flag.Int("d", 5, "")
	warmup := flag.Int("w", 1, "")
	streams := flag.Int("streams", 1, "concurrent streams on each HTTP/2 connection")
	flag.Parse()

	for i := 0; i < *connections; i++ {
		switch *mode {
		case "plain":
			conn, err := net.Dial("tcp", *addr)
			if err != nil {
				panic(err)
			}
			go raw(conn)
		case "tls":
			conn, err := tls.Dial("tcp", *addr, &tls.Config{InsecureSkipVerify: true, NextProtos: []string{"http/1.1"}})
			if err != nil {
				panic(err)
			}
			go raw(conn)
		case "h2":
			// A transport of its own per connection, or they'd all share one.
			client := &http.Client{Transport: &http.Transport{
				TLSClientConfig:   &tls.Config{InsecureSkipVerify: true},
				ForceAttemptHTTP2: true,
			}}
			url := "https://" + *addr + "/plaintext"
			for s := 0; s < *streams; s++ {
				go func() {
					for {
						response, err := client.Get(url)
						if err != nil {
							failed.Add(1)
							return
						}
						io.Copy(io.Discard, response.Body)
						response.Body.Close()
						if response.ProtoMajor != 2 || response.StatusCode != 200 {
							failed.Add(1)
							return
						}
						finish()
					}
				}()
			}
		}
	}
	time.Sleep(time.Duration(*warmup) * time.Second)
	measuring.Store(true)
	time.Sleep(time.Duration(*seconds) * time.Second)
	measuring.Store(false)
	fmt.Printf("rps=%d errors=%d\n", counted.Load()/int64(*seconds), failed.Load())
}
