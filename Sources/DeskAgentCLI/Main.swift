import DeskAgent

// Keep the entry point out of the module linked into the release-mode test runner.
@main
enum DeskAgentCLI {
    static func main() async {
        await DeskAgent.runCommand()
    }
}
