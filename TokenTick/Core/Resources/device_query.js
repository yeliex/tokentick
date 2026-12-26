// The caller supplies request through stdin before this program, never through shell arguments.
// Return bounded source projections; interpretation and durable cursors belong to Swift.
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const crypto = require('node:crypto');
const fail = reason => { throw Object.assign(new Error(reason), { reason }); };
const encode = value => JSON.stringify(value, (_, v) => typeof v === 'bigint' ? JSON.rawJSON(v.toString()) : v);
try {
    let DatabaseSync;
    try { DatabaseSync = require('node:sqlite').DatabaseSync; } catch { fail('unsupported'); }
    if (typeof DatabaseSync !== 'function' || typeof JSON.rawJSON !== 'function') fail('unsupported');
    let root;
    try {
        root = fs.realpathSync(request.root || process.env.CODEX_HOME || path.join(os.homedir(), '.codex'));
        if (!fs.statSync(root).isDirectory()) fail('missingDirectory');
    } catch (error) {
        if (error.code === 'ENOENT' || error.code === 'ENOTDIR') fail('missingDirectory');
        throw error;
    }
    function source(name) {
        if (typeof name !== 'string' || path.basename(name) !== name || name.includes('\\') || name.includes('/')) fail('invalidPath');
        const result = fs.realpathSync(path.join(root, name));
        const relative = path.relative(root, result);
        if (!relative || relative === '..' || relative.startsWith('..' + path.sep) || path.isAbsolute(relative)) fail('invalidPath');
        return result;
    }
    function database(name, body) {
        return readDatabase(source(name), body);
    }
    function readDatabase(file, body) {
        const db = new DatabaseSync(file, { readOnly: true, timeout: 250 });
        try {
            // A short read transaction keeps each page and its cursor on the same source snapshot.
            db.exec('BEGIN');
            return body(db);
        } finally { db.close(); }
    }
    function columns(db, table) { return new Set(db.prepare('PRAGMA table_info(' + table + ')').all().map(row => row.name)); }
    const names = () => fs.readdirSync(root);
    let result;
    switch (request.operation) {
    case 'root': result = root; break;
    case 'executables': {
        const windows = process.platform === 'win32';
        const candidates = [];
        if (process.platform === 'darwin') {
            for (const app of ['Codex.app', 'ChatGPT.app'])
                for (const p of ['/Applications', path.join(os.homedir(), 'Applications')])
                    for (const entry of ['codex', 'codex-cli/bin/codex'])
                        candidates.push(path.join(p, app, 'Contents/Resources', entry));
        }
        if (windows && process.env.ProgramFiles) {
            const apps = path.join(process.env.ProgramFiles, 'WindowsApps');
            try {
                for (const name of fs.readdirSync(apps).filter(n => n.startsWith('OpenAI.Codex_'))
                    .sort((a, b) => b.localeCompare(a, undefined, {numeric: true})))
                    candidates.push(path.join(apps, name, 'app/resources/codex.exe'));
            } catch {}
        }
        const directories = (process.env.PATH || '').split(path.delimiter).filter(Boolean);
        if (process.platform === 'darwin') directories.push('/opt/homebrew/bin', '/usr/local/bin');
        for (const p of directories)
            for (const name of windows ? ['codex.exe', 'codex.cmd'] : ['codex'])
                candidates.push(path.join(p, name));
        const seen = new Set();
        result = [];
        for (const p of candidates) {
            try {
                fs.accessSync(p, fs.constants.X_OK);
                const target = fs.realpathSync(p);
                if (!fs.statSync(p).isFile() || seen.has(target)) continue;
                seen.add(target);
                result.push(p);
            } catch {}
        }
        if (!result.length) fail('missingExecutable');
        break;
    }
    case 'catalog': {
        const files = names().filter(name => /^state_\d+\.sqlite$/.test(name))
            .sort((a, b) => Number(b.slice(6, -7)) - Number(a.slice(6, -7)));
        if (!files.length) { result = { entries: [], desktop: null, next: null, available: false }; break; }
        result = database(files[0], db => {
            const fields = columns(db, 'threads');
            if (!fields.has('id') || !fields.has('title')) fail('unsupported');
            const title = fields.has('name') ? "COALESCE(NULLIF(TRIM(t.name),''),NULLIF(TRIM(t.title),''))" : "NULLIF(TRIM(t.title),'')";
            const cwd = fields.has('cwd') ? 't.cwd' : 'NULL';
            const projectID = fields.has('project_id') ? 't.project_id' : 'NULL';
            const projects = fields.has('project_id') && db.prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='projects'").get();
            if (projects && !['id', 'name'].every(name => columns(db, 'projects').has(name))) fail('unsupported');
            const join = projects ? 'p.name AS projectName FROM threads t LEFT JOIN projects p ON p.id=t.project_id' : 'NULL AS projectName FROM threads t';
            const after = request.after ?? null;
            if (after !== null && (typeof after !== 'string' || after.length > 256)) fail('invalidResponse');
            const spawn = fields.has('source') ? "CASE WHEN json_valid(t.source) THEN json_extract(t.source,'$.subagent.thread_spawn.parent_thread_id') END" : 'NULL';
            const sourceNickname = fields.has('source') ? "CASE WHEN json_valid(t.source) THEN json_extract(t.source,'$.subagent.thread_spawn.agent_nickname') END" : 'NULL';
            const nickname = fields.has('agent_nickname') ? `COALESCE(NULLIF(TRIM(t.agent_nickname),''),${sourceNickname})` : sourceNickname;
            const edges = ['child_thread_id', 'parent_thread_id'].every(name => columns(db, 'thread_spawn_edges').has(name));
            const parent = edges ? `COALESCE(${spawn},(SELECT CASE WHEN COUNT(DISTINCT e.parent_thread_id)=1 THEN MIN(e.parent_thread_id) END FROM thread_spawn_edges e WHERE e.child_thread_id=t.id))` : spawn;
            const rows = db.prepare(`SELECT t.id,${title} AS title,${cwd} AS cwd,${projectID} AS projectID,${parent} AS parentThreadID,${nickname} AS agentNickname,${join} WHERE (? IS NULL OR t.id>?) ORDER BY t.id LIMIT 513`).all(after, after);
            return { entries: rows.slice(0, 512), desktop: null, next: rows.length > 512 ? rows[511].id : null, available: true };
        });
        const settings = ['local-projects', 'thread-project-assignments', 'thread-workspace-root-hints', 'projectless-thread-ids', 'thread-projectless-output-directories'];
        const prefixes = ['electron-owner-value:thread-workspace-root-hints:', 'electron-owner-value:thread-projectless-output-directories:'];
        if (request.includeDesktop !== false && names().includes('.codex-global-state.sqlite')) {
            result.desktop = database('.codex-global-state.sqlite', db => {
                const max = 32 * 1024 * 1024;
                const rows = db.prepare(`SELECT key, CASE WHEN length(CAST(value AS BLOB))<=? THEN value END AS value
                    FROM settings WHERE scope='global' AND (key IN (?,?,?,?,?) OR key GLOB ? OR key GLOB ?)`)
                    .all(max, ...settings, ...prefixes.map(prefix => prefix + '*'));
                if (!rows.length) return null;
                let bytes = 0;
                return Object.fromEntries(rows.map(({key, value}) => {
                    if (typeof value !== 'string' || (bytes += Buffer.byteLength(value)) > max) fail('unsupported');
                    return [key, JSON.parse(value)];
                }));
            });
        }
        if (request.includeDesktop !== false && result.desktop === null && names().includes('.codex-global-state.json')) {
            const file = source('.codex-global-state.json');
            const fd = fs.openSync(file, 'r');
            try {
                if (fs.fstatSync(fd).size > 32 * 1024 * 1024) fail('unsupported');
                const bytes = Buffer.alloc(32 * 1024 * 1024 + 1);
                let size = 0, n;
                while ((n = fs.readSync(fd, bytes, size, bytes.length - size, null)) > 0) {
                    size += n;
                    if (size === bytes.length) fail('unsupported');
                }
                const state = JSON.parse(bytes.subarray(0, size).toString('utf8'));
                result.desktop = Object.fromEntries(Object.entries(state).filter(([key]) =>
                    settings.includes(key) || prefixes.some(prefix => key.startsWith(prefix))));
            } finally { fs.closeSync(fd); }
        }
        break;
    }
    case 'skydive': {
        const home = os.homedir();
        const sky = path.join(root, 'skydive');
        const activityRoots = [sky];
        const taskRoots = [path.join(sky, 'tasks')];
        let userRoot;
        try { userRoot = fs.realpathSync(process.env.CODEX_HOME || path.join(home, '.codex')); } catch {}
        let prefs;
        if (root === userRoot && process.platform === 'darwin') {
            const library = path.join(home, 'Library');
            taskRoots.push(path.join(library, 'Application Support/com.openai.sky.dive/Tasks'));
            activityRoots.push(path.join(library, 'Group Containers/2DC432GLL2.com.openai.sky.Skydive/Library/Application Support'));
            prefs = path.join(library, 'Preferences/com.openai.sky.dive.plist');
        } else if (root === userRoot && process.platform === 'win32') {
            const local = process.env.LOCALAPPDATA || path.join(home, 'AppData', 'Local');
            const cache = path.join(local, 'Packages/OpenAI.Codex_2p2nqsd0c76g0/LocalCache/Local');
            activityRoots.push(cache, path.join(cache, 'skydive'));
            prefs = path.join(cache, 'com.openai.skydive.windows.plist');
        }
        const databases = [];
        const activity = Object.create(null), tasks = [], seconds = new Set();
        function project(file, store) {
            if (path.relative(file, fs.realpathSync(file))) fail('invalidPath');
            readDatabase(file, db => {
                if (!store) {
                    for (const row of db.prepare(skydiveSQL.activity).iterate()) activity[row.local_hour] = row.total;
                    return;
                }
                const tables = new Set(db.prepare("SELECT name FROM sqlite_schema WHERE type IN ('table','view')").all().map(r => r.name));
                for (const key of ['tasks', 'history_items']) {
                    const name = tables.has('retained_' + key) ? 'retained_' + key : key;
                    if (!tables.has(name)) continue;
                    for (const row of db.prepare(skydiveSQL[key].replace('SOURCE', name)).iterate()) {
                        if (key === 'history_items') seconds.add(row.second);
                        else tasks.push({ ...row, id: store + '/' + row.id });
                    }
                }
            });
        }
        function stores(dir, depth) {
            if (!fs.existsSync(dir)) return;
            if (path.relative(dir, fs.realpathSync(dir))) fail('invalidPath');
            for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
                if (!entry.isDirectory() || entry.isSymbolicLink() || entry.name.startsWith('.')) continue;
                const folder = path.join(dir, entry.name), db = path.join(folder, 'primary.sqlite3');
                if (depth && !fs.existsSync(db)) stores(folder, depth - 1);
                else if (fs.existsSync(db)) databases.push(db);
            }
        }
        for (const dir of taskRoots) stores(dir, 1);
        let activityUnavailable = false;
        for (const dir of activityRoots) {
            const file = path.join(dir, 'LocalInputStatistics/activity.sqlite3');
            if (!fs.existsSync(file)) continue;
            try { project(file); }
            catch (error) {
                if (error.reason) throw error;
                activityUnavailable = true;
            }
        }
        const timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone;
        result = { timeZone, activity: {}, tasks, seconds: [] };
        // Native hours may become readable without a file change. Check them before skipping task history.
        if (databases.length || Object.keys(activity).length) {
            const files = databases.flatMap(file => [file, file + '-wal']);
            if (prefs) files.push(prefs);
            const hash = crypto.createHash('sha256').update(timeZone).update(encode(Object.entries(activity).sort()));
            try {
                for (const file of files.sort()) {
                    const info = fs.statSync(file, { bigint: true, throwIfNoEntry: false });
                    if (info) hash.update(encode([file, info.dev, info.ino, info.size, info.mtimeNs]));
                }
                result.fingerprint = hash.digest('base64');
                if (request.fingerprint === result.fingerprint) break;
            } catch {
                // Missing metadata only disables the shortcut for this pass.
            }
        }
        for (const file of databases) project(file, path.basename(path.dirname(file)));
        if (activityUnavailable && !seconds.size && !Object.keys(activity).length) fail('inaccessible');
        result.activity = activity;
        result.seconds = [...seconds];
        if (prefs && fs.existsSync(prefs) && (tasks.length || seconds.size || Object.keys(activity).length)) {
            // Only the model options are allowed to leave the remote user's preferences.
            const { spawnSync } = require('node:child_process');
            let options;
            if (process.platform === 'darwin') {
                options = spawnSync('/usr/libexec/PlistBuddy', ['-x', '-c', 'Print :skydive.startupModels:models:options', prefs], {timeout: 3000});
            } else {
                const powershell = path.join(process.env.SystemRoot, 'System32/WindowsPowerShell/v1.0/powershell.exe');
                const script = [
                    '[Console]::OutputEncoding = [Text.Encoding]::UTF8',
                    '[xml]$p = Get-Content -Raw -Encoding UTF8 -LiteralPath $env:TOKENTICK_SKYDIVE_PREFS',
                    `$a = $p.SelectSingleNode('//key[.="skydive.startupModels"]/following-sibling::dict[1]/key[.="models"]/following-sibling::dict[1]/key[.="options"]/following-sibling::array[1]')`,
                    'if ($a) { [Console]::Write("<plist>" + $a.OuterXml + "</plist>") }'
                ].join('\n');
                options = spawnSync(powershell, ['-NoProfile', '-NonInteractive', '-Command', script],
                    { env: {...process.env, TOKENTICK_SKYDIVE_PREFS: prefs}, timeout: 5000 });
            }
            if (options.status === 0 && options.stdout.length) result.options = options.stdout.toString('base64');
            else delete result.fingerprint;
        }
        break;
    }
    case 'traceFiles': result = names().filter(name => /^logs_\d+\.sqlite$/.test(name)).sort(); break;
    case 'tracePage': {
        if (typeof request.file !== 'string' || !/^logs_\d+\.sqlite$/.test(request.file)) fail('invalidPath');
        const file = source(request.file);
        const before = fs.statSync(file, { bigint: true });
        result = database(request.file, db => {
            function integers(sql) {
                const statement = db.prepare(sql);
                statement.setReadBigInts(true);
                return statement;
            }
            const maximum = integers('SELECT COALESCE(MAX(id),0) AS id FROM logs').get().id;
            const anchor = id => {
                const row = db.prepare('SELECT json_array(ts,length(feedback_log_body),substr(feedback_log_body,1,512)) AS value FROM logs WHERE id=?').get(id);
                return row ? crypto.createHash('sha256').update(row.value).digest('hex') : null;
            };
            let start = 0n;
            const previous = request.cursor;
            if (previous && BigInt(previous.inode) === before.ino && BigInt(previous.device) === before.dev && BigInt(previous.lastID) <= maximum && previous.anchor === anchor(BigInt(previous.lastID))) start = BigInt(previous.lastID);
            const fields = columns(db, 'logs');
            const sql = tracePageSQL.replaceAll('TRACE_THREAD', fields.has('thread_id') ? 'thread_id' : 'NULL')
                .replaceAll('TRACE_TARGET', fields.has('target') ? 'target' : 'NULL');
            const rows = integers(sql).iterate(start, maximum);
            const entries = [];
            let bytes = 0, more = false;
            for (const row of rows) {
                const size = Buffer.byteLength(encode(row));
                if (entries.length && (entries.length >= 64 || bytes + size > 8 * 1024 * 1024)) { more = true; break; }
                entries.push(row); bytes += size;
            }
            const last = more ? entries.at(-1).id : maximum;
            return { entries, cursor: { inode: before.ino, device: before.dev, lastID: last, anchor: anchor(last) }, hasMore: more };
        });
        const after = fs.statSync(file, { bigint: true });
        if (after.ino !== before.ino || after.dev !== before.dev || after.size < before.size) fail('changed');
        break;
    }
    default: fail('unsupported');
    }
    const output = encode({ result });
    if (Buffer.byteLength(output) > 32 * 1024 * 1024) fail('unsupported');
    process.stdout.write(output);
} catch (error) {
    // Never forward SQLite, path, or source-content diagnostics into product copy.
    process.stdout.write(JSON.stringify({ failure: error.reason || 'inaccessible' }));
}
