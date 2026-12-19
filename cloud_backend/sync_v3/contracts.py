"""Wire contract v3. Revisions order changes; timestamps describe user history."""
import json
import re
from typing import Any, Literal

from pydantic import BaseModel, ConfigDict, Field, SkipValidation, field_validator, model_validator
from pydantic_core import PydanticCustomError

KINDS = {
    'conversations', 'messages', 'message_blocks', 'message_projection_mappings',
    'providers', 'memories', 'summarization_records', 'memory_tombstones',
    'diaries', 'topic_handoffs', 'settings', 'plugin_presets', 'contact_memory',
    'media_assets', 'context_summaries', 'memory_items', 'memory_progress',
}
PROTOCOL_VERSION = 3
PAYLOAD_VERSION = 1
MAX_DOCUMENT_BYTES = 4 * 1024 * 1024
MEDIA_URI_PREFIX = 'aicove-media://'
MEDIA_URI_PATTERN = MEDIA_URI_PREFIX + r'[0-9a-f]{64}'
JSON_VALUE_MEDIA_FIELDS = {'json_value_media', 'json_value_bytes', 'json_value_sha256'}
MESSAGE_CHILD_OWNER_KEYS = {'message_blocks': 'message_id', 'message_projection_mappings': 'raw_message_id'}
DOCUMENT_OWNER_KEYS = {
    **MESSAGE_CHILD_OWNER_KEYS, 'messages': 'conversation_id',
    'context_summaries': 'owner_id', 'memory_items': 'owner_id', 'memory_progress': 'owner_id',
}


def safe_op_id(value):
    return (isinstance(value, str) and 1 <= len(value) <= 100 and bool(value.strip())
            and not re.search(r'[\x00-\x1f\x7f-\x9f\ud800-\udfff]', value))


class Contract(BaseModel):
    model_config = ConfigDict(extra='forbid', strict=True)


class MediaLocation(Contract):
    device_id: str = Field(min_length=1, max_length=100)
    path: str = Field(min_length=1, max_length=4096)


class MediaAsset(Contract):
    media_version: Literal[1] = 1
    media_id: str = Field(pattern=r'^[0-9a-f]{64}$')
    mime_type: str = Field(min_length=1, max_length=100)
    byte_length: int = Field(ge=0)
    created_at_ms: int = Field(ge=0)
    original_required: bool = False
    last_chat_at_ms: int = Field(default=0, ge=0)
    width: int | None = Field(default=None, gt=0)
    height: int | None = Field(default=None, gt=0)
    thumbnail_blob: str | None = Field(default=None, pattern=r'^[0-9a-f]{64}$')
    original_blob: str | None = Field(default=None, pattern=r'^[0-9a-f]{64}$')
    original_sha256: str | None = Field(default=None, pattern=r'^[0-9a-f]{64}$')
    locations: list[MediaLocation] = Field(default_factory=list, max_length=100)


class Mutation(Contract):
    op_id: str = Field(min_length=1, max_length=100)
    kind: str
    entity_id: str = Field(min_length=1, max_length=200)
    base_version: int = Field(ge=0)
    action: Literal['put', 'delete'] = 'put'
    payload_version: Literal[1] = 1
    payload: dict[str, Any] = Field(default_factory=dict)
    blob_ids: list[str] = Field(default_factory=list, max_length=500)
    media_ids: list[str] = Field(default_factory=list, max_length=500)

    @field_validator('kind')
    @classmethod
    def known_kind(cls, value):
        if value not in KINDS:
            raise ValueError('unsupported entity kind')
        return value

    @field_validator('payload')
    @classmethod
    def bounded_payload(cls, value):
        if len(canonical(value).encode()) > MAX_DOCUMENT_BYTES:
            raise PydanticCustomError('document_too_large', 'document too large')
        if value.get('row') and not isinstance(value['row'], dict):
            raise ValueError('document row must be an object')
        if 'setting_times_version' in value or 'setting_times' in value:
            version = value.get('setting_times_version')
            if type(version) is not int or version != 1:
                raise ValueError('unsupported setting times version')
            times = value.get('setting_times')
            if not isinstance(times, dict) or len(times) > 1000:
                raise ValueError('invalid setting times')
            for key, stamp in times.items():
                if (not isinstance(key, str) or not 1 <= len(key) <= 200
                        or not isinstance(stamp, dict) or set(stamp) != {'at_ms', 'device_id'}
                        or type(stamp['at_ms']) is not int or not 0 <= stamp['at_ms'] <= 253402300799999
                        or not isinstance(stamp['device_id'], str) or len(stamp['device_id']) > 100):
                    raise ValueError('invalid setting edit stamp')
        return value

    @model_validator(mode='after')
    def document_owner(self):
        owner_key = DOCUMENT_OWNER_KEYS.get(self.kind)
        owner = (self.payload.get('row') or {}).get(owner_key) if owner_key else None
        if owner is not None and (not isinstance(owner, str) or '\x00' in owner):
            raise ValueError('invalid document row owner')
        return self

    @field_validator('blob_ids', 'media_ids')
    @classmethod
    def valid_blobs(cls, value):
        if len(set(value)) != len(value):
            raise ValueError('duplicate blob reference')
        for item in value:
            if len(item) != 64 or any(c not in '0123456789abcdef' for c in item):
                raise ValueError('invalid blob digest')
        return value

    @model_validator(mode='after')
    def media_contract(self):
        if self.kind == 'media_assets' and self.action == 'put':
            media = MediaAsset(**self.payload)
            if media.media_id != self.entity_id:
                raise ValueError('media identity differs from entity ID')
            if media.original_sha256 and media.original_blob and media.original_blob != media.original_sha256:
                raise ValueError('original blob does not match its content digest')
            expected = {b for b in (media.original_blob, media.thumbnail_blob) if b}
            if set(self.blob_ids) != expected or self.media_ids:
                raise ValueError('media blob references do not match metadata')
        return self

    @model_validator(mode='after')
    def external_json_contract(self):
        if not JSON_VALUE_MEDIA_FIELDS.intersection(self.payload):
            return self
        uri = self.payload.get('json_value_media')
        length = self.payload.get('json_value_bytes')
        digest = self.payload.get('json_value_sha256')
        if (self.kind not in {'settings', 'plugin_presets'} or 'json_value' in self.payload
                or not isinstance(digest, str) or digest not in self.media_ids
                or uri != MEDIA_URI_PREFIX + digest or type(length) is not int or length <= 0):
            raise ValueError('invalid external JSON reference')
        return self


class BlobInventory(Contract):
    digests: list[str] = Field(max_length=512)

    @field_validator('digests')
    @classmethod
    def valid_digests(cls, value):
        return Mutation.valid_blobs(value)


class Push(Contract):
    protocol_version: Literal[3] = 3
    epoch: str
    device_id: str = Field(min_length=1, max_length=100)
    # Individual mutation fields are validated by the engine so a valid op_id
    # can receive a rejection without blocking the rest of the batch.
    mutations: list[SkipValidation[Mutation]] = Field(min_length=1, max_length=100)


class SnapshotCreate(Contract):
    name: str = Field(min_length=1, max_length=100)


class Restore(Contract):
    op_id: str = Field(min_length=1, max_length=100)
    device_id: str = Field(min_length=1, max_length=100)
    epoch: str
    expected_cursor: int = Field(ge=0)


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False, allow_nan=False)
