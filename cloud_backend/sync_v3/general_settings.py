"""The General page is device-local, including historical sync documents."""
import json
from .contracts import canonical
from .setting_merge import media_references

LOCAL_GENERAL_SETTINGS = {  # Keep in sync with localGeneralSettings (Dart).
    'message_chunking_enabled', 'message_format_config',
    'stream_segment_delay_seconds', 'chat_display_style',
    'auto_scroll_on_send', 'auto_scroll_on_ai_reply', 'bubble_show_thinking',
    'allow_multi_message_send',
    'document_show_thinking', 'document_show_tool_calls',
    'text_scale_factor', 'ui_scale_factor',
    'image_preview_scale', 'windows_window_controls_side',
    'windows_close_behavior', 'chat_background_color',
    'global_background_color', 'global_wallpaper',
    'global_wallpaper_custom_image', 'global_wallpaper_mask',
    'global_wallpaper_customs', 'global_wallpaper_custom_id',
    'global_wallpaper_styles', 'is_dark_mode', 'use_system_theme',
    'hide_user_avatar', 'single_avatar_per_turn',
    'expand_audio_text', 'skip_vision_compat_dialog',
    'interface_skin', 'accent_color', 'dark_accent_color', 'glass_effect_enabled',
    'glass_blur_sigma', 'frosted_blur_sigma', 'glass_tint_fill',
    'frosted_tint_fill', 'use_liquid_glass', 'user_name', 'user_avatar',
}


def project_payload(kind, payload):
    if (kind != 'settings' or payload.get('storage') != 'preference'
            or payload.get('key') != 'aicove.ui_models.v1'):
        return payload
    value = payload.get('json_value')
    encoded = isinstance(value, str)
    if encoded:
        try:
            value = json.loads(value)
        except ValueError:
            return payload
    if not isinstance(value, dict) and 'json_value_media' not in payload:
        return payload
    result = dict(payload)
    if isinstance(value, dict):
        value = {k: v for k, v in value.items() if k not in LOCAL_GENERAL_SETTINGS}
        result['json_value'] = canonical(value) if encoded else value
    if 'setting_times' in result:
        result['setting_times'] = {k: v for k, v in result['setting_times'].items()
                                   if k not in LOCAL_GENERAL_SETTINGS}
    return result


def project_media_ids(kind, payload, media_ids):
    if (kind == 'settings' and payload.get('key') == 'aicove.ui_models.v1'
            and 'json_value_media' not in payload):
        return sorted(set(media_ids) & media_references(payload))
    # An externalized original can contain further media references.
    return media_ids


def public_document(document):
    if document is None:
        return None
    result = dict(document)
    result['payload'] = project_payload(result['kind'], result['payload'])
    if (result['kind'] == 'settings' and result['payload'].get('key') == 'aicove.ui_models.v1'):
        result['media_ids'] = project_media_ids(result['kind'], result['payload'], result.get('media_ids', []))
    if result['kind'] == '_conflicts':
        payload = dict(result['payload'])
        payload['incoming'] = public_document(payload['incoming'])
        payload['current'] = public_document(payload['current'])
        result['payload'] = payload
    return result
