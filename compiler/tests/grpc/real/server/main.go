// A grpc-go server for tests/grpc/real.slop's client to call: billing.BillingService answered as real.slop answers it, on several listeners
// that each differ in one way, and interop.Mirror on one that checks the bytes it's sent against what grpc-go writes for the same message.
// It says each listener's port as `port NAME N` and serves until it's sent SIGTERM.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/base64"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/health"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/keepalive"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/wrapperspb"

	"interop/pb/billingpb"
	"interop/pb/shapespb"
)

// What a slow call came to, by its number, for GetInvoice with a negative id to ask about.
var seen sync.Map

type billing struct {
	billingpb.UnimplementedBillingServiceServer
	name     string
	accepted *atomic.Int64
	// For the listener whose GetInvoice 9999 stops it gracefully, and starts another on its port.
	graceful func()
	// grpc-go's own health service, on the main listener, whose `billing.BillingService` GetInvoice 4242 makes NOT_SERVING and 4243
	// SERVING again, as real.slop's check `flag` does.
	health *health.Server
}

func first(md metadata.MD, key string) (string, bool) {
	if values := md.Get(key); len(values) > 0 {
		return values[0], true
	}
	return "", false
}

func (b *billing) GetInvoice(ctx context.Context, req *billingpb.GetInvoiceRequest) (*billingpb.Invoice, error) {
	switch {
	case req.Id == 404:
		return nil, status.Error(codes.NotFound, "no invoice 404")
	case (req.Id == 4242 || req.Id == 4243) && b.health != nil:
		serving := healthpb.HealthCheckResponse_SERVING
		if req.Id == 4242 {
			serving = healthpb.HealthCheckResponse_NOT_SERVING
		}
		b.health.SetServingStatus("billing.BillingService", serving)
		return &billingpb.Invoice{Id: req.Id, Who: b.name}, nil
	case req.Id == 9998:
		return &billingpb.Invoice{Id: req.Id, Who: strconv.FormatInt(b.accepted.Load(), 10)}, nil
	case req.Id == 9999 && b.graceful != nil:
		go b.graceful()
		return &billingpb.Invoice{Id: req.Id, Who: "stopping"}, nil
	case req.Id < 0:
		who, ok := seen.Load(-req.Id)
		if !ok {
			who = "nothing"
		}
		return &billingpb.Invoice{Id: req.Id, Who: who.(string)}, nil
	}
	md, _ := metadata.FromIncomingContext(ctx)
	who, ok := first(md, "x-who")
	if !ok {
		who = b.name
	}
	head := metadata.Pairs("x-head", "from the head")
	tail := metadata.Pairs("x-tail", "from the end")
	invoice := &billingpb.Invoice{Id: req.Id, Who: who, Kind: billingpb.Kind_CARD}
	if data, ok := first(md, "x-data-bin"); ok {
		head.Append("x-echo-bin", data)
		tail.Append("x-echo-bin", data)
		invoice.Note = wrapperspb.String(base64.StdEncoding.EncodeToString([]byte(data)))
	}
	if deadline, ok := ctx.Deadline(); ok {
		invoice.SawTimeout = strconv.FormatInt(time.Until(deadline).Nanoseconds(), 10)
	}
	grpc.SetHeader(ctx, head)
	grpc.SetTrailer(ctx, tail)
	return invoice, nil
}

func (b *billing) Fail(ctx context.Context, req *billingpb.FailRequest) (*billingpb.Invoice, error) {
	grpc.SetHeader(ctx, metadata.Pairs("x-head-meta", "here"))
	grpc.SetTrailer(ctx, metadata.Pairs("x-trailer-meta", "secret"))
	md, _ := metadata.FromIncomingContext(ctx)
	if data, ok := first(md, "x-data-bin"); ok {
		grpc.SetHeader(ctx, metadata.Pairs("x-echo-bin", data))
		grpc.SetTrailer(ctx, metadata.Pairs("x-echo-bin", data))
	}
	switch req.Where {
	case "failed":
		return nil, status.Error(codes.Code(req.Status), req.Message)
	case "error":
		return nil, status.Error(codes.Unknown, "") // as real.slop says of an error that isn't a grpc.Failed
	case "panic":
		return nil, status.Error(codes.Internal, "the handler panicked")
	case "late":
		return nil, status.Error(codes.Canceled, "cancelled by the handler itself")
	}
	return &billingpb.Invoice{Who: "fine"}, nil
}

func (b *billing) Slow(ctx context.Context, req *billingpb.SlowRequest) (*billingpb.Invoice, error) {
	number := int64(req.Ms % 1000)
	seen.Store(number, "started")
	select {
	case <-time.After(time.Duration(int64(req.Ms)-number) * time.Millisecond):
		seen.Store(number, "finished")
		return &billingpb.Invoice{Who: b.name}, nil
	case <-ctx.Done():
		seen.Store(number, "stopped")
		return nil, status.FromContextError(ctx.Err()).Err()
	}
}

func (b *billing) Watch(req *billingpb.WatchRequest, out grpc.ServerStreamingServer[billingpb.WatchReply]) error {
	count := req.Count
	if count >= 100000 {
		// The head goes at once, well before the first reply.
		out.SendHeader(metadata.Pairs("x-stream-head", "watching", "x-early", "yes"))
		time.Sleep(300 * time.Millisecond)
		count -= 100000
	} else {
		out.SetHeader(metadata.Pairs("x-stream-head", "watching"))
	}
	n := count
	if n < 0 {
		n = -n
	}
	for i := int32(1); i <= n; i++ {
		if err := out.Send(&billingpb.WatchReply{N: i}); err != nil {
			return err
		}
	}
	out.SetTrailer(metadata.Pairs("x-stream-trailer", "done"))
	if count < 0 {
		return status.Errorf(codes.FailedPrecondition, "stopped after %d", n)
	}
	return nil
}

func (b *billing) Collect(in grpc.ClientStreamingServer[billingpb.Chunk, billingpb.Summary]) error {
	var count, sum int32
	for {
		chunk, err := in.Recv()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		count++
		sum += chunk.N
	}
	in.SetTrailer(metadata.Pairs("x-sum", strconv.Itoa(int(sum))))
	return in.SendAndClose(&billingpb.Summary{Count: count})
}

func (b *billing) Chat(stream grpc.BidiStreamingServer[billingpb.Note, billingpb.Note]) error {
	for {
		note, err := stream.Recv()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		text := note.Text
		switch {
		case text == "stop":
			return status.Error(codes.Aborted, "told to stop")
		case text == "end":
			return nil
		case strings.HasPrefix(text, "#"):
			continue
		case strings.HasPrefix(text, "size "):
			size, _ := strconv.Atoi(strings.TrimPrefix(text, "size "))
			text = strings.Repeat("x", size)
		case strings.HasPrefix(text, "slow"):
			time.Sleep(250 * time.Millisecond)
			text = "echo " + text
		default:
			text = "echo " + text
		}
		if err := stream.Send(&billingpb.Note{Text: text}); err != nil {
			return err
		}
	}
}

// Bytes in, bytes out: what the mirror is sent, as it was sent.
type raw struct{}

func (raw) Marshal(v any) ([]byte, error)      { return *(v.(*[]byte)), nil }
func (raw) Unmarshal(data []byte, v any) error { *(v.(*[]byte)) = append([]byte(nil), data...); return nil }
func (raw) Name() string                       { return "proto" }

func messageFor(method string) proto.Message {
	switch method {
	case "/interop.Mirror/Scalars":
		return &shapespb.Scalars{}
	case "/interop.Mirror/Optionals":
		return &shapespb.Optionals{}
	case "/interop.Mirror/Repeateds":
		return &shapespb.Repeateds{}
	case "/interop.Mirror/WellKnown":
		return &shapespb.WellKnown{}
	case "/interop.Mirror/Maps":
		return &shapespb.Maps{}
	case "/interop.Mirror/Pick":
		return &shapespb.Pick{}
	case "/interop.Mirror/Tree":
		return &shapespb.Tree{}
	case "/interop.Mirror/Invoice":
		return &billingpb.Invoice{}
	}
	return nil
}

// The message read as grpc-go reads it and written as it writes it, which has to be the bytes it came as, and then sent back as they came.
func mirror(_ any, stream grpc.ServerStream) error {
	method, _ := grpc.MethodFromServerStream(stream)
	message := messageFor(method)
	if message == nil {
		return status.Errorf(codes.Unimplemented, "no method %s", method)
	}
	var in []byte
	if err := stream.RecvMsg(&in); err != nil {
		return err
	}
	if err := proto.Unmarshal(in, message); err != nil {
		return status.Errorf(codes.InvalidArgument, "grpc-go can't read it: %v", err)
	}
	again, err := proto.MarshalOptions{Deterministic: true}.Marshal(message)
	if err != nil {
		return status.Errorf(codes.Internal, "grpc-go can't write it: %v", err)
	}
	if !bytes.Equal(in, again) {
		return status.Errorf(codes.InvalidArgument, "sent %x, which grpc-go writes as %x", in, again)
	}
	return stream.SendMsg(&in)
}

// A listener that counts the connections it takes.
type counting struct {
	net.Listener
	accepted *atomic.Int64
}

func (c counting) Accept() (net.Conn, error) {
	conn, err := c.Listener.Accept()
	if err == nil {
		c.accepted.Add(1)
	}
	return conn, err
}

func listen(port int) net.Listener {
	for tries := 0; ; tries++ {
		lis, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
		if err == nil {
			return lis
		}
		if tries > 200 {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

var servers []*grpc.Server
var mu sync.Mutex

func serve(name string, lis net.Listener, b *billing, options ...grpc.ServerOption) *grpc.Server {
	accepted := &atomic.Int64{}
	if b != nil {
		b.accepted = accepted
	}
	server := grpc.NewServer(options...)
	if b != nil {
		billingpb.RegisterBillingServiceServer(server, b)
	}
	if b != nil && b.health != nil {
		healthpb.RegisterHealthServer(server, b.health)
	}
	mu.Lock()
	servers = append(servers, server)
	mu.Unlock()
	go server.Serve(counting{lis, accepted})
	if name != "" {
		fmt.Printf("port %s %d\n", name, lis.Addr().(*net.TCPAddr).Port)
	}
	return server
}

func main() {
	cert := flag.String("cert", "", "a certificate, for the listener over TLS")
	key := flag.String("key", "", "its key")
	flag.Parse()

	statuses := health.NewServer()
	for _, name := range []string{"", "live", "billing.BillingService"} {
		statuses.SetServingStatus(name, healthpb.HealthCheckResponse_SERVING)
	}
	serve("main", listen(0), &billing{name: "Ada", health: statuses})
	serve("mirror", listen(0), nil, grpc.ForceServerCodec(raw{}), grpc.UnknownServiceHandler(mirror))
	serve("limited", listen(0), &billing{name: "Ada"}, grpc.MaxConcurrentStreams(2))
	serve("aged", listen(0), &billing{name: "Ada"}, grpc.KeepaliveParams(keepalive.ServerParameters{MaxConnectionAge: 500 * time.Millisecond, MaxConnectionAgeGrace: 20 * time.Second}))
	serve("pings", listen(0), &billing{name: "Ada"}, grpc.KeepaliveParams(keepalive.ServerParameters{Time: time.Second, Timeout: time.Second}))
	// GetInvoice 9999 stops this one gracefully, with its calls in hand let finish, and starts another on its port, whose GetInvoice says `second`.
	gracefulLis := listen(0)
	port := gracefulLis.Addr().(*net.TCPAddr).Port
	var graceful *grpc.Server
	var once sync.Once
	b := &billing{name: "first"}
	b.graceful = func() {
		once.Do(func() {
			done := make(chan struct{})
			go func() {
				graceful.GracefulStop()
				close(done)
			}()
			serve("", listen(port), &billing{name: "second"})
			<-done
		})
	}
	graceful = serve("graceful", gracefulLis, b)
	if *cert != "" {
		pair, err := tls.LoadX509KeyPair(*cert, *key)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		serve("tls", listen(0), &billing{name: "Ada"}, grpc.Creds(credentials.NewServerTLSFromCert(&pair)))
	}
	fmt.Println("serving")

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	<-stop
	mu.Lock()
	defer mu.Unlock()
	for _, server := range servers {
		server.Stop()
	}
}
