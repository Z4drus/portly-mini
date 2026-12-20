import Darwin
import PortlyCore

let usage = """
portlyd \(portlyVersion): the Portly Mini supervisor.

Runs the dev servers and temporary jobs configured for Portly and answers the
`portly` CLI on 127.0.0.1. The CLI starts it when needed; there is no
reason to start it by hand. 'portly quit', SIGTERM or SIGINT stop it, with
every server and job it runs.

Options:
  --version   Print the version and exit.
  --help      Print this help and exit.

Environment:
  PORTLY_CONFIG_DIR   Configuration folder instead of ~/.config/portly.
"""

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case PTYProcess.trampolineArgument? where arguments.count > 1:
    PTYProcess.runTrampoline(Array(arguments.dropFirst()))
case nil:
    Daemon.run()
case "--version", "-V":
    print(portlyVersion)
case "--help", "-h":
    print(usage)
case let unknown?:
    fputs("portlyd: unknown argument '\(unknown)'\n\n\(usage)\n", stderr)
    exit(64)
}
