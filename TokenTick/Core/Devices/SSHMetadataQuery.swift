import Foundation

/// Fixed source projections over system SSH; source content never becomes command text.
struct SSHMetadataQuery: Sendable {
    enum Shell: Sendable { case posix, powershell, commandPrompt }
    struct Request: Encodable {
        let operation: String
        let root: String?
        var after: String? = nil
        var includeDesktop = true
        var file: String? = nil
        var cursor: Cursor? = nil
        var fingerprint: String? = nil

        struct Cursor: Encodable {
            let inode: String
            let device: String
            let lastID: String
            let anchor: String?
            init(_ value: CodexFastEvidence.Cursor) {
                inode = String(value.inode); device = String(value.device)
                lastID = String(value.lastID); anchor = value.anchor
            }
        }
    }
    private struct Reply<Value: Decodable>: Decodable {
        let result: Value?
        let failure: DeviceSourceFailure?
    }
    let arguments: [String]
    let environment: [String: String]
    let command: String

    static func command(path: String, shell: Shell) throws -> String {
        guard !path.isEmpty, !path.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw DeviceSourceFailure.invalidPath
        }
        switch shell {
        case .posix:
            return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "' -"
        case .powershell:
            return "& '" + path.replacingOccurrences(of: "'", with: "''") + "' -"
        case .commandPrompt:
            // cmd expands percent variables even inside quotes; never interpret a source path as one.
            guard !path.contains(where: { "%!\"".contains($0) }) else { throw DeviceSourceFailure.unsupported }
            return "\"" + path + "\" -"
        }
    }

    func accountSession(root: String) async throws -> CodexAPISession {
        let executables = try await read(.init(operation: "executables", root: root), as: [String].self)
        guard command.hasSuffix(" -") else { throw DeviceSourceFailure.unsupported }
        return try Self.openSession(executables: executables) { executable in
            try launcher(executable: executable, root: root)
        }
    }

    static func openSession(executables: [String], timeout: TimeInterval = 30,
                            launcher: (String) throws -> Process) throws -> CodexAPISession {
        var lastError: any Error = DeviceSourceFailure.missingExecutable
        for executable in executables {
            try Task.checkCancellation()
            let ssh = try launcher(executable)
            do { return try CodexAPISession(process: ssh, timeout: timeout, remote: true) }
            catch CodexAPIError.timeout {
                throw DeviceCommand.Failure.timeout
            } catch {
                try Task.checkCancellation()
                // The launcher maps child failures to 1, leaving 255 for SSH transport errors.
                if ssh.processIdentifier <= 0 || (!ssh.isRunning && ssh.terminationStatus == 255) {
                    throw DeviceSourceFailure.inaccessible
                }
                lastError = error
            }
        }
        throw lastError
    }

    private func launcher(executable: String, root: String) throws -> Process {
        // A static launcher carries the selected home as JSON; the RPC stream stays on stdin/stdout.
        let home = String(decoding: try JSONEncoder().encode(root), as: UTF8.self)
        let path = String(decoding: try JSONEncoder().encode(executable), as: UTF8.self)
        let script = """
        const executable = \(path);
        const windows = process.platform === 'win32';
        const shell = windows && executable.endsWith('.cmd');
        const child = require('node:child_process').spawn(shell ? '\"' + executable + '\"' : executable, ['app-server', '--stdio'], {
            stdio: ['inherit', 'pipe', 'inherit'], env: {...process.env, CODEX_HOME: \(home)},
            shell
        });
        // Report a silent CLI before the SSH deadline. Later account calls have their own timeouts.
        const timer = setTimeout(() => child.kill('SIGKILL'), 25000);
        child.stdout.once('data', () => clearTimeout(timer));
        child.stdout.pipe(process.stdout);
        child.on('error', () => process.exit(1));
        child.on('close', code => process.exit(code === 0 ? 0 : 1));
        """
        let encoded = Data(script.utf8).base64EncodedString()
        let launcher = String(command.dropLast()) + "-e \"eval(Buffer.from('\(encoded)','base64').toString())\""
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        ssh.arguments = arguments + [launcher]
        ssh.environment = environment
        return ssh
    }

    static func input(_ request: Request) throws -> Data {
        guard let script = Bundle.module.url(forResource: "device_query", withExtension: "js") else {
            throw DeviceSourceFailure.unsupported
        }
        var input = Data("const request = ".utf8)
        input.append(try JSONEncoder().encode(request))
        input.append(Data(";\nconst tracePageSQL = ".utf8))
        input.append(try JSONEncoder().encode(DeviceTracePage.pageSQL))
        if request.operation == "skydive" {
            input.append(Data(";\nconst skydiveSQL = ".utf8))
            input.append(try JSONEncoder().encode(SkydiveSource.sql))
        }
        input.append(Data(";\n".utf8))
        input.append(try Data(contentsOf: script))
        return input
    }

    func read<Value: Decodable & Sendable>(_ request: Request, as: Value.Type) async throws -> Value {
        let reply = try await DeviceCommand.run(executable: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: arguments + [command], input: Self.input(request), environment: environment,
            timeout: 60, outputLimit: 32 * 1_024 * 1_024)
        guard reply.status == 0 else { throw DeviceSourceFailure.inaccessible }
        return try Self.decode(reply.output, as: Value.self)
    }

    static func decode<Value: Decodable>(_ data: Data, as: Value.Type) throws -> Value {
        guard let reply = try? JSONDecoder().decode(Reply<Value>.self, from: data) else {
            throw DeviceSourceFailure.invalidResponse
        }
        if let failure = reply.failure { throw failure }
        guard let result = reply.result else { throw DeviceSourceFailure.invalidResponse }
        return result
    }
}
