// Server reflection, asked with grpc-go's own reflection client of the service tests/grpc/real.slop serves: what it lists, each file it
// gives built into a registry by protobuf-go, which checks it as protoc would, and each compared with what protoc makes of the same
// .proto files, and with grpc-go's own descriptors of gRPC's health and reflection files. Options other than those a descriptor needs to
// read a message aren't carried, so a file's options are left out of the comparison. Each check says `ok NAME` or `FAIL NAME: why`.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"slices"
	"sort"
	"strings"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	reflectionpb "google.golang.org/grpc/reflection/grpc_reflection_v1"
	"google.golang.org/protobuf/encoding/prototext"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protodesc"
	"google.golang.org/protobuf/types/descriptorpb"
)

var failed int

func say(name string, err error) {
	if err != nil {
		failed++
		fmt.Printf("FAIL %s: %v\n", name, err)
		return
	}
	fmt.Printf("ok %s\n", name)
}

type asker struct {
	stream grpc.BidiStreamingClient[reflectionpb.ServerReflectionRequest, reflectionpb.ServerReflectionResponse]
}

func (a asker) ask(request *reflectionpb.ServerReflectionRequest) (*reflectionpb.ServerReflectionResponse, error) {
	if err := a.stream.Send(request); err != nil {
		return nil, err
	}
	reply, err := a.stream.Recv()
	if err != nil {
		return nil, err
	}
	if !proto.Equal(reply.OriginalRequest, request) || reply.ValidHost != request.Host {
		return nil, fmt.Errorf("the reply didn't carry the request: %v", reply)
	}
	return reply, nil
}

// The files a reply gave, read.
func filesIn(reply *reflectionpb.ServerReflectionResponse) ([]*descriptorpb.FileDescriptorProto, error) {
	answer := reply.GetFileDescriptorResponse()
	if answer == nil {
		return nil, fmt.Errorf("no files: %v", reply)
	}
	var out []*descriptorpb.FileDescriptorProto
	for _, raw := range answer.FileDescriptorProto {
		file := &descriptorpb.FileDescriptorProto{}
		if err := proto.Unmarshal(raw, file); err != nil {
			return nil, err
		}
		out = append(out, file)
	}
	return out, nil
}

// A file as it's compared: without its options, which aren't carried, or what protoc says of where things are in it.
func plain(file *descriptorpb.FileDescriptorProto) *descriptorpb.FileDescriptorProto {
	copied := proto.Clone(file).(*descriptorpb.FileDescriptorProto)
	copied.Options = nil
	copied.SourceCodeInfo = nil
	return copied
}

func same(served, want *descriptorpb.FileDescriptorProto) error {
	a, b := plain(served), plain(want)
	if proto.Equal(a, b) {
		return nil
	}
	return fmt.Errorf("%s differs: served\n%s\nwhere protoc has\n%s", want.GetName(), prototext.Format(a), prototext.Format(b))
}

func main() {
	addr := flag.String("addr", "", "the service")
	set := flag.String("protoc", "", "what protoc made of tests/grpc/cases, with what it imports")
	flag.Parse()
	conn, err := grpc.NewClient(*addr, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		fmt.Println("FAIL dial:", err)
		os.Exit(1)
	}
	defer conn.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	stream, err := reflectionpb.NewServerReflectionClient(conn).ServerReflectionInfo(ctx)
	if err != nil {
		fmt.Println("FAIL the stream:", err)
		os.Exit(1)
	}
	a := asker{stream}

	listed, err := a.ask(&reflectionpb.ServerReflectionRequest{Host: "here", MessageRequest: &reflectionpb.ServerReflectionRequest_ListServices{}})
	var names []string
	if err == nil {
		for _, s := range listed.GetListServicesResponse().GetService() {
			names = append(names, s.Name)
		}
		sort.Strings(names)
		want := []string{"billing.BillingService", "grpc.health.v1.Health", "grpc.reflection.v1.ServerReflection", "interop.Mirror", "shapes.Shapes"}
		if !slices.Equal(names, want) {
			err = fmt.Errorf("listed %v", names)
		}
	}
	say("the services listed", err)

	// Every service's file, with what it imports.
	got := map[string]*descriptorpb.FileDescriptorProto{}
	for _, name := range names {
		reply, err := a.ask(&reflectionpb.ServerReflectionRequest{MessageRequest: &reflectionpb.ServerReflectionRequest_FileContainingSymbol{FileContainingSymbol: name}})
		if err == nil {
			var files []*descriptorpb.FileDescriptorProto
			files, err = filesIn(reply)
			if err == nil && !slices.ContainsFunc(files[0].Service, func(s *descriptorpb.ServiceDescriptorProto) bool {
				return files[0].GetPackage()+"."+s.GetName() == name
			}) {
				err = fmt.Errorf("the first file, %s, doesn't have it", files[0].GetName())
			}
			for _, f := range files {
				got[f.GetName()] = f
			}
		}
		say("the file of "+name, err)
	}

	// Symbols of every kind, and a file by its name.
	for _, symbol := range []string{"billing.Invoice", "billing.Invoice.TotalsEntry", "billing.Kind", "shapes.Pick", "billing.BillingService.Chat", "grpc.health.v1.HealthCheckResponse.ServingStatus"} {
		reply, err := a.ask(&reflectionpb.ServerReflectionRequest{MessageRequest: &reflectionpb.ServerReflectionRequest_FileContainingSymbol{FileContainingSymbol: symbol}})
		if err == nil {
			_, err = filesIn(reply)
		}
		say("the file of "+symbol, err)
	}
	for _, file := range []string{"billing.proto", "google/protobuf/timestamp.proto"} {
		reply, err := a.ask(&reflectionpb.ServerReflectionRequest{MessageRequest: &reflectionpb.ServerReflectionRequest_FileByFilename{FileByFilename: file}})
		var files []*descriptorpb.FileDescriptorProto
		if err == nil {
			files, err = filesIn(reply)
		}
		if err == nil && files[0].GetName() != file {
			err = fmt.Errorf("the first file was %s", files[0].GetName())
		}
		say("the file "+file, err)
	}
	for _, request := range []*reflectionpb.ServerReflectionRequest{
		{MessageRequest: &reflectionpb.ServerReflectionRequest_FileByFilename{FileByFilename: "nope.proto"}},
		{MessageRequest: &reflectionpb.ServerReflectionRequest_FileContainingSymbol{FileContainingSymbol: "billing.Nope"}},
		{MessageRequest: &reflectionpb.ServerReflectionRequest_FileContainingExtension{FileContainingExtension: &reflectionpb.ExtensionRequest{ContainingType: "billing.Invoice", ExtensionNumber: 100}}},
		{MessageRequest: &reflectionpb.ServerReflectionRequest_AllExtensionNumbersOfType{AllExtensionNumbersOfType: "billing.Nope"}},
	} {
		reply, err := a.ask(request)
		if err == nil && reply.GetErrorResponse().GetErrorCode() != 5 {
			err = fmt.Errorf("it said %v", reply)
		}
		say(fmt.Sprintf("NOT_FOUND for %v", request.MessageRequest), err)
	}
	numbers, err := a.ask(&reflectionpb.ServerReflectionRequest{MessageRequest: &reflectionpb.ServerReflectionRequest_AllExtensionNumbersOfType{AllExtensionNumbersOfType: "billing.Invoice"}})
	if err == nil && (numbers.GetAllExtensionNumbersResponse().GetBaseTypeName() != "billing.Invoice" || len(numbers.GetAllExtensionNumbersResponse().GetExtensionNumber()) != 0) {
		err = fmt.Errorf("it said %v", numbers)
	}
	say("no extension numbers of a message", err)
	stream.CloseSend()

	// protobuf-go builds them all, which checks them.
	var all descriptorpb.FileDescriptorSet
	var names2 []string
	for name, f := range got {
		all.File = append(all.File, f)
		names2 = append(names2, name)
	}
	sort.Strings(names2)
	_, err = protodesc.NewFiles(&all)
	say("protobuf-go builds "+strings.Join(names2, ", "), err)

	// Each against protoc's, and gRPC's own two against grpc-go's.
	raw, err := os.ReadFile(*set)
	var made descriptorpb.FileDescriptorSet
	if err == nil {
		err = proto.Unmarshal(raw, &made)
	}
	if err != nil {
		say("protoc's descriptors", err)
	}
	want := map[string]*descriptorpb.FileDescriptorProto{}
	for _, f := range made.File {
		want[f.GetName()] = f
	}
	want["grpc/health/v1/health.proto"] = protodesc.ToFileDescriptorProto(healthpb.File_grpc_health_v1_health_proto)
	want["grpc/reflection/v1/reflection.proto"] = protodesc.ToFileDescriptorProto(reflectionpb.File_grpc_reflection_v1_reflection_proto)
	for _, name := range names2 {
		w, ok := want[name]
		if !ok {
			say("served "+name, fmt.Errorf("there's nothing to compare it with"))
			continue
		}
		say("served "+name+" is protoc's", same(got[name], w))
	}
	if failed > 0 {
		fmt.Printf("reflection: %d failed\n", failed)
		os.Exit(1)
	}
	fmt.Println("reflection: every check passed")
}
