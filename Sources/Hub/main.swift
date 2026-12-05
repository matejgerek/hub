import Foundation
import HubCore

// One binary, two modes: the window, or `--agent` (headless update run started by launchd).
if CommandLine.arguments.contains("--agent") {
    AgentMode.run()
} else {
    HubApp.main()
}
