import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:snapmon/features/settings/settings_screen.dart';

void main() {
  // GitHub Pages が docs/ を公開する URL。独自ドメインを付けない (docs/CNAME が無い) リポジトリは、
  // https://<owner>.github.io/<リポジトリ名>/ で配信される (https://github.com/bannzai/snapmon/issues/449 )
  final publicPageRoot = Uri.parse('https://bannzai.github.io/snapmon/');

  /// 公開ページの URL [uri] を配信する、docs/ の中の Markdown のファイルと、その permalink。
  /// [uri] が [publicPageRoot] の下に無い時は throw する。
  ({File file, String permalink}) publicPageSource(Uri uri) {
    if (uri.scheme != publicPageRoot.scheme ||
        uri.host != publicPageRoot.host ||
        !uri.path.startsWith(publicPageRoot.path)) {
      throw StateError('$uri が $publicPageRoot の下に無い');
    }
    final pagePath = uri.path.substring(publicPageRoot.path.length);
    return (file: File('docs/$pagePath.md'), permalink: '/$pagePath');
  }

  test('docs/ に独自ドメインの設定 (CNAME) を置かない', () {
    expect(File('docs/CNAME').existsSync(), isFalse);
  });

  test('紹介ページの URL は、GitHub Pages が docs/ を公開する URL の直下を指す', () {
    expect(landingPageUri, publicPageRoot);
  });

  test(
    '利用規約・プライバシーポリシー・アカウントの削除の案内・特定商取引法に基づく表記の URL は、docs/ にファイルがあるパスを指す',
    () {
      for (final uri in [
        termsUri,
        privacyPolicyUri,
        accountDeletionUri,
        specifiedCommercialTransactionsUri,
      ]) {
        expect(
          publicPageSource(uri).file.existsSync(),
          isTrue,
          reason: '$uri',
        );
      }
    },
  );

  test('各ページのファイルは、アプリが開く URL のパスで公開する (permalink が公開の URL からの相対のパスと同じ)', () {
    for (final uri in [
      termsUri,
      privacyPolicyUri,
      accountDeletionUri,
      specifiedCommercialTransactionsUri,
    ]) {
      final source = publicPageSource(uri);
      expect(
        source.file.readAsStringSync(),
        startsWith('---\npermalink: ${source.permalink}\n---\n'),
        reason: '$uri',
      );
    }
  });

  test('利用規約は、Web 版の販売条件を定める特定商取引法に基づく表記へリンクする', () {
    expect(
      File('docs/${termsUri.pathSegments.last}.md').readAsStringSync(),
      contains(
        '[特定商取引法に基づく表記](${specifiedCommercialTransactionsUri.pathSegments.single})',
      ),
    );
  });

  test('特定商取引法に基づく表記は、請求があれば販売事業者の氏名・住所・電話番号を開示することと請求先を書く', () {
    final page = File(
      'docs/${specifiedCommercialTransactionsUri.pathSegments.last}.md',
    ).readAsStringSync();
    expect(page, contains('ご請求をいただいた場合に、遅滞なく電子メールで開示します'));
    expect(page, contains(contactUri.path));
  });
}
