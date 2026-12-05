-- A second client, to show none of this is only for VS Code: Neovim's own, with no configuration but `sloppy lsp` as its server, run with no display.
--
--     nvim --headless -u NONE -i NONE -n -l nvim.lua SLOPPY DIRECTORY
local sloppy, directory = arg[1], arg[2]

local function fail(what, got)
  io.stderr:write("FAILED nvim: " .. what .. ": " .. vim.inspect(got) .. "\n")
  os.exit(1)
end

local path = directory .. "/a.slop"
local text = {
  "// The greeting.",
  "fn hilsen(navn: string): string {",
  '  return "🎉 ${navn}"',
  "}",
  "",
  "fn main() {",
  '  let 𐌰 = "é"; print(hilsen(𐌰)); print("🎉🎉 ${nope}")',
  "}",
}
vim.fn.writefile(text, path)
vim.cmd.edit(path)
local buffer = vim.api.nvim_get_current_buf()

local client = vim.lsp.get_client_by_id(vim.lsp.start({ name = "sloppy", cmd = { sloppy, "lsp" }, root_dir = directory }))
if not client then fail("no client", nil) end
if not vim.wait(10000, function() return client.initialized end) then fail("it didn't initialize", client) end

if not vim.wait(10000, function() return #vim.diagnostic.get(buffer) > 0 end) then fail("no diagnostics", nil) end
local found = vim.diagnostic.get(buffer)[1]
local line = text[found.lnum + 1]
if line:sub(found.col + 1, found.end_col) ~= "nope" then fail("where the diagnostic is", found) end
if not found.message:find("nothing called") then fail("what it says", found) end

local function at(needle, row)
  local column = text[row + 1]:find(needle, 1, true) - 1
  return { textDocument = { uri = vim.uri_from_bufnr(buffer) }, position = { line = row, character = vim.str_utfindex(text[row + 1], client.offset_encoding, column) } }
end

local function ask(method, params)
  local replies = vim.lsp.buf_request_sync(buffer, method, params, 10000)
  if not replies or not replies[client.id] then fail("no reply to " .. method, replies) end
  if replies[client.id].err then fail(method, replies[client.id].err) end
  return replies[client.id].result
end

local hover = ask("textDocument/hover", at("hilsen(𐌰)", 6))
if not hover.contents.value:find("fn hilsen", 1, true) then fail("hover", hover) end

local definition = ask("textDocument/definition", at("hilsen(𐌰)", 6))
if definition[1].range.start.line ~= 1 or definition[1].range.start.character ~= 3 then fail("definition", definition) end

local references = ask("textDocument/references", vim.tbl_extend("force", at("𐌰 =", 6), { context = { includeDeclaration = true } }))
if #references ~= 2 then fail("references", references) end

local prepared = ask("textDocument/prepareRename", at("hilsen(𐌰)", 6))
if prepared.placeholder ~= "hilsen" then fail("prepareRename", prepared) end

local edit = ask("textDocument/rename", vim.tbl_extend("force", at("hilsen(𐌰)", 6), { newName = "greet" }))
vim.lsp.util.apply_workspace_edit(edit, client.offset_encoding)
if vim.api.nvim_buf_get_lines(buffer, 1, 2, false)[1] ~= "fn greet(navn: string): string {" then fail("the renamed line", vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) end
if not vim.api.nvim_buf_get_lines(buffer, 6, 7, false)[1]:find("print(greet(𐌰))", 1, true) then fail("the renamed use", vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) end

-- It's kept up with those edits, and a mess gets formatted.
vim.api.nvim_buf_set_lines(buffer, 0, 1, false, { "// The   greeting.   " })
vim.lsp.buf.format({ async = false, bufnr = buffer })
if vim.api.nvim_buf_get_lines(buffer, 0, 1, false)[1] ~= "// The   greeting." then fail("what was formatted", vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) end

local symbols = ask("textDocument/documentSymbol", { textDocument = { uri = vim.uri_from_bufnr(buffer) } })
if #symbols ~= 2 or symbols[1].name ~= "greet" then fail("symbols", symbols) end

client:stop()
if not vim.wait(10000, function() return client:is_stopped() end) then fail("it didn't stop", nil) end
print("ok nvim: with " .. client.offset_encoding .. " positions")
vim.cmd("qa!")
