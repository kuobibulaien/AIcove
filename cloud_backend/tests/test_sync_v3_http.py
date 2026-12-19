import hashlib
import os
import tempfile
import unittest
from datetime import timedelta
from pathlib import Path
from unittest.mock import patch

from cryptography.fernet import Fernet
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from auth import create_access_token, decode_token, get_password_hash, router as auth_router
from database import Base, get_db
from models import User
from sync_v3.api import router
from sync_v3.admin import router as admin_router
from sync_v3.contracts import MAX_DOCUMENT_BYTES


class SyncHttpTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.env = patch.dict(os.environ, {
            'SYNC_V3_ENCRYPTION_KEY': Fernet.generate_key().decode(),
            'SYNC_V3_BLOB_DIR': str(Path(self.temp.name) / 'blobs'),
        })
        self.env.start()
        self.engine = create_engine('sqlite:///' + str(Path(self.temp.name) / 'db'),
                                    connect_args={'check_same_thread': False})
        Base.metadata.create_all(self.engine)
        sessions = sessionmaker(self.engine, autoflush=False)
        with sessions.begin() as db:
            db.add_all([User(id=i, username=f'user{i}', password_hash='unused', is_admin=i == 2) for i in (1, 2)])
        self.sessions = sessions
        def database():
            with sessions() as db:
                yield db
        app = FastAPI()
        app.include_router(auth_router)
        app.include_router(router)
        app.include_router(admin_router)
        app.dependency_overrides[get_db] = database
        self.client = TestClient(app)
        self.headers = {'Authorization': 'Bearer ' + create_access_token({'sub': '1'})}
        self.other = {'Authorization': 'Bearer ' + create_access_token({'sub': '2'})}
        self.base = '/api/v1/sync/v3'
        self.epoch = self.client.get(self.base + '/status', headers=self.headers).json()['epoch']

    def tearDown(self):
        self.client.close()
        self.engine.dispose()
        self.env.stop()
        self.temp.cleanup()

    def post(self, mutations, **kwargs):
        return self.client.post(self.base + '/push', headers=self.headers, json={
            'epoch': self.epoch, 'device_id': 'phone', 'mutations': mutations, **kwargs})

    def test_two_devices_attachment_raw_message_and_snapshot_roundtrip(self):
        attachment = b'attachment data'
        digest = hashlib.sha256(attachment).hexdigest()
        response = self.client.put(self.base + '/blobs/' + digest, headers=self.headers, content=attachment)
        self.assertEqual(response.status_code, 200, response.text)
        raw = {'content': 'hello', 'raw_payload': '{"role":"assistant","tool_calls":[]}', 'created_at': 100}
        response = self.post([{'op_id': 'create', 'kind': 'messages', 'entity_id': 'm',
                              'base_version': 0, 'payload': raw, 'blob_ids': [digest]}])
        self.assertEqual(response.status_code, 200, response.text)
        pulled = self.client.get(self.base + '/pull', headers=self.headers, params={'epoch': self.epoch}).json()
        self.assertEqual(pulled['changes'][0]['payload'], raw)
        self.assertEqual(self.client.get(self.base + '/blobs/' + digest, headers=self.headers).content, attachment)
        saved = self.client.post(self.base + '/snapshots', headers=self.headers, json={'name': 'test'}).json()
        snapshot = self.client.get(self.base + '/snapshots/' + saved['snapshot_id'], headers=self.headers).json()
        self.assertEqual(snapshot['blob_ids'], [digest])
        notification = self.client.get(self.base + '/wait', headers=self.headers,
                                       params={'epoch': self.epoch, 'after': 0, 'timeout': 0}).json()
        self.assertEqual(notification['cursor'], 1)

    def test_persistent_login_works_without_refresh_and_disabled_account_is_rejected(self):
        with self.sessions.begin() as db:
            db.get(User, 1).password_hash = get_password_hash('fixture-password')
        with patch('auth.PERSISTENT_SESSION_USER_IDS', frozenset({1})):
            response = self.client.post('/api/v1/auth/login', json={
                'username': 'user1', 'password': 'fixture-password'})
            self.assertEqual(response.status_code, 200)
            token = response.json()['access_token']
            self.assertNotIn('exp', decode_token(token))
            headers = {'Authorization': 'Bearer ' + token}
            # A far-future decode does not require a renewal endpoint.
            with patch('jose.jwt.timegm', return_value=4102444800):
                self.assertEqual(self.client.get(self.base + '/status', headers=headers).status_code, 200)
            renewed = self.client.post('/api/v1/auth/refresh', headers=headers)
            self.assertEqual(renewed.status_code, 200)
            self.assertEqual(renewed.json()['access_token'], token)
        with self.sessions.begin() as db:
            db.get(User, 1).is_active = False
        self.assertEqual(self.client.get(self.base + '/status', headers=headers).status_code, 403)
        self.assertEqual(self.client.get('/api/v1/auth/me', headers=headers).status_code, 403)

    def test_refresh_renews_valid_token_and_rejects_expired_or_disabled(self):
        renewed = self.client.post('/api/v1/auth/refresh', headers=self.headers)
        self.assertEqual(renewed.status_code, 200, renewed.text)
        self.assertEqual(renewed.json()['user']['id'], 1)
        token = renewed.json()['access_token']
        self.assertEqual(self.client.get(self.base + '/status',
                                         headers={'Authorization': 'Bearer ' + token}).status_code, 200)
        expired = create_access_token({'sub': '1'}, timedelta(seconds=-1))
        self.assertEqual(self.client.post('/api/v1/auth/refresh',
                                          headers={'Authorization': 'Bearer ' + expired}).status_code, 401)
        self.assertIn(self.client.post('/api/v1/auth/refresh').status_code, (401, 403))
        with self.sessions.begin() as db:
            db.get(User, 1).is_active = False
        self.assertEqual(self.client.post('/api/v1/auth/refresh', headers=self.headers).status_code, 403)

    def test_missing_credentials_and_cross_account_files_and_snapshots(self):
        self.assertIn(self.client.get(self.base + '/status').status_code, (401, 403))
        digest = hashlib.sha256(b'private').hexdigest()
        self.client.put(self.base + '/blobs/' + digest, headers=self.headers, content=b'private')
        self.assertEqual(self.client.get(self.base + '/blobs/' + digest, headers=self.other).status_code, 404)
        saved = self.client.post(self.base + '/snapshots', headers=self.headers, json={'name': 'test'}).json()
        self.assertEqual(self.client.get(self.base + '/snapshots/' + saved['snapshot_id'], headers=self.other).status_code, 404)

    def test_corrupt_upload_not_published(self):
        digest = 'a' * 64
        self.assertEqual(self.client.put(self.base + '/blobs/' + digest, headers=self.headers, content=b'wrong').status_code, 422)
        self.assertEqual(self.client.get(self.base + '/blobs/' + digest, headers=self.headers).status_code, 404)
        self.assertEqual(list((Path(self.temp.name) / 'blobs' / '1').iterdir()), [])

    def test_unknown_contract_is_rejected_without_losing_fields(self):
        response = self.post([{'op_id': 'a', 'kind': 'messages', 'entity_id': 'm',
                              'base_version': 0, 'new_semantics': True}])
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(response.json()['results'][0]['status'], 'rejected')
        self.assertEqual(response.json()['results'][0]['code'], 'invalid_mutation')
        self.assertEqual(response.json()['cursor'], 0)
        self.assertEqual(self.post([], protocol_version=4).status_code, 422)
        self.assertEqual(self.client.get(self.base + '/pull', headers=self.headers,
                                         params={'epoch': self.epoch, 'limit': 1000}).status_code, 422)

    def test_mixed_push_returns_ordered_rejections_and_keeps_successful_receipts(self):
        message = {'op_id': 'first', 'kind': 'messages', 'entity_id': 'first',
                   'base_version': 0, 'payload': {'text': 'first version'}}
        setting = {'op_id': 'base-setting', 'kind': 'settings', 'entity_id': 'pref',
                   'base_version': 0, 'payload': {
                       'storage': 'preference', 'key': 'pref', 'json_value': {'key': 'old'},
                       'setting_times_version': 1, 'setting_times': {}}}
        self.assertEqual(self.post([message, setting]).status_code, 200)
        oversized = dict(message, op_id='too-large', entity_id='large',
                         payload={'text': '字' * (MAX_DOCUMENT_BYTES // 3 + 1)})
        invalid = dict(message, op_id='invalid', entity_id='invalid', payload_version=2,
                       payload={'text': 'private rejected payload'})
        invalid_row = dict(message, op_id='invalid-row', entity_id='invalid-row', payload={'row': 'not a row'})
        invalid_owner = dict(message, op_id='invalid-owner', kind='message_blocks',
                             payload={'row': {'message_id': ['not a message ID']}})
        invalid_times = dict(setting, op_id='invalid-times', payload={
            'storage': 'preference', 'key': 'aicove.ui_models.v1',
            'json_value': {'default_model': 'new'}, 'setting_times': []})
        applied = dict(message, op_id='accepted', entity_id='accepted')
        merged = dict(setting, op_id='merged', payload={
            **setting['payload'], 'json_value': {'key': 'new'},
            'setting_times': {'key': {'at_ms': 1, 'device_id': 'phone'}}})
        conflict = dict(message, op_id='conflicting', payload={'text': 'different version'})
        batch = [oversized, applied, invalid, merged, invalid_row, invalid_owner, invalid_times, conflict]
        response = self.post(batch)
        self.assertEqual(response.status_code, 200, response.text[:1000])
        result = response.json()
        self.assertEqual([(item['op_id'], item['status'], item.get('code')) for item in result['results']], [
            ('too-large', 'rejected', 'document_too_large'),
            ('accepted', 'applied', None),
            ('invalid', 'rejected', 'invalid_mutation'),
            ('merged', 'merged', None),
            ('invalid-row', 'rejected', 'invalid_mutation'),
            ('invalid-owner', 'rejected', 'invalid_mutation'),
            ('invalid-times', 'rejected', 'invalid_mutation'),
            ('conflicting', 'conflict', None),
        ])
        self.assertEqual(set(result['results'][0]), {'op_id', 'status', 'code', 'message'})
        self.assertNotIn('private rejected payload', response.text)
        self.assertEqual(result['cursor'], 5)
        self.assertEqual(self.post(batch).json(), result)
        changed = self.post([dict(invalid, payload_version=1)])
        self.assertEqual(changed.status_code, 409)
        self.assertEqual(changed.json()['detail']['code'], 'op_id_reused')
        pulled = self.client.get(self.base + '/pull', headers=self.headers, params={'epoch': self.epoch}).json()
        self.assertEqual([d['seq'] for d in pulled['changes']], [1, 2, 3, 4, 5])

    def test_invalid_push_envelope_or_unusable_op_id_keeps_batch_uncommitted(self):
        message = {'op_id': 'ok', 'kind': 'messages', 'entity_id': 'm', 'base_version': 0}
        for overrides in ({'protocol_version': 4}, {'protocol_version': 3.0}, {'device_id': ''},
                          {'device_id': 4}, {'epoch': 1}, {'extra': True}):
            with self.subTest(overrides=overrides):
                self.assertEqual(self.post([message], **overrides).status_code, 422)
        for invalid in ({}, [], [message] * 101):
            with self.subTest(length=len(invalid)):
                self.assertEqual(self.post(invalid).status_code, 422)
        for invalid in (None, {}, {'op_id': 1}, {'op_id': ''}, {'op_id': ' '}, {'op_id': 'x\x00y'},
                        {'op_id': 'x' * 101}):
            with self.subTest(item=invalid):
                self.assertEqual(self.post([message, invalid]).status_code, 422)
        stale = self.post([message], epoch='old')
        self.assertEqual(stale.status_code, 409)
        self.assertEqual(stale.json()['detail']['code'], 'epoch_mismatch')
        self.assertEqual(self.client.get(self.base + '/status', headers=self.headers).json()['cursor'], 0)

    def test_external_json_preserves_payloads_and_original_on_read(self):
        original = ('"' + '字' * (MAX_DOCUMENT_BYTES // 3 + 1) + '"').encode()
        digest = hashlib.sha256(original).hexdigest()
        blob_url = self.base + '/blobs/' + digest
        self.assertEqual(self.client.put(blob_url, headers=self.headers, content=original).status_code, 200)
        asset = {'op_id': 'asset', 'kind': 'media_assets', 'entity_id': digest,
                 'base_version': 0, 'blob_ids': [digest], 'payload': {
                     'media_id': digest, 'original_blob': digest, 'original_sha256': digest,
                     'original_required': True, 'mime_type': 'application/json',
                     'byte_length': len(original), 'created_at_ms': 1}}
        nested_id = 'a' * 64
        nested_asset = {'op_id': 'nested-asset', 'kind': 'media_assets', 'entity_id': nested_id,
                        'base_version': 0, 'payload': {'media_id': nested_id,
                        'mime_type': 'image/png', 'byte_length': 1, 'created_at_ms': 1}}
        fields = {'json_value_media': 'aicove-media://' + digest,
                  'json_value_bytes': len(original), 'json_value_sha256': digest}
        preset = {'op_id': 'preset', 'kind': 'plugin_presets', 'entity_id': 'preset',
                  'base_version': 0, 'media_ids': [digest], 'payload': {
                      'storage': 'file', 'name': 'preserved metadata', **fields}}
        metadata = dict(asset, op_id='metadata', blob_ids=[], payload={
            **asset['payload'], 'original_blob': None, 'original_sha256': None})
        self.assertEqual(self.post([metadata]).status_code, 200)
        pending = self.post([preset])
        self.assertEqual(pending.status_code, 409)
        self.assertEqual(pending.json()['detail']['code'], 'missing_media')
        for suffix, override in [('no-sha', {'original_sha256': None}),
                                 ('bad-mime', {'mime_type': 'text/plain'})]:
            wrong_asset = dict(asset, op_id=suffix, payload={**asset['payload'], **override})
            wrong_preset = dict(preset, op_id='preset-' + suffix)
            bad = self.post([wrong_asset, wrong_preset])
            self.assertEqual(bad.status_code, 200, bad.text)
            self.assertEqual(bad.json()['results'][1].get('code'), 'invalid_mutation')
        setting = {'op_id': 'setting', 'kind': 'settings', 'entity_id': 'preference',
                   'base_version': 0, 'media_ids': [digest, nested_id], 'payload': {
                       'storage': 'preference', 'key': 'aicove.ui_models.v1', 'client_schema': 18,
                       'setting_times_version': 1, 'setting_times': {
                           'default_model': {'at_ms': 1, 'device_id': 'phone'},
                           'user_name': {'at_ms': 1, 'device_id': 'phone'},
                       }, **fields}}
        bad_reference = dict(preset, op_id='bad-reference', entity_id='bad-reference', media_ids=[])
        bad_length = dict(preset, op_id='bad-length', entity_id='bad-length', payload={
            **preset['payload'], 'json_value_bytes': len(original) + 1})
        bad_identity = dict(preset, op_id='bad-identity', entity_id='bad-identity',
                            media_ids=[nested_id], payload={
                                **preset['payload'], 'json_value_media': 'aicove-media://' + nested_id})
        result = self.post([asset, nested_asset, preset, setting, bad_reference, bad_length, bad_identity])
        self.assertEqual(result.status_code, 200, result.text[:1000])
        self.assertEqual([item['status'] for item in result.json()['results']], [
            'applied', 'applied', 'applied', 'applied', 'rejected', 'rejected', 'rejected'])
        updated = self.post([dict(setting, op_id='new-clock', payload={**setting['payload'],
            'setting_times': {'default_model': {'at_ms': 2, 'device_id': 'phone'}}})])
        self.assertEqual(updated.status_code, 200, updated.text)
        merged = updated.json()['results'][0]
        self.assertEqual(merged['status'], 'merged')
        params = {'epoch': self.epoch, 'stage': 'head'}
        head = self.client.get(self.base + '/read', headers=self.headers, params=params).json()
        pull = self.client.get(self.base + '/pull', headers=self.headers, params=params).json()
        self.assertEqual({d['entity_id'] for d in head['dependencies']}, {digest, nested_id})
        for docs in (head['documents'], pull['changes'][-1:]):
            doc = next(d for d in docs if d['entity_id'] == 'preference')
            self.assertEqual(doc, merged['document'])
            self.assertEqual(doc['payload'], {**setting['payload'],
                'setting_times': {'default_model': {'at_ms': 2, 'device_id': 'phone'}}})
            self.assertEqual(set(doc['media_ids']), {digest, nested_id})
        self.assertEqual(next(d for d in head['documents'] if d['entity_id'] == 'preset')['payload'],
                         preset['payload'])
        self.assertEqual(self.client.get(blob_url, headers=self.headers).content, original)
        stale = self.post([dict(setting, op_id='older-inline', payload={
            'storage': 'preference', 'key': 'aicove.ui_models.v1', 'json_value': {'default_model': 'old'},
            'setting_times_version': 1, 'setting_times': {'default_model': {'at_ms': 1, 'device_id': 'phone'}}})])
        self.assertEqual(stale.status_code, 200, stale.text)
        self.assertEqual(stale.json()['results'][0]['status'], 'conflict')
        self.assertEqual(stale.json()['results'][0]['current'], merged['document'])

    def test_provisioned_account_login_token_can_access_sync(self):
        credentials = {'username': 'new-user', 'password': 'local-test-password'}
        with self.sessions.begin() as db:
            db.add(User(username=credentials['username'],
                        password_hash=get_password_hash(credentials['password'])))
        self.assertEqual(self.client.post('/api/v1/auth/register', json=credentials).status_code, 404)
        login = self.client.post('/api/v1/auth/login', json=credentials)
        self.assertEqual(login.status_code, 200, login.text)
        headers = {'Authorization': 'Bearer ' + login.json()['access_token']}
        result = self.client.get(self.base + '/status', headers=headers)
        self.assertEqual(result.status_code, 200, result.text)

    def test_admin_reads_v3_counts_and_disabled_account_tokens_stop_working(self):
        self.post([{'op_id': 'create', 'kind': 'messages', 'entity_id': 'm',
                    'base_version': 0, 'payload': {}}])
        response = self.client.get('/api/v1/admin/users', headers=self.other)
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(response.json()['users'][0]['sync_counts']['messages'], 1)
        self.assertEqual(self.client.delete('/api/v1/admin/users/1', headers=self.other).status_code, 404)
        response = self.client.put('/api/v1/admin/users/1/active', headers=self.other, json={'is_active': False})
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(self.client.get(self.base + '/status', headers=self.headers).status_code, 403)
