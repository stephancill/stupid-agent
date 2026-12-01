import Foundation

/// A command line for the `shell` tool: commands joined by `;`, `&&`, `||` or new lines, each with its words and
/// redirections. Quoting follows the POSIX shell: single quotes are literal, double quotes and backslashes escape.
/// There are no pipes, variables, substitutions or globs: anything that would mean one is refused, so a command never
/// runs differently from how it reads.
public struct ShellScript: Equatable, Sendable {
    public var steps: [Step]

    public struct Step: Equatable, Sendable {
        /// When the step runs, after the one before it.
        public var condition: Condition
        public var command: Command
    }

    public enum Condition: Equatable, Sendable {
        /// First, or after `;` or a new line.
        case always
        /// After `&&`.
        case ifSucceeded
        /// After `||`.
        case ifFailed
    }

    public struct Command: Equatable, Sendable {
        public var words: [String]
        /// `> file`, `>> file` or `> /dev/null`.
        public var stdout: OutputRedirect?
        /// `2>&1` or `2> /dev/null`.
        public var stderr: ErrorRedirect?

        public var name: String { words.first ?? "" }
        public var arguments: [String] { Array(words.dropFirst()) }
    }

    public enum OutputRedirect: Equatable, Sendable {
        case file(path: String, append: Bool)
        case discard
    }

    public enum ErrorRedirect: Equatable, Sendable {
        case toStdout
        case discard
    }

    public struct ParseError: Error, LocalizedError, Equatable, Sendable {
        public let message: String
        public var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    public init(steps: [Step]) {
        self.steps = steps
    }

    public init(parsing text: String) throws {
        var lexer = ShellLexer(text)
        let tokens = try lexer.tokens()
        var steps: [Step] = []
        var condition = Condition.always
        var current = Command(words: [])
        var index = 0

        func finish(next: Condition, operatorText: String) throws {
            if current.words.isEmpty {
                // Blank lines and trailing `;` are fine; `&& ||` with nothing between them isn't.
                guard current.stdout == nil, current.stderr == nil else { throw ParseError("A redirection needs a command before it.") }
                if next != .always || condition != .always {
                    throw ParseError("Expected a command before \(operatorText).")
                }
            } else {
                steps.append(Step(condition: condition, command: current))
            }
            current = Command(words: [])
            condition = next
        }

        while index < tokens.count {
            let token = tokens[index]
            index += 1
            switch token {
            case let .word(word):
                current.words.append(word)
            case .and: try finish(next: .ifSucceeded, operatorText: "&&")
            case .or: try finish(next: .ifFailed, operatorText: "||")
            case .separator: try finish(next: .always, operatorText: ";")
            case let .redirectOutput(append):
                guard index < tokens.count, case let .word(target) = tokens[index] else {
                    throw ParseError("Expected a file name after \(append ? ">>" : ">").")
                }
                index += 1
                current.stdout = target == "/dev/null" ? .discard : .file(path: target, append: append)
            case .redirectError:
                guard index < tokens.count, case let .word(target) = tokens[index] else {
                    throw ParseError("Expected &1 or /dev/null after 2>.")
                }
                index += 1
                switch target {
                case "&1": current.stderr = .toStdout
                case "/dev/null": current.stderr = .discard
                default: throw ParseError("Only 2>&1 and 2>/dev/null are supported: stderr can't go to a file.")
                }
            }
        }
        if current.words.isEmpty {
            if condition != .always { throw ParseError("Expected a command at the end.") }
            if current.stdout != nil || current.stderr != nil { throw ParseError("A redirection needs a command before it.") }
        } else {
            steps.append(Step(condition: condition, command: current))
        }
        guard !steps.isEmpty else { throw ParseError("The command is empty.") }
        self.steps = steps
    }
}

enum ShellToken: Equatable {
    case word(String)
    case and
    case or
    case separator
    case redirectOutput(append: Bool)
    case redirectError
}

/// Splits a command line into words and operators.
struct ShellLexer {
    private let characters: [Character]
    private var position = 0

    init(_ text: String) {
        characters = Array(text)
    }

    private typealias ParseError = ShellScript.ParseError

    private static let noPipes = "Pipes (|) aren't supported. Run the pipeline on the remote computer inside quotes, such as ssh user@host 'ls | head', or process the output with javascript."
    private static let noSubstitution = "Variables and substitutions ($, `) aren't supported. Write the value out, or put remote commands in single quotes: ssh user@host 'echo $HOME'."

    mutating func tokens() throws -> [ShellToken] {
        var tokens: [ShellToken] = []
        var word = ""
        /// Whether a word has started, so `''` is an empty word rather than nothing.
        var inWord = false
        /// Whether any part of the word was quoted or escaped, so a quoted "2" before > is a word.
        var quoted = false

        func endWord() {
            if inWord { tokens.append(.word(word)) }
            word = ""
            inWord = false
            quoted = false
        }

        while let character = peek() {
            switch character {
            case " ", "\t":
                advance()
                endWord()
            case "\n", "\r":
                advance()
                endWord()
                tokens.append(.separator)
            case "#" where !inWord:
                while let next = peek(), next != "\n" { advance() }
            case ";":
                advance()
                endWord()
                tokens.append(.separator)
            case "&":
                advance()
                guard peek() == "&" else {
                    throw ParseError("Running commands in the background (&) isn't supported.")
                }
                advance()
                endWord()
                tokens.append(.and)
            case "|":
                advance()
                guard peek() == "|" else { throw ParseError(Self.noPipes) }
                advance()
                endWord()
                tokens.append(.or)
            case ">":
                advance()
                if inWord, !quoted, word == "2" {
                    word = ""
                    inWord = false
                    tokens.append(.redirectError)
                    // `2>&1`: the target is the word `&1`.
                    if peek() == "&" {
                        advance()
                        var target = "&"
                        while let next = peek(), next.isNumber {
                            target.append(next)
                            advance()
                        }
                        tokens.append(.word(target))
                    }
                    continue
                }
                endWord()
                if peek() == ">" {
                    advance()
                    tokens.append(.redirectOutput(append: true))
                } else {
                    tokens.append(.redirectOutput(append: false))
                }
            case "<":
                throw ParseError("Input redirection (<) isn't supported. For curl, use -d @file; for remote commands, copy the file with scp first.")
            case "'":
                advance()
                inWord = true
                quoted = true
                var closed = false
                while let next = peek() {
                    advance()
                    if next == "'" {
                        closed = true
                        break
                    }
                    word.append(next)
                }
                guard closed else { throw ParseError("A single quote isn't closed.") }
            case "\"":
                advance()
                inWord = true
                quoted = true
                var closed = false
                while let next = peek() {
                    advance()
                    if next == "\"" {
                        closed = true
                        break
                    }
                    if next == "\\", let escaped = peek(), ["\"", "\\", "$", "`", "\n"].contains(escaped) {
                        advance()
                        if escaped != "\n" { word.append(escaped) }
                        continue
                    }
                    if next == "`" || (next == "$" && Self.startsSubstitution(peek())) {
                        throw ParseError(Self.noSubstitution)
                    }
                    word.append(next)
                }
                guard closed else { throw ParseError("A double quote isn't closed.") }
            case "\\":
                advance()
                guard let escaped = peek() else { throw ParseError("The command ends with a backslash.") }
                advance()
                // A backslash before a new line continues the line.
                if escaped == "\n" { continue }
                inWord = true
                quoted = true
                word.append(escaped)
            case "`":
                throw ParseError(Self.noSubstitution)
            case "$" where Self.startsSubstitution(peek(offset: 1)):
                throw ParseError(Self.noSubstitution)
            case "(", ")":
                throw ParseError("Subshells and grouping with parentheses aren't supported. Quote the text if it's part of an argument.")
            default:
                advance()
                inWord = true
                word.append(character)
            }
        }
        endWord()
        return tokens
    }

    /// Whether `$` followed by this character would be expanded by a shell.
    private static func startsSubstitution(_ next: Character?) -> Bool {
        guard let next else { return false }
        return next == "{" || next == "(" || next == "_" || next.isLetter || next.isNumber || "?!#@*$-".contains(next)
    }

    private func peek(offset: Int = 0) -> Character? {
        position + offset < characters.count ? characters[position + offset] : nil
    }

    private mutating func advance() {
        position += 1
    }
}

/// Where an `ssh` or `scp` command connects.
public struct SSHDestination: Hashable, Sendable, CustomStringConvertible {
    public var user: String
    public var host: String
    public var port: Int

    public init(user: String, host: String, port: Int = 22) {
        self.user = user
        self.host = host
        self.port = port
    }

    /// `user@host`, with `:port` when it isn't 22.
    public var description: String {
        let host = host.contains(":") ? "[\(host)]" : host
        return "\(user)@\(host)" + (port == 22 ? "" : ":\(port)")
    }

    /// The name known_hosts uses: `host`, or `[host]:port` on another port.
    public var knownHostsName: String {
        port == 22 ? host.lowercased() : "[\(host.lowercased())]:\(port)"
    }

    /// `user@host` or `ssh://user@host:port`. Without a user it fails: the app has no local user name to fall back on.
    public static func parse(_ text: String, port: Int?, user: String?) throws -> SSHDestination {
        var rest = text
        var parsedPort: Int?
        if rest.hasPrefix("ssh://") {
            rest.removeFirst("ssh://".count)
            if rest.hasSuffix("/") { rest.removeLast() }
            if let colon = rest.lastIndex(of: ":"), !rest[colon...].contains("]"), let value = Int(rest[rest.index(after: colon)...]) {
                parsedPort = value
                rest = String(rest[..<colon])
            }
        }
        var parsedUser = user
        if let at = rest.lastIndex(of: "@") {
            parsedUser = String(rest[..<at])
            rest = String(rest[rest.index(after: at)...])
        }
        if rest.hasPrefix("["), rest.hasSuffix("]") { rest = String(rest.dropFirst().dropLast()) }
        guard !rest.isEmpty else { throw ShellScript.ParseError("Missing the host in \(text).") }
        guard let parsedUser, !parsedUser.isEmpty else {
            throw ShellScript.ParseError("Say which user to log in as: user@\(rest).")
        }
        let finalPort = parsedPort ?? port ?? 22
        guard (1...65535).contains(finalPort) else { throw ShellScript.ParseError("\(finalPort) isn't a valid port.") }
        return SSHDestination(user: parsedUser, host: rest, port: finalPort)
    }
}
