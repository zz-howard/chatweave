import 'model.dart';
import 'wire_check.dart';

const builtinTypes = {
  'markdown',
  'metric',
  'metric_group',
  'dataset',
  'time_series',
  'comparison',
  'breakdown',
  'category_series',
  'diagram',
  'diff',
  'status',
  'choice',
  'confirmation',
  'form_intent'
};

/// Consumer checks preserve unknown fields and let unknown block types degrade.
final _blockChecks = Expando<Object>();
final _strictBlockChecks = Expando<Object>();
final _validBlockRevision = Object();

/// Immutable block JSON identity is its local revision. Both successes and
/// failures are cached; changing any block content produces a new revision.
void validateBlock(Json b,
    {Limits limits = const Limits(), bool strict = false}) {
  if (!identical(limits, const Limits())) {
    _validateBlock(b, limits: limits, strict: strict);
    return;
  }
  b = object(freeze(b));
  final checks = strict ? _strictBlockChecks : _blockChecks;
  final cached = checks[b];
  if (identical(cached, _validBlockRevision)) return;
  if (cached != null) throw cached;
  try {
    _validateBlock(b, limits: limits, strict: strict);
    checks[b] = _validBlockRevision;
  } catch (error) {
    checks[b] = error;
    rethrow;
  }
}

void checkConsumerBlocks(Message message, {Limits limits = const Limits()}) {
  for (final block in message.blocks) {
    try {
      validateBlock(block.json, limits: limits);
    } catch (_) {/* Block-local fallback. */}
  }
}

void _validateBlock(Json b, {required Limits limits, required bool strict}) {
  limits.checkBlock(b);
  if (strict && !WireCheck().accepts(b, 'content-block.schema.json')) {
    throw const ProtocolError('validation_failed');
  }
  if (b['id'] is! String ||
      b['type'] is! String ||
      b['schemaVersion'] is! int) {
    throw const ProtocolError('validation_failed');
  }
  if ((b['status'] == 'pending' || b['status'] == 'error') &&
      !b.containsKey('data')) return;
  if (b['data'] is! Map<Object?, Object?>)
    throw const ProtocolError('validation_failed');
  final data = object(b['data']);
  final required = switch (b['type']) {
    'markdown' => ['text'],
    'metric' => ['label', 'value'],
    'metric_group' => ['metrics'],
    'dataset' => ['columns', 'rows'],
    'time_series' => ['series', 'xType'],
    'comparison' => ['subjects', 'attributes', 'values'],
    'breakdown' => ['parts'],
    'category_series' => ['points'],
    'diagram' => ['steps'],
    'diff' => ['path', 'hunks'],
    'status' => ['label', 'state'],
    'choice' => ['prompt', 'options', 'action'],
    'confirmation' => ['title', 'action'],
    'form_intent' => ['fields', 'action'],
    _ => <String>[],
  };
  if (required.any((k) => !data.containsKey(k))) {
    throw const ProtocolError('validation_failed');
  }
  final definition = switch (b['type']) {
    'metric_group' => 'metricGroupData',
    'time_series' => 'timeSeriesData',
    'category_series' => 'categorySeriesData',
    'form_intent' => 'formIntentData',
    _ => '${b['type']}Data',
  };
  if (!strict &&
      builtinTypes.contains(b['type']) &&
      b['schemaVersion'] == 1 &&
      !WireCheck(consumer: true)
          .accepts(data, 'content-block.schema.json#/\$defs/$definition')) {
    throw const ProtocolError('validation_failed');
  }
  if (b['schemaVersion'] == 1) {
    switch (b['type']) {
      case 'metric':
        _validateMetric(data);
      case 'metric_group':
        for (final metric in objects(data['metrics'])) {
          _validateMetric(metric);
        }
      case 'diff':
        var rows = 0;
        for (final hunk in objects(data['hunks'])) {
          rows += objects(hunk['rows']).length;
          if (rows > 500) throw const ProtocolError('diff_row_count');
        }
      case 'diagram':
        _validateDiagram(data);
    }
  }
  if (object(b['metadata'] ?? <String, Object?>{})['provenance'] == 'adapter' &&
      b['type'] != 'markdown') throw const ProtocolError('invalid_provenance');
}

void _validateMetric(Json data) {
  if (data['delta'] == null) return;
  final delta = object(data['delta']);
  final value = delta['value'] as num;
  final consistent = switch (delta['direction']) {
    'up' => value > 0,
    'down' => value < 0,
    'flat' => value == 0,
    _ => true,
  };
  if (!consistent) throw const ProtocolError('metric_delta_direction');
}

void _validateDiagram(Json data) {
  final steps = objects(data['steps']);
  final positions = <String, int>{};
  for (var i = 0; i < steps.length; i++) {
    final id = steps[i]['id'] as String?;
    if (id == null) continue;
    if (positions.containsKey(id)) {
      throw const ProtocolError('duplicate_diagram_step_id');
    }
    positions[id] = i;
  }
  final grouped = <int>{};
  for (final group in objects(data['groups'])) {
    final from = positions[group['from']];
    final to = positions[group['to']];
    if (from == null || to == null) {
      throw const ProtocolError('invalid_diagram_group_endpoint');
    }
    if (from > to) {
      throw const ProtocolError('invalid_diagram_group_order');
    }
    for (var i = from; i <= to; i++) {
      if (!grouped.add(i)) {
        throw const ProtocolError('overlapping_diagram_groups');
      }
    }
  }
}

void validateMessage(Json m,
    {Limits limits = const Limits(),
    bool legacySteps = false,
    bool strictBlocks = false}) {
  limits.checkMessage(m);
  final blocks = objects(m['blocks']);
  final ids = <Object?>{};
  for (final b in blocks) {
    if (!ids.add(b['id'])) throw const ProtocolError('duplicate_block_id');
    validateBlock(b, limits: limits, strict: strictBlocks);
  }
  if (legacySteps) return;
  final steps = objects(m['steps']);
  final seen = <Object?, (Json, int)>{};
  for (final step in steps) {
    if (seen.containsKey(step['id']))
      throw const ProtocolError('duplicate_step_id');
    final parent = step['parentStepId'];
    var depth = 1;
    if (parent != null) {
      final previous = seen[parent];
      if (previous == null || previous.$1['kind'] != 'delegate') {
        throw const ProtocolError('invalid_parent');
      }
      depth = previous.$2 + 1;
      if (const ['running', 'awaiting_user'].contains(step['state']) &&
          previous.$1['state'] != 'running')
        throw const ProtocolError('invalid_parent');
    }
    if (depth > 3) throw const ProtocolError('step_depth');
    if (step['blockId'] != null && !ids.contains(step['blockId'])) {
      throw const ProtocolError('invalid_block_reference');
    }
    seen[step['id']] = (step, depth);
  }
  if (m['status'] == 'paused') {
    final interrupt = object(m['interrupt']);
    final step = seen[interrupt['stepId']]?.$1;
    final block =
        blocks.where((b) => b['id'] == interrupt['blockId']).firstOrNull;
    if (step == null ||
        step['state'] != 'awaiting_user' ||
        step['blockId'] != interrupt['blockId'] ||
        block == null ||
        !const ['choice', 'confirmation', 'form_intent']
            .contains(block['type']) ||
        (object(object(block['data'])['state'] ?? <String, Object?>{})[
                    'status'] ??
                'open') !=
            'open') {
      throw const ProtocolError('invalid_interrupt');
    }
    final allowed = <Object?>{step['id']};
    var current = step;
    while (current['parentStepId'] != null) {
      current = seen[current['parentStepId']]!.$1;
      allowed.add(current['id']);
    }
    if (steps
        .any((s) => s['state'] == 'running' && !allowed.contains(s['id']))) {
      throw const ProtocolError('pause_other_step');
    }
  }
}
