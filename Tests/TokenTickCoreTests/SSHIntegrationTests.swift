import Foundation
import Testing
@testable import TokenTickCore

struct SSHIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TOKENTICK_TEST_SSH_CONFIG"] != nil))
    func containerSupportsInitialScanAppendRestartAndProjectChanges() async throws {
        let config = try #require(ProcessInfo.processInfo.environment["TOKENTICK_TEST_SSH_CONFIG"])
        let arguments = ["-F", config, "fixture"]
        func node(_ script: String) async throws {
            let result = try await DeviceCommand.run(executable: URL(fileURLWithPath: "/usr/bin/ssh"),
                arguments: arguments + ["node -"], input: Data(script.utf8), timeout: 30)
            try #require(result.status == 0, "Fixture setup failed: \(String(decoding: result.diagnostic, as: UTF8.self))")
        }
        try await node(#"""
        const fs = require('node:fs');
        const { DatabaseSync } = require('node:sqlite');
        const root = '/root/.codex';
        const file = root + '/sessions/rollout-2026-09-09T00-00-00-00000000-0000-0000-0000-000000000001.jsonl';
        const header = {timestamp:'2026-09-09T00:00:00Z',type:'session_meta',payload:{id:'00000000-0000-0000-0000-000000000001'}};
        const turn = {type:'turn_context',payload:{turn_id:'turn-1',model:'gpt-test'}};
        const usage = {timestamp:'2026-09-09T00:00:01Z',type:'token_usage_record',payload:{thread_id:header.payload.id,turn_id:'turn-1',response_id:'one',usage:{input_tokens:100,output_tokens:20,total_tokens:120},thread_token_usage:{input_tokens:100,output_tokens:20,total_tokens:120}}};
        fs.writeFileSync(file,[header,turn,usage].map(JSON.stringify).join('\n')+'\n');
        const db = new DatabaseSync(root+'/state_5.sqlite');
        db.exec("CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,project_id TEXT); CREATE TABLE projects(id TEXT PRIMARY KEY,name TEXT); INSERT INTO projects VALUES ('p','First'); INSERT INTO threads VALUES ('00000000-0000-0000-0000-000000000001','Task','p')");
        db.close();
        """#)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageStore(databaseURL: directory.appendingPathComponent("usage.sqlite"))
        let device = RemoteDevice(name: "Container", connection: .ssh(host: "fixture", user: nil, port: nil, codexHome: "/root/.codex"))
        let service = DeviceSyncService(store: store, executable: Bundle.main.executableURL!,
            sshConfiguration: URL(fileURLWithPath: config))
        let beforeTest = try store.tableCounts()
        // A broken CLI earlier on the remote PATH must not hide the working one.
        try await node(#"""
        const fs = require('node:fs');
        fs.renameSync('/usr/local/bin/codex', '/usr/bin/codex');
        fs.writeFileSync('/usr/local/bin/codex', '#!/bin/sh\ntouch /tmp/attempted\nexit 1\n', {mode: 0o755});
        """#)
        let connection = try await service.test(device)
        try await node(#"""
        const fs = require('node:fs');
        fs.accessSync('/tmp/attempted');
        fs.renameSync('/usr/bin/codex', '/usr/local/bin/codex');
        """#)
        #expect(connection.root == "/root/.codex")
        #expect(connection.accountEmail == "remote@example.invalid")
        #expect(try store.tableCounts() == beforeTest)
        var configuration = DeviceConfiguration()
        configuration.devices = [device]
        #expect(try store.deviceCollectionDates(configuration).isEmpty)
        let first = try await service.synchronize(device)
        #expect(first.dataChanged)
        #expect(first.accountEmail == "remote@example.invalid")
        #expect(try store.usageRecords().rows.map(\.accountID) == ["remote-account"])
        #expect(first.scan?.insertedRequests == 1 && first.scan?.issueCount == 0)
        #expect(try store.threadInfo(ids: ["00000000-0000-0000-0000-000000000001"]).values.first?.projectName == "First")
        try await node(#"""
        const fs=require('node:fs'),{DatabaseSync}=require('node:sqlite');
        const file='/root/.codex/sessions/rollout-2026-09-09T00-00-00-00000000-0000-0000-0000-000000000001.jsonl';
        const row=JSON.parse(fs.readFileSync(file,'utf8').trim().split('\n').at(-1));
        row.payload.response_id='two'; row.payload.thread_token_usage={input_tokens:200,output_tokens:40,total_tokens:240};
        fs.appendFileSync(file,JSON.stringify(row)+'\n');
        const db=new DatabaseSync('/root/.codex/state_5.sqlite');db.exec('UPDATE threads SET project_id=NULL');db.close();
        """#)
        let second = try await service.synchronize(device)
        #expect(second.accountEmail == nil)
        #expect(second.scan?.insertedRequests == 1 && second.scan?.duplicateRequests == 0)
        let beforeRepeatTest = try store.tableCounts()
        let completionBeforeTest = try store.deviceCollectionDates(configuration)
        _ = try await service.test(device)
        #expect(try store.tableCounts() == beforeRepeatTest)
        #expect(try store.deviceCollectionDates(configuration) == completionBeforeTest)
        let unchanged = try await service.synchronize(device)
        #expect(unchanged.scan?.unchangedFiles == 1 && !unchanged.dataChanged)
        #expect(try store.threadInfo(ids: ["00000000-0000-0000-0000-000000000001"]).values.first?.projectName == nil)
        #expect(try store.usageRecords().rows.count == 2)
        try await node(#"""
        const fs=require('node:fs'),{zstdCompressSync}=require('node:zlib');
        const file='/root/.codex/sessions/rollout-2026-09-09T00-00-00-00000000-0000-0000-0000-000000000001.jsonl';
        fs.writeFileSync(file+'.zst',zstdCompressSync(fs.readFileSync(file)));fs.unlinkSync(file);
        """#)
        let compressed = try await service.synchronize(device)
        #expect(compressed.scan?.duplicateRequests == 2 && compressed.scan?.issueCount == 0)
        #expect(try await service.synchronize(device).scan?.unchangedFiles == 1)
        #expect(try store.usageRecords().rows.count == 2)

        try await node("require('node:fs').renameSync('/usr/local/bin/codex', '/usr/local/bin/codex-hidden');")
        let skipped = try await service.synchronize(device)
        #expect(skipped.accountEmail == nil)
        #expect(skipped.scan?.unchangedFiles == 1 && skipped.scan?.issueCount == 0)
        let completionBeforeFailure = try store.deviceCollectionDates(configuration)
        let countsBeforeFailure = try store.tableCounts()
        let missingCLI = try await service.test(device)
        #expect(missingCLI.accountEmail == nil)
        #expect(missingCLI.accountError == DeviceSourceFailure.missingExecutable.localizedDescription)
        #expect(try store.tableCounts() == countsBeforeFailure)
        #expect(try store.deviceCollectionDates(configuration) == completionBeforeFailure)
        try await node(#"""
        const fs = require('node:fs');
        const id = '00000000-0000-0000-0000-000000000002';
        const file = '/root/.codex/sessions/rollout-2026-09-09T00-00-00-'+id+'.jsonl';
        const header = {timestamp:'2026-09-09T00:00:00Z',type:'session_meta',payload:{id}};
        const turn = {type:'turn_context',payload:{turn_id:'turn-2',model:'gpt-test'}};
        const tokens = {input_tokens:100,output_tokens:20,total_tokens:120};
        const usage = {timestamp:'2026-09-09T00:00:02Z',type:'token_usage_record',payload:{thread_id:id,turn_id:'turn-2',response_id:'three',usage:tokens,thread_token_usage:tokens}};
        fs.writeFileSync(file,[header,turn,usage].map(JSON.stringify).join('\n')+'\n');
        """#)
        let partial = try await service.synchronize(device)
        #expect(partial.accountEmail == nil)
        #expect(partial.scan?.diagnosticCounts["account"] == 1)
        #expect(partial.scan?.issues.contains { $0.message == DeviceSourceFailure.missingExecutable.localizedDescription } == true)
        #expect(partial.scan?.insertedRequests == 1)
        let all = try store.usageRecords().rows
        #expect(all.count == 3 && all.filter { $0.accountID == nil }.count == 1)
        #expect(try store.deviceCollectionDates(configuration) == completionBeforeFailure)

        let missingDirectory = RemoteDevice(name: "Missing", connection: .ssh(host: "fixture", user: nil, port: nil, codexHome: "/root/missing-codex"))
        await #expect(throws: DeviceSourceFailure.missingDirectory) { try await service.test(missingDirectory) }
        await #expect(throws: DeviceSourceFailure.missingDirectory) { try await service.synchronize(missingDirectory) }
        #expect(try store.usageRecords().rows.count == 3)

        // A Skydive-only change must refresh the device even with unchanged rollouts and no CLI.
        try await node(#"""
        const fs = require('node:fs'), { DatabaseSync } = require('node:sqlite');
        const dir = '/root/.codex/skydive/tasks/profile/store';
        fs.mkdirSync(dir, {recursive: true});
        fs.mkdirSync('/root/.codex/skydive/LocalInputStatistics');
        fs.writeFileSync('/root/.codex/skydive/LocalInputStatistics/activity.sqlite3', 'unavailable');
        const db = new DatabaseSync(dir+'/primary.sqlite3');
        db.exec("CREATE TABLE history_items(kind TEXT,created REAL); INSERT INTO history_items VALUES ('command',100),('reasoning',101)");
        db.close();
        """#)
        let activity = try await service.synchronize(device)
        #expect(activity.dataChanged && activity.scan?.skydiveChanged == true)
        let record = try #require(try store.usageRecords().rows.first { $0.skydiveSeconds != nil })
        #expect(record.skydiveSeconds == 2 && record.skydiveEstimated && record.device == device.id)
        #expect(record.accountID == nil && record.knownAmountNanoUSD == nil)
        let repeated = try await service.synchronize(device)
        #expect(!repeated.dataChanged && repeated.scan?.skydiveChanged == false)
    }
}
