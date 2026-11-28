import AppKit

let arguments = Array(CommandLine.arguments.dropFirst())
if let i = arguments.firstIndex(of: "--bench") {
    Bench.run(Array(arguments[(i + 1)...]))
}
if let i = arguments.firstIndex(of: "--selftest"), i + 1 < arguments.count {
    SelfTest.run(dir: arguments[i + 1])
}

if arguments.contains("--login-item-status") {
    print("login item state: \(LoginItem.state), app: \(Bundle.main.bundlePath)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
