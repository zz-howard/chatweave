import 'dart:convert';
import 'dart:io';

import 'package:chatweave_core/chatweave_core.dart';
import 'package:test/test.dart';

void main() {
  for (final type in builtinTypes) {
    test('runtime_${type}_rejects_wrong_field_type', () {
      final b = object(jsonDecode(
          File('../../../fixtures/conformance/blocks/$type-valid.json')
              .readAsStringSync()));
      final data = {...object(b['data'])};
      final key = switch (type) {
        'markdown' => 'text',
        'metric' => 'label',
        'metric_group' => 'metrics',
        'dataset' => 'rows',
        'time_series' => 'series',
        'comparison' => 'subjects',
        'breakdown' => 'parts',
        'category_series' => 'points',
        'diagram' => 'steps',
        'diff' => 'hunks',
        'status' => 'state',
        'choice' => 'options',
        'confirmation' => 'action',
        'form_intent' => 'fields',
        _ => throw StateError(type),
      };
      data[key] = true;
      expect(() => validateBlock({...b, 'data': data}),
          throwsA(isA<ProtocolError>()));
    });
  }
  test('metric delta direction agrees with value', () {
    for (final (direction, value, valid) in [
      ('up', 1, true),
      ('up', 0, false),
      ('up', -1, false),
      ('down', -1, true),
      ('down', 0, false),
      ('down', 1, false),
      ('flat', 0, true),
      ('flat', 1, false),
      ('flat', -1, false),
    ]) {
      final metric = {
        'label': 'Latency',
        'value': 240,
        'previous': {'value': 320},
        'delta': {'value': value, 'direction': direction},
      };
      for (final (type, data) in [
        ('metric', metric),
        (
          'metric_group',
          {
            'metrics': [metric]
          }
        ),
      ]) {
        void check() => validateBlock({
              'id': 'metric',
              'type': type,
              'schemaVersion': 1,
              'data': data,
              'fallbackText': 'Latency',
            });
        if (valid) {
          check();
        } else {
          final error = isA<ProtocolError>()
              .having((e) => e.code, 'code', 'metric_delta_direction');
          expect(check, throwsA(error));
        }
      }
    }
  });
  test('diff row limit is shared across hunks', () {
    final hunks = [
      for (var i = 0; i < 50; i++)
        {
          'oldStart': 0,
          'newStart': 1,
          'rows': [
            for (var j = 0; j < 10; j++) {'op': 'add', 'new': ''}
          ],
        }
    ];
    final rows = hunks.first['rows'] as List<Map<String, String>>;
    rows.first['new'] = List.filled(2000, 'a').join();
    void check() => validateBlock({
          'id': 'diff',
          'type': 'diff',
          'schemaVersion': 1,
          'data': {'path': 'src/config.js', 'hunks': hunks},
          'fallbackText': 'Config changes',
        });
    check();
    rows.add({'op': 'add', 'new': ''});
    final error =
        isA<ProtocolError>().having((e) => e.code, 'code', 'diff_row_count');
    expect(check, throwsA(error));
  });
  test('producer fold rejects fields that consumers preserve', () {
    final metric = {
      'id': 'metric',
      'type': 'metric',
      'schemaVersion': 1,
      'fallbackText': 'Latency 240 ms, previous 320 ms',
      'data': {
        'label': 'Latency',
        'value': 240,
        'unit': 'ms',
        'previous': {'value': 320},
      },
    };
    final diff = {
      'id': 'diff',
      'type': 'diff',
      'schemaVersion': 1,
      'fallbackText': 'Config changes',
      'data': {
        'path': 'config.js',
        'hunks': [
          {
            'oldStart': 0,
            'newStart': 1,
            'rows': [
              {'op': 'add', 'new': ''}
            ],
          }
        ],
      },
    };
    final invalidMetric = {
      ...metric,
      'data': {
        ...object(metric['data']),
        'previous': {'value': 320, 'unit': 's'},
      },
    };
    final invalidDiff = {
      ...diff,
      'data': {
        ...object(diff['data']),
        'action': {'type': 'patch.apply'},
      },
    };
    for (final (valid, invalid) in [
      (metric, invalidMetric),
      (diff, invalidDiff),
    ]) {
      Message checkpoint(Json block) => Message.fromJson({
            'id': 'm',
            'status': 'complete',
            'rev': 1,
            'blocks': [block],
          });
      final validMessage = checkpoint(valid);
      FoldState(strictBlocks: true).restore(validMessage, 1);
      final invalidMessage = checkpoint(invalid);
      final consumer = FoldState()..restore(invalidMessage, 1);
      final retained = consumer.message.blocks.single;
      validateBlock(retained.json);
      expect(retained.json, invalid);
      expect(() => FoldState(strictBlocks: true).restore(invalidMessage, 1),
          throwsA(isA<ProtocolError>()));
      validateBlock(retained.json);
      final strict = FoldState(strictBlocks: true);
      StreamEvent event(int seq, String type, Json fields) =>
          StreamEvent.fromJson({
            'protocolVersion': '0.1',
            'type': type,
            'messageId': 'm',
            'seq': seq,
            ...fields,
          });
      strict.apply(event(1, 'message.start', {
        'message': {
          'id': 'm',
          'role': 'assistant',
          'createdAt': '2026-12-20T00:00:00Z',
        },
      }));
      strict.apply(event(2, 'block.start', {
        'blockId': valid['id'],
        'blockType': valid['type'],
        'schemaVersion': 1,
        'index': 0,
      }));
      expect(
          () => strict.apply(event(3, 'block.data', {
                'blockId': valid['id'],
                'data': invalid['data'],
                'fallbackText': invalid['fallbackText'],
              })),
          throwsA(isA<ProtocolError>()));
      expect(strict.lastSeq, 2);
      strict.apply(event(3, 'block.data', {
        'blockId': valid['id'],
        'data': valid['data'],
        'fallbackText': valid['fallbackText'],
      }));
      expect(strict.lastSeq, 3);
    }
  });
  test('runtime_interaction_state_rejects_cross_type_answer', () {
    final b = object(jsonDecode(
        File('../../../fixtures/conformance/blocks/choice-valid.json')
            .readAsStringSync()));
    final data = {
      ...object(b['data']),
      'state': {
        'status': 'resolved',
        'outcome': 'confirm',
        'resolvedAt': '2026-10-26T09:31:00Z',
      }
    };
    expect(() => validateBlock({...b, 'data': data}),
        throwsA(isA<ProtocolError>()));
  });
  test('consumer_restore_sync_snapshot_and_patch_preserve_bad_block', () {
    final good = {
      'id': 'good',
      'type': 'markdown',
      'schemaVersion': 1,
      'data': {'text': '天气晴朗'},
    };
    for (final badData in <Object?>[
      true,
      {'label': true},
      null
    ]) {
      final bad = {
        'id': 'bad',
        'type': 'metric',
        'schemaVersion': 1,
        'fallbackText': '天气暂不可用',
        'data': badData,
      };
      final message = Message.fromJson({
        'id': 'm',
        'status': 'complete',
        'rev': 1,
        'blocks': [good, bad],
      });
      final restored = FoldState()..restore(message, 1);
      expect(restored.message.blocks.last.json, bad);
      expect(() => FoldState(strictBlocks: true)..restore(message, 1),
          throwsA(isA<ProtocolError>()));
      final store = BlockStore()
        ..apply(SyncMessage(Message.fromJson({
          ...message.json,
          'status': 'streaming',
          'rev': 0,
          'lastSeq': 1,
        })))
        ..apply(SyncMessage(message));
      store.apply(ApplyStream(StreamEvent.fromJson({
        'type': 'message.snapshot',
        'messageId': 'm',
        'seq': 1,
        'message': message.json,
      })));
      store.apply(const ActionPatch('m', 'bad', 2, {
        'data': {'value': false},
      }));
      final next = store.snapshot.messages['m']!;
      expect(next.rev, 2);
      expect(next.blocks.first.json, good);
      expect(next.blocks.last['fallbackText'], '天气暂不可用');
      expect(() => validateBlock(next.blocks.last.json),
          throwsA(isA<ProtocolError>()));
    }
  });
  test('diagnostics_export_excludes_payload_and_errors', () {
    final store = BlockStore();
    store.recordDiagnostic('actions', 'm/b', {
      'phase': 'confirming',
      'actionId': 'intent',
      'payload': {'secret': 'private'},
      'error': 'private',
    });
    final export = jsonEncode(store.inspect());
    expect(export, contains('intent'));
    expect(export, isNot(contains('private')));
    expect(export, isNot(contains('payload')));
  });
}
