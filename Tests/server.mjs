// Учебный сервер для проверки отправки. Данные только в памяти и временной папке. node Tests/server.mjs <папка>
// Умеет подвести: файл с «зависнет» в названии обычным способом не принимает, а при отправке кусками один раз рвёт связь.
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const dir = process.argv[2], key = crypto.randomBytes(16).toString('hex');
fs.mkdirSync(dir, { recursive: true });
fs.writeFileSync(path.join(dir, 'access-key'), key);
const files = new Map(), parts = new Map(), items = new Map(), inbox = [], ops = new Set(), dropped = new Set();
let rev = 0;
const stats = { hung: 0, dropped: 0, chunks: 0, bytes: 0 };
const body = async (req) => { const list = []; for await (const b of req) list.push(b); return Buffer.concat(list); };
const sha = (b) => crypto.createHash('sha256').update(b).digest('hex');

http.createServer(async (req, res) => {
  const send = (status, data) => { res.writeHead(status, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(data)); };
  try {
    const url = new URL(req.url, 'http://x'), p = url.pathname, q = (k) => url.searchParams.get(k) || '', m = req.method;
    if (p === '/health') return send(200, { ok: true });
    if (p === '/stats') return send(200, stats);
    if (req.headers.authorization !== `Bearer ${key}`) { await body(req); return send(401, { error: 'Нет доступа' }); }
    if (p === '/api/files' && m === 'POST') {
      if (q('name').includes('зависнет')) { stats.hung += 1; req.once('data', () => req.pause()); req.on('error', () => {}); return; }
      const hash = crypto.createHash('sha256'); let size = 0;
      for await (const b of req) { hash.update(b); size += b.length; }
      const sum = hash.digest('hex'), old = files.get(q('id'));
      if (old) return send(200, { id: q('id'), ...old });
      if (sum !== q('sha256')) return send(422, { error: 'Файл повредился' });
      files.set(q('id'), { size, sha256: sum });
      return send(200, { id: q('id'), size, sha256: sum });
    }
    if (p === '/api/chunk') {
      const id = q('id'), old = files.get(id), at = `${id}.${q('sha256')}`, have = () => parts.get(at)?.length ?? 0;
      if (m === 'GET') return send(200, old ? { done: true, have: old.size, sha256: old.sha256 } : { done: false, have: have() });
      if (q('name').includes('зависнет') && have() > 0 && !dropped.has(id)) { dropped.add(id); stats.dropped += 1; req.on('error', () => {}); req.once('data', () => req.destroy()); return; }
      const got = await body(req), total = Number(q('size'));
      if (old) return send(200, { done: true, have: old.size, sha256: old.sha256 });
      if (Number(q('offset')) !== have() || !got.length) return send(200, { done: false, have: have() });
      stats.chunks += 1; stats.bytes += got.length;
      parts.set(at, Buffer.concat([parts.get(at) ?? Buffer.alloc(0), got]));
      if (have() < total) return send(200, { done: false, have: have() });
      const all = parts.get(at); parts.delete(at);
      if (sha(all) !== q('sha256')) return send(422, { error: 'Файл повредился' });
      files.set(id, { size: all.length, sha256: sha(all) });
      return send(200, { done: true, have: all.length, sha256: sha(all) });
    }
    const data = m === 'GET' ? null : JSON.parse((await body(req)).toString() || '{}');
    if (p === '/api/layers') return send(200, []);
    if (p === '/api/inbox' && m === 'GET') return send(200, inbox.map((x) => ({ ...x, files: x.files.map((id) => ({ id, name: id, size: files.get(id).size })) })));
    if (p === '/api/inbox') {
      if (!data.files.every((f) => files.has(f))) return send(400, { error: 'Файл не найден' });
      if (!inbox.some((x) => x.id === data.id)) inbox.push({ ...data, status: 'new', answer: '' });
      return send(200, { ok: true });
    }
    if (p === '/api/changes') return send(200, { items: [...items.values()].filter((x) => x.rev > Number(q('since') || 0)), rev, more: false });
    if (p === '/api/reals') return send(200, []);
    if (p === '/api/scan-rooms') return send(200, [...new Set([...items.values()].filter((x) => x.parent && x.layer === 'walls' && !x.deleted).map((x) => x.parent))]);
    if (p === '/api/tasks/count') return send(200, { open: 3 });
    if (p === '/api/scan-names') return send(200, Object.fromEntries([...items.values()].filter((x) => x.kind === 'scan' && !x.deleted).map((x) => [x.id, x.name])));
    if (p === '/api/scans') return send(200, [...items.values()].filter((x) => x.kind === 'scan' && !x.deleted).map((x) => x.id));
    let r = /^\/api\/scan\/([\w-]+)\/extra$/.exec(p);
    if (r) return send(200, [...items.values()].filter((x) => x.parent === r[1] && !x.deleted && !x.first));
    if (/^\/api\/scan\/[\w-]+\/name$/.test(p)) return send(200, { ok: true });
    r = /^\/api\/items\/([\w-]+)$/.exec(p);
    if (r) {
      const id = r[1], old = items.get(id);
      if (ops.has(data.op_id)) return send(200, { rev: old?.rev ?? 0, repeated: true });
      if ((old?.rev ?? 0) !== data.base_rev) return send(409, { error: 'Объект уже изменили' });
      ops.add(data.op_id); rev += 1;
      // содержимое самой съёмки в список добавленного позже не входит
      const first = old?.first ?? !!(data.item?.parent && id.startsWith(`${data.item.parent}-`));
      items.set(id, { ...(data.item ?? old), id, rev, deleted: m === 'DELETE', first });
      return send(200, { rev });
    }
    return send(404, { error: 'Не найдено' });
  } catch (e) { if (!res.headersSent && !res.destroyed) send(500, { error: String(e.message) }); }
}).listen(Number(process.env.PORT || 18780), '127.0.0.1');
