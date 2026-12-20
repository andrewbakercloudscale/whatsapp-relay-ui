import Foundation

/// Made-up status for screenshots and UI work: `--demo setup|single|multi|qr|add|added|down`.
/// No real numbers, names or messages, so the pictures can go in the public README.
enum DemoData {
    static let voice = VoiceSettings(
        provider: "together", speed: 1.1,
        providers: [
            "together": .init(hasKey: true, keySource: "saved", keyHint: "9f2c", voice: "bf_emma", style: "warm and light, smiling",
                              voices: [.init(id: "aiden", label: "Aiden · American man · follows style", styled: true),
                                       .init(id: "bf_emma", label: "Emma · British woman", styled: nil)],
                              keyPage: "https://api.together.ai/settings/api-keys"),
            "openai": .init(hasKey: false, keySource: "none", keyHint: "", voice: "marin", style: "",
                            voices: [.init(id: "marin", label: "Marin · best quality", styled: true)],
                            keyPage: "https://platform.openai.com/api-keys"),
        ],
        openaiShutdown: "2027-01-06")

    /// Personal is off limits; replies always come from Work, signed.
    static let assistant = AssistantSettings(replyFrom: "work", accounts: [
        "main": .init(allowSend: false, signature: ""),
        "work": .init(allowSend: true, signature: "Alex's AI Assistant"),
    ])

    static var scene: String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--demo"), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    static func status(for scene: String) -> HostStatus? {
        let now = Date()
        func iso(_ secondsAgo: TimeInterval) -> String {
            ISO8601DateFormatter().string(from: now.addingTimeInterval(-secondsAgo))
        }

        let main: [String: Any] = [
            "id": "main", "label": "Personal", "main": true,
            "status": scene == "down" ? "disconnected" : "connected",
            "health": scene == "down" ? "broken" : "healthy",
            "user": "15550101234:12@s.whatsapp.net", "userName": "Alex", "hasCreds": true,
            "connectedAt": iso(3 * 3600 + 120), "recentChatCount": 412,
            "lastDisconnect": ["code": 428, "label": "connection_closed", "at": iso(240)],
            "lastMessage": ["at": iso(180), "chatName": "Book club", "isGroup": true, "from": "Sam Rivera",
                            "preview": "Running ten minutes late, save me a seat and order the usual please", "live": true],
        ]
        let work: [String: Any] = [
            "id": "work", "label": "Work", "main": false, "status": "connected", "health": "healthy",
            "user": "15550109876:4@s.whatsapp.net", "userName": "Alex (Acme)", "hasCreds": true,
            "connectedAt": iso(26 * 60), "recentChatCount": 87,
            "lastMessage": ["at": iso(540), "chatName": "Jordan Lee", "isGroup": false, "from": "Jordan Lee",
                            "preview": "Deck looks good. Can you send the final version before the 3pm call?", "live": true],
        ]
        let linking: [String: Any] = [
            "id": "shop", "label": "Shop", "main": false, "status": "awaiting_qr_scan", "health": "working",
            "hasCreds": false, "qr": "2@demo-only-not-a-real-whatsapp-link,demo,demo,demo",
            "qrExpiresAt": ISO8601DateFormatter().string(from: now.addingTimeInterval(150)),
        ]

        let setup: [String: Any] = [
            "id": "main", "label": "Main", "main": true, "status": "awaiting_qr_scan", "health": "working",
            "hasCreds": false, "qr": "2@demo-only-not-a-real-whatsapp-link,demo,demo,demo",
            "qrExpiresAt": ISO8601DateFormatter().string(from: now.addingTimeInterval(170)),
        ]

        let accounts: [[String: Any]]
        switch scene {
        case "setup": accounts = [setup]
        case "single", "down", "blocked": accounts = [main]
        case "qr": accounts = [main, work, linking]
        case "added":
            var shop = linking
            shop["status"] = "connected"; shop["health"] = "healthy"; shop["hasCreds"] = true
            shop["qr"] = NSNull(); shop["qrExpiresAt"] = NSNull()
            shop["user"] = "15550107777:2@s.whatsapp.net"; shop["userName"] = "Corner Shop"
            shop["connectedAt"] = iso(5); shop["recentChatCount"] = 0
            accounts = [main, work, shop]
        default: accounts = [main, work]
        }

        let events: [[String: Any]] = [
            ["at": iso(3 * 3600 + 130), "kind": "host_started", "account": NSNull()],
            ["at": iso(3 * 3600 + 120), "kind": "status:connected", "account": "main"],
            ["at": iso(30 * 60), "kind": "account_added", "detail": "Work", "account": "work"],
            ["at": iso(26 * 60), "kind": "status:connected", "account": "work"],
            ["at": iso(240), "kind": scene == "down" ? "status:disconnected" : "sent",
             "detail": scene == "down" ? "last_disconnect=connection_closed" : "15550104444@s.whatsapp.net", "account": "main"],
        ]

        var top = accounts[0]
        top["pid"] = 4242
        top["accounts"] = accounts
        top["events"] = scene == "setup"
            ? [["at": iso(20), "kind": "host_started", "account": NSNull()], ["at": iso(15), "kind": "link_started", "detail": "waiting for QR scan", "account": "main"]]
            : scene == "single" || scene == "down" ? events.filter { ($0["account"] as? String) != "work" } : events
        top["overallHealth"] = scene == "down" ? "broken" : (scene == "qr" || scene == "setup" ? "working" : "healthy")
        top["hostStartedAt"] = iso(3 * 3600 + 130)
        if scene == "blocked" {
            top["blockedBy"] = "pid 1153 from /home/pi/.local/share/whatsapp-relay-ui"
            top["overallHealth"] = "broken"
        }

        guard let data = try? JSONSerialization.data(withJSONObject: top) else { return nil }
        return try? JSONDecoder().decode(HostStatus.self, from: data)
    }
}
