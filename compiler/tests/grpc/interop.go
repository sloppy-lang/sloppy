// A gRPC caller with nothing of Sloppy's in it: Go's own HTTP/2, without TLS by prior knowledge, and messages made by hand, against the
// service tests/grpc/service.slop serves with `serve`. It checks a unary call with its metadata and trailers, an rpc that isn't there, a
// deadline the server keeps, and both ways at once: each note is answered before the next is sent, which a server that read the whole
// request first couldn't do. Its only argument is the server's port. It uses nothing but Go's standard library, so it builds offline.
package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"
)

func frame(message []byte) []byte {
	out := make([]byte, 5, 5+len(message))
	binary.BigEndian.PutUint32(out[1:], uint32(len(message)))
	return append(out, message...)
}

func varint(n uint64) []byte {
	var out []byte
	for n >= 0x80 {
		out = append(out, byte(n)|0x80)
		n >>= 7
	}
	return append(out, byte(n))
}

func text(field int, s string) []byte {
	out := append(varint(uint64(field<<3|2)), varint(uint64(len(s)))...)
	return append(out, s...)
}

// The first string field of that number in a message.
func stringField(message []byte, field int) string {
	for at := 0; at < len(message); {
		key, n := binary.Uvarint(message[at:])
		at += n
		switch key & 7 {
		case 0:
			_, n = binary.Uvarint(message[at:])
			at += n
		case 2:
			length, n := binary.Uvarint(message[at:])
			at += n
			if int(key>>3) == field {
				return string(message[at : at+int(length)])
			}
			at += int(length)
		default:
			return ""
		}
	}
	return ""
}

func readMessage(r io.Reader) ([]byte, error) {
	head := make([]byte, 5)
	if _, err := io.ReadFull(r, head); err != nil {
		return nil, err
	}
	message := make([]byte, binary.BigEndian.Uint32(head[1:]))
	_, err := io.ReadFull(r, message)
	return message, err
}

func fail(format string, args ...any) {
	fmt.Printf("interop: "+format+"\n", args...)
	os.Exit(1)
}

func call(client *http.Client, base, path string, body io.Reader, headers map[string]string) *http.Response {
	req, _ := http.NewRequest("POST", base+path, body)
	req.Header.Set("Content-Type", "application/grpc")
	req.Header.Set("TE", "trailers")
	for name, value := range headers {
		req.Header.Set(name, value)
	}
	resp, err := client.Do(req)
	if err != nil {
		fail("%s: %v", path, err)
	}
	if resp.ProtoMajor != 2 {
		fail("%s: answered over HTTP/%d", path, resp.ProtoMajor)
	}
	return resp
}

func main() {
	base := "http://127.0.0.1:" + os.Args[1]
	protocols := new(http.Protocols)
	protocols.SetUnencryptedHTTP2(true)
	client := &http.Client{Transport: &http.Transport{Protocols: protocols}, Timeout: 20 * time.Second}

	// Unary, with metadata in and out.
	resp := call(client, base, "/billing.BillingService/GetInvoice", bytes.NewReader(frame(append(varint(8), varint(7)...))), map[string]string{"x-who": "Go"})
	message, err := readMessage(resp.Body)
	if err != nil {
		fail("GetInvoice: %v", err)
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if who := stringField(message, 2); who != "Go" {
		fail("GetInvoice: who is %q", who)
	}
	if resp.Header.Get("X-Head") != "from the head" || resp.Trailer.Get("X-Tail") != "from the end" || resp.Trailer.Get("Grpc-Status") != "0" {
		fail("GetInvoice: head %v, trailers %v", resp.Header, resp.Trailer)
	}

	// An rpc the service hasn't got: a head that is only trailers.
	resp = call(client, base, "/billing.BillingService/Refund", bytes.NewReader(frame(nil)), nil)
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.Header.Get("Grpc-Status") != "12" {
		fail("Refund: head %v", resp.Header)
	}

	// A deadline the server gives up on by itself.
	resp = call(client, base, "/billing.BillingService/Slow", bytes.NewReader(frame(append(varint(8), varint(4099)...))), map[string]string{"grpc-timeout": "50m"})
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.Header.Get("Grpc-Status") != "4" {
		fail("Slow: head %v, trailers %v", resp.Header, resp.Trailer)
	}

	// Both ways at once: a note, its echo, then the next.
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	reader, writer := io.Pipe()
	req, _ := http.NewRequestWithContext(ctx, "POST", base+"/billing.BillingService/Chat", reader)
	req.Header.Set("Content-Type", "application/grpc")
	req.Header.Set("TE", "trailers")
	go writer.Write(frame(text(1, "note 1")))
	resp, err = client.Do(req)
	if err != nil {
		fail("Chat: %v", err)
	}
	for n := 1; n <= 3; n++ {
		message, err := readMessage(resp.Body)
		if err != nil {
			fail("Chat: reply %d: %v", n, err)
		}
		if got, want := stringField(message, 1), fmt.Sprintf("echo note %d", n); got != want {
			fail("Chat: reply %d is %q", n, got)
		}
		if n < 3 {
			go writer.Write(frame(text(1, fmt.Sprintf("note %d", n+1))))
		}
	}
	writer.Close()
	if rest, _ := io.ReadAll(resp.Body); len(rest) != 0 || resp.Trailer.Get("Grpc-Status") != "0" {
		fail("Chat: after the replies, %d bytes and trailers %v", len(rest), resp.Trailer)
	}
	fmt.Println("interop: Go's HTTP/2 called the service, both ways at once")
}
