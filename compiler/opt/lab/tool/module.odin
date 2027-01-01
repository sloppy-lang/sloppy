package main

import "core:os"
import opt "../../"

module :: proc(args: []string) {
	if len(args) != 2 do fail("module TEXT MODULE")
	text, unread := os.read_entire_file(args[0], context.allocator)
	if unread != nil do fail("%s: %s", args[0], os.error_string(unread))
	memory: opt.Arena
	functions, problem := opt.parse_lab(string(text), &memory)
	if why, wrong := problem.?; wrong do fail("%s: %s", args[0], why)
	made := opt.Lab_Module{version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = functions}
	if why, wrong := opt.save_module(&made, {}, args[1]).?; wrong do fail("%s", why)
}
