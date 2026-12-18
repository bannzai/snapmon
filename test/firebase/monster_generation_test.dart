import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snapmon/features/capture/monster_generator.dart';
import 'package:snapmon/firebase/monster_generation.dart';

void main() {
  group('generationLanguageCode', () {
    test('日本語の端末は ja を返す', () {
      expect(
        generationLanguageCode(preferredLocales: const [Locale('ja', 'JP')]),
        'ja',
      );
    });

    test('英語・スペイン語の端末は、画面に使う言語のコード (en・es) を返す', () {
      expect(
        generationLanguageCode(preferredLocales: const [Locale('en', 'US')]),
        'en',
      );
      expect(
        generationLanguageCode(preferredLocales: const [Locale('es', 'ES')]),
        'es',
      );
    });

    test('翻訳の無い言語を先に、日本語を後に選んだ端末は、画面と同じく ja を返す', () {
      expect(
        generationLanguageCode(
          preferredLocales: const [Locale('xx'), Locale('ja')],
        ),
        'ja',
      );
    });

    test('翻訳の無い言語だけの端末は、画面と同じく en を返す', () {
      expect(
        generationLanguageCode(preferredLocales: const [Locale('xx')]),
        'en',
      );
    });
  });

  group('generateCallableData', () {
    test('英語の端末では、画面の言語のコード en を language として渡す', () {
      expect(
        generateCallableData(
          uid: 'alice',
          requestID: 'request-1',
          maskSource: GenerationMaskSource.crop,
          preferredLocales: const [Locale('en', 'US')],
        ),
        {
          'requestID': 'request-1',
          'photoPath': 'users/alice/photos/request-1',
          'maskPath': 'users/alice/masks/request-1',
          'maskSource': 'crop',
          'language': 'en',
        },
      );
    });

    test('マスクが無い時は maskPath を渡さず、日本語の端末は ja を渡す', () {
      expect(
        generateCallableData(
          uid: 'alice',
          requestID: 'request-1',
          maskSource: GenerationMaskSource.none,
          preferredLocales: const [Locale('ja', 'JP')],
        ),
        {
          'requestID': 'request-1',
          'photoPath': 'users/alice/photos/request-1',
          'maskSource': 'none',
          'language': 'ja',
        },
      );
    });

    test('スペイン語の端末は es を渡す (サーバーが英語で生成する)', () {
      expect(
        generateCallableData(
          uid: 'alice',
          requestID: 'request-1',
          maskSource: GenerationMaskSource.none,
          preferredLocales: const [Locale('es', 'ES')],
        )['language'],
        'es',
      );
    });
  });
}
