import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

void main() {
  test('inline levels take precedence while older routes filter the shared choices by ID', () {
    final caps = AgentSessionCapabilities.fromJson({
      'models': {
        'options': [
          {
            'id': 'new',
            'group': 'provider',
            'speedGroup': 'route',
            'speedLabel': 'Fast',
            'effortIds': ['low'],
            'efforts': [
              {'id': 'max', 'label': 'Max'},
            ],
          },
          {'id': 'old', 'effortIds': ['low']},
          {'id': 'fixed', 'effortIds': []},
          {'id': 'default'},
        ],
      },
      'effort': {
        'levels': [
          {'id': 'low'},
          {'id': 'high'},
        ],
      },
    });
    expect(caps.effortsFor('new').single.id, 'max');
    expect(caps.effortsFor('old').single.id, 'low');
    expect(caps.effortsFor('fixed'), isEmpty);
    expect(caps.effortsFor('default'), caps.efforts);
    final cached = AgentOption.fromJson(caps.models.first.toJson());
    expect((cached.group, cached.speedGroup, cached.speedLabel), ('provider', 'route', 'Fast'));
    expect(cached.efforts!.single.id, 'max');
    expect(cached.effortIds, ['low']);
  });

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
