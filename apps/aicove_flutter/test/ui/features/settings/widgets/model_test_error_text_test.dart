import 'package:aicove_flutter/src/ui/features/settings/widgets/model_test_sheet.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('strips nested exception prefixes and keeps the server reason', () {
    final error = Exception(
      '模型测试失败: Exception: TTS 请求失败: 401 - {"status":401,\n "message":"Invalid token"}',
    );
    expect(
      describeModelTestError(error),
      'TTS 请求失败: 401 - {"status":401, "message":"Invalid token"}',
    );
  });

  test('truncates very long reasons', () {
    final text = describeModelTestError(StateError('x' * 3000));
    expect(text.length, 2001);
    expect(text.endsWith('…'), isTrue);
  });

  test('falls back when the error has no text', () {
    expect(describeModelTestError(Exception('')), '未知错误');
  });

  test('redacts the tested key and common secret shapes', () {
    final text = describeModelTestError(
      Exception(
        'ClientException: failed, uri=https://x.example.com/v1?key=AIzaSecret '
        'Authorization: Bearer abc123 echoed fish-key-123',
      ),
      apiKey: 'fish-key-123',
    );
    expect(text, isNot(contains('AIzaSecret')));
    expect(text, isNot(contains('abc123')));
    expect(text, isNot(contains('fish-key-123')));
  });

  test('groups identical model errors while preserving first-seen order', () {
    final groups = groupModelTestErrors([
      (label: 'Alpha Model', error: 'HTTP 401: Invalid token'),
      (label: 'model-01', error: 'Connection timed out'),
      (label: 'model-02', error: 'HTTP 401: Invalid token'),
    ]);

    expect(groups, hasLength(2));
    expect(groups[0].labels, ['Alpha Model', 'model-02']);
    expect(groups[0].error, 'HTTP 401: Invalid token');
    expect(groups[1].labels, ['model-01']);
    expect(groups[1].error, 'Connection timed out');

    expect(
      formatModelTestErrorsForCopy(groups),
      'Alpha Model、model-02\nHTTP 401: Invalid token\n\n'
      'model-01\nConnection timed out',
    );
  });
}
