# Sloppy for VS Code

Highlighting comes from a TextMate grammar, SQL in `db.sql { }` and `schema { }` included. The rest comes from `sloppy lsp`:

- errors with their `help` lines as you type, and `sloppy lint`'s findings as warnings once there are no errors
- go to definition (including into the libraries), find references, rename, hover and completion
- the outline, formatting, and quick fixes for what `sloppy fix` offers

It isn't on any marketplace. [Tools](../../site/src/content/docs/tools.mdx#an-editor) describes it.

It needs `sloppy` [installed](../../site/src/content/docs/install.mdx) and on `PATH`, or `"sloppy.path"` set to it in your settings.

## Installing

As a package, with Node installed:

```sh
cd editors/vscode
npm install
npx @vscode/vsce package --skip-license
code --install-extension sloppy-0.0.1.vsix       # or codium
```

Or, to work on it, link it in. Changes to the grammar and `extension.js` then only need the window reloaded:

```sh
cd editors/vscode
npm install
ln -s "$PWD" ~/.vscode/extensions/sloppy        # or ~/.vscode-oss/extensions for VSCodium
```

## Debugging

F5 on a `.slop` file builds it with `sloppy build -g` and starts it under gdb. Breakpoints go in the margin of `.slop` files, stepping goes by their lines, and locals and values show as the language writes them and open into their fields. It needs gdb 14 or later, run as `gdb -i dap`. [Tools](../../site/src/content/docs/tools.mdx#a-debugger) explains a `-g` build.

With no `launch.json`, F5 debugs the open file. A `launch.json` can say more:

```json
{
  "version": "0.2.0",
  "configurations": [
    { "type": "sloppy", "request": "launch", "name": "The server", "program": "${workspaceFolder}/src", "args": ["--port", "8080"] },
    { "type": "sloppy", "request": "attach", "name": "One that's running", "pid": 4242 },
    { "type": "sloppy", "request": "attach", "name": "On the build machine", "target": "localhost:2345", "program": "${workspaceFolder}/app" }
  ]
}
```

In a `launch`, `program` is a `.slop` file or a directory that's one program, built into the system's temporary directory. In an `attach`, it's the program itself, as `sloppy build -g -o app` made it. With a `target` (a `gdbserver` to connect to), it's the local copy. An attach leaves the program paused where gdb found it, and Continue resumes it. `"sloppy.debugger"` in the settings names another gdb, or `lldb-dap`, which is the default on a Mac and shows values as C has them.

## Testing

`tests/test.sh DIRECTORY` checks the grammar against the compiler's lexer on every `.slop` file in the repository, with no display. It uses what VS Code runs grammars with, installed into `DIRECTORY`. `compiler/test.sh` runs it too. No test runs the extension's own code inside VS Code. [`compiler/tests/debug/dap.py`](../../compiler/tests/debug/dap.py) tests the debugger's side of F5.
