"""FAQ scope hierarchy (migration 0103) through HTTP and guarded SQL on the disposable cluster.

A standard question is owned by one level and, at business level, one business. Tabs list
only what that level owns, descendants inherit an applicable answer, and crawled macro
questions are offered once at their owner with near-duplicates folded.
"""
import json
from uuid import uuid4

import asyncpg
import pytest

from test_permission_baseline import disposable_operator
from test_permission_content import call
from test_permission_foundations import permission_accounts, h  # noqa: F401  (fixture)
from test_project_content_core import run, runtime
from test_content_workspace import setup_project
from test_faq_intake import app as operator_call

SUB_BUSINESS = ('solar', 'senx', 'ngernsod_jaidee')
PREFIX = {'solar': 'solar_', 'senx': 'senx_', 'ngernsod_jaidee': 'ngernsod_'}
WORKSPACE = '/v1/admin/content/workspace'


async def scoped_world(ids):
    """Two phases of one synthetic group under brand A and an unrelated project under brand B."""
    projects = await setup_project(ids['editor'], count=3)
    db = await disposable_operator()
    await db.set_type_codec('jsonb', schema='pg_catalog', encoder=json.dumps, decoder=json.loads)
    try:
        digest = uuid4().hex * 2
        group = 'FSH' + uuid4().hex[:10]
        await db.execute("insert into staging.intake_batches(manifest_sha256,manifest,datasets) values($1,'{}','{}')", digest)
        await db.execute('insert into staging.dw_project_groups(project_group_id,source_record,manifest_sha256) values($1,$2,$3)',
                         group, {'project_group_name': 'Synthetic FAQ scope group'}, digest)
        for project in projects[:2]:
            await db.execute("insert into staging.dw_projects(rem_project_id,source_record,source_snapshot_at,source_fingerprint,provenance) values($1,$2,now(),$3,'{}')",
                             project['rem_project_id'], {'project_id': project['rem_project_id'], 'rem_project_group_id': group}, digest)
        brands = [await db.fetchval('select public_brand_id from hub.brands where id=$1', project['brand_id']) for project in projects]
    finally:
        await db.close()
    first, second, other = projects
    return {'group': group, 'first': first, 'other': other, 'phase': first['rem_project_id'], 'brand': brands[0], 'other_brand': brands[2]}


def propose(client, key, level, template, owner=None, **extra):
    changes = {'topic': 'design', 'default_level': level, 'question_template': {'th': template}, 'answer_kind': 'text', **extra}
    if owner is not None:
        changes['owner_scope_id'] = owner
    response = client.put(f'/v1/admin/faq/questions/{key}', json={'expected_revision': 0, 'changes': changes}, headers=h('editor'))
    assert response.status_code == 200, response.text
    approved = client.post(f'/v1/admin/faq/questions/{key}/approve', json={'expected_revision': 1, 'decision': 'approved'}, headers=h('publisher'))
    assert approved.status_code == 200, approved.text
    return approved.json()['data']


def answer(client, key, level, ref, text, phases=()):
    response = client.post('/v1/admin/faq', headers=h('editor'), json={'expected_revision': 0, 'changes': {
        'question_key': key, 'scope_type': level, 'scope_id': ref, 'question': {'th': 'Synthetic scoped question'},
        'short_answer': {'th': text}, 'answer_kind': 'text', 'applies_to_project_ids': list(phases)}})
    assert response.status_code == 200, response.text
    return response.json()['data']


def page(client, level, ref, phase=None, query=None):
    params = {key: value for key, value in (('phase', phase), ('q', query)) if value}
    response = client.get(f'{WORKSPACE}/{level}/{ref}/faq', params=params, headers=h('viewer'))
    assert response.status_code == 200, response.text
    return response.json()['data']


def keys(data):
    return {row['question_key'] for row in data['items']}


def row_of(data, key):
    return next(row for row in data['items'] if row['question_key'] == key)


def unmatched(data):
    return [cluster['label']['th'] for cluster in data['unmatched_clusters']]


def test_sub_business_questions_stay_on_their_own_tab_and_owners_are_validated(permission_accounts):
    client, ids = permission_accounts

    async def check():
        world = await scoped_world(ids)
        tag = uuid4().hex[:10]
        owned = {code: propose(client, PREFIX[code] + tag, 'business', f'Synthetic {code} question {tag}', owner=code)['question_key']
                 for code in SUB_BUSINESS}
        corporate = propose(client, 'corp_' + tag, 'corporate', f'Synthetic corporate policy {tag}')['question_key']
        project = propose(client, 'proj_' + tag, 'project', '{project} synthetic location ' + tag)['question_key']
        group = propose(client, 'grp_' + tag, 'project_group', '{project} synthetic shared entrance ' + tag)['question_key']
        assert set(owned.values()) == {PREFIX[code] + tag for code in SUB_BUSINESS}
        assert keys(page(client, 'project_group', world['group'], query=tag)) == {group}
        assert keys(page(client, 'brand', world['brand'], query=tag)) == set()
        assert keys(page(client, 'brand', world['other_brand'], query=tag)) == set()
        assert keys(page(client, 'project', world['first']['public_project_id'], world['phase'], tag)) == {project}
        assert not keys(page(client, 'business', 'residential', query=tag)) & set(owned.values())
        for code in SUB_BUSINESS:
            assert keys(page(client, 'business', code, query=tag)) == {owned[code]}
        # Corporate lists only corporate questions; no project-specific question is dumped there.
        assert keys(page(client, 'corporate', 'sena', query=tag)) == {corporate}
        assert keys(page(client, 'programme', 'LIVNEX', query=tag)) == set()

        # The owner is a scope of the question's own level; omitting it later keeps it.
        for key, changes in [('bad_corp_' + tag, {'default_level': 'corporate', 'owner_scope_id': 'solar'}),
                             ('bad_owner_' + tag, {'default_level': 'business', 'owner_scope_id': 'invented'})]:
            refused = client.put(f'/v1/admin/faq/questions/{key}', headers=h('editor'), json={'expected_revision': 0, 'changes': {
                'topic': 'design', 'question_template': {'th': 'Synthetic'}, 'answer_kind': 'text', **changes}})
            assert refused.status_code == 422, refused.text
        bank = client.get('/v1/admin/faq/questions', headers=h('viewer')).json()['data']
        assert {row['id'] for row in bank['scope_owners']['businesses']} == {'residential', *SUB_BUSINESS}
        senx = next(row for row in bank['items'] if row['question_key'] == owned['senx'])
        assert senx['owner_scope_id'] == 'senx' and senx['default_level'] == 'business'
        edited = client.put(f"/v1/admin/faq/questions/{senx['question_key']}", headers=h('editor'), json={'expected_revision': senx['revision'], 'changes': {
            'topic': 'design', 'default_level': 'business', 'question_template': {'th': 'Synthetic senx question edited'}, 'answer_kind': 'text'}})
        assert edited.status_code == 200 and edited.json()['data']['owner_scope_id'] == 'senx'
    run(check())


def test_answer_written_at_the_owning_level_is_inherited_and_never_duplicated(permission_accounts):
    client, ids = permission_accounts

    async def check():
        world = await scoped_world(ids)
        tag = uuid4().hex[:10]
        corporate = propose(client, 'corp_' + tag, 'corporate', f'Synthetic credit policy {tag}', show_on_project_pages=True)['question_key']
        solar = propose(client, 'solar_' + tag, 'business', f'Synthetic solar savings {tag}', owner='solar')['question_key']
        saved = answer(client, corporate, 'corporate', 'sena', 'SENA reviews every credit case')
        answer(client, solar, 'business', 'solar', 'Solar panels lower the monthly bill')

        assert row_of(page(client, 'corporate', 'sena', query=tag), corporate)['display_state'] == 'own'
        for level, ref, phase in [('project_group', world['group'], None), ('brand', world['brand'], None),
                                  ('project', world['first']['public_project_id'], world['phase'])]:
            data = page(client, level, ref, phase, tag)
            inherited = row_of(data, corporate)
            assert inherited['own_level'] is False and inherited['own_answer'] is None
            assert inherited['effective_answer']['id'] == saved['id']
            assert inherited['effective_answer']['source']['scope_type'] == 'corporate'
            assert solar not in keys(data)
        assert not keys(page(client, 'business', 'residential', query=tag)) & {solar}
        assert not keys(page(client, 'business', 'senx', query=tag)) & {solar}
        solar_row = row_of(page(client, 'business', 'solar', query=tag), solar)
        assert solar_row['own_level'] is True and solar_row['display_state'] == 'own'

        # A project override wins only on that phase; the other project keeps inheriting.
        override = answer(client, corporate, 'project', world['phase'], 'This phase reviews credit on site', [world['phase']])
        row = row_of(page(client, 'project', world['first']['public_project_id'], world['phase'], tag), corporate)
        assert row['own_level'] is True and row['own_answer']['id'] == override['id']
        assert row['effective_answer']['source']['scope_type'] == 'project'
        other = row_of(page(client, 'project', world['other']['public_project_id'], world['other']['rem_project_id'], tag), corporate)
        assert other['own_level'] is False and other['effective_answer']['source']['scope_type'] == 'corporate'
    run(check())


def test_macro_clusters_are_offered_once_at_their_owner_with_duplicates_folded(permission_accounts):
    client, ids = permission_accounts

    async def check():
        world = await scoped_world(ids)
        tag = uuid4().hex[:12]
        db = await runtime()
        await db.set_type_codec('jsonb', schema='pg_catalog', encoder=json.dumps, decoder=json.loads)
        operator = await disposable_operator()
        await operator.set_type_codec('jsonb', schema='pg_catalog', encoder=json.dumps, decoder=json.loads)
        scope = operator.transaction()
        await scope.start()
        try:
            digest = uuid4().hex * 2
            await operator.execute("insert into staging.knowledge_batches(manifest_sha256,manifest) values($1,'{}')", digest)
            candidates = {}
            for name, rem in [('a', world['phase']), ('b', world['other']['rem_project_id']), ('c', None), ('d', None), ('e', world['phase'])]:
                candidates[name] = await operator.fetchval("""insert into staging.knowledge_candidates
                    (batch_sha256,source_key,kind,project_ids,topic,source_ref,evidence) values($1,$2,'faq',$3,'design','synthetic',
                    $4) returning id""", digest, f'{tag}:{name}', [rem] if rem else [],
                    {'question': 'Synthetic ' + name, 'short_answer': {'th': 'Synthetic answer'}})
            clusters = []
            for sort, (template, member, rem, level) in enumerate([
                ('livnex คืออะไร', 'c', None, 'corporate'),
                ('+ livnex คืออะไร', 'a', world['phase'], 'project'),
                ('โปรแกรม เช่าออม livnex คืออะไร', 'b', world['other']['rem_project_id'], 'project'),
                ('ติดบูโรกู้ได้ไหม', 'd', None, 'corporate'),
                ('ค่าส่วนกลางเท่าไหร่', 'e', world['phase'], 'brand'),
            ], 1):
                clusters.append(await operator.fetchval("""insert into staging.faq_clusters(cluster_key,generation_sha256,algorithm,sort_key,
                    template,member_candidate_ids,variants,answer_groups,project_ids,suggested_level,suggested_kind,suggestion_basis)
                    values($1,$2,'synthetic',$3,$4,$5::uuid[],$6,'[]',$7,$8,'text','heuristic') returning id""",
                    uuid4().hex * 2, digest, sort, template, [candidates[member]],
                    [{'candidate_id': str(candidates[member]), 'question': template}], [rem] if rem else [], level))
            report = json.loads(await operator.fetchval('select staging.faq_clusters_classify(false)::text'))
            assert report['superseded_rows'] == 2
            assert {level: report['after'][level] for level in ('programme', 'corporate', 'project')} == {'programme': 1, 'corporate': 1, 'project': 1}
            # Evidence lineage is intact: every member still points at its candidate and cluster.
            assert await operator.fetchval("""select count(*)=5 from staging.faq_clusters c cross join lateral unnest(c.member_candidate_ids) m
                join staging.knowledge_candidates k on k.id=m where c.algorithm='synthetic'""")
            canonical, duplicate, other_duplicate = clusters[:3]

            # The fixture lives in this operator transaction, so the guarded commands run on the
            # same connection under the application role (HTTP reads use other connections).
            async def faq_page(level, ref, phase=None):
                return await operator_call(operator, ids['viewer'], 'select hub.workspace_faq($1,$2,$3,$4,$5,$6,$7)',
                                           level, ref, phase, '', None, 100, 'th')

            # Project tabs no longer carry the duplicated LivNex question; the owner tab offers it once.
            project_page = await faq_page('project', world['first']['public_project_id'], world['phase'])
            assert [label for label in unmatched(project_page) if 'livnex' in label] == []
            assert unmatched(await faq_page('programme', 'LIVNEX')) == ['livnex คืออะไร']
            assert unmatched(await faq_page('corporate', 'sena')) == ['ติดบูโรกู้ได้ไหม']
            assert unmatched(await faq_page('brand', world['brand'])) == []
            assert unmatched(project_page) == ['ค่าส่วนกลางเท่าไหร่']
            # The intake list hides the folded duplicates; the detail points at the remaining cluster.
            listing = await operator_call(operator, ids['viewer'], "select hub.faq_intake_clusters('{\"level\":\"programme\"}',0,100)")
            assert [item['template'] for item in listing['items']] == ['livnex คืออะไร'] and listing['items'][0]['scope_ref'] == 'LIVNEX'
            detail = await operator_call(operator, ids['viewer'], 'select hub.faq_intake_cluster($1)', duplicate)
            assert detail['superseded_by'] == str(canonical) and detail['superseded_by_sort_key'] == 1 and detail['superseded_by_template'] == 'livnex คืออะไร'
            other_detail = await operator_call(operator, ids['viewer'], 'select hub.faq_intake_cluster($1)', other_duplicate)
            assert other_detail['superseded_by'] == str(canonical)
            with pytest.raises(asyncpg.CheckViolationError, match='merged into another cluster'):
                await operator_call(operator, ids['editor'], "select hub.decide_faq_cluster($1,$2,'reject',$3)", duplicate, detail['revision'], {'note': 'late duplicate'})
            # A classified cluster resolves to its owner tab, never back to the project it was crawled from.
            resolved = await operator_call(operator, ids['viewer'], 'select hub.workspace_resolve(null,$1,null)', canonical)
            assert (resolved['level'], resolved['id'], resolved['item']) == ('programme', 'LIVNEX', str(canonical))
            resolved = await operator_call(operator, ids['viewer'], 'select hub.workspace_resolve(null,$1,$2)', clusters[4], world['phase'])
            assert (resolved['level'], resolved['id']) == ('project', world['first']['public_project_id'])
            # Operators classify; the application role never can.
            with pytest.raises(asyncpg.InsufficientPrivilegeError):
                await call(db, ids['admin'], 'select staging.faq_clusters_classify(true)')
        finally:
            await scope.rollback()
            await operator.close()
            await db.close()
    run(check())
