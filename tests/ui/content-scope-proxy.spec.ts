import * as uploadContext from "../../apps/admin/lib/upload-context";
import { uploadText } from "../../apps/admin/lib/upload-text";
import { expect, test } from '@playwright/test';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import { runInNewContext } from 'node:vm';
import { contentAllowsApi, contentAllowsQuery } from '../../apps/admin/lib/content-routes';
import { h1AllowsApi, h1Unavailable } from '../../apps/admin/lib/hosted-config';
import { capabilityKey, contentScopeExpired, emptyCapabilities, type HubAccount } from '../../apps/admin/lib/hub-permissions';

const requireAdmin = createRequire(resolve('apps/admin/package.json'));
const compiler = requireAdmin('typescript') as { transpileModule(source: string, options: object): { outputText: string }; ModuleKind: { CommonJS: number }; ScriptTarget: { ES2022: number } };
const next = requireAdmin('next/server') as { NextRequest: new (url: string, init?: RequestInit) => Request; NextResponse: typeof Response };
const origin = 'http://127.0.0.1:3000';
const uuid = '66000000-0000-4000-8000-000000000001';
const privateText = 'Synthetic private content never delivered after revocation';

function signal() {
  let release!: () => void;
  const promise = new Promise<void>(done => { release = done; });
  return { promise, release };
}

function account(): HubAccount {
  return { id: 'synthetic-account', status: 'ACTIVE', role: 'editor', capabilities: { ...emptyCapabilities, published_consumer: true,
    tabs: { projects: { view: true, edit: true }, brands: { view: true }, knowledge: { view: true }, registry: { view: true } } },
    content_scope: { fingerprint: 'scope-one', expires_at: null } };
}

function harness(hosted = false) {
  const state = { authenticate: async (): Promise<string | null> => "editor", account: account(), authorityStatus: 200, now: Date.parse('2026-11-05T03:00:00Z'), meReads: 0, contentReads: 0, invalidations: 0,
    upstream: [] as { url: URL; init?: RequestInit }[],
    resource: (_url: URL): Response | Promise<Response> => Response.json({ data: { text: privateText } }) };
  const fetched = signal();
  const fakeFetch = async (input: string | URL | Request, init?: RequestInit) => {
    expect(init?.cache).toBe('no-store');
    const url = new URL(typeof input === 'string' ? input : input instanceof URL ? input.href : input.url, origin);
    if (url.pathname === '/v1/me') {
      state.meReads++;
      return Response.json(state.authorityStatus === 200 ? { data: structuredClone(state.account) } : { error: {} }, { status: state.authorityStatus });
    }
    state.upstream.push({ url, init }); state.contentReads++; fetched.release();
    return state.resource(url);
  };
  // Execute the actual route and actual uncached /me reader. Only environment
  // identity adapters and network transport are synthetic; no config is loaded.
  const modules: Record<string, unknown> = {
    'next/server': next,
    '@/lib/upload-context': uploadContext, '@/lib/upload-text': { uploadText },
    '@/lib/content-routes': { contentAllowsApi, contentAllowsQuery },
    '@/lib/local-session': { getLocalRole: () => state.authenticate(), getRoleToken: () => 'synthetic-bearer', hasSameLocalOrigin: () => true,
      isLocalMode: () => !hosted, isLoopback: (host: string) => host === '127.0.0.1', localRequestOrigin: () => true },
    '@/lib/hosted-session': { getHostedIdentity: async () => ({ token: 'synthetic-bearer' }) },
    '@/lib/hosted-config': { h1AllowsApi, h1Unavailable, hostedConfig: () => ({ apiOrigin: 'http://127.0.0.1:8000', adminOrigin: origin }), isHostedMode: () => hosted },
  };
  function load(name: string, path: string) {
    const module = { exports: {} };
    const code = compiler.transpileModule(readFileSync(resolve(path), 'utf8'), { compilerOptions: { module: compiler.ModuleKind.CommonJS, target: compiler.ScriptTarget.ES2022 } }).outputText;
    runInNewContext(code, { module, exports: module.exports, require: (key: string) => {
      if (!(key in modules)) throw new Error(`Unowned test dependency: ${key}`);
      return modules[key];
    }, fetch: fakeFetch, process: { env: { HUB_API_URL: 'http://127.0.0.1:8000' } }, URL, URLSearchParams, Request, Response, Headers,
    ReadableStream, TextDecoder, TextEncoder, AbortController, AbortSignal, setTimeout, clearTimeout, Event,
    window: { dispatchEvent(event: Event) { expect(event.type).toBe('hub-content-access-invalidated'); expect('detail' in event).toBe(false); state.invalidations++; } },
    Date: { now: () => state.now, parse: Date.parse } }, { filename: path });
    modules[name] = module.exports;
    return module.exports;
  }
  load('@/lib/hub-permissions', 'apps/admin/lib/hub-permissions.ts');
  load('@/lib/hub-account', 'apps/admin/lib/hub-account.ts');
  load('@/lib/content-scope-text', 'apps/admin/lib/content-scope-text.ts');
  const route = load('proxy', 'apps/admin/app/api/hub/[...path]/route.ts') as Record<string, (request: Request, context: { params: Promise<{ path: string[] }> }) => Promise<Response>>;
  const call = (path: string, method = 'GET', body?: object) => route[method](new next.NextRequest(`${origin}/api/hub/${path}`, {
    method, headers: { Origin: origin, 'Content-Type': 'application/json' }, ...(body ? { body: JSON.stringify(body) } : {}),
  }), { params: Promise.resolve({ path: path.split('?')[0].split('/') }) });
  const helper = load('request', 'apps/admin/components/hub-request.ts') as { request<T>(path: string): Promise<T> };
  const raw = (request: Request, path = "v1/admin/assets") => route[request.method](request, { params: Promise.resolve({ path: path.split("/") }) });
  return { raw, state, fetched: fetched.promise, call, request: helper.request };
}

function delayedBody(contentType: string, body: string) {
  const ready = signal();
  const response = new Response(new ReadableStream<Uint8Array>({ async start(controller) {
    await ready.promise; controller.enqueue(new TextEncoder().encode(body)); controller.close();
  } }), { headers: { 'Content-Type': contentType, 'Content-Disposition': 'inline; filename="synthetic.png"' } });
  return { response, release: ready.release };
}

test('authority key includes scope and deadline while an absent scope stays unrestricted', () => {
  const before = account();
  expect(capabilityKey(before)).not.toBe(capabilityKey({ ...before, content_scope: { fingerprint: 'scope-two', expires_at: null } }));
  const expiry = '2026-11-05T03:00:00Z';
  const timed = { ...before, content_scope: { fingerprint: 'scope-one', expires_at: expiry } };
  expect(capabilityKey(before)).not.toBe(capabilityKey(timed));
  expect(contentScopeExpired(timed, Date.parse(expiry) - 1)).toBe(false);
  expect(contentScopeExpired(timed, Date.parse(expiry))).toBe(true);
  expect(contentScopeExpired({ ...before, content_scope: undefined }, Date.parse(expiry))).toBe(false);
  expect(contentScopeExpired({ ...before, content_scope: { fingerprint: 'bad', expires_at: 'invalid' } })).toBe(true);
});

for (const change of ['scope', 'capability', 'suspend', 'identity', 'expiry', 'unavailable'] as const) {
  test(`private JSON held at the proxy is discarded on ${change}`, async () => {
    const fixture = harness();
    if (change === 'expiry') fixture.state.account.content_scope!.expires_at = new Date(fixture.state.now + 1_000).toISOString();
    const body = delayedBody('application/json', JSON.stringify({ data: { text: privateText } }));
    fixture.state.resource = () => body.response;
    const pending = fixture.call('v1/admin/projects/PROJECT-A');
    await fixture.fetched;
    if (change === 'scope') fixture.state.account.content_scope!.fingerprint = 'scope-two';
    if (change === 'capability') fixture.state.account.capabilities!.tabs.projects.view = false;
    if (change === 'suspend') fixture.state.account.status = 'SUSPENDED';
    if (change === 'identity') fixture.state.account.id = 'another-account';
    if (change === 'expiry') fixture.state.now += 1_000;
    if (change === 'unavailable') fixture.state.authorityStatus = 503;
    body.release();
    const response = await pending;
    expect(response.status).toBe(change === 'unavailable' ? 503 : 403);
    const result = await response.json();
    expect(result.error.invalidate_access).toBe(true);
    expect(JSON.stringify(result)).not.toContain(privateText);
    // The synthetic upstream carries no serving fingerprint (X-Hub-Authority-Key), so the
    // proxy keeps a baseline live read before the held body and a second one after it.
    expect(fixture.state.meReads).toBe(2);
  });
}

for (const [path, type] of [[`v1/admin/assets/${uuid}/thumbnail`, 'image/png'], [`v1/admin/web/publications/${uuid}/preview`, 'text/html'], ['v1/admin/brands/completeness.csv', 'text/csv']]) {
  test(`delayed ${type} is guarded and an unchanged allowed neighbour retains its headers`, async () => {
    for (const denied of [true, false]) {
      const fixture = harness();
      fixture.state.account.content_scope = null;
      const body = delayedBody(type, privateText);
      fixture.state.resource = () => body.response;
      const pending = fixture.call(path);
      await fixture.fetched;
      if (denied) fixture.state.account.capabilities!.tabs.projects.view = false;
      body.release();
      const response = await pending;
      expect(response.status).toBe(denied ? 403 : 200);
      const received = await response.text();
      if (denied) expect(received).not.toContain(privateText);
      else {
        expect(received).toBe(privateText);
        expect(response.headers.get('Content-Type')).toContain(type);
        expect(response.headers.get('X-Content-Type-Options')).toBe('nosniff');
        if (type === 'text/html') expect(response.headers.get('Content-Security-Policy')).toContain("default-src 'none'");
        if (type === 'text/csv') expect(response.headers.get('Content-Disposition')).toContain('brand-completeness.csv');
      }
    }
  });
}

test('ordinary object denial is not promoted to global authority loss', async () => {
  const fixture = harness();
  fixture.state.resource = () => Response.json({ error: { code: 'object_denied' } }, { status: 403 });
  const response = await fixture.call('v1/admin/projects/PROJECT-A');
  expect(response.status).toBe(403);
  expect((await response.json()).error).toEqual({ code: 'object_denied' });
});

test('shared request helper sends only explicit content-free invalidation and still rejects the response', async () => {
  const fixture = harness();
  fixture.state.resource = () => Response.json({ error: { code: 'object_denied' } }, { status: 403 });
  await expect(Promise.resolve(fixture.request('v1/admin/projects/PROJECT-A'))).rejects.toMatchObject({ status: 403, code: 'object_denied' });
  expect(fixture.state.invalidations).toBe(0);
  fixture.state.resource = () => Response.json({ error: { code: 'content_authority_changed', invalidate_access: true } }, { status: 403 });
  await expect(Promise.resolve(fixture.request('v1/admin/projects/PROJECT-A'))).rejects.toMatchObject({ status: 403, code: 'content_authority_changed' });
  expect(fixture.state.invalidations).toBe(1);
});

test('expired starting authority denies delivery of any private resource', async () => {
  const fixture = harness();
  fixture.state.account.content_scope!.expires_at = new Date(fixture.state.now).toISOString();
  const response = await fixture.call('v1/admin/projects/PROJECT-A');
  // Without a serving fingerprint the proxy reads live authority once before the body
  // is accepted; FastAPI itself denies scoped reads, and the proxy discards the body.
  expect(response.status).toBe(403);
  expect(JSON.stringify(await response.json())).not.toContain(privateText);
  expect(fixture.state.contentReads).toBe(1);
  expect(fixture.state.meReads).toBe(1);
});

test('served authority fingerprint delivers a private GET without any live account read', async () => {
  const fixture = harness();
  fixture.state.resource = () => Response.json({ data: { text: privateText } }, { headers: {
    'X-Hub-Authority-Key': 'a'.repeat(64), 'X-Hub-Authority-Expires': new Date(fixture.state.now + 3_600_000).toISOString() } });
  const response = await fixture.call('v1/admin/projects/PROJECT-A');
  expect(response.status).toBe(200);
  expect((await response.json()).data.text).toBe(privateText);
  expect(fixture.state.contentReads).toBe(1);
  expect(fixture.state.meReads).toBe(0);
});

test('served authority fingerprint whose scope deadline passed discards the private body', async () => {
  const fixture = harness();
  const headers = { 'X-Hub-Authority-Key': 'b'.repeat(64), 'X-Hub-Authority-Expires': new Date(fixture.state.now + 1_000).toISOString() };
  const body = delayedBody('application/json', JSON.stringify({ data: { text: privateText } }));
  fixture.state.resource = () => new Response(body.response.body, { headers });
  const pending = fixture.call('v1/admin/projects/PROJECT-A');
  await fixture.fetched;
  fixture.state.now += 1_000;
  body.release();
  const response = await pending;
  expect(response.status).toBe(403);
  const result = await response.json();
  expect(result.error.invalidate_access).toBe(true);
  expect(JSON.stringify(result)).not.toContain(privateText);
  expect(fixture.state.meReads).toBe(0);
});

test('a malformed or missing serving fingerprint falls back to both live authority reads', async () => {
  for (const key of ['', 'not-a-fingerprint', 'f'.repeat(63)]) {
    const fixture = harness();
    fixture.state.resource = () => Response.json({ data: { text: privateText } }, { headers: key ? { 'X-Hub-Authority-Key': key } : {} });
    expect((await fixture.call('v1/admin/projects/PROJECT-A')).status).toBe(200);
    expect(fixture.state.meReads).toBe(2);
  }
});

test('upstream denial with a serving fingerprint still invalidates only on live authority loss', async () => {
  const fixture = harness();
  fixture.state.resource = () => Response.json({ error: { code: 'account_inactive' } }, { status: 403, headers: { 'X-Hub-Authority-Key': 'd'.repeat(64) } });
  // An unchanged active account keeps the ordinary object-level 403 (not promoted).
  expect((await fixture.call('v1/admin/projects/PROJECT-A')).status).toBe(403);
  fixture.state.account.status = 'SUSPENDED';
  const response = await fixture.call('v1/admin/projects/PROJECT-A');
  expect(response.status).toBe(403);
  expect((await response.json()).error).toEqual({ code: 'content_authority_changed', message: expect.any(String), invalidate_access: true });
});

test('writes keep both live authority reads even when the upstream carries a fingerprint', async () => {
  const fixture = harness();
  fixture.state.resource = () => Response.json({ data: { ok: true } }, { headers: { 'X-Hub-Authority-Key': 'e'.repeat(64) } });
  expect((await fixture.call('v1/admin/projects/PROJECT-A', 'PATCH', { public_name: { th: 'Synthetic' } })).status).toBe(200);
  expect(fixture.state.meReads).toBe(2);
});

test('H1 private authentication loss during the resource request invalidates cached source', async () => {
  const fixture = harness(true);
  fixture.state.resource = () => Response.json({ error: { message: privateText } }, { status: 401 });
  const response = await fixture.call('v1/admin/projects/PROJECT-A');
  expect(response.status).toBe(401);
  const body = await response.json();
  expect(body.error.invalidate_access).toBe(true);
  expect(JSON.stringify(body)).not.toContain(privateText);
});

for (const hosted of [false, true]) {
  test(`account-own projection is read exactly once in ${hosted ? 'H1' : 'local'} transport`, async () => {
    const fixture = harness(hosted);
    expect((await fixture.call('v1/me')).status).toBe(200);
    expect(fixture.state.meReads).toBe(1);
    expect(fixture.state.contentReads).toBe(0);
  });
}

test('unrelated operations and own access-request do not acquire a content scope dependency', async () => {
  const fixture = harness();
  fixture.state.account.content_scope!.expires_at = new Date(fixture.state.now - 1).toISOString();
  expect((await fixture.call('v1/admin/ads/settings')).status).toBe(200);
  expect((await fixture.call('v1/me/access-request', 'POST', { reason: 'Synthetic request' })).status).toBe(200);
  expect(fixture.state.meReads).toBe(0);
});

test('unclassified paths and extra queries fail before resource or authority reads', async () => {
  const fixture = harness();
  expect((await fixture.call('v1/admin/content/unmapped')).status).toBe(404);
  expect((await fixture.call('v1/admin/projects/PROJECT-A?unmapped=1')).status).toBe(404);
  expect(fixture.state.meReads).toBe(0);
  expect(fixture.state.contentReads).toBe(0);
});

for (const partial of [true, false]) {
  test(`assistant ${partial ? 'partial frame' : 'queued next frame'} is discarded after scope changes`, async () => {
    const fixture = harness();
    let source!: ReadableStreamDefaultController<Uint8Array>, cancelled = false;
    fixture.state.resource = () => new Response(new ReadableStream<Uint8Array>({ start(controller) { source = controller; }, cancel() { cancelled = true; } }), { headers: { 'Content-Type': 'text/event-stream' } });
    const response = await fixture.call('v1/admin/assistant/runs', 'POST', { message: 'Synthetic prompt' });
    const reader = response.body!.getReader();
    const encode = (value: string) => new TextEncoder().encode(value);
    if (!partial) {
      source.enqueue(encode('event: status\ndata: {"state":"running"}\n\n'));
      expect(new TextDecoder().decode((await reader.read()).value)).toContain('event: status');
    }
    const waiting = reader.read();
    source.enqueue(encode(`event: answer_delta\ndata: {"text":"${privateText}"}`));
    fixture.state.account.content_scope!.fingerprint = 'scope-two';
    source.enqueue(encode('\r\n\r\n'));
    const received = new TextDecoder().decode((await waiting).value);
    expect(received).toMatch(/^event: error\n/);
    expect(received).toContain('"invalidate_access":true');
    expect(received).not.toContain(privateText);
    expect((await reader.read()).done).toBe(true);
    await expect.poll(() => cancelled).toBe(true);
  });
}

test('allowed assistant frames preserve frame boundaries and complete normally', async () => {
  const fixture = harness();
  const text = 'event: answer_delta\ndata: {"text":"allowed-neighbour"}\n\nevent: done\ndata: {}\n\n';
  fixture.state.resource = () => new Response(text, { headers: { 'Content-Type': 'text/event-stream' } });
  const response = await fixture.call('v1/admin/assistant/runs', 'POST', { message: 'Synthetic prompt' });
  expect(await response.text()).toBe(text);
  expect(fixture.state.meReads).toBe(3);
});


const uploadRaw = (fixture: ReturnType<typeof harness>, header: string | null, extra: Record<string,string> = {}, body: BodyInit = 'synthetic', signal?: AbortSignal) =>
  fixture.raw(new next.NextRequest(origin + '/api/hub/v1/admin/assets', { method:'POST',
    headers:{ Origin:origin, 'Content-Type':'image/png', 'X-Filename':'synthetic.png', ...(header === null ? {} : {'X-Upload-Context':header}), ...extra },
    body, signal, ...(body instanceof ReadableStream ? {duplex:'half'} : {}) } as RequestInit));
test('upload proxy rejects missing/duplicate contexts and length overflow before upstream', async () => {
 const f=harness();
 for(const header of [null,'{"v":1,"kind":"intake","kind":"intake"}','{"v":1,"kind":"intake"}, {"v":1,"kind":"intake"}']) expect((await uploadRaw(f,header)).status).toBe(422);
 expect((await uploadRaw(f,'{"v":1,"kind":"intake"}',{'Content-Length':String(10*1024*1024+1)})).status).toBe(413);
 expect((await uploadRaw(f,'{"v":1,"kind":"intake"}',{'Content-Length':'wrong'})).status).toBe(400);
 expect(f.state.contentReads).toBe(0);
});
test('upload proxy forwards original valid ASCII and evidence remains explicit opt-in', async () => {
 const f=harness(), raw='{ "v":1, "kind":"intake" }';
 expect((await uploadRaw(f,raw)).status).toBe(200);
 expect(new Headers(f.state.upstream[0].init!.headers).get('x-upload-context')).toBe(raw);
 expect(Buffer.from(f.state.upstream[0].init!.body as ArrayBuffer).toString()).toBe('synthetic');
 const path='v1/admin/assets/'+uuid;
 await f.raw(new next.NextRequest(origin+'/api/hub/'+path),path);
 expect(new Headers(f.state.upstream[1].init!.headers).has('x-upload-context')).toBe(false);
 await f.raw(new next.NextRequest(origin+'/api/hub/'+path,{headers:{'X-Upload-Context':raw}}),path);
 expect(new Headers(f.state.upstream[2].init!.headers).get('x-upload-context')).toBe(raw);
});
test('upload proxy has one nonqueued slot and releases it after completion', async () => {
 const f=harness(), held=signal(), header='{"v":1,"kind":"intake"}';
 f.state.resource=async()=>{await held.promise;return Response.json({data:{id:uuid}});};
 const first=uploadRaw(f,header); await f.fetched;
 const second=await uploadRaw(f,header);
 expect(second.status).toBe(429);expect(second.headers.get('retry-after')).toBe('1');
 expect(second.headers.get('cache-control')).toContain('no-store');expect(f.state.contentReads).toBe(1);
 held.release();expect((await first).status).toBe(200);expect((await uploadRaw(f,header)).status).toBe(200);
});
test('cancelled upload body cancels reading and releases its slot without upstream', async () => {
 const f=harness(), reading=signal(), abort=new AbortController();let cancelled=false;
 const body=new ReadableStream({pull(){reading.release();},cancel(){cancelled=true;}});
 const pending=uploadRaw(f,'{"v":1,"kind":"intake"}',{},body,abort.signal);
 await reading.promise;abort.abort();
 expect((await pending).status).toBe(400);expect(cancelled).toBe(true);expect(f.state.contentReads).toBe(0);
 expect((await uploadRaw(f,'{"v":1,"kind":"intake"}')).status).toBe(200);
});

test('unauthenticated uploads stay 401 and cannot take or release an admitted slot', async () => {
 const f=harness(), header='{"v":1,"kind":"intake"}';
 f.state.authenticate=async()=>null;
 expect((await uploadRaw(f,header)).status).toBe(401);
 expect(f.state.meReads).toBe(0);expect(f.state.contentReads).toBe(0);
 f.state.authenticate=async()=>"editor";
 const held=signal();f.state.resource=async()=>{await held.promise;return Response.json({data:{id:uuid}});};
 const owner=uploadRaw(f,header);await f.fetched;
 f.state.authenticate=async()=>null;
 expect((await uploadRaw(f,header)).status).toBe(401);
 f.state.authenticate=async()=>"editor";
 expect((await uploadRaw(f,header)).status).toBe(429);
 expect((await uploadRaw(f,null)).status).toBe(422);
 expect((await uploadRaw(f,header)).status).toBe(429);
 expect(f.state.contentReads).toBe(1);
 held.release();expect((await owner).status).toBe(200);
 expect((await uploadRaw(f,header)).status).toBe(200);
});
test('pending unauthenticated lookup does not reserve upload admission', async () => {
 const f=harness(), held=signal(), entered=signal(), header='{"v":1,"kind":"intake"}';
 f.state.authenticate=async()=>{entered.release();await held.promise;return null;};
 const denied=uploadRaw(f,header);await entered.promise;
 f.state.authenticate=async()=>"editor";
 expect((await uploadRaw(f,header)).status).toBe(200);
 held.release();expect((await denied).status).toBe(401);
 expect((await uploadRaw(f,header)).status).toBe(200);
});
test('current authority denial cannot acquire or release another upload slot', async () => {
 const f=harness(), header='{"v":1,"kind":"intake"}', held=signal();
 f.state.resource=async()=>{await held.promise;return Response.json({data:{id:uuid}});};
 const owner=uploadRaw(f,header);await f.fetched;
 f.state.authorityStatus=401;
 expect((await uploadRaw(f,header)).status).toBe(401);
 f.state.authorityStatus=200;
 expect((await uploadRaw(f,header)).status).toBe(429);
 held.release();expect((await owner).status).toBe(200);
});
