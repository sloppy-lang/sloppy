// The extension starts `sloppy lsp` for `.slop` files. On F5 it builds the program with `sloppy build -g` and hands it to a debugger that already speaks
// VS Code's protocol: gdb's own `gdb -i dap`, or `lldb-dap`. The rest is in the grammar and the compiler.
const { workspace, window, debug, DebugAdapterExecutable } = require("vscode");
const { LanguageClient } = require("vscode-languageclient/node");
const { execFile } = require("child_process");
const crypto = require("crypto");
const fs = require("fs");
const os = require("os");
const path = require("path");

let client;

function sloppy() {
  return workspace.getConfiguration("sloppy").get("path");
}

// The debugger started for a session: the one in the settings, or else `gdb` (`lldb-dap` on a Mac).
function debuggerPath() {
  return workspace.getConfiguration("sloppy").get("debugger") || (process.platform === "darwin" ? "lldb-dap" : "gdb");
}

function isGdb() {
  return path.basename(debuggerPath()).includes("gdb");
}

// Runs `sloppy build -g` on a file or directory, into its own place outside the project, and returns the program's path.
function build(program, cwd) {
  const name = path.basename(program, ".slop") || "program";
  const out = path.join(os.tmpdir(), "sloppy-debug", crypto.createHash("sha1").update(program).digest("hex").slice(0, 12), name);
  return new Promise((resolve, reject) => {
    execFile(sloppy(), ["build", "-g", "-o", out, program], { cwd }, (error, _stdout, stderr) => {
      if (error) reject(new Error(stderr || error.message));
      else resolve(out);
    });
  });
}

const configurations = {
  // F5 with no launch.json, on a `.slop` file, debugs that file.
  resolveDebugConfiguration(_folder, config) {
    if (!config.type && !config.request && !config.name) {
      const editor = window.activeTextEditor;
      if (!editor || editor.document.languageId !== "sloppy") return undefined;
      return { type: "sloppy", request: "launch", name: "Debug this file", program: editor.document.fileName };
    }
    return config;
  },
  // The configuration names the source; the debugger gets the built program instead. Attaching names the program itself, if it has to.
  async resolveDebugConfigurationWithSubstitutedVariables(folder, config) {
    if (config.request !== "launch") {
      if (config.pid && !config.program) {
        try {
          config.program = fs.readlinkSync(`/proc/${config.pid}/exe`);
        } catch {
          // Not Linux, or not ours to look at: the debugger says so itself.
        }
      }
      return config;
    }
    const cwd = config.cwd || (folder ? folder.uri.fsPath : path.dirname(config.program));
    try {
      config.source = config.program;
      config.program = await build(config.program, cwd);
    } catch (e) {
      window.showErrorMessage(`\`sloppy build -g\` failed, so there's nothing to debug:\n${e.message}`, { modal: true });
      return undefined;
    }
    return { ...config, cwd };
  },
};

const adapters = {
  createDebugAdapterDescriptor(session) {
    if (!isGdb()) return new DebugAdapterExecutable(debuggerPath(), []);
    // gdb runs a program's own script, which shows values as the language writes them, only for a program it's been told to trust.
    const trusted = session.configuration.program ? ["-iex", `add-auto-load-safe-path ${session.configuration.program}`] : [];
    return new DebugAdapterExecutable(debuggerPath(), ["-q", "-i", "dap", ...trusted]);
  },
};

async function activate(context) {
  context.subscriptions.push(
    debug.registerDebugConfigurationProvider("sloppy", configurations),
    debug.registerDebugAdapterDescriptorFactory("sloppy", adapters),
  );
  const command = sloppy();
  client = new LanguageClient("sloppy", "Sloppy", { command, args: ["lsp"] }, {
    documentSelector: [{ scheme: "file", language: "sloppy" }],
    synchronize: { fileEvents: workspace.createFileSystemWatcher("**/*.{slop,sql,toml}") }, // a change that wasn't typed, such as switching branches
  });
  try {
    await client.start();
  } catch (e) {
    window.showErrorMessage(`Can't start \`${command} lsp\`: ${e.message}. Set "sloppy.path" to where the compiler is.`);
  }
}

function deactivate() {
  return client?.stop();
}

module.exports = { activate, deactivate };
