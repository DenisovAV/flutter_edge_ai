// #873: which URLs a finished download may stand for (sameDownloadSource), and
// how core prints one (urlForLog); which URLs get the Hugging Face token
// (isHuggingFaceUrl).
import 'package:flutter_edge_ai/src/utils/network_url.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('sameDownloadSource', () {
    void same(String a, String b) =>
        expect(sameDownloadSource(a, b), isTrue, reason: '$a\n$b');
    void different(String a, String b) =>
        expect(sameDownloadSource(a, b), isFalse, reason: '$a\n$b');

    const blob = 'https://acct.blob.core.windows.net/models/m.task';
    const other = 'https://cdn.example.invalid/m.task';

    test('the query is compared, in any order', () {
      different('$other?id=A', '$other?id=B');
      same('$other?id=A&export=download', '$other?export=download&id=A');
    });

    test('X-Amz-* and X-Goog-* are ignored on any link', () {
      same(
        '$other?X-Amz-Signature=old&X-Amz-Date=1&rev=main',
        '$other?rev=main&X-Amz-Signature=new&X-Amz-Date=2',
      );
      same('$other?X-Goog-Signature=old', '$other?X-Goog-Signature=new');
    });

    test('Azure SAS names: ignored on blob.core.windows.net or with sig, '
        'compared elsewhere', () {
      same('$blob?sp=r&se=1&sig=old', '$blob?sp=r&se=2&sig=new');
      same('$blob?sv=1&sp=r', '$blob?sv=2&sp=w');
      same('$other?sp=a&sig=old', '$other?sp=b&sig=new');
      different('$other?sp=a', '$other?sp=b');
      different('$other?st=a&sr=b', '$other?st=c&sr=b');
    });

    test('CloudFront names: ignored with Key-Pair-Id, compared without', () {
      same(
        '$other?Policy=p1&Signature=s1&Key-Pair-Id=K',
        '$other?Policy=p2&Signature=s2&Key-Pair-Id=K',
      );
      different('$other?policy=a', '$other?policy=b');
      different('$other?expires=1', '$other?expires=2');
      different('$other?Signature=a', '$other?Signature=b');
    });

    test(
      'V2 signed links: Signature and Expires ignored with an access id',
      () {
        same(
          '$other?AWSAccessKeyId=A&Signature=s1&Expires=1',
          '$other?AWSAccessKeyId=B&Signature=s2&Expires=2',
        );
        same(
          '$other?GoogleAccessId=g&Signature=s1&Expires=1',
          '$other?GoogleAccessId=g&Signature=s2&Expires=2',
        );
      },
    );

    test('a token that is not a signing parameter is compared', () {
      different('$other?alt=media&token=a', '$other?alt=media&token=b');
    });
  });

  group('urlForLog', () {
    test('no query, fragment or credentials', () {
      expect(
        urlForLog(
          'https://user:pass@example.invalid:8443/m.task?alt=media&token=t#f',
        ),
        'https://example.invalid:8443/m.task',
      );
      expect(
        urlForLog('https://example.invalid/m.task?key=AIzaSecret'),
        'https://example.invalid/m.task',
      );
    });

    test('a URL that does not parse is not printed', () {
      for (final url in [
        'http://[::1/m?token=secret',
        'not a url?token=secret',
      ]) {
        expect(urlForLog(url), isNot(contains('secret')), reason: url);
      }
    });
  });

  group('isHuggingFaceUrl', () {
    test('huggingface.co and its subdomains', () {
      for (final url in [
        'https://huggingface.co/org/repo/resolve/main/model.litertlm',
        'https://HuggingFace.co/org/repo/resolve/main/model.litertlm',
        'https://cdn-lfs.huggingface.co/repos/ab/cd/model.bin',
        'https://cdn-lfs-us-1.huggingface.co/repos/ab/cd/model.bin',
        'HTTPS://huggingface.co:443/org/repo/resolve/main/m.bin',
      ]) {
        expect(isHuggingFaceUrl(url), isTrue, reason: url);
      }
    });

    test('a URL that is not https gets no token, on any Hugging Face host', () {
      for (final url in [
        'http://huggingface.co/org/repo/resolve/main/model.litertlm',
        'http://huggingface.co:443/org/repo/resolve/main/m.bin',
        'http://cdn-lfs.huggingface.co/repos/ab/cd/model.bin',
        'ws://huggingface.co/org/repo',
        'huggingface.co/org/repo/resolve/main/model.litertlm',
      ]) {
        expect(isHuggingFaceUrl(url), isFalse, reason: url);
      }
    });

    test('a host that only contains the name is not Hugging Face', () {
      for (final url in [
        'https://huggingface.co.example.com/org/repo/m.bin',
        'https://myhuggingface.co/org/repo/m.bin',
        'https://nothuggingface.co/org/repo/m.bin',
        'https://huggingface.co.evil.com/org/repo/m.bin',
        'https://huggingface.com/org/repo/m.bin',
        'https://example.com/huggingface.co/m.bin',
        'https://example.com/m.bin?mirror=huggingface.co',
        'https://huggingface.co@example.com/m.bin',
        'https://example.com#huggingface.co',
        'not a url huggingface.co',
        '',
      ]) {
        expect(isHuggingFaceUrl(url), isFalse, reason: url);
      }
    });

    // A download from huggingface.co is redirected to a signed link on these
    // hosts (`us.aws.cdn.hf.co/xet-bridge-us/…?X-Amz-…`, 2026-12-29), which
    // needs no token; none was sent to them before either.
    test('the redirect hosts of a download do not get the token', () {
      for (final url in [
        'https://us.aws.cdn.hf.co/xet-bridge-us/abc?X-Amz-Signature=x',
        'https://cas-bridge.xethub.hf.co/xet-bridge-us/abc?X-Amz-Signature=x',
        'https://cdn-lfs.hf.co/repos/ab/cd/model.bin',
        'https://hf.co/org/repo/resolve/main/m.bin',
      ]) {
        expect(isHuggingFaceUrl(url), isFalse, reason: url);
      }
    });
  });
}
