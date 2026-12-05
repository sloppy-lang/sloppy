// connect-go's gRPC-Web client, connect.WithGRPCWeb(), calling the BillingService tests/grpc/real.slop mounts with grpcWeb: over HTTP/1.1,
// over HTTP/2 without TLS, and over TLS, which is how a browser calls it. Each shape of call a gRPC-Web client can make, metadata both ways,
// statuses with and without replies before them, deadlines, cancelling, the size limit, and a service mounted with `grpc` alone refusing
// it. Each check says `ok NAME` or `FAIL NAME: why`; the last line says how many failed.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/proto"

	"interop/pb/billingpb"
)

var failures atomic.Int64
var printing sync.Mutex

func say(format string, args ...any) {
	printing.Lock()
	defer printing.Unlock()
	fmt.Printf(format+"\n", args...)
}

func check(group *sync.WaitGroup, name string, run func() error) {
	group.Add(1)
	go func() {
		defer group.Done()
		started := time.Now()
		if err := run(); err != nil {
			failures.Add(1)
			say("FAIL %s: %v", name, err)
			return
		}
		say("ok %s (%d ms)", name, time.Since(started).Milliseconds())
	}()
}

// The service's rpcs, as connect-go calls them by path with protobuf-go's types.
type billing struct {
	getInvoice *connect.Client[billingpb.GetInvoiceRequest, billingpb.Invoice]
	fail       *connect.Client[billingpb.FailRequest, billingpb.Invoice]
	slow       *connect.Client[billingpb.SlowRequest, billingpb.Invoice]
	watch      *connect.Client[billingpb.WatchRequest, billingpb.WatchReply]
	collect    *connect.Client[billingpb.Chunk, billingpb.Summary]
	chat       *connect.Client[billingpb.Note, billingpb.Note]
	missing    *connect.Client[billingpb.GetInvoiceRequest, billingpb.Invoice]
	mirror     *connect.Client[billingpb.Invoice, billingpb.Invoice]
	// What the slow calls are numbered from, so each transport's are its own.
	from int32
	// Whether this transport can stream a request, which over HTTP/1.1 connect-go only does for a client stream.
	h2 bool
}

func clients(client *http.Client, base string, from int32, h2 bool) billing {
	web := connect.WithGRPCWeb()
	at := func(path string) string { return base + path }
	return billing{
		getInvoice: connect.NewClient[billingpb.GetInvoiceRequest, billingpb.Invoice](client, at("/billing.BillingService/GetInvoice"), web),
		fail:       connect.NewClient[billingpb.FailRequest, billingpb.Invoice](client, at("/billing.BillingService/Fail"), web),
		slow:       connect.NewClient[billingpb.SlowRequest, billingpb.Invoice](client, at("/billing.BillingService/Slow"), web),
		watch:      connect.NewClient[billingpb.WatchRequest, billingpb.WatchReply](client, at("/billing.BillingService/Watch"), web),
		collect:    connect.NewClient[billingpb.Chunk, billingpb.Summary](client, at("/billing.BillingService/Collect"), web),
		chat:       connect.NewClient[billingpb.Note, billingpb.Note](client, at("/billing.BillingService/Chat"), web),
		missing:    connect.NewClient[billingpb.GetInvoiceRequest, billingpb.Invoice](client, at("/billing.BillingService/Refund"), web),
		mirror:     connect.NewClient[billingpb.Invoice, billingpb.Invoice](client, at("/interop.Mirror/Invoice"), web),
		from:       from,
		h2:         h2,
	}
}

func wantCode(err error, want connect.Code) error {
	if got := connect.CodeOf(err); got != want {
		return fmt.Errorf("wanted %v, got %v (%v)", want, got, err)
	}
	return nil
}

func unary(api billing) error {
	data := []byte{0, 1, 2, 3, 255, 'x'}
	request := connect.NewRequest(&billingpb.GetInvoiceRequest{Id: 7})
	request.Header().Set("x-who", "Go")
	request.Header().Set("x-data-bin", connect.EncodeBinaryHeader(data))
	reply, err := api.getInvoice.CallUnary(context.Background(), request)
	if err != nil {
		return err
	}
	invoice := reply.Msg
	if invoice.Id != 7 || invoice.Who != "Go" || invoice.Kind != billingpb.Kind_CARD || invoice.SawTimeout != "" {
		return fmt.Errorf("the reply was %v", invoice)
	}
	if note, err := connect.DecodeBinaryHeader(invoice.Note.GetValue()); err != nil || !bytes.Equal(note, data) {
		return fmt.Errorf("the -bin value reached the handler as %q", invoice.Note.GetValue())
	}
	if got := reply.Header().Get("x-head"); got != "from the head" {
		return fmt.Errorf("the head's metadata was %v", reply.Header())
	}
	if got, err := connect.DecodeBinaryHeader(reply.Header().Get("x-echo-bin")); err != nil || !bytes.Equal(got, data) {
		return fmt.Errorf("the head's -bin metadata was %q", reply.Header().Get("x-echo-bin"))
	}
	if got := reply.Trailer().Get("x-tail"); got != "from the end" {
		return fmt.Errorf("the trailers were %v", reply.Trailer())
	}
	if got, err := connect.DecodeBinaryHeader(reply.Trailer().Get("x-echo-bin")); err != nil || !bytes.Equal(got, data) {
		return fmt.Errorf("the trailers' -bin metadata was %q", reply.Trailer().Get("x-echo-bin"))
	}
	if reply.Header().Get("grpc-status") != "" {
		return fmt.Errorf("a reply with a message had its status in its head: %v", reply.Header())
	}
	return nil
}

// What needs escaping in grpc-message: `%`, what isn't ASCII, and control characters.
const said = "café 50% done ✓\ttab\nline"

// A failure before any reply is a reply that is only its head, and its metadata is all there.
func statuses(api billing) error {
	for _, code := range []int32{3, 5, 7, 9, 16} {
		_, err := api.fail.CallUnary(context.Background(), connect.NewRequest(&billingpb.FailRequest{Status: code, Message: said, Where: "failed"}))
		var failed *connect.Error
		if !errors.As(err, &failed) || failed.Code() != connect.Code(code) || failed.Message() != said {
			return fmt.Errorf("status %d came back as %v", code, err)
		}
		if failed.Meta().Get("x-head-meta") != "here" || failed.Meta().Get("x-trailer-meta") != "secret" {
			return fmt.Errorf("status %d's metadata was %v", code, failed.Meta())
		}
	}
	_, err := api.fail.CallUnary(context.Background(), connect.NewRequest(&billingpb.FailRequest{Where: "error"}))
	if err := wantCode(err, connect.CodeUnknown); err != nil {
		return err
	}
	if strings.Contains(err.Error(), "mustn't") {
		return fmt.Errorf("an unmapped error said %q", err)
	}
	_, err = api.fail.CallUnary(context.Background(), connect.NewRequest(&billingpb.FailRequest{Where: "panic"}))
	if err := wantCode(err, connect.CodeInternal); err != nil {
		return err
	}
	if reply, err := api.fail.CallUnary(context.Background(), connect.NewRequest(&billingpb.FailRequest{Where: "fine"})); err != nil || reply.Msg.Who != "fine" {
		return fmt.Errorf("after the failures: %v", err)
	}
	_, err = api.fail.CallUnary(context.Background(), connect.NewRequest(&billingpb.FailRequest{Where: "late"}))
	if err := wantCode(err, connect.CodeCanceled); err != nil {
		return err
	}
	_, err = api.missing.CallUnary(context.Background(), connect.NewRequest(&billingpb.GetInvoiceRequest{}))
	if err := wantCode(err, connect.CodeUnimplemented); err != nil {
		return fmt.Errorf("an rpc that isn't there: %v", err)
	}
	if !strings.Contains(err.Error(), "Refund") {
		return fmt.Errorf("an rpc that isn't there said %q", err)
	}
	// A service mounted with `grpc` alone answers gRPC-Web with a 415, which connect-go takes as Unknown.
	_, err = api.mirror.CallUnary(context.Background(), connect.NewRequest(&billingpb.Invoice{}))
	if err == nil {
		return fmt.Errorf("a service mounted without grpcWeb answered")
	}
	return nil
}

func streamedReplies(api billing) error {
	stream, err := api.watch.CallServerStream(context.Background(), connect.NewRequest(&billingpb.WatchRequest{Count: 4}))
	if err != nil {
		return err
	}
	var got []int32
	for stream.Receive() {
		got = append(got, stream.Msg().N)
	}
	if err := stream.Err(); err != nil {
		return err
	}
	if stream.ResponseHeader().Get("x-stream-head") != "watching" {
		return fmt.Errorf("the head was %v", stream.ResponseHeader())
	}
	if fmt.Sprint(got) != "[1 2 3 4]" || stream.ResponseTrailer().Get("x-stream-trailer") != "done" {
		return fmt.Errorf("replies %v, trailers %v", got, stream.ResponseTrailer())
	}
	stream.Close()
	many, err := api.watch.CallServerStream(context.Background(), connect.NewRequest(&billingpb.WatchRequest{Count: 3000}))
	if err != nil {
		return err
	}
	n := int32(0)
	for many.Receive() {
		n++
		if many.Msg().N != n {
			return fmt.Errorf("reply %d was %d", n, many.Msg().N)
		}
	}
	if err := many.Err(); err != nil || n != 3000 {
		return fmt.Errorf("3000 replies ended after %d: %v", n, err)
	}
	many.Close()
	failing, err := api.watch.CallServerStream(context.Background(), connect.NewRequest(&billingpb.WatchRequest{Count: -2}))
	if err != nil {
		return err
	}
	n = 0
	for failing.Receive() {
		n++
	}
	err = failing.Err()
	if err := wantCode(err, connect.CodeFailedPrecondition); err != nil || n != 2 {
		return fmt.Errorf("after %d replies: %v", n, err)
	}
	var failed *connect.Error
	if !errors.As(err, &failed) || failed.Message() != "stopped after 2" || failing.ResponseTrailer().Get("x-stream-trailer") != "done" {
		return fmt.Errorf("it ended %v with trailers %v", err, failing.ResponseTrailer())
	}
	failing.Close()
	none, err := api.watch.CallServerStream(context.Background(), connect.NewRequest(&billingpb.WatchRequest{Count: 0}))
	if err != nil {
		return err
	}
	if none.Receive() || none.Err() != nil {
		return fmt.Errorf("no replies ended with %v", none.Err())
	}
	return none.Close()
}

// A request that streams: connect-go sends it as it's written, and the server reads it to its end over HTTP/1.1 before it answers.
func streamedRequest(api billing) error {
	stream := api.collect.CallClientStream(context.Background())
	for n := int32(1); n <= 50; n++ {
		if err := stream.Send(&billingpb.Chunk{N: n}); err != nil {
			return err
		}
	}
	summary, err := stream.CloseAndReceive()
	if err != nil {
		return err
	}
	if summary.Msg.Count != 50 || summary.Trailer().Get("x-sum") != "1275" {
		return fmt.Errorf("summary %v, trailers %v", summary.Msg, summary.Trailer())
	}
	empty := api.collect.CallClientStream(context.Background())
	if summary, err := empty.CloseAndReceive(); err != nil || summary.Msg.Count != 0 {
		return fmt.Errorf("an empty request gave %v", err)
	}
	return nil
}

// Both ways, over HTTP/2: each reply read before the next message is sent.
func bothWays(api billing) error {
	stream := api.chat.CallBidiStream(context.Background())
	for n := 0; n < 100; n++ {
		if err := stream.Send(&billingpb.Note{Text: fmt.Sprintf("round %d", n)}); err != nil {
			return fmt.Errorf("round %d: %v", n, err)
		}
		reply, err := stream.Receive()
		if err != nil {
			return fmt.Errorf("round %d: %v", n, err)
		}
		if reply.Text != fmt.Sprintf("echo round %d", n) {
			return fmt.Errorf("round %d came back as %q", n, reply.Text)
		}
	}
	stream.CloseRequest()
	if _, err := stream.Receive(); !errors.Is(err, io.EOF) {
		return fmt.Errorf("the end was %v", err)
	}
	stream.CloseResponse()
	stopped := api.chat.CallBidiStream(context.Background())
	stopped.Send(&billingpb.Note{Text: "one"})
	stopped.Send(&billingpb.Note{Text: "stop"})
	if reply, err := stopped.Receive(); err != nil || reply.Text != "echo one" {
		return fmt.Errorf("before the stop: %v %v", reply, err)
	}
	_, err := stopped.Receive()
	stopped.CloseResponse()
	return wantCode(err, connect.CodeAborted)
}

// What the handler made of a slow call, polled until it's `want`.
func waitFor(api billing, number int32, want string) error {
	var last string
	for range 200 {
		reply, err := api.getInvoice.CallUnary(context.Background(), connect.NewRequest(&billingpb.GetInvoiceRequest{Id: -int64(number)}))
		if err != nil {
			return err
		}
		last = reply.Msg.Who
		if last == want {
			return nil
		}
		time.Sleep(10 * time.Millisecond)
	}
	return fmt.Errorf("slow call %d was %q, not %q", number, last, want)
}

func deadlines(api billing) error {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	reply, err := api.getInvoice.CallUnary(ctx, connect.NewRequest(&billingpb.GetInvoiceRequest{Id: 8}))
	if err != nil {
		return err
	}
	left, _ := strconv.ParseInt(reply.Msg.SawTimeout, 10, 64)
	if left <= 200*int64(time.Millisecond) || left > int64(time.Second) {
		return fmt.Errorf("the handler saw %q left", reply.Msg.SawTimeout)
	}
	short, cancelShort := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer cancelShort()
	started := time.Now()
	_, err = api.slow.CallUnary(short, connect.NewRequest(&billingpb.SlowRequest{Ms: 3000 + api.from + 1}))
	if err := wantCode(err, connect.CodeDeadlineExceeded); err != nil {
		return err
	}
	if time.Since(started) > 1500*time.Millisecond {
		return fmt.Errorf("the deadline took %v", time.Since(started))
	}
	if err := waitFor(api, api.from+1, "stopped"); err != nil {
		return err
	}
	stop, cancelStop := context.WithCancel(context.Background())
	time.AfterFunc(400*time.Millisecond, cancelStop)
	_, err = api.slow.CallUnary(stop, connect.NewRequest(&billingpb.SlowRequest{Ms: 5000 + api.from + 2}))
	if err := wantCode(err, connect.CodeCanceled); err != nil {
		return err
	}
	if err := waitFor(api, api.from+2, "stopped"); err != nil {
		return err
	}
	if _, err := api.slow.CallUnary(context.Background(), connect.NewRequest(&billingpb.SlowRequest{Ms: api.from + 3})); err != nil {
		return err
	}
	return waitFor(api, api.from+3, "finished")
}

// A FailRequest of exactly `size` bytes, which answers with a small reply.
func requestOf(size int) *billingpb.FailRequest {
	request := &billingpb.FailRequest{Where: "fine"}
	text := size - proto.Size(request) - 5
	for {
		request.Message = strings.Repeat("m", text)
		got := proto.Size(request)
		if got == size {
			return request
		}
		text += size - got
	}
}

func sizes(api billing) error {
	const limit = 4 * 1024 * 1024
	if _, err := api.fail.CallUnary(context.Background(), connect.NewRequest(requestOf(limit))); err != nil {
		return fmt.Errorf("a request of the limit: %v", err)
	}
	_, err := api.fail.CallUnary(context.Background(), connect.NewRequest(requestOf(limit+1)))
	if err := wantCode(err, connect.CodeResourceExhausted); err != nil {
		return fmt.Errorf("a request over the limit: %v", err)
	}
	return nil
}

// Many calls at once.
func many(api billing) error {
	var group sync.WaitGroup
	var wrong atomic.Int64
	for n := 0; n < 100; n++ {
		group.Add(1)
		go func() {
			defer group.Done()
			reply, err := api.getInvoice.CallUnary(context.Background(), connect.NewRequest(&billingpb.GetInvoiceRequest{Id: int64(1000 + n)}))
			if err != nil || reply.Msg.Id != int64(1000+n) {
				wrong.Add(1)
			}
		}()
	}
	group.Wait()
	if n := wrong.Load(); n > 0 {
		return fmt.Errorf("%d of 100 went wrong", n)
	}
	return nil
}

func all(group *sync.WaitGroup, over string, api billing) {
	check(group, over+": unary, with metadata both ways and -bin", func() error { return unary(api) })
	check(group, over+": statuses, before any reply, an rpc that isn't there and a service without grpcWeb", func() error { return statuses(api) })
	check(group, over+": replies that stream, and a failure after them", func() error { return streamedReplies(api) })
	check(group, over+": a request that streams", func() error { return streamedRequest(api) })
	check(group, over+": a deadline reaching the handler, expiring, and a cancel", func() error { return deadlines(api) })
	check(group, over+": a request of the 4 MiB limit and one over it", func() error { return sizes(api) })
	check(group, over+": 100 calls at once", func() error { return many(api) })
	if api.h2 {
		check(group, over+": both ways, a reply to each message before the next", func() error { return bothWays(api) })
	}
}

func main() {
	addr := flag.String("addr", "", "the service, without TLS")
	tlsAddr := flag.String("tls", "", "the service over TLS")
	cert := flag.String("cert", "", "the certificate that one has")
	flag.Parse()

	one := &http.Client{Transport: &http.Transport{}}
	plainTwo := new(http.Protocols)
	plainTwo.SetUnencryptedHTTP2(true)
	two := &http.Client{Transport: &http.Transport{Protocols: plainTwo}}
	var group sync.WaitGroup
	all(&group, "HTTP/1.1", clients(one, "http://"+*addr, 20, false))
	all(&group, "HTTP/2", clients(two, "http://"+*addr, 30, true))
	if *tlsAddr != "" {
		pem, err := os.ReadFile(*cert)
		if err != nil {
			say("FAIL the certificate: %v", err)
			os.Exit(1)
		}
		pool := x509.NewCertPool()
		pool.AppendCertsFromPEM(pem)
		secure := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, ServerName: "localhost"}, ForceAttemptHTTP2: true}}
		all(&group, "TLS", clients(secure, "https://"+*tlsAddr, 40, true))
	}
	group.Wait()
	if n := failures.Load(); n > 0 {
		say("interop: connect-go's gRPC-Web client, %d failed", n)
		os.Exit(1)
	}
	say("interop: connect-go's gRPC-Web client, every check passed")
}
