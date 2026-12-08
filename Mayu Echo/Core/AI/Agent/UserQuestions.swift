import Foundation

/// The agent asking the user something it can't work out itself, with choices to click, as
/// Claude does. The turn waits for the answer.
nonisolated enum UserQuestions {
    static let toolName = "ask_user"

    struct Question: Equatable, Sendable {
        struct Option: Equatable, Sendable, Identifiable {
            let label: String
            let detail: String?

            var id: String { label }
        }

        let text: String
        let options: [Option]
        /// More than one choice can be picked.
        let allowsSeveral: Bool
    }

    static let schema: [String: Any] = [
        "name": toolName,
        "description": "Ask the user a question and wait for the answer. They see it with a button for each choice, and can write their own answer instead. Use it only when a decision is genuinely theirs, like which approach to take or what they prefer, and you can't find the answer in the project or the conversation. Never use it to ask permission for something your tools already ask about.",
        "parameters": [
            "type": "object",
            "properties": [
                "question": ["type": "string", "description": "The question, complete on its own, ending with a question mark."],
                "options": [
                    "type": "array",
                    "description": "Two to four choices. Put the one you'd recommend first and add \"(Recommended)\" to its label. Leave out an \"Other\" choice: the user can always write their own answer.",
                    "items": [
                        "type": "object",
                        "properties": [
                            "label": ["type": "string", "description": "One to five words."],
                            "description": ["type": "string", "description": "What choosing it means, in a sentence."]
                        ],
                        "required": ["label"]
                    ]
                ],
                "multi_select": ["type": "boolean", "description": "True if more than one choice can be picked."]
            ],
            "required": ["question", "options"]
        ]
    ]

    static let textDescription = #"{"question": "<the question>", "options": [{"label": "<1-5 words>", "description": "<what it means>"}], "multi_select": false} — asks the user and waits for their answer. Only for decisions that are genuinely theirs."#

    /// How it's offered: alongside other tools that aren't the project's, so every engine and
    /// tool format already carries it.
    static let spec: ExternalToolSpec = {
        let parameters = schema["parameters"] ?? [String: Any]()
        let json = (try? JSONSerialization.data(withJSONObject: parameters)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"

        return ExternalToolSpec(
            name: toolName,
            description: schema["description"] as? String ?? "",
            inputSchemaJSON: json,
            isReadOnly: true,
            serverID: "",
            serverName: "",
            toolName: toolName
        )
    }()

    /// The question in a call, or nil if it has no question or fewer than two choices.
    static func parse(argumentsJSON: String) -> Question? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any],
              let text = (object["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }

        var seen: Set<String> = []
        let options = (object["options"] as? [Any] ?? []).compactMap { item -> Question.Option? in
            let label: String?
            let detail: String?

            if let text = item as? String {
                label = text
                detail = nil
            } else if let fields = item as? [String: Any] {
                label = (fields["label"] ?? fields["title"]) as? String
                detail = (fields["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                return nil
            }

            guard let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty,
                  seen.insert(label).inserted else {
                return nil
            }

            return Question.Option(label: label, detail: detail?.isEmpty == true ? nil : detail)
        }

        guard options.count >= 2 else {
            return nil
        }

        return Question(
            text: text,
            options: Array(options.prefix(6)),
            allowsSeveral: object["multi_select"] as? Bool ?? false
        )
    }

    /// What the model is told when the user answers.
    static func answerText(choices: [String], note: String) -> String {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []

        if !choices.isEmpty {
            parts.append(choices.count == 1 ? "The user chose: \(choices[0])" : "The user chose: \(choices.joined(separator: "; "))")
        }

        if !note.isEmpty {
            parts.append(choices.isEmpty ? "The user answered: \(note)" : "They added: \(note)")
        }

        return parts.isEmpty ? skippedText : parts.joined(separator: "\n")
    }

    static let skippedText = "The user didn’t answer. Carry on with your best judgment, and say what you assumed."
    static let invalidText = "Error: 'ask_user' needs a 'question' and at least two 'options', each with a 'label'."
}
