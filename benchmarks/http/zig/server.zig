// The benchmark app on Zig's std.http.Server, with a thread per connection, since std has no event loop in 0.15. See ../README.md.
//
// std.http.Server doesn't send a Date header, and nothing here adds one, so its responses are 37 bytes shorter than the others'.
const std = @import("std");

const text = std.http.Header{ .name = "Content-Type", .value = "text/plain; charset=utf-8" };
const json = std.http.Header{ .name = "Content-Type", .value = "application/json" };

fn reply(request: *std.http.Server.Request, status: std.http.Status, header: *const std.http.Header, body: []const u8) !void {
    try request.respond(body, .{ .status = status, .extra_headers = header[0..1] });
}

const Tally = struct { sku: []const u8, quantity: i64 = 0, cents: i64 = 0 };

fn moreCentsFirst(_: void, a: Tally, b: Tally) bool {
    if (a.cents != b.cents) return a.cents > b.cents;
    return std.mem.lessThan(u8, a.sku, b.sku);
}

// POST /work, the same steps in every server here: a checksum of the body, then its lines added up by SKU in a hash table, sorted, and written out.
// An arena per request is how Zig would usually do this, which isn't one allocation per object like the others.
fn work(allocator: std.mem.Allocator, body: []const u8) ![]const u8 {
    var digest: u32 = 2166136261;
    for (0..4) |_| {
        for (body) |byte| digest = (digest ^ byte) *% 16777619;
    }
    var tallies = std.StringHashMap(Tally).init(allocator);
    var lines: i64 = 0;
    var total: i64 = 0;
    var rows = std.mem.splitScalar(u8, body, '\n');
    while (rows.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ',');
        const sku = fields.next() orelse return error.BadBody;
        const quantity = try std.fmt.parseInt(i64, fields.next() orelse return error.BadBody, 10);
        const cents = try std.fmt.parseInt(i64, fields.next() orelse return error.BadBody, 10);
        const found = try tallies.getOrPutValue(sku, .{ .sku = sku });
        found.value_ptr.quantity += quantity;
        found.value_ptr.cents += quantity * cents;
        lines += 1;
        total += quantity * cents;
    }
    const sorted = try allocator.alloc(Tally, tallies.count());
    var values = tallies.valueIterator();
    var next: usize = 0;
    while (values.next()) |tally| : (next += 1) sorted[next] = tally.*;
    std.mem.sort(Tally, sorted, {}, moreCentsFirst);
    var out = std.Io.Writer.Allocating.init(allocator);
    try out.writer.print("{{\"lines\":{d},\"total\":{d},\"digest\":{d},\"items\":[", .{ lines, total, digest });
    for (sorted, 0..) |tally, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("{{\"sku\":\"{s}\",\"quantity\":{d},\"cents\":{d}}}", .{ tally.sku, tally.quantity, tally.cents });
    }
    try out.writer.writeAll("]}");
    return out.written();
}

fn route(request: *std.http.Server.Request) !void {
    const target = request.head.target;
    const method = request.head.method;
    if (method == .GET and std.mem.eql(u8, target, "/plaintext")) {
        return reply(request, .ok, &text, "Hello, World!");
    }
    if (method == .GET and std.mem.eql(u8, target, "/json")) {
        var out: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&out);
        try std.json.Stringify.value(.{ .message = "Hello, World!" }, .{}, &writer);
        return reply(request, .ok, &json, writer.buffered());
    }
    if (method == .GET and std.mem.startsWith(u8, target, "/users/")) {
        var out: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&out);
        try std.json.Stringify.value(.{ .id = target[7..] }, .{}, &writer);
        return reply(request, .ok, &json, writer.buffered());
    }
    if (method == .POST and std.mem.eql(u8, target, "/echo")) {
        var read_buffer: [4096]u8 = undefined;
        var body: [4096]u8 = undefined;
        const reader = try request.readerExpectContinue(&read_buffer);
        const length = try reader.readSliceShort(&body);
        return reply(request, .ok, &text, body[0..length]);
    }
    if (method == .POST and std.mem.eql(u8, target, "/work")) {
        var read_buffer: [4096]u8 = undefined;
        var body: [4096]u8 = undefined;
        const reader = try request.readerExpectContinue(&read_buffer);
        const length = try reader.readSliceShort(&body);
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        return reply(request, .ok, &json, try work(arena.allocator(), body[0..length]));
    }
    return reply(request, .not_found, &text, "Not Found\n");
}

fn serve(connection: std.net.Server.Connection) void {
    defer connection.stream.close();
    std.posix.setsockopt(connection.stream.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1))) catch return;
    var read_buffer: [8192]u8 = undefined;
    var write_buffer: [8192]u8 = undefined;
    var reader = connection.stream.reader(&read_buffer);
    var writer = connection.stream.writer(&write_buffer);
    var server = std.http.Server.init(reader.interface(), &writer.interface);
    while (true) {
        var request = server.receiveHead() catch return;
        route(&request) catch return;
        if (!request.head.keep_alive) return;
    }
}

pub fn main() !void {
    const address = try std.net.Address.parseIp("127.0.0.1", 18088);
    var listener = try address.listen(.{ .reuse_address = true, .kernel_backlog = 4096 });
    while (true) {
        const connection = try listener.accept();
        // Zig's default thread stack is 16 MiB of address space. With 1,024 connections that's over the 4 GiB cap every server runs under,
        // so this has to be smaller. Nothing here goes deep.
        const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, serve, .{connection});
        thread.detach();
    }
}
