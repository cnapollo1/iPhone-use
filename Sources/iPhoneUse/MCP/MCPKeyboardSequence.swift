import CoreFoundation
import Foundation

enum MCPKeyboardAction {
    case request(MCPToolRequest)
    case delay(TimeInterval)
}

/// Validate the complete sequence before the server acquires locks or sends input.
enum MCPKeyboardSequence {
    static let textOptions = TextEntry.textOptions

    static let schema: [String: Any] = {
        let seconds: [String: Any] = ["type": "number", "minimum": 0, "maximum": 5]
        let waitSchema: [String: Any] = [
            "anyOf": [
                ["type": "number", "minimum": 0, "maximum": 5] as [String: Any],
                [
                    "type": "object", "additionalProperties": false,
                    "properties": [
                        "min": ["type": "number", "minimum": 0, "maximum": 5],
                        "max": ["type": "number", "minimum": 0, "maximum": 5],
                    ],
                    "required": ["min", "max"],
                ] as [String: Any],
                [
                    "type": "array", "minItems": 2, "maxItems": 2,
                    "items": ["type": "number", "minimum": 0, "maximum": 5],
                ] as [String: Any],
            ]
        ]
        var text: [String: Any] = [
            "type": ["enum": ["text"]],
            "text": ["type": "string", "minLength": 1, "maxLength": 256],
        ]
        for option in textOptions { text[option] = ["type": "boolean"] }
        func step(_ properties: [String: Any], _ required: [String]) -> [String: Any] {
            ["type": "object", "additionalProperties": false, "properties": properties, "required": required]
        }
        let waitControl: [String: Any] = ["wait_before": waitSchema, "wait_after": waitSchema]
        return [
            "type": "array", "minItems": 1, "maxItems": 16,
            "items": [
                "oneOf": [
                    step(text.merging(waitControl) { _, new in new }, ["text"]),
                    step(
                        [
                            "type": ["enum": ["key"]], "key": ["type": "string", "minLength": 1],
                            "modifiers": [
                                "type": "array",
                                "items": ["type": "string", "enum": KeyboardMap.modifiers.keys.sorted()],
                            ],
                        ].merging(waitControl) { _, new in new }, ["key"]),
                    step(["delay": seconds], ["delay"]),
                    step(["wait": seconds], ["wait"]),
                    step(["type": ["enum": ["delay", "wait"]], "seconds": seconds], ["type", "seconds"]),
                ]
            ],
        ]
    }()

    private static func parseWait(
        _ raw: Any?, label: String, table: StringsMCP, jitter: Bool
    ) throws -> (min: TimeInterval, max: TimeInterval)? {
        guard let raw else { return nil }
        if let number = raw as? NSNumber, !isBoolean(number), number.doubleValue.isFinite {
            let value = number.doubleValue
            guard (0...5).contains(value) else { throw MCPServer.MCPError(table.kbDelay(label)) }
            guard value > 0 else { return (0, 0) }
            return jitter ? (value * 0.8, min(5, value * 1.2)) : (value, value)
        }
        if let object = raw as? [String: Any],
            let lo = object["min"] as? NSNumber, let hi = object["max"] as? NSNumber,
            !isBoolean(lo), !isBoolean(hi), lo.doubleValue.isFinite, hi.doubleValue.isFinite,
            (0...5).contains(lo.doubleValue), (0...5).contains(hi.doubleValue),
            lo.doubleValue <= hi.doubleValue
        {
            return (lo.doubleValue, hi.doubleValue)
        }
        if let array = raw as? [Any], array.count == 2,
            let lo = array[0] as? NSNumber, let hi = array[1] as? NSNumber,
            !isBoolean(lo), !isBoolean(hi), lo.doubleValue.isFinite, hi.doubleValue.isFinite,
            (0...5).contains(lo.doubleValue), (0...5).contains(hi.doubleValue),
            lo.doubleValue <= hi.doubleValue
        {
            return (lo.doubleValue, hi.doubleValue)
        }
        throw MCPServer.MCPError(table.kbDelay(label))
    }

    private static func delayAction(_ range: (min: TimeInterval, max: TimeInterval)?) -> [MCPKeyboardAction] {
        guard let range, range.max > 0 else { return [] }
        let seconds = range.max > range.min ? Double.random(in: range.min...range.max) : range.min
        return [.delay(seconds)]
    }

    static func actions(arguments: [String: Any], language: AppLanguage = .en) throws -> [MCPKeyboardAction] {
        let table = StringsMCP(language: language)
        let waitKeys: Set<String> = ["wait_before", "wait_after"]
        guard
            Set(arguments.keys).isSubset(of: ["steps", "actions", "device", "device_id", "include_image", "observe"]),
            ["device", "device_id"].allSatisfy({ arguments[$0] == nil || arguments[$0] is String }),
            arguments["include_image"] == nil || isBoolean(arguments["include_image"]),
            let steps = (arguments["steps"] ?? arguments["actions"]) as? [[String: Any]],
            (1...16).contains(steps.count)
        else { throw MCPServer.MCPError(table.keyboardSequenceRange) }
        if let original = arguments["steps"], let alias = arguments["actions"],
            !NSDictionary(dictionary: ["steps": original]).isEqual(to: ["steps": alias])
        {
            throw MCPServer.MCPError(table.keyboardSequenceRange)
        }

        var textCount = 0
        return try steps.enumerated().flatMap { index, step -> [MCPKeyboardAction] in
            let label = table.kbStepLabel(index + 1)
            if let text = step["text"] as? String,
                Set(step.keys).isSubset(of: Set(["type", "text"] + textOptions).union(waitKeys)),
                step["type"] == nil || step["type"] as? String == "text"
            {
                textCount += text.count
                guard !text.isEmpty, textCount <= 256,
                    step["use_clipboard"] as? Bool == true || KeyboardMap.keyboardText(for: text) != nil
                else { throw MCPServer.MCPError(table.kbAscii(label)) }
                let before = try parseWait(step["wait_before"], label: label, table: table, jitter: true)
                let after = try parseWait(step["wait_after"], label: label, table: table, jitter: true)
                // Preserve one validated text transaction. Splitting clear/commit
                // shortcuts here would bypass USB's input-mode/preflight gate.
                var body = step
                body.removeValue(forKey: "type")
                body.removeValue(forKey: "wait_before")
                body.removeValue(forKey: "wait_after")
                _ = try TypeTextRequest(body, language: language)
                return delayAction(before) + [.request(MCPToolRequest(path: "/type", body: body))] + delayAction(after)
            }
            if let key = step["key"] as? String,
                Set(step.keys).isSubset(of: Set(["type", "key", "modifiers"]).union(waitKeys)),
                step["type"] == nil || step["type"] as? String == "key",
                // Character(String) traps for unknown multi-character names.
                KeyboardMap.named[key.lowercased()] != nil || key.count == 1,
                KeyboardMap.code(for: key) != nil,
                step["modifiers"] == nil || step["modifiers"] is [String]
            {
                let modifiers = step["modifiers"] as? [String] ?? []
                guard KeyboardMap.modifierMask(for: modifiers) != nil else {
                    throw MCPServer.MCPError(table.kbUnknownModifier(label))
                }
                let before = try parseWait(step["wait_before"], label: label, table: table, jitter: true)
                let after = try parseWait(step["wait_after"], label: label, table: table, jitter: true)
                let body: [String: Any] = ["key": key, "modifiers": modifiers]
                return delayAction(before) + [.request(MCPToolRequest(path: "/key", body: body))] + delayAction(after)
            }
            let rawDelay: Any?
            if Set(step.keys) == ["delay"] {
                rawDelay = step["delay"]
            } else if Set(step.keys) == ["wait"] {
                rawDelay = step["wait"]
            } else if Set(step.keys) == ["type", "seconds"],
                let type = step["type"] as? String, ["delay", "wait"].contains(type)
            {
                rawDelay = step["seconds"]
            } else {
                throw MCPServer.MCPError(table.kbExpected(label))
            }
            guard let seconds = rawDelay as? NSNumber, !isBoolean(seconds),
                seconds.doubleValue.isFinite, (0...5).contains(seconds.doubleValue)
            else { throw MCPServer.MCPError(table.kbDelay(label)) }
            return [.delay(seconds.doubleValue)]
        }
    }

    static func isBoolean(_ value: Any?) -> Bool {
        TextEntry.isBoolean(value)
    }
}
