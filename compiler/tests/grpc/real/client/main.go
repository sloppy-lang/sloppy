// A grpc-go client calling the service tests/grpc/real.slop serves: every shape of call, metadata, statuses, deadlines, cancelling, the size
// limit, many streams on one connection, a flood of messages still arriving when the server ends a call, keepalive PINGs, compression, and
// interop.Mirror's bytes checked against grpc-go's own. Each check says `ok NAME` or `FAIL NAME: why`; the last line says how many failed. It
// runs against grpc-go's own server too, which is how a check is known to be right.
package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/encoding/gzip"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/keepalive"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/stats"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/durationpb"
	"google.golang.org/protobuf/types/known/timestamppb"
	"google.golang.org/protobuf/types/known/wrapperspb"

	"interop/pb/billingpb"
	"interop/pb/shapespb"
)

var failures atomic.Int64
var printing sync.Mutex

func say(format string, args ...any) {
	printing.Lock()
	defer printing.Unlock()
	fmt.Printf(format+"\n", args...)
}

// One check, run on a goroutine of its own beside the rest.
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

// Connections a client opened, which should stay at one however many calls it makes.
type connections struct{ opened atomic.Int64 }

func (c *connections) TagRPC(ctx context.Context, _ *stats.RPCTagInfo) context.Context   { return ctx }
func (c *connections) HandleRPC(context.Context, stats.RPCStats)                         {}
func (c *connections) TagConn(ctx context.Context, _ *stats.ConnTagInfo) context.Context { return ctx }
func (c *connections) HandleConn(_ context.Context, s stats.ConnStats) {
	if _, ok := s.(*stats.ConnBegin); ok {
		c.opened.Add(1)
	}
}

func dial(addr string, extra ...grpc.DialOption) (*grpc.ClientConn, *connections) {
	counted := &connections{}
	options := append([]grpc.DialOption{grpc.WithTransportCredentials(insecure.NewCredentials()), grpc.WithStatsHandler(counted)}, extra...)
	conn, err := grpc.NewClient(addr, options...)
	if err != nil {
		say("FAIL dial %s: %v", addr, err)
		os.Exit(1)
	}
	return conn, counted
}

func within(d time.Duration) (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.Background(), d)
}

func codeOf(err error) codes.Code { return status.Code(err) }

func wantCode(err error, want codes.Code) error {
	if got := codeOf(err); got != want {
		return fmt.Errorf("wanted %v, got %v (%v)", want, got, err)
	}
	return nil
}

// A -bin value back, whether it was padded or not.
func unbase64(text string) ([]byte, error) {
	if out, err := base64.StdEncoding.DecodeString(text); err == nil {
		return out, nil
	}
	return base64.RawStdEncoding.DecodeString(text)
}

func unary(api billingpb.BillingServiceClient) error {
	data := []byte{0, 1, 2, 3, 255, 'x'}
	ctx := metadata.AppendToOutgoingContext(context.Background(), "x-who", "Go", "x-data-bin", string(data))
	var head, tail metadata.MD
	invoice, err := api.GetInvoice(ctx, &billingpb.GetInvoiceRequest{Id: 7}, grpc.Header(&head), grpc.Trailer(&tail))
	if err != nil {
		return err
	}
	if invoice.Id != 7 || invoice.Who != "Go" || invoice.Kind != billingpb.Kind_CARD || invoice.SawTimeout != "" {
		return fmt.Errorf("the reply was %v", invoice)
	}
	note, err := unbase64(invoice.Note.GetValue())
	if err != nil || !bytes.Equal(note, data) {
		return fmt.Errorf("the -bin value reached the handler as %q", invoice.Note.GetValue())
	}
	if got := head.Get("x-head"); len(got) != 1 || got[0] != "from the head" {
		return fmt.Errorf("the head's metadata was %v", head)
	}
	if got := head.Get("x-echo-bin"); len(got) != 1 || got[0] != string(data) {
		return fmt.Errorf("the head's -bin metadata was %q", got)
	}
	if got := tail.Get("x-tail"); len(got) != 1 || got[0] != "from the end" {
		return fmt.Errorf("the trailers were %v", tail)
	}
	if got := tail.Get("x-echo-bin"); len(got) != 1 || got[0] != string(data) {
		return fmt.Errorf("the trailers' -bin metadata was %q", got)
	}
	return nil
}

func streamedReplies(api billingpb.BillingServiceClient) error {
	stream, err := api.Watch(context.Background(), &billingpb.WatchRequest{Count: 4})
	if err != nil {
		return err
	}
	head, err := stream.Header()
	if err != nil || len(head.Get("x-stream-head")) != 1 {
		return fmt.Errorf("the head was %v, %v", head, err)
	}
	var got []int32
	for {
		reply, err := stream.Recv()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		got = append(got, reply.N)
	}
	if fmt.Sprint(got) != "[1 2 3 4]" || len(stream.Trailer().Get("x-stream-trailer")) != 1 {
		return fmt.Errorf("replies %v, trailers %v", got, stream.Trailer())
	}
	many, err := api.Watch(context.Background(), &billingpb.WatchRequest{Count: 3000})
	if err != nil {
		return err
	}
	for n := int32(1); ; n++ {
		reply, err := many.Recv()
		if err == io.EOF {
			if n != 3001 {
				return fmt.Errorf("3000 replies ended after %d", n-1)
			}
			break
		}
		if err != nil || reply.N != n {
			return fmt.Errorf("reply %d: %v %v", n, reply, err)
		}
	}
	failing, err := api.Watch(context.Background(), &billingpb.WatchRequest{Count: -2})
	if err != nil {
		return err
	}
	for n := int32(1); n <= 2; n++ {
		if reply, err := failing.Recv(); err != nil || reply.N != n {
			return fmt.Errorf("failing reply %d: %v %v", n, reply, err)
		}
	}
	_, err = failing.Recv()
	if err := wantCode(err, codes.FailedPrecondition); err != nil {
		return err
	}
	if status.Convert(err).Message() != "stopped after 2" || len(failing.Trailer().Get("x-stream-trailer")) != 1 {
		return fmt.Errorf("it ended %v with trailers %v", err, failing.Trailer())
	}
	none, err := api.Watch(context.Background(), &billingpb.WatchRequest{Count: 0})
	if err != nil {
		return err
	}
	if _, err := none.Recv(); err != io.EOF {
		return fmt.Errorf("no replies ended with %v", err)
	}
	return nil
}

func streamedRequest(api billingpb.BillingServiceClient) error {
	stream, err := api.Collect(context.Background())
	if err != nil {
		return err
	}
	for n := int32(1); n <= 50; n++ {
		if err := stream.Send(&billingpb.Chunk{N: n}); err != nil {
			return err
		}
	}
	summary, err := stream.CloseAndRecv()
	if err != nil {
		return err
	}
	if summary.Count != 50 || fmt.Sprint(stream.Trailer().Get("x-sum")) != "[1275]" {
		return fmt.Errorf("summary %v, trailers %v", summary, stream.Trailer())
	}
	empty, err := api.Collect(context.Background())
	if err != nil {
		return err
	}
	if summary, err := empty.CloseAndRecv(); err != nil || summary.Count != 0 {
		return fmt.Errorf("an empty request gave %v %v", summary, err)
	}
	return nil
}

func bothWays(api billingpb.BillingServiceClient) error {
	stream, err := api.Chat(context.Background())
	if err != nil {
		return err
	}
	for n := 0; n < 200; n++ {
		if err := stream.Send(&billingpb.Note{Text: fmt.Sprintf("round %d", n)}); err != nil {
			return err
		}
		reply, err := stream.Recv()
		if err != nil {
			return fmt.Errorf("round %d: %v", n, err)
		}
		if reply.Text != fmt.Sprintf("echo round %d", n) {
			return fmt.Errorf("round %d came back as %q", n, reply.Text)
		}
	}
	stream.CloseSend()
	if _, err := stream.Recv(); err != io.EOF {
		return fmt.Errorf("the end was %v", err)
	}
	aborted, err := api.Chat(context.Background())
	if err != nil {
		return err
	}
	aborted.Send(&billingpb.Note{Text: "one"})
	aborted.Send(&billingpb.Note{Text: "stop"})
	if reply, err := aborted.Recv(); err != nil || reply.Text != "echo one" {
		return fmt.Errorf("before the stop: %v %v", reply, err)
	}
	_, err = aborted.Recv()
	return wantCode(err, codes.Aborted)
}

// What needs escaping in grpc-message: `%`, what isn't ASCII, and control characters.
const said = "café 50% done ✓\ttab\nline"

func statuses(api billingpb.BillingServiceClient) error {
	for _, code := range []int32{3, 5, 7, 9, 16, 42} {
		var head, tail metadata.MD
		_, err := api.Fail(context.Background(), &billingpb.FailRequest{Status: code, Message: said, Where: "failed"}, grpc.Header(&head), grpc.Trailer(&tail))
		got := status.Convert(err)
		if got.Code() != codes.Code(code) || got.Message() != said {
			return fmt.Errorf("status %d came back as %d %q", code, got.Code(), got.Message())
		}
		all := metadata.Join(head, tail)
		if len(all.Get("x-head-meta")) != 1 || len(all.Get("x-trailer-meta")) != 1 {
			return fmt.Errorf("status %d's metadata: head %v, trailers %v", code, head, tail)
		}
	}
	_, err := api.Fail(context.Background(), &billingpb.FailRequest{Where: "error"})
	if err := wantCode(err, codes.Unknown); err != nil {
		return err
	}
	if strings.Contains(status.Convert(err).Message(), "mustn't") {
		return fmt.Errorf("an unmapped error said %q", status.Convert(err).Message())
	}
	_, err = api.Fail(context.Background(), &billingpb.FailRequest{Where: "panic"})
	if err := wantCode(err, codes.Internal); err != nil {
		return err
	}
	if invoice, err := api.Fail(context.Background(), &billingpb.FailRequest{Where: "fine"}); err != nil || invoice.Who != "fine" {
		return fmt.Errorf("after the failures: %v %v", invoice, err)
	}
	_, err = api.Fail(context.Background(), &billingpb.FailRequest{Where: "late"})
	return wantCode(err, codes.Canceled)
}

// What the handler made of a slow call, polled until it's `want`.
func waitFor(api billingpb.BillingServiceClient, number int64, want string) error {
	var last string
	for range 200 {
		invoice, err := api.GetInvoice(context.Background(), &billingpb.GetInvoiceRequest{Id: -number})
		if err != nil {
			return err
		}
		last = invoice.Who
		if last == want {
			return nil
		}
		time.Sleep(10 * time.Millisecond)
	}
	return fmt.Errorf("slow call %d was %q, not %q", number, last, want)
}

func deadlines(api billingpb.BillingServiceClient) error {
	ctx, cancel := within(time.Second)
	defer cancel()
	invoice, err := api.GetInvoice(ctx, &billingpb.GetInvoiceRequest{Id: 8})
	if err != nil {
		return err
	}
	left, _ := strconv.ParseInt(invoice.SawTimeout, 10, 64)
	if left <= 200*int64(time.Millisecond) || left > int64(time.Second) {
		return fmt.Errorf("the handler saw %q left", invoice.SawTimeout)
	}
	short, cancelShort := within(400 * time.Millisecond)
	defer cancelShort()
	started := time.Now()
	_, err = api.Slow(short, &billingpb.SlowRequest{Ms: 3001})
	if err := wantCode(err, codes.DeadlineExceeded); err != nil {
		return err
	}
	if time.Since(started) > 1500*time.Millisecond {
		return fmt.Errorf("the deadline took %v", time.Since(started))
	}
	if err := waitFor(api, 1, "stopped"); err != nil {
		return err
	}
	stop, cancelStop := context.WithCancel(context.Background())
	time.AfterFunc(400*time.Millisecond, cancelStop)
	_, err = api.Slow(stop, &billingpb.SlowRequest{Ms: 5002})
	if err := wantCode(err, codes.Canceled); err != nil {
		return err
	}
	if err := waitFor(api, 2, "stopped"); err != nil {
		return err
	}
	if _, err := api.Slow(context.Background(), &billingpb.SlowRequest{Ms: 3}); err != nil {
		return err
	}
	return waitFor(api, 3, "finished")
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

func sizes(api billingpb.BillingServiceClient) error {
	const limit = 4 * 1024 * 1024
	if _, err := api.Fail(context.Background(), requestOf(limit)); err != nil {
		return fmt.Errorf("a request of the limit: %v", err)
	}
	_, err := api.Fail(context.Background(), requestOf(limit+1))
	if err := wantCode(err, codes.ResourceExhausted); err != nil {
		return fmt.Errorf("a request over the limit: %v", err)
	}
	// A reply of the limit, which grpc-go's own limit takes, and one over it, which it doesn't.
	for _, extra := range []int{0, 1} {
		stream, err := api.Chat(context.Background())
		if err != nil {
			return err
		}
		text := limit - 4 - 1 + extra // the field's key and its four-byte length
		stream.Send(&billingpb.Note{Text: fmt.Sprintf("size %d", text)})
		reply, err := stream.Recv()
		if extra == 0 && (err != nil || len(reply.Text) != text) {
			return fmt.Errorf("a reply of the limit: %v", err)
		}
		if extra == 1 {
			if err := wantCode(err, codes.ResourceExhausted); err != nil {
				return fmt.Errorf("a reply over the limit: %v", err)
			}
		}
		stream.CloseSend()
	}
	return nil
}

// Many calls at once on one connection, more than the server takes at once.
func many(api billingpb.BillingServiceClient) error {
	var group sync.WaitGroup
	errs := make(chan error, 600)
	for n := range 500 {
		group.Add(1)
		go func() {
			defer group.Done()
			invoice, err := api.GetInvoice(context.Background(), &billingpb.GetInvoiceRequest{Id: int64(n + 1000)})
			if err != nil || invoice.Id != int64(n+1000) {
				errs <- fmt.Errorf("call %d: %v %v", n, invoice, err)
			}
		}()
	}
	for n := range 50 {
		group.Add(1)
		go func() {
			defer group.Done()
			stream, err := api.Chat(context.Background())
			if err != nil {
				errs <- err
				return
			}
			for k := range 20 {
				stream.Send(&billingpb.Note{Text: fmt.Sprintf("%d/%d", n, k)})
				if reply, err := stream.Recv(); err != nil || reply.Text != fmt.Sprintf("echo %d/%d", n, k) {
					errs <- fmt.Errorf("chat %d, %d: %v %v", n, k, reply, err)
					return
				}
			}
			stream.CloseSend()
			if _, err := stream.Recv(); err != io.EOF {
				errs <- fmt.Errorf("chat %d ended %v", n, err)
			}
		}()
	}
	group.Wait()
	close(errs)
	for err := range errs {
		return err
	}
	return nil
}

// The server ending a call both ways while thousands of small messages are still on their way to it, with another call open on the same
// connection that has to carry on, five times over. A note that starts with `#` is taken and not answered, so the server reads as fast as
// it can and the stop comes in the middle of a stream that's going at full speed.
func flood(api billingpb.BillingServiceClient) error {
	beside, err := api.Chat(context.Background())
	if err != nil {
		return err
	}
	for round := range 5 {
		stream, err := api.Chat(context.Background())
		if err != nil {
			return err
		}
		go func() {
			for n := range 60000 {
				text := "#" + strconv.Itoa(n)
				if n == 20000 {
					text = "stop"
				}
				if stream.Send(&billingpb.Note{Text: text}) != nil {
					return
				}
			}
		}()
		_, err = stream.Recv()
		if err := wantCode(err, codes.Aborted); err != nil {
			return fmt.Errorf("round %d: %v", round, err)
		}
		time.Sleep(100 * time.Millisecond)
		beside.Send(&billingpb.Note{Text: fmt.Sprintf("still here %d", round)})
		if reply, err := beside.Recv(); err != nil || reply.Text != fmt.Sprintf("echo still here %d", round) {
			return fmt.Errorf("round %d: the call beside it got %v %v", round, reply, err)
		}
	}
	beside.CloseSend()
	return nil
}

// grpc-go's keepalive, at its shortest: a PING after 10 s of nothing, which has to be answered within 2 s, in a call that takes 12 s.
func pings(addr string) error {
	conn, counted := dial(addr, grpc.WithKeepaliveParams(keepalive.ClientParameters{Time: 10 * time.Second, Timeout: 2 * time.Second, PermitWithoutStream: true}))
	defer conn.Close()
	api := billingpb.NewBillingServiceClient(conn)
	if _, err := api.Slow(context.Background(), &billingpb.SlowRequest{Ms: 12004}); err != nil {
		return err
	}
	if n := counted.opened.Load(); n != 1 {
		return fmt.Errorf("it took %d connections", n)
	}
	return nil
}

// grpc-go offers gzip once it's linked in, as here, which mustn't change anything; a call that compresses is Unimplemented, cleanly.
func compression(api billingpb.BillingServiceClient) error {
	if _, err := api.GetInvoice(context.Background(), &billingpb.GetInvoiceRequest{Id: 9}); err != nil {
		return err
	}
	_, err := api.GetInvoice(context.Background(), &billingpb.GetInvoiceRequest{Id: 9}, grpc.UseCompressor(gzip.Name))
	if err := wantCode(err, codes.Unimplemented); err != nil {
		return err
	}
	if !strings.Contains(status.Convert(err).Message(), "gzip") {
		return fmt.Errorf("it said %q", status.Convert(err).Message())
	}
	_, err = api.GetInvoice(context.Background(), &billingpb.GetInvoiceRequest{Id: 9})
	return err
}

func unimplemented(conn *grpc.ClientConn) error {
	var out billingpb.Invoice
	err := conn.Invoke(context.Background(), "/billing.BillingService/Refund", &billingpb.GetInvoiceRequest{}, &out)
	if err := wantCode(err, codes.Unimplemented); err != nil {
		return err
	}
	err = conn.Invoke(context.Background(), "/billing.Nothing/Here", &billingpb.GetInvoiceRequest{}, &out)
	return wantCode(err, codes.Unimplemented)
}

// Bytes in, bytes out, for the mirror's calls.
type raw struct{}

func (raw) Marshal(v any) ([]byte, error)      { return *(v.(*[]byte)), nil }
func (raw) Unmarshal(data []byte, v any) error { *(v.(*[]byte)) = append([]byte(nil), data...); return nil }
func (raw) Name() string                       { return "proto" }

// Each message as grpc-go writes it, sent as those bytes, and what comes back has to be the same bytes.
func mirrored(conn *grpc.ClientConn) error {
	when := time.Date(2026, 11, 28, 12, 30, 45, 123456789, time.UTC)
	cases := map[string]proto.Message{
		"Scalars": &shapespb.Scalars{ADouble: 3.25, AFloat: 1.5, AInt32: -7, AInt64: math.MinInt64 + 1, AUint32: math.MaxUint32, AUint64: math.MaxInt64,
			ASint32: -123456, ASint64: math.MinInt64, AFixed32: math.MaxUint32, AFixed64: math.MaxInt64, ASfixed32: math.MinInt32, ASfixed64: -1,
			ABool: true, AString: "héllo\x00there", ABytes: []byte{0, 255, 7}, Colour: shapespb.Colour_GREEN},
		"Scalars/negative zero": &shapespb.Scalars{ADouble: math.Copysign(0, -1), AFloat: float32(math.Copysign(0, -1))},
		"Scalars/empty":         &shapespb.Scalars{},
		"Scalars/unnamed enum":  &shapespb.Scalars{Colour: shapespb.Colour(-5)},
		"Optionals": &shapespb.Optionals{ADouble: proto.Float64(0), AFloat: proto.Float32(0), AInt32: proto.Int32(0), AInt64: proto.Int64(0),
			AUint32: proto.Uint32(0), AUint64: proto.Uint64(0), ASint32: proto.Int32(0), ASint64: proto.Int64(0), AFixed32: proto.Uint32(0),
			AFixed64: proto.Uint64(0), ASfixed32: proto.Int32(0), ASfixed64: proto.Int64(0), ABool: proto.Bool(false), AString: proto.String(""),
			ABytes: []byte{}, Colour: shapespb.Colour_COLOUR_UNSET.Enum()},
		"Repeateds": &shapespb.Repeateds{ADouble: []float64{1, -2.5}, AFloat: []float32{3}, AInt32: []int32{-1, 0, 1}, AInt64: []int64{math.MaxInt64},
			AUint32: []uint32{math.MaxUint32}, AUint64: []uint64{1, 2}, ASint32: []int32{-1, 1}, ASint64: []int64{-2}, AFixed32: []uint32{5},
			AFixed64: []uint64{6}, ASfixed32: []int32{-7}, ASfixed64: []int64{-8}, ABool: []bool{true, false}, AString: []string{"a", ""},
			ABytes: [][]byte{{1}, {}}, Colour: []shapespb.Colour{shapespb.Colour_RED, shapespb.Colour_GREEN}, Unpacked: []int32{1, 2, 3},
			Scalars: []*shapespb.Scalars{{AInt32: 1}, {}}, Instants: []*timestamppb.Timestamp{timestamppb.New(when), {}},
			Spans: []*durationpb.Duration{durationpb.New(-1500 * time.Millisecond)}, Flags: []*wrapperspb.BoolValue{wrapperspb.Bool(true), wrapperspb.Bool(false)}},
		"WellKnown": &shapespb.WellKnown{Instant: timestamppb.New(when), Span: durationpb.New(90*time.Minute + 5), ADouble: wrapperspb.Double(2.5),
			AFloat: wrapperspb.Float(-1), AInt64: wrapperspb.Int64(-9), AUint64: wrapperspb.UInt64(9), AInt32: wrapperspb.Int32(-3),
			AUint32: wrapperspb.UInt32(3), ABool: wrapperspb.Bool(true), AString: wrapperspb.String("w"), ABytes: wrapperspb.Bytes([]byte{9})},
		"WellKnown/zeros": &shapespb.WellKnown{Instant: timestamppb.New(time.Unix(0, 0)), Span: durationpb.New(0), ADouble: wrapperspb.Double(0),
			AFloat: wrapperspb.Float(0), AInt64: wrapperspb.Int64(0), AUint64: wrapperspb.UInt64(0), AInt32: wrapperspb.Int32(0),
			AUint32: wrapperspb.UInt32(0), ABool: wrapperspb.Bool(false), AString: wrapperspb.String(""), ABytes: wrapperspb.Bytes(nil)},
		"WellKnown/before 1970": &shapespb.WellKnown{Instant: timestamppb.New(time.Date(1960, 1, 1, 0, 0, 0, 5, time.UTC)), Span: durationpb.New(-time.Nanosecond)},
		"Maps": &shapespb.Maps{Names: map[string]string{"a": "1", "b": "", "": "x"}, Weights: map[int32]float64{-1: 0.5, 0: 0, 7: 1},
			Blobs: map[bool][]byte{false: {}, true: {1, 2}}, Colours: map[uint64]shapespb.Colour{1: shapespb.Colour_RED, 2: shapespb.Colour_COLOUR_UNSET},
			Nested: map[string]*shapespb.Scalars{"n": {AInt32: 4}, "empty": {}}, Mixed: map[int64]uint32{-3: 3, 4: 0}},
		"Pick/double":   &shapespb.Pick{Choice: &shapespb.Pick_ADouble{ADouble: 0}},
		"Pick/string":   &shapespb.Pick{Choice: &shapespb.Pick_AString{AString: ""}},
		"Pick/scalars":  &shapespb.Pick{Choice: &shapespb.Pick_Scalars{Scalars: &shapespb.Scalars{}}},
		"Pick/instant":  &shapespb.Pick{Choice: &shapespb.Pick_Instant{Instant: timestamppb.New(when)}},
		"Pick/sint32":   &shapespb.Pick{Choice: &shapespb.Pick_ASint32{ASint32: -1}},
		"Pick/colour":   &shapespb.Pick{Choice: &shapespb.Pick_Colour{Colour: shapespb.Colour_COLOUR_UNSET}},
		"Tree": &shapespb.Tree{Label: "root", Parent: &shapespb.Tree{Label: "up"}, Children: []*shapespb.Tree{{Label: "a"}, {}},
			Named: map[string]*shapespb.Tree{"x": {Label: "y", Children: []*shapespb.Tree{{}}}}},
		"Invoice": &billingpb.Invoice{Id: 5, Who: "w", Lines: []*billingpb.Line{{Description: "d", Cents: -3, Discount: -2, Quantities: []int32{1, -1}}},
			CreatedAt: timestamppb.New(when), Grace: durationpb.New(time.Second), Note: wrapperspb.String(""), Totals: map[string]int64{"a": 1, "b": -1},
			Kind: billingpb.Kind_CASH, Payment: &billingpb.Invoice_Iban{Iban: "NO93"}},
	}
	for name, message := range cases {
		method := "/interop.Mirror/" + strings.Split(name, "/")[0]
		sent, err := proto.MarshalOptions{Deterministic: true}.Marshal(message)
		if err != nil {
			return err
		}
		var back []byte
		if err := conn.Invoke(context.Background(), method, &sent, &back, grpc.ForceCodec(raw{})); err != nil {
			return fmt.Errorf("%s: %v", name, err)
		}
		if !bytes.Equal(sent, back) {
			return fmt.Errorf("%s: sent %x and got back %x", name, sent, back)
		}
	}
	return nil
}

// grpc-go's own health client: the whole server, a name with no checks, one whose check fails and passes again while it's watched, all
// of them listed, and one that isn't there.
func healthChecks(conn *grpc.ClientConn, api billingpb.BillingServiceClient) error {
	client := healthpb.NewHealthClient(conn)
	for _, name := range []string{"", "live", "billing.BillingService"} {
		reply, err := client.Check(context.Background(), &healthpb.HealthCheckRequest{Service: name})
		if err != nil || reply.Status != healthpb.HealthCheckResponse_SERVING {
			return fmt.Errorf("Check(%q): %v %v", name, reply, err)
		}
	}
	_, err := client.Check(context.Background(), &healthpb.HealthCheckRequest{Service: "nope"})
	if err := wantCode(err, codes.NotFound); err != nil {
		return fmt.Errorf("Check of a name that isn't there: %v", err)
	}
	listed, err := client.List(context.Background(), &healthpb.HealthListRequest{})
	if err != nil {
		return fmt.Errorf("List: %v", err)
	}
	for _, name := range []string{"", "live", "billing.BillingService"} {
		if got := listed.Statuses[name]; got == nil || got.Status != healthpb.HealthCheckResponse_SERVING {
			return fmt.Errorf("List gave %v", listed.Statuses)
		}
	}
	unknown, err := client.Watch(context.Background(), &healthpb.HealthCheckRequest{Service: "nope"})
	if err != nil {
		return err
	}
	if reply, err := unknown.Recv(); err != nil || reply.Status != healthpb.HealthCheckResponse_SERVICE_UNKNOWN {
		return fmt.Errorf("Watch of a name that isn't there: %v %v", reply, err)
	}
	ctx, cancel := within(10 * time.Second)
	defer cancel()
	watch, err := client.Watch(ctx, &healthpb.HealthCheckRequest{Service: "billing.BillingService"})
	if err != nil {
		return err
	}
	for _, step := range []struct {
		id   int64
		want healthpb.HealthCheckResponse_ServingStatus
	}{{0, healthpb.HealthCheckResponse_SERVING}, {4242, healthpb.HealthCheckResponse_NOT_SERVING}, {4243, healthpb.HealthCheckResponse_SERVING}} {
		if step.id != 0 {
			if _, err := api.GetInvoice(context.Background(), &billingpb.GetInvoiceRequest{Id: step.id}); err != nil {
				return err
			}
		}
		if reply, err := watch.Recv(); err != nil || reply.Status != step.want {
			return fmt.Errorf("Watch, after %d: %v %v", step.id, reply, err)
		}
	}
	return nil
}

func main() {
	addr := flag.String("addr", "", "the service, without TLS")
	mirrorAddr := flag.String("mirror", "", "where interop.Mirror is, if it isn't on -addr")
	tlsAddr := flag.String("tls", "", "the service over TLS")
	cert := flag.String("cert", "", "the certificate that one has")
	flag.Parse()
	if *mirrorAddr == "" {
		*mirrorAddr = *addr
	}

	conn, counted := dial(*addr, grpc.WithDefaultCallOptions(grpc.MaxCallSendMsgSize(64<<20)))
	api := billingpb.NewBillingServiceClient(conn)
	mirror, _ := dial(*mirrorAddr)
	var group sync.WaitGroup
	check(&group, "unary, with metadata both ways and -bin", func() error { return unary(api) })
	check(&group, "replies that stream", func() error { return streamedReplies(api) })
	check(&group, "a request that streams", func() error { return streamedRequest(api) })
	check(&group, "both ways, a reply to each message before the next", func() error { return bothWays(api) })
	check(&group, "statuses and messages that need escaping", func() error { return statuses(api) })
	check(&group, "a deadline reaching the handler, expiring, and a cancel", func() error { return deadlines(api) })
	check(&group, "a message of the 4 MiB limit and one over it, each way", func() error { return sizes(api) })
	check(&group, "500 calls and 50 chats at once on one connection", func() error { return many(api) })
	check(&group, "a flood of messages still coming when the server ends the call", func() error { return flood(api) })
	check(&group, "keepalive PINGs answered in a 12 s call", func() error { return pings(*addr) })
	check(&group, "gzip offered, and a call that uses it Unimplemented", func() error { return compression(api) })
	check(&group, "an rpc and a service that aren't there", func() error { return unimplemented(conn) })
	check(&group, "every shape of message, byte for byte", func() error { return mirrored(mirror) })
	check(&group, "the health service", func() error { return healthChecks(conn, api) })
	if *tlsAddr != "" {
		check(&group, "over TLS", func() error {
			creds, err := credentials.NewClientTLSFromFile(*cert, "localhost")
			if err != nil {
				return err
			}
			secure, err := grpc.NewClient(*tlsAddr, grpc.WithTransportCredentials(creds))
			if err != nil {
				return err
			}
			defer secure.Close()
			api := billingpb.NewBillingServiceClient(secure)
			if err := unary(api); err != nil {
				return err
			}
			if err := bothWays(api); err != nil {
				return err
			}
			return streamedReplies(api)
		})
	}
	group.Wait()
	if n := counted.opened.Load(); n != 1 {
		failures.Add(1)
		say("FAIL one connection for all of it: there were %d", n)
	} else {
		say("ok one connection for all of it")
	}
	conn.Close()
	mirror.Close()
	if n := failures.Load(); n > 0 {
		say("interop: grpc-go's client, %d failed", n)
		os.Exit(1)
	}
	say("interop: grpc-go's client, every check passed")
}

