"""Real HTTP/SQL authorization, a local provider double, and no saved drafts."""
import asyncio
from types import SimpleNamespace

import pytest

from sena_hub_api.content_translation import DEFAULT_MODEL, EnglishDraft
from test_permission_baseline import disposable_operator
from test_permission_content import set_bit
from test_permission_foundations import h, permission_accounts


PATH = '/v1/admin/content/translate-inline'
SOURCE = 'ข้อมูลส่วนตัว ศัพท์อนุมัติ ศัพท์อนุมัติ ศัพท์ร่าง {project} 22.5'


@pytest.fixture
def glossary():
    async def prepare():
        db = await disposable_operator()
        try:
            await db.execute("""insert into hub.translation_glossary(term_key,term,status) values
                ('test.inline.approved','{"th":"ศัพท์อนุมัติ","en":"Approved brand"}','active'),
                ('test.inline.proposed','{"th":"ศัพท์ร่าง","en":"Unapproved brand"}','proposed')""")
        finally:
            await db.close()

    async def cleanup():
        db = await disposable_operator()
        try:
            await db.execute("delete from hub.translation_glossary where term_key in ('test.inline.approved','test.inline.proposed')")
        finally:
            await db.close()

    asyncio.run(prepare())
    try:
        yield
    finally:
        asyncio.run(cleanup())


def test_inline_projects_editor_uses_approved_terms_and_protected_values(permission_accounts, glossary, monkeypatch, caplog):
    client, actors = permission_accounts
    asyncio.run(set_bit(actors['viewer'], 'knowledge', can_view=False))
    asyncio.run(set_bit(actors['viewer'], 'projects', can_edit=True, can_view=True))
    # The input belongs to an unsaved form. Only the supplied Thai is sent, and
    # approved glossary replacements/slots/numbers stay on our side of the provider.
    calls = []

    class FakeClient:
        def __init__(self, **options):
            assert options == {'api_key': 'synthetic-dedicated-key', 'base_url': 'https://api.openai.com/v1',
                               'max_retries': 0, 'timeout': 25}
            self.responses = self

        async def parse(self, **options):
            assert options['model'] == 'test-translation-model' and options['store'] is False
            assert options['text_format'] is EnglishDraft
            masked = options['input'][1]['content']
            assert 'ศัพท์ร่าง' in masked and 'ศัพท์อนุมัติ' not in masked
            assert '{project}' not in masked and '22.5' not in masked
            assert 'private-field-key' not in str(options)
            calls.append('translate')
            return SimpleNamespace(status='completed', output_parsed=EnglishDraft(
                english=masked.replace('ข้อมูลส่วนตัว', 'Private copy').replace('ศัพท์ร่าง', 'Draft term')))

        async def close(self):
            calls.append('closed')

    monkeypatch.setenv('HUB_TRANSLATION_OPENAI_API_KEY', 'synthetic-dedicated-key')
    monkeypatch.setenv('OPENAI_API_KEY', 'synthetic-fallback-key')
    monkeypatch.setenv('HUB_TRANSLATION_MODEL', 'test-translation-model')
    monkeypatch.setattr('openai.AsyncOpenAI', FakeClient)

    async def saved_counts():
        db = await disposable_operator()
        try:
            return tuple(await db.fetchrow("""select (select count(*) from hub.content_translations),
                (select count(*) from hub.translation_jobs)"""))
        finally:
            await db.close()

    before = asyncio.run(saved_counts())
    response = client.post(PATH, headers=h('viewer'), json={'text_th': SOURCE, 'field_key': 'private-field-key'})
    assert response.status_code == 200
    assert response.json()['data'] == {'english': 'Private copy Approved brand Approved brand Draft term {project} 22.5',
                                       'glossary_applied': 2, 'model': 'test-translation-model'}
    assert asyncio.run(saved_counts()) == before
    assert calls == ['translate', 'closed']
    for private in (SOURCE, 'private-field-key', 'synthetic-dedicated-key', 'synthetic-fallback-key'):
        assert private not in caplog.text


def test_inline_validation_permissions_and_missing_provider(permission_accounts, monkeypatch, caplog):
    client, _ = permission_accounts
    monkeypatch.delenv('HUB_TRANSLATION_OPENAI_API_KEY', raising=False)
    monkeypatch.delenv('OPENAI_API_KEY', raising=False)
    monkeypatch.setattr('openai.AsyncOpenAI', lambda **options: pytest.fail('A denied/invalid request reached the provider'))
    assert client.post(PATH, json={'text_th': SOURCE}).status_code == 401
    for role in ('viewer', 'agency', 'service_consumer', 'pending'):
        assert client.post(PATH, headers=h(role), json={'text_th': SOURCE}).status_code == 403
    for body in ({}, {'text_th': ''}, {'text_th': ' \t\n'}, {'text_th': 'ก' * 12001},
                 {'text_th': SOURCE, 'max_length': 0}, {'text_th': SOURCE, 'max_length': 12001},
                 {'text_th': SOURCE, 'max_length': True}, {'text_th': SOURCE, 'private-extra-key': True}):
        response = client.post(PATH, headers=h('editor'), json=body)
        assert response.status_code == 422 and response.json()['error']['code'] == 'validation_error'
        assert SOURCE not in response.text and 'private-extra-key' not in response.text
    response = client.post(PATH, headers=h('editor'), json={'text_th': 'ก' * 12000, 'max_length': 12000})
    assert response.status_code == 503 and 'กรอกภาษาอังกฤษ' in response.json()['error']['message']
    assert SOURCE not in caplog.text


def test_inline_fallback_key_default_model_and_sanitized_provider_failures(permission_accounts, monkeypatch, caplog):
    client, _ = permission_accounts
    monkeypatch.delenv('HUB_TRANSLATION_OPENAI_API_KEY', raising=False)
    monkeypatch.delenv('HUB_TRANSLATION_MODEL', raising=False)
    monkeypatch.setenv('OPENAI_API_KEY', 'synthetic-fallback-key')
    outputs = iter(['English', 'Dropped protected tokens', 'An oversized result', None])

    class FakeClient:
        def __init__(self, **options):
            assert options['api_key'] == 'synthetic-fallback-key'
            assert options['max_retries'] == 0 and options['timeout'] == 25
            self.responses = self

        async def parse(self, **options):
            assert options['model'] == DEFAULT_MODEL
            output = next(outputs)
            if output is None:
                raise RuntimeError('private-provider-diagnostics')
            return SimpleNamespace(status='completed', output_parsed=EnglishDraft(english=output))

        async def close(self):
            pass

    monkeypatch.setattr('openai.AsyncOpenAI', FakeClient)
    assert client.post(PATH, headers=h('editor'), json={'text_th': 'ข้อความ'}).json()['data'] == {
        'english': 'English', 'model': DEFAULT_MODEL, 'glossary_applied': 0}
    for body in ({'text_th': SOURCE}, {'text_th': 'ข้อความ', 'max_length': 3}, {'text_th': SOURCE}):
        response = client.post(PATH, headers=h('editor'), json=body)
        assert response.status_code == 502 and response.json()['error']['code'] == 'translation_failed'
        for private in (SOURCE, 'synthetic-fallback-key', 'private-provider-diagnostics'):
            assert private not in response.text and private not in caplog.text
