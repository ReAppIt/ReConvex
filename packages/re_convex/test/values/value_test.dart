import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:re_convex/src/browser/sync/protocol.dart';
import 'package:re_convex/src/values/compare.dart';
import 'package:re_convex/src/values/value.dart';
import 'package:re_convex/src/vendor/long.dart';

const int _minInt64 = -0x8000000000000000;

// `double.nan`'s sign bit depends on the platform, so build NaNs from bits.
double _nan({required bool negative}) =>
    (ByteData(8)
          ..setUint64(0, negative ? 0xFFF8000000000000 : 0x7FF8000000000000))
        .getFloat64(0);

Matcher _throwsMessage(Pattern pattern) => throwsA(
  isA<ArgumentError>().having(
    (e) => e.message as String,
    'message',
    pattern is String ? contains(pattern) : matches(pattern),
  ),
);

void main() {
  group('convexToJson', () {
    test('serializes objects', () {
      expect(convexToJson({'property': 'value'}), {'property': 'value'});
    });

    test('serializes objects with BigInt values', () {
      expect(convexToJson({'property': 5151996}), {
        'property': {r'$integer': '/JxOAAAAAAA='},
      });
    });

    test('throws an error on class instances', () {
      expect(
        () => convexToJson(DateTime.utc(1970)),
        _throwsMessage(RegExp('DateTime.*is not a supported Convex type')),
      );
    });

    test('throws an error on class instances inside object', () {
      expect(
        () => convexToJson({'hello': DateTime.utc(1970)}),
        _throwsMessage(
          RegExp(
            r'DateTime.*is not a supported Convex type \(present at path '
            r'\.hello in original object',
          ),
        ),
      );
    });

    // BigInts throw in JSON.stringify, so ensure we can format them in errors.
    test("doesn't crash on bigint error", () {
      expect(
        () => convexToJson({
          'bigint': 123,
          'bad': [<int>{}],
        }),
        _throwsMessage(
          'is not a supported Convex type (present at path .bad[0] in '
          'original object {"bigint":"123n","bad":[',
        ),
      );
    });

    test('sorts object keys', () {
      expect(
        (convexToJson({'b': 1.0, 'a': 2.0})! as Map<String, Object?>).keys,
        ['a', 'b'],
      );
    });

    test('encodes special floats, bytes and the commit timestamp', () {
      expect(convexToJson(_nan(negative: false)), {r'$float': 'AAAAAAAA+H8='});
      expect(convexToJson(-0.0), {r'$float': 'AAAAAAAAAIA='});
      expect(convexToJson(1.5), 1.5);
      expect(convexToJson(Uint8List.fromList([1, 2, 3])), {r'$bytes': 'AQID'});
      expect(convexToJson(commitTsPlaceholder), {r'$commitTs': null});
    });

    test('rejects reserved and non-ASCII field names', () {
      expect(
        () => convexToJson({r'$id': 1.0}),
        _throwsMessage("starts with a '\$', which is reserved."),
      );
      expect(
        () => convexToJson({'héllo': 1.0}),
        _throwsMessage('Field names can only contain non-control ASCII'),
      );
    });

    test('names functions and symbols cleanly with their path', () {
      expect(
        () => convexToJson({'cb': () {}}),
        _throwsMessage(
          'Function "[Function]" is not a supported Convex type '
          '(present at path .cb in original object {"cb":"[Function]"})',
        ),
      );
      expect(
        () => convexToJson({'sym': #foo}),
        _throwsMessage(
          'Symbol "Symbol(\\"foo\\")" is not a supported Convex type '
          '(present at path .sym',
        ),
      );
    });
  });

  group('jsonToConvex', () {
    test('deserializes object with BigInt value', () {
      expect(
        jsonToConvex({
          'property': {r'$integer': '/JxOAAAAAAA='},
        }),
        {'property': 5151996},
      );
    });

    test('decodes every JSON number as a double', () {
      final value = jsonToConvex({
        'n': 5,
        'list': <Object?>[1],
      });
      expect((value! as Map<String, Object?>)['n'], isA<double>());
      expect(value, {
        'n': 5.0,
        'list': [1.0],
      });
    });

    test('decodes special floats, bytes and the commit timestamp', () {
      expect(jsonToConvex({r'$float': 'AAAAAAAA+H8='}), isNaN);
      expect(jsonToConvex({r'$bytes': 'AQID'}), Uint8List.fromList([1, 2, 3]));
      expect(jsonToConvex({r'$commitTs': null}), commitTsPlaceholder);
      expect(
        () => jsonToConvex({r'$float': 'AAAAAAAA8D8='}),
        throwsFormatException,
      );
      expect(() => jsonToConvex({r'$set': <Object?>[]}), throwsFormatException);
    });
  });

  group('Our hand-rolled bigint code matches the fast implementation', () {
    test('bigInt to bytes to bigint match', () {
      final random = Random(42);
      final tests = [
        0,
        1,
        -1,
        maxInt64,
        _minInt64,
        for (var i = 0; i < 100; i++)
          (random.nextInt(1 << 32) << 32) | random.nextInt(1 << 32),
      ];
      for (final num in tests) {
        expect(base64ToBigInt(bigIntToBase64(num)), num);
      }
    });
  });

  group('compare', () {
    test('NaNs and negative zero', () {
      final positiveNaN = _nan(negative: false);
      final negativeNaN = _nan(negative: true);
      final values = [negativeNaN, -0.0, 0.0, 1.0, positiveNaN];
      const repr = ['-NaN', '-0', '0', '1', '+NaN'];

      for (var i = 0; i < values.length; i++) {
        for (var j = i + 1; j < values.length; j++) {
          expect(
            compareValues(values[i], values[j]),
            -1,
            reason: 'compare ${repr[i]} ${repr[j]}',
          );
          expect(
            compareValues(values[j], values[i]),
            1,
            reason: 'compare ${repr[j]} ${repr[i]}',
          );
        }
      }
    });

    test('orders values by type, then value', () {
      final ordered = <Object?>[
        undefinedValue,
        null,
        -3,
        5,
        1.5,
        false,
        true,
        'a',
        'b',
        Uint8List.fromList([1]),
        <Object?>[1.0],
        <String, Object?>{'a': 1.0},
      ];
      for (var i = 0; i + 1 < ordered.length; i++) {
        expect(compareValues(ordered[i], ordered[i + 1]), lessThan(0));
      }
    });

    test('compares strings in UTF-8 code point order across surrogates', () {
      // U+E000 sorts before U+1F600 in UTF-8 even though 0xD83D < 0xE000.
      expect(compareValues('\uE000', '😀'), lessThan(0));
      expect(compareValues('😀', '\uE000'), greaterThan(0));
      expect(compareValues('😀', '😀'), 0);
      expect(compareValues('😀', '😁'), lessThan(0));
    });

    test('compares bytes, lists, and objects structurally', () {
      expect(
        compareValues(Uint8List.fromList([1, 2]), Uint8List.fromList([1, 3])),
        lessThan(0),
      );
      expect(
        compareValues(Uint8List.fromList([1, 2]), Uint8List.fromList([1, 2])),
        0,
      );
      expect(
        compareValues(<Object?>[1.0, 'a'], <Object?>[1.0, 'b']),
        lessThan(0),
      );
      expect(
        compareValues(
          <String, Object?>{'b': 1.0, 'a': 2.0},
          <String, Object?>{'a': 2.0, 'b': 1.0},
        ),
        0,
      );
      expect(
        compareValues(<String, Object?>{'a': 1.0}, <String, Object?>{'a': 2.0}),
        lessThan(0),
      );
    });
  });

  group('stringifyValueForError', () {
    test('truncates long values without splitting a surrogate pair', () {
      final long = 'a' * 16368 + '😀' * 10;
      final str = stringifyValueForError(long);
      expect(str, endsWith('a[...truncated]'));
      expect(str.length, 16383);
    });
  });

  group('jsonToConvexOwned & convexToJsonString', () {
    test('jsonToConvexOwned mutates decoded trees in place and matches '
        'jsonToConvex', () {
      final wire = jsonEncode({
        'id': 'doc_1',
        'count': 42,
        'ratio': 1.5,
        'flag': true,
        'empty': null,
        'big': {r'$integer': bigIntToBase64(-9007199254740993)},
        'negZero': {r'$float': 'AAAAAAAAAIA='},
        'nan': {r'$float': 'AAAAAAAA+H8='},
        'bytes': {r'$bytes': 'AQID'},
        'ts': {r'$commitTs': null},
        'list': [
          1,
          2.5,
          'ok',
          {r'$integer': bigIntToBase64(7)},
          {'nestedInt': 9},
        ],
      });
      final reference = jsonToConvex(jsonDecode(wire))! as Map<String, Object?>;
      final ownedRaw = jsonDecode(wire)! as Map<String, Object?>;
      final ownedList = ownedRaw['list']! as List<Object?>;
      final owned = jsonToConvexOwned(ownedRaw)! as Map<String, Object?>;

      expect(identical(owned, ownedRaw), isTrue);
      expect(identical(owned['list'], ownedList), isTrue);
      expect(owned['count'], isA<double>());
      expect(owned['count'], 42.0);
      expect(owned['big'], -9007199254740993);
      expect((owned['negZero']! as double).isNegative, isTrue);
      expect(owned['nan'], isNaN);
      expect(owned['bytes'], Uint8List.fromList([1, 2, 3]));
      expect(identical(owned['ts'], commitTsPlaceholder), isTrue);
      expect(owned['list'], [
        1.0,
        2.5,
        'ok',
        7,
        {'nestedInt': 9.0},
      ]);
      expect(owned['big'], reference['big']);
      expect(owned['list'], reference['list']);
    });

    test('convexToJsonString matches jsonEncode(convexToJson(...))', () {
      final cases = <Value>[
        <String, Value>{},
        {'single': 'value'},
        {'z': 1.0, 'a': -0.0, 'm': _nan(negative: false)},
        {
          'int64': maxInt64,
          'minInt64': _minInt64,
          'inf': double.infinity,
          'negInf': double.negativeInfinity,
          'bytes': Uint8List.fromList([0, 1, 255]),
          'buf': Uint8List.fromList([4, 5]).buffer,
          'commit': commitTsPlaceholder,
          'escaped': 'line1\n"quote"\\slash\t\u0000café🚀',
          'key"quote': 'v',
          r'key\slash': 'w',
          'nested': [
            null,
            true,
            false,
            0.0,
            42.5,
            {'b': 2.0, 'a': 1.0},
          ],
        },
      ];
      for (final value in cases) {
        expect(convexToJsonString(value), jsonEncode(convexToJson(value)));
      }
    });

    test('convexToJsonString preserves error messages and paths', () {
      expect(
        () => convexToJsonString({
          'bigint': 123,
          'bad': [<int>{}],
        }),
        _throwsMessage(
          'is not a supported Convex type (present at path .bad[0] in '
          'original object {"bigint":"123n","bad":[',
        ),
      );
      expect(
        () => convexToJsonString({r'$reserved': 1.0}),
        _throwsMessage("starts with a '\$', which is reserved."),
      );
    });

    test('u64ToLong and longToU64 round-trip fast path and URL-safe input', () {
      for (final bits in [0, 1, 42, maxInt64, _minInt64, -1]) {
        final raw = Long.fromBits(bits);
        final encoded = longToU64(raw);
        expect(u64ToLong(encoded), raw);
        final urlSafe = encoded.replaceAll('+', '-').replaceAll('/', '_');
        expect(u64ToLong(urlSafe), raw);
      }
      expect(() => u64ToLong('bad'), throwsFormatException);
    });

    test('convexArgsFreshEqual matches fresh trees and rejects reused '
        'containers or type mismatches', () {
      expect(convexArgsFreshEqual(const {}, {}), isTrue);
      expect(
        convexArgsFreshEqual(
          {
            'a': 'x',
            'n': 1.5,
            'i': 7,
            'nil': null,
            'nested': {
              'list': <Object?>[1.0, true, 'ok'],
            },
          },
          {
            'a': 'x',
            'n': 1.5,
            'i': 7,
            'nil': null,
            'nested': {
              'list': <Object?>[1.0, true, 'ok'],
            },
          },
        ),
        isTrue,
      );
      // Reused mutable containers must return false so mutations aren't missed.
      final reused = <String, Value>{'k': 'v'};
      expect(convexArgsFreshEqual(reused, reused), isFalse);
      final sharedList = <Object?>[1.0];
      expect(
        convexArgsFreshEqual({'xs': sharedList}, {'xs': sharedList}),
        isFalse,
      );
      // Convex distinguishes int64 vs float64, -0.0 vs 0.0, and null vs absent.
      expect(convexArgsFreshEqual({'n': 1}, {'n': 1.0}), isFalse);
      expect(convexArgsFreshEqual({'n': 0.0}, {'n': -0.0}), isFalse);
      expect(convexArgsFreshEqual({'a': null}, {'b': null}), isFalse);
      expect(
        convexArgsFreshEqual(
          {'n': _nan(negative: false)},
          {'n': _nan(negative: false)},
        ),
        isTrue,
      );
      expect(
        convexArgsFreshEqual(
          {'n': _nan(negative: false)},
          {'n': _nan(negative: true)},
        ),
        isFalse,
      );
    });
  });
}
