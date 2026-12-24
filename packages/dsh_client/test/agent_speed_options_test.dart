import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

void main() {
  test('speed metadata keeps opaque ids and supported effort choices', () {
    final options = AgentSessionCapabilities.fromJson({
      'models': {
        'current': 'route2',
        'options': [
          {'id': 'route1', 'label': 'Example', 'speedGroup': 'base', 'speedLabel': 'Standard'},
          {
            'id': 'route2',
            'label': 'Example · Fast',
            'speedGroup': 'base',
            'speedLabel': 'Fast',
            'effortIds': ['low', 'high'],
          },
          {'id': 'legacy', 'label': 'Legacy'},
          {'id': 'other', 'speedGroup': 'missing-label', 'effortIds': []},
        ],
      },
    });
    expect(options.model, 'route2');
    expect(options.models.map((o) => o.speedGroup), ['base', 'base', null, null]);
    expect(options.models[1].speedLabel, 'Fast');
    expect(options.models[1].effortIds, ['low', 'high']);
    expect(options.models[2].effortIds, isNull);
    expect(options.models[3].effortIds, isEmpty);
  });
}
