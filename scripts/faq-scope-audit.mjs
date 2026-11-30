// FAQ scope audit: before/after counts by level for the crawled FAQ clusters, and how
// many near-duplicate clusters the scope-hierarchy classification (migration 0103) folds.
//
// Default mode replays a read-only knowledge snapshot (candidates grouped by cluster)
// inside a private disposable PostgreSQL that never touches the working database:
//   node scripts/faq-scope-audit.mjs --snapshot .local/faq-team-20261126/snapshot.json [--levels live-levels.csv]
// `--levels` is an optional CSV (sort_key,suggested_level) exported read-only from the
// live cluster table; without it the replay approximates the pre-fix heuristic.
// `--database <name>` audits an existing local working database read-only (dry run only;
// the migration must already be applied).
// Reports: artifacts/exports/SENA-FAQ-scope-audit-<date>.{json,md,csv}.
import { createHash } from 'node:crypto';
import { mkdir, mkdtemp, readdir, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import pg from 'pg';
import EmbeddedPostgres from 'embedded-postgres';
import { applyLocalMigrations } from './local-migrations.mjs';
import { initialiseDisposableDb } from './initialise-disposable-db.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const args = process.argv.slice(2);
const value = flag => { const index = args.indexOf(flag); return index >= 0 ? args[index + 1] : undefined; };
const LEVELS = ['corporate', 'business', 'programme', 'brand', 'project_group', 'project', 'unit_type'];
const PORT = 55438;
const PUNCT = /[\?？!！"“”'‘’.,:;()\[\]]+/g;
const POLITE = /(?:\s*(?:ครับ|ค่ะ|คะ|นะคะ|นะครับ|นะ|จ้า|คับ))+$/;
const normalize = text => String(text ?? '').normalize('NFC').toLowerCase().replace(/\s+/g, ' ').trim();
const template = text => normalize(text).replace(PUNCT, ' ').replace(/\s+/g, ' ').replace(POLITE, '').trim();
const sha = value => createHash('sha256').update(value).digest('hex');
const tally = rows => Object.fromEntries(LEVELS.map(level => [level, rows.filter(row => row.suggested_level === level).length]));
const sortOf = (report, id) => report.rows.find(other => other.id === id)?.sort_key ?? '';

async function readLevels(file) {
  if (!file) return new Map();
  return new Map((await readFile(file, 'utf8')).split(/\r?\n/).slice(1).filter(Boolean).map(line => { const [key, level] = line.split(','); return [Number(key), level.trim()]; }));
}

// RFC 4180 reader for the Business Sheet exports (quoted fields may contain commas).
function csv(text) {
  const rows = [];
  let row = [], cell = '', quoted = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (quoted) { if (c === '"') { if (text[i + 1] === '"') { cell += '"'; i++; } else quoted = false; } else cell += c; }
    else if (c === '"') quoted = true;
    else if (c === ',') { row.push(cell); cell = ''; }
    else if (c === '\n' || c === '\r') { if (c === '\r' && text[i + 1] === '\n') i++; row.push(cell); if (row.some(value => value !== '')) rows.push(row); row = []; cell = ''; }
    else cell += c;
  }
  if (cell !== '' || row.length) { row.push(cell); if (row.some(value => value !== '')) rows.push(row); }
  return rows;
}
const sheetDirectory = async explicit => {
  if (explicit) return explicit;
  const base = path.join(root, '.local/business-sheet-intake');
  const entries = await readdir(base).catch(() => []);
  return entries.sort().at(-1) ? path.join(base, entries.sort().at(-1)) : undefined;
};

// Project -> brand and project -> group from the Business Sheet, so the replay can
// reproduce the old volume heuristic and let the brand and project-group rules run.
async function loadBusinessSheet(db, directory) {
  if (!directory) return { brandOf: () => undefined, groupOf: () => undefined };
  const projects = csv(await readFile(path.join(directory, 'Project.csv'), 'utf8'));
  const header = projects.shift();
  const column = name => header.findIndex(field => field.trim() === name);
  const idColumn = column('Project ID'), brandColumn = column('Brand');
  const groups = csv(await readFile(path.join(directory, 'ProjectGroupMaster.csv'), 'utf8'));
  const groupHeader = groups.shift();
  const groupIdColumn = groupHeader.findIndex(field => field.trim() === 'ProjectGroupID'), membersColumn = groupHeader.findIndex(field => field.trim() === 'ProjectID_Set');
  const brandOf = new Map(), groupOf = new Map(), brands = new Map();
  for (const row of projects) {
    const id = (row[idColumn] ?? '').trim(), brand = (row[brandColumn] ?? '').trim();
    if (!id) continue;
    if (brand) { brands.set(brand, 'sheet_' + brand.toLowerCase().replace(/[^a-z0-9]+/g, '_')); brandOf.set(id, brands.get(brand)); }
  }
  for (const row of groups) for (const member of (row[membersColumn] ?? '').split(/[|,;\s]+/).filter(Boolean)) groupOf.set(member, (row[groupIdColumn] ?? '').trim());
  const digest = sha('faq-scope-audit-sheet:' + directory);
  await db.query("insert into staging.intake_batches(manifest_sha256,manifest,datasets) values($1,'{}','{}') on conflict do nothing", [digest]);
  for (const [name, remBrandId] of brands) {
    await db.query(`insert into staging.rem_brands(rem_brand_id,brand_name_rem,source_updated_at,source_fingerprint) values($1,$2,now(),repeat('a',64)) on conflict do nothing`, [remBrandId, name]);
    await db.query("insert into hub.brands(rem_brand_id,public_name) values($1,$2) on conflict do nothing", [remBrandId, { th: name }]);
  }
  const brandByName = new Map([...brands].map(([name, id]) => [id, name]));
  for (const [id, remBrandId] of brandOf) {
    await db.query(`insert into staging.rem_projects(rem_project_id,project_name_rem,rem_brand_id,source_updated_at,source_fingerprint)
      values($1,$2,$3,now(),repeat('a',64)) on conflict do nothing`, [id, id, remBrandId]);
  }
  const groupIds = [...new Set(groupOf.values())];
  for (const id of groupOf.keys()) {
    await db.query(`insert into staging.rem_projects(rem_project_id,project_name_rem,source_updated_at,source_fingerprint)
      values($1,$1,now(),repeat('a',64)) on conflict do nothing`, [id]);
  }
  for (const groupId of groupIds) {
    await db.query("insert into staging.dw_project_groups(project_group_id,source_record,manifest_sha256) values($1,'{}',$2) on conflict do nothing", [groupId, digest]);
  }
  for (const [id, groupId] of groupOf) {
    await db.query(`insert into staging.dw_projects(rem_project_id,source_record,source_snapshot_at,source_fingerprint,provenance)
      values($1,$2,now(),repeat('a',64),'{}') on conflict do nothing`, [id, { project_id: id, rem_project_group_id: groupId }]);
  }
  return { brandOf: id => brandOf.get(id), groupOf: id => groupOf.get(id), brands: brands.size, groups: groupIds.length };
}

async function loadClusters(db, snapshot, file, levels, sheet) {
  const groups = new Map();
  for (const candidate of snapshot.candidates) {
    if (!candidate.question_group) continue;
    if (!groups.has(candidate.question_group)) groups.set(candidate.question_group, []);
    groups.get(candidate.question_group).push(candidate);
  }
  const fallback = sha('faq-scope-audit-snapshot');
  const batchFor = url => url ? sha('faq-scope-audit:' + url) : fallback;
  const purpose = JSON.stringify({ purpose: 'faq scope audit replay', source: path.basename(file) });
  for (const digest of new Set([fallback, ...snapshot.candidates.map(candidate => batchFor(candidate.source_url))])) {
    await db.query('insert into staging.knowledge_batches(manifest_sha256,manifest) values($1,$2) on conflict do nothing', [digest, purpose]);
  }
  for (const candidate of snapshot.candidates) {
    await db.query(`insert into staging.knowledge_candidates(id,batch_sha256,source_key,kind,project_ids,topic,source_url,source_ref,evidence,holds)
      values($1,$2,$3,'faq',$4,$5,$6,$7,$8,$9) on conflict (id) do nothing`,
    [candidate.record_id, batchFor(candidate.source_url), `audit:${candidate.record_id}`, candidate.project_ids ?? [], candidate.topic ?? 'design',
      candidate.source_url, candidate.source_ref, JSON.stringify({ canonical_question: candidate.question, short_answer: candidate.answer,
        alt_questions: candidate.variants ?? {}, source_kind: candidate.source_kind }), candidate.holds ?? []]);
  }
  let approximate = 0;
  await db.query('begin');
  for (const [key, members] of [...groups.entries()].sort((a, b) => a[0] - b[0])) {
    const counts = new Map();
    for (const member of members) { const text = template(member.question?.th); counts.set(text, (counts.get(text) ?? 0) + 1); }
    const representative = [...counts.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))[0][0];
    const projectIds = [...new Set(members.flatMap(member => member.project_ids ?? []))].sort();
    const brandIds = [...new Set(projectIds.map(id => sheet.brandOf(id)).filter(Boolean))].sort();
    // The old volume heuristic: one answer shared across brands suggested corporate, across
    // projects of one brand suggested brand, otherwise project (answers grouped by exact text).
    const answers = new Map();
    for (const member of members) {
      const answer = normalize(member.answer?.th);
      if (!answers.has(answer)) answers.set(answer, { projects: new Set(), brands: new Set() });
      for (const id of member.project_ids ?? []) { answers.get(answer).projects.add(id); if (sheet.brandOf(id)) answers.get(answer).brands.add(sheet.brandOf(id)); }
    }
    const heuristic = [...answers.values()].some(group => group.brands.size > 1) ? 'corporate' : [...answers.values()].some(group => group.projects.size > 1) ? 'brand' : 'project';
    const level = levels.get(Number(key)) ?? heuristic;
    if (!levels.has(Number(key))) approximate++;
    await db.query(`insert into staging.faq_clusters(cluster_key,generation_sha256,algorithm,sort_key,template,member_candidate_ids,variants,answer_groups,
      project_ids,brand_ids,suggested_level,suggested_kind,suggestion_basis)
      values($1,$2,'snapshot-replay',$3,$4,$5::uuid[],$6,'[]',$7,$8,$9,'text','heuristic')`,
    [sha('audit:' + key), fallback, Number(key), representative, members.map(member => member.record_id),
      JSON.stringify(members.map(member => ({ candidate_id: member.record_id, question: member.question?.th, alt_questions: [], source_url: member.source_url,
        source_ref: member.source_ref, source_kind: member.source_kind, project_ids: member.project_ids ?? [], programme_ids: [], holds: member.holds ?? [] }))),
      projectIds, brandIds, level]);
  }
  await db.query('commit');
  return { clusters: groups.size, limitation: 'Snapshot replay: cluster templates are the most common normalized member question and answer groups use exact text'
    + (approximate ? `; ${approximate} pre-fix levels are reproduced from the old volume heuristic` : '')
    + (sheet.brands ? `; brand links (${sheet.brands} brands) and DW groups (${sheet.groups}) come from the Business Sheet export` : '; brand links and DW group membership are absent, so brand-owned and project-group rules stay inert')
    + '. Run with --database against the live cluster table for exact counts.' };
}

// Own private PostgreSQL under .local/test-runs; removed when the audit ends.
async function replaySnapshot(file, levelsFile) {
  const snapshot = JSON.parse(await readFile(file, 'utf8'));
  const levels = await readLevels(levelsFile);
  const base = path.join(root, '.local/test-runs');
  await mkdir(base, { recursive: true });
  const directory = await mkdtemp(path.join(base, 'faq-scope-audit-'));
  const dataDirectory = path.join(directory, 'postgres');
  const config = JSON.parse(await readFile(path.join(root, '.local/development.json'), 'utf8'));
  const server = new EmbeddedPostgres({ databaseDir: dataDirectory, user: 'postgres', password: config.adminPassword, port: PORT, persistent: true,
    authMethod: 'scram-sha-256', initdbFlags: ['--encoding=UTF8', '--locale=C'], postgresFlags: ['-h', '127.0.0.1'], onLog: () => {}, onError: () => {} });
  let db, started = false;
  const dispose = async () => {
    await db?.end().catch(() => {});
    if (started) await server.stop().catch(() => {});
    const actual = await realpath(directory).catch(() => null);
    if (actual && actual.startsWith(await realpath(base) + path.sep)) await rm(actual, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }).catch(() => {});
  };
  try {
    await initialiseDisposableDb(dataDirectory, config.adminPassword);
    await server.start();
    started = true;
    const bootstrap = server.getPgClient('postgres', '127.0.0.1');
    await bootstrap.connect();
    await bootstrap.query('CREATE DATABASE sena_hub_local');
    await bootstrap.end();
    db = new pg.Client({ host: '127.0.0.1', port: PORT, database: 'sena_hub_local', user: 'postgres', password: config.adminPassword });
    await db.connect();
    await db.query("select set_config('app.actor_id','00000000-0000-0000-0000-000000000001',false)");
    await applyLocalMigrations(db);
    const sheet = await loadBusinessSheet(db, await sheetDirectory(value('--business-sheet')));
    const loaded = await loadClusters(db, snapshot, file, levels, sheet);
    return { db, dispose, ...loaded, source: `snapshot ${path.basename(file)}: ${snapshot.candidates.length} candidates in ${loaded.clusters} clusters, captured ${snapshot.tally?.timestamp ?? 'unknown'}` };
  } catch (error) {
    await dispose();
    throw error;
  }
}

async function audit(db) {
  const before = (await db.query('select sort_key, template, suggested_level from staging.faq_clusters order by sort_key')).rows;
  await db.query('begin');
  const plan = JSON.parse((await db.query('select staging.faq_clusters_classify(true)::text report')).rows[0].report);
  await db.query('rollback');
  return { before, plan };
}

function render(report, meta) {
  const total = key => LEVELS.reduce((n, level) => n + (report[key][level] ?? 0), 0);
  const folded = report.superseded_total ?? report.superseded_now ?? 0;
  return [
    '# SENA FAQ scope audit', '', `Source: ${meta.source}`, `Generated: ${new Date().toISOString()}`, '',
    'Crawled FAQ clusters by suggested level, before and after the scope-hierarchy classification (migration 0103, dry run).', '',
    '| Level | Before | After |', '|---|---:|---:|',
    ...LEVELS.filter(level => report.before[level] || report.after[level]).map(level => `| ${level} | ${report.before[level] ?? 0} | ${report.after[level] ?? 0} |`),
    `| **Clusters offered to editors** | **${total('before')}** | **${total('after')}** |`, '',
    `Near-duplicate clusters folded: **${folded}** into ${report.macro_groups} canonical macro topics.`, '',
    '## Moves', '', '| From > To | Clusters |', '|---|---:|',
    ...Object.entries(report.moved).sort().map(([move, count]) => `| ${move.replace('>', ' > ')} | ${count} |`), '',
    '## Canonical owner topics (answer once here)', '', '| Topic | Clusters filed |', '|---|---:|',
    ...Object.entries(report.reasons).filter(([reason]) => reason.includes(':')).sort().map(([reason, count]) => `| ${reason} | ${count} |`), '',
    '## Per-cluster plan', '', '| # | Template | Before | After | Owner | Topic | Folded into # |', '|---:|---|---|---|---|---|---:|',
    ...(report.rows ?? []).map(row => `| ${row.sort_key} | ${String(row.template).replace(/\|/g, '\\|')} | ${row.from} | ${row.to} | ${row.scope_ref ?? ''} | ${row.macro_key ?? row.reason} | ${row.superseded_by ? sortOf(report, row.superseded_by) : ''} |`), '',
    `> ${meta.limitation}`, '',
  ].join('\n');
}

async function main() {
  const database = value('--database');
  let replay;
  let db, meta, dispose = () => {};
  if (database) {
    const config = JSON.parse(await readFile(path.join(root, '.local/development.json'), 'utf8'));
    db = new pg.Client({ host: '127.0.0.1', port: 55432, database, user: 'postgres', password: config.adminPassword });
    await db.connect();
    await db.query('set default_transaction_read_only = on');
    meta = { source: `local working database ${database} (read-only dry run)`, limitation: 'Live cluster table: exact levels, brand links and DW group membership.' };
  } else {
    replay = await replaySnapshot(value('--snapshot') ?? path.join(root, '.local/faq-team-20261126/snapshot.json'), value('--levels'));
    db = replay.db;
    dispose = replay.dispose;
    meta = replay;
  }
  try {
    const { before, plan } = await audit(db);
    const report = { ...plan, before: tally(before) };
    const stamp = new Date().toISOString().slice(0, 10);
    const out = path.join(root, 'artifacts/exports');
    await mkdir(out, { recursive: true });
    const base = path.join(out, `SENA-FAQ-scope-audit-${stamp}`);
    await writeFile(base + '.json', JSON.stringify({ meta: { source: meta.source, limitation: meta.limitation }, report }, null, 2));
    await writeFile(base + '.md', render(report, meta));
    const cell = value => `"${String(value ?? '').replace(/"/g, '""')}"`;
    await writeFile(base + '.csv', ['sort_key,template,from,to,scope_ref,macro_key,reason,folded_into',
      ...(report.rows ?? []).map(row => [row.sort_key, row.template, row.from, row.to, row.scope_ref, row.macro_key, row.reason, row.superseded_by ? sortOf(report, row.superseded_by) : ''].map(cell).join(','))].join('\n'));
    console.log(JSON.stringify({ source: meta.source, before: report.before, after: report.after, moved: report.moved,
      superseded: report.superseded_total ?? report.superseded_now, macro_groups: report.macro_groups, exports: `artifacts/exports/SENA-FAQ-scope-audit-${stamp}.{json,md,csv}` }, null, 2));
  } finally {
    await dispose();
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => { console.error(error.message); process.exitCode = 1; });
}
